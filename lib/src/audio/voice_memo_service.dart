import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'gemma_correction_client.dart';
import 'gemma_model.dart';
import 'transcript_correction_supervisor.dart' show promptFitsContextBudget;
import 'voice_memo_models.dart';
import 'voice_memo_store.dart';

typedef VoiceMemoLog =
    void Function(String source, String message, {bool isError});
typedef VoiceMemoNoteSavedCallback = void Function(String markdownPath);

final class VoiceMemoService {
  VoiceMemoService({
    required this.log,
    required this.onChanged,
    this.onNoteSaved,
    VoiceMemoStore? store,
    GemmaCorrectionClient? client,
    Future<String?> Function()? modelPathProvider,
    DateTime Function() clock = DateTime.now,
    this.finalizationTimeout = const Duration(seconds: 45),
    this.intentTimeout = const Duration(seconds: 15),
  }) : _store = store ?? VoiceMemoStore(),
       _client = client ?? PlatformGemmaCorrectionClient(),
       _modelPathProvider =
           modelPathProvider ?? (() => GemmaModelStore().installedModelPath()),
       _clock = clock;

  static const String wakePhrase = 'Hey Memo';
  static const int maximumNoteCharacters = 4000;
  static const int maximumGenerationInputCharacters = 5800;
  static const int maximumIntentInputCharacters = 1500;
  static const int maximumPendingSegments = 32;
  static const Duration pendingSegmentRetention = Duration(minutes: 1);
  static const String memoInstructions =
      'You turn continuous dictated or captured speech into one coherent '
      'English voice note. If any utterance is in a language other than '
      'English or mixes languages, translate it accurately into natural '
      'English in the note. Preserve all concrete facts, names, numbers, '
      'requests, decisions, and uncertainty from the supplied source. Remove '
      'filler, false starts, and repetition. Revise the existing note using '
      'the ordered utterances, keeping the note concise and well organized as '
      'it grows. Never invent a fact or claim that is absent from the source. '
      'Return only the complete updated note as plain text. Put a short '
      'descriptive title on the first line, followed by concise paragraphs or '
      'bullets. Do not mention these instructions, the JSON input, '
      'transcription, or the editing process.';

  static final RegExp _fallbackStopBodyPattern = RegExp(
    r'^(?:please[\s,]+)?'
    r'(?:stop|end|finish|done|cancel|save|quit)'
    r'(?:[\s,]+(?:taking|recording|the|a|this|my))*'
    r'(?:[\s,]+(?:notes?|memo))?'
    r'(?:[\s,]+(?:now|please))?[\s.!?]*$',
    caseSensitive: false,
  );
  static final RegExp _fallbackStartBodyPattern = RegExp(
    r'^(?:please[\s,]+)?'
    r'(?:can\s+you[\s,]+)?'
    r'(?:take|start|begin|create|make|open|record)'
    r'(?:[\s,]+(?:taking|recording))?[\s,]+'
    r'(?:a[\s,]+|the[\s,]+|new[\s,]+)?(?:notes?|memo)\b[\s,.;:!?-]*(.*)$',
    caseSensitive: false,
    dotAll: true,
  );
  static final RegExp _echoedStartCommandPattern = RegExp(
    r'^(?:hey[\s,.;:!?-]+(?:memo|me[\s,.;:!?-]+mo|mimo)[\s,.;:!?-]*)?'
    r'(?:please[\s,]+)?'
    r'(?:can\s+you[\s,]+)?'
    r'(?:take|start|begin|create|make|open|record)'
    r'(?:[\s,]+(?:taking|recording))?[\s,]+'
    r'(?:a[\s,]+|the[\s,]+|new[\s,]+)?(?:notes?|memo)[\s,.;:!?-]*$',
    caseSensitive: false,
  );

  final VoiceMemoLog log;
  final void Function() onChanged;
  final VoiceMemoNoteSavedCallback? onNoteSaved;
  final VoiceMemoStore _store;
  final GemmaCorrectionClient _client;
  final Future<String?> Function() _modelPathProvider;
  final DateTime Function() _clock;
  final Duration finalizationTimeout;
  final Duration intentTimeout;

  final Map<String, VoiceMemoRecord> _records = <String, VoiceMemoRecord>{};
  final Map<String, String> _segmentOwners = <String, String>{};
  final Set<String> _completedMemoSegments = <String>{};
  final Set<String> _openSegments = <String>{};
  final Set<String> _awaitingRawSegments = <String>{};
  final Set<String> _awaitingFinalSegments = <String>{};
  final Map<String, String> _pendingControlRawTranscripts = <String, String>{};
  final Map<String, _PendingMemoSegment> _pendingSegments =
      <String, _PendingMemoSegment>{};

  String? _activeId;
  Timer? _finalizationTimer;
  Future<void> _storageTail = Future<void>.value();
  Future<void> _acceptFinalTail = Future<void>.value();
  bool _generationActive = false;
  bool _generationRequested = false;
  bool _initialized = false;
  bool _disposed = false;
  int _inputRevision = 0;
  int _generatedInputRevision = -1;
  String? lastFinalizedId;

  List<VoiceMemoRecord> get records {
    final values = _records.values.toList(growable: false)
      ..sort((left, right) => right.updatedAt.compareTo(left.updatedAt));
    return List<VoiceMemoRecord>.unmodifiable(values);
  }

  VoiceMemoRecord? get activeMemo =>
      _activeId == null ? null : _records[_activeId];
  bool get isActive => activeMemo?.isActive ?? false;
  bool get isFinalizing => activeMemo?.status == VoiceMemoStatus.finalizing;

  /// Live line-by-line transcript feed for the G2 glasses while a memo is
  /// active: empty on trigger (so the glasses stay on one listening header
  /// line) and one newline-separated line per captured transcript as it
  /// arrives.
  String get displayText {
    final active = activeMemo;
    if (active == null) {
      return '';
    }
    final transcripts = active.sources
        .map((source) => source.memoText.trim())
        .where((text) => text.isNotEmpty)
        .toList(growable: false);
    if (transcripts.isNotEmpty) {
      return transcripts.join('\n');
    }
    return active.note.trim();
  }

  static String buildIntentClassificationInstructions({
    required bool memoActive,
  }) =>
      'You classify voice commands for the local Hey Memo note-taking '
      'assistant. A note session is currently '
      '${memoActive ? 'ACTIVE' : 'INACTIVE'}.\n'
      'The wake phrase "Hey Memo" may appear as an ASR variant such as '
      '"Hey me mo" or "Hey mimo".\n'
      'Classify the utterance into exactly one intent:\n'
      '- "start_note": The speaker asks Hey Memo to start or take a note '
      '(for example: "Hey Memo take a note", "Hey Memo start taking notes", '
      '"Hey Memo start a note", "Hey Memo take a note about ..."). '
      'If the speaker also dictates note content immediately after the '
      'command phrase, put only that dictated content in "content"; '
      'otherwise set "content" to "". Never copy command words like '
      '"Hey Memo" or "take a note" into "content".\n'
      '- "stop_note": The speaker asks to stop, end, or finish taking the '
      'note (for example: "Hey Memo stop", "Hey Memo stop taking note", '
      '"Hey Memo stop taking notes", "Hey Memo end taking note", '
      '"Hey Memo finish the note", "Hey Memo done", "end taking note", '
      '"stop taking note"). Set "content" to "".\n'
      '- "none": Anything else, including casual remarks, questions, '
      'greetings, bare "Hey Memo" with no command, or ordinary speech not '
      'asking to start or stop note taking. Set "content" to "".\n'
      'Return ONLY a single JSON object with keys "intent" and "content", '
      'for example {"intent":"start_note","content":""} or '
      '{"intent":"stop_note","content":""} or '
      '{"intent":"none","content":""}. '
      'Do not add markdown, code fences, or explanations.';

  static MemoIntentClassification parseIntentClassification(
    String candidate, {
    required String utterance,
  }) {
    var cleaned = candidate.trim();
    cleaned = cleaned
        .replaceFirst(RegExp(r'^```(?:json)?\s*', caseSensitive: false), '')
        .replaceFirst(RegExp(r'\s*```$'), '')
        .trim();
    if (cleaned.isEmpty) {
      throw const FormatException('The memo intent classification is empty.');
    }

    final startBrace = cleaned.indexOf('{');
    final endBrace = cleaned.lastIndexOf('}');
    if (startBrace >= 0 && endBrace > startBrace) {
      final jsonSlice = cleaned.substring(startBrace, endBrace + 1);
      final decoded = jsonDecode(jsonSlice);
      if (decoded is Map<Object?, Object?>) {
        final intent = _parseIntentLabel('${decoded['intent'] ?? ''}');
        if (intent == null) {
          throw const FormatException('The memo intent label is unrecognized.');
        }
        if (intent != MemoIntent.startNote) {
          return MemoIntentClassification(intent: intent);
        }
        final rawContent = decoded['content'];
        final content = rawContent is String
            ? _sanitizeStartContent(rawContent, utterance: utterance)
            : '';
        return MemoIntentClassification(intent: intent, content: content);
      }
    }

    final labelOnly = cleaned
        .replaceAll(RegExp(r'^[\s"`*]+|[\s"`*.,!?;:]+$'), '')
        .trim();
    final intent = _parseIntentLabel(labelOnly);
    if (intent == null) {
      throw const FormatException('The memo intent response is invalid.');
    }
    if (intent != MemoIntent.startNote) {
      return MemoIntentClassification(intent: intent);
    }
    final fallbackContent = _extractFallbackStartContent(utterance);
    return MemoIntentClassification(intent: intent, content: fallbackContent);
  }

  /// Deterministic local fallback used only when Gemma is unavailable, times
  /// out, or returns unparseable output so start/stop note control stays safe.
  static MemoIntentClassification classifyIntentFallback(
    String utterance, {
    required bool memoActive,
  }) {
    final trimmed = utterance.trim();
    if (trimmed.isEmpty) {
      return const MemoIntentClassification(intent: MemoIntent.none);
    }
    if (memoActive && MemoInvocation.isStandaloneStopCandidate(trimmed)) {
      return const MemoIntentClassification(intent: MemoIntent.stopNote);
    }
    final invocation = MemoInvocation.parseAcousticVariant(trimmed);
    if (invocation == null) {
      return const MemoIntentClassification(intent: MemoIntent.none);
    }
    final body = invocation.body.trim();
    if (body.isEmpty) {
      return const MemoIntentClassification(intent: MemoIntent.none);
    }
    if (_fallbackStopBodyPattern.hasMatch(body)) {
      return const MemoIntentClassification(intent: MemoIntent.stopNote);
    }
    final startMatch = _fallbackStartBodyPattern.firstMatch(body);
    if (startMatch != null) {
      final content = _sanitizeStartContent(
        startMatch.group(1) ?? '',
        utterance: trimmed,
      );
      return MemoIntentClassification(
        intent: MemoIntent.startNote,
        content: content,
      );
    }
    return const MemoIntentClassification(intent: MemoIntent.none);
  }

  static MemoIntent? _parseIntentLabel(String raw) {
    final normalized = raw
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[\s-]+'), '_');
    return switch (normalized) {
      'start_note' || 'startnote' || 'start' => MemoIntent.startNote,
      'stop_note' || 'stopnote' || 'stop' || 'end_note' => MemoIntent.stopNote,
      'none' || 'other' => MemoIntent.none,
      _ => null,
    };
  }

  static String _sanitizeStartContent(
    String candidate, {
    required String utterance,
  }) {
    final cleaned = candidate
        .replaceAll(
          RegExp(r'[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]'),
          '',
        )
        .trim();
    if (cleaned.isEmpty || _echoedStartCommandPattern.hasMatch(cleaned)) {
      return '';
    }
    if (cleaned.length > utterance.length + 32) {
      return _extractFallbackStartContent(utterance);
    }
    return cleaned;
  }

  static String _extractFallbackStartContent(String utterance) {
    final invocation = MemoInvocation.parseAcousticVariant(utterance);
    if (invocation == null) {
      return '';
    }
    final startMatch = _fallbackStartBodyPattern.firstMatch(invocation.body);
    if (startMatch == null) {
      return '';
    }
    final extracted = (startMatch.group(1) ?? '').trim();
    return _echoedStartCommandPattern.hasMatch(extracted) ? '' : extracted;
  }

  Future<void> initialize() async {
    if (_initialized || _disposed) {
      return;
    }
    _initialized = true;
    await _store.initialize();
    final loaded = await _store.loadRecords();
    for (final record in loaded) {
      var retained = record;
      if (record.isActive) {
        retained = record.copyWith(
          status: VoiceMemoStatus.interrupted,
          note: record.note.isEmpty ? _fallbackNote(record.sources) : null,
          updatedAt: _now(),
          errorCode: 'app_restarted',
        );
        await _store.save(retained);
      }
      _records[retained.id] = retained;
    }
    onChanged();
  }

  Future<List<String>> savedMarkdownPaths() async {
    if (!_initialized || _disposed) {
      return const <String>[];
    }
    await _storageTail;
    return _store.savedMarkdownPaths(records: _records.values);
  }

  /// Records a raw transcript for a live memo or buffers it while waiting for
  /// intent classification when no memo is active.
  bool acceptRawTranscript(String segmentId, String transcript) {
    if (_disposed || segmentId.isEmpty || transcript.trim().isEmpty) {
      return false;
    }
    if (_completedMemoSegments.contains(segmentId)) {
      return true;
    }
    final active = activeMemo;
    if (active == null) {
      _rememberPendingRaw(segmentId, transcript);
      return false;
    }
    final owner = _segmentOwners[segmentId];
    if (active.status == VoiceMemoStatus.finalizing &&
        owner != active.id &&
        !_awaitingRawSegments.contains(segmentId)) {
      return false;
    }
    _segmentOwners[segmentId] = active.id;
    _openSegments.remove(segmentId);
    _awaitingRawSegments.remove(segmentId);
    _awaitingFinalSegments.add(segmentId);
    if (_isActiveControlCandidate(transcript)) {
      _pendingControlRawTranscripts[segmentId] = transcript.trim();
      return true;
    }
    _upsertSource(
      segmentId: segmentId,
      rawTranscript: transcript,
      memoText: transcript.trim(),
    );
    return true;
  }

  /// Classifies "Hey Memo" intents (and standalone stop-note commands while
  /// active) and consumes transcribed or translated utterances for the active
  /// continuous note.
  Future<bool> acceptFinalTranscript(
    String segmentId,
    String transcript, {
    String? rawTranscript,
  }) {
    final completer = Completer<bool>();
    final next = _acceptFinalTail.then((_) async {
      try {
        final consumed = await _acceptFinalTranscriptSerialized(
          segmentId,
          transcript,
          rawTranscript: rawTranscript,
        );
        completer.complete(consumed);
      } on Object catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    _acceptFinalTail = next.then<void>((_) {}, onError: (_) {});
    return completer.future;
  }

  Future<bool> _acceptFinalTranscriptSerialized(
    String segmentId,
    String transcript, {
    String? rawTranscript,
  }) async {
    if (_disposed || segmentId.isEmpty || transcript.trim().isEmpty) {
      if (segmentId.isNotEmpty) {
        discardSegment(segmentId);
      }
      return false;
    }
    if (_completedMemoSegments.contains(segmentId)) {
      return true;
    }
    final active = activeMemo;
    if (active == null) {
      return _handleInactiveFinalTranscript(
        segmentId: segmentId,
        transcript: transcript,
        rawTranscript: rawTranscript,
      );
    }
    return _handleActiveFinalTranscript(
      active: active,
      segmentId: segmentId,
      transcript: transcript,
      rawTranscript: rawTranscript,
    );
  }

  Future<bool> _handleInactiveFinalTranscript({
    required String segmentId,
    required String transcript,
    String? rawTranscript,
  }) async {
    final pending = _pendingSegments[segmentId];
    final effectiveRaw = (rawTranscript ?? pending?.rawTranscript ?? transcript)
        .trim();
    final hasWake =
        MemoInvocation.hasWakeEvidence(effectiveRaw) &&
        MemoInvocation.hasWakeEvidence(transcript);
    if (!hasWake) {
      _rememberPendingFinal(segmentId, effectiveRaw, transcript);
      return false;
    }
    final classification = await _classifyIntent(
      utterance: transcript.trim(),
      memoActive: false,
    );
    if (_disposed) {
      return false;
    }
    final currentActive = activeMemo;
    if (currentActive != null) {
      return _applyActiveClassification(
        active: currentActive,
        segmentId: segmentId,
        effectiveRaw: effectiveRaw,
        transcript: transcript.trim(),
        classification: classification,
      );
    }
    if (classification.intent != MemoIntent.startNote) {
      _pendingSegments.remove(segmentId);
      log(
        'Memo',
        '[WorkBench][Memo] state=intent_ignored '
            'intent=${classification.intent.wireName} active=false',
      );
      return false;
    }
    _startMemo(
      segmentId: segmentId,
      rawTranscript: effectiveRaw,
      initialContent: classification.content,
      finalTranscript: transcript.trim(),
    );
    await _claimPendingSegments(segmentId);
    return true;
  }

  Future<bool> _handleActiveFinalTranscript({
    required VoiceMemoRecord active,
    required String segmentId,
    required String transcript,
    String? rawTranscript,
  }) async {
    if (_segmentOwners[segmentId] != active.id) {
      if (active.status == VoiceMemoStatus.finalizing) {
        return false;
      }
      _segmentOwners[segmentId] = active.id;
    }
    _openSegments.remove(segmentId);
    _awaitingRawSegments.remove(segmentId);
    _awaitingFinalSegments.remove(segmentId);
    final pendingControlRaw = _pendingControlRawTranscripts.remove(segmentId);
    final existing = _sourceFor(active, segmentId);
    final effectiveRaw =
        (rawTranscript ??
                pendingControlRaw ??
                existing?.rawTranscript ??
                transcript)
            .trim();
    final trimmedTranscript = transcript.trim();
    final isWakeControl =
        MemoInvocation.hasWakeEvidence(effectiveRaw) &&
        MemoInvocation.hasWakeEvidence(trimmedTranscript);
    final isStandaloneStop =
        MemoInvocation.isStandaloneStopCandidate(trimmedTranscript) ||
        MemoInvocation.isStandaloneStopCandidate(effectiveRaw);

    if (isWakeControl || isStandaloneStop) {
      if (active.status == VoiceMemoStatus.finalizing) {
        _markCompletedSegment(segmentId);
        _finishIfSettled();
        return true;
      }
      final classification = await _classifyIntent(
        utterance: trimmedTranscript,
        memoActive: true,
      );
      if (_disposed) {
        return true;
      }
      final latest = activeMemo;
      if (latest == null || latest.id != active.id) {
        return true;
      }
      return _applyActiveClassification(
        active: latest,
        segmentId: segmentId,
        effectiveRaw: effectiveRaw,
        transcript: trimmedTranscript,
        classification: classification,
      );
    }

    _upsertSource(
      segmentId: segmentId,
      rawTranscript: effectiveRaw,
      memoText: trimmedTranscript,
      finalTranscript: trimmedTranscript,
    );
    _finishIfSettled();
    return true;
  }

  bool _applyActiveClassification({
    required VoiceMemoRecord active,
    required String segmentId,
    required String effectiveRaw,
    required String transcript,
    required MemoIntentClassification classification,
  }) {
    switch (classification.intent) {
      case MemoIntent.stopNote:
        _markCompletedSegment(segmentId);
        log('Memo', '[WorkBench][Memo] state=stop_requested source=voice_intent');
        requestFinalize(reason: 'voice_stop');
        return true;
      case MemoIntent.startNote:
        log(
          'Memo',
          '[WorkBench][Memo] state=start_ignored reason=already_active '
              'has_content=${classification.content.isNotEmpty}',
        );
        if (classification.content.isNotEmpty) {
          _upsertSource(
            segmentId: segmentId,
            rawTranscript: effectiveRaw,
            memoText: classification.content,
            finalTranscript: transcript,
          );
        } else {
          _markCompletedSegment(segmentId);
        }
        _finishIfSettled();
        return true;
      case MemoIntent.none:
        final stripped =
            MemoInvocation.parseAcousticVariant(transcript)?.body ?? transcript;
        if (stripped.isNotEmpty) {
          _upsertSource(
            segmentId: segmentId,
            rawTranscript: effectiveRaw,
            memoText: stripped,
            finalTranscript: transcript,
          );
        } else {
          _markCompletedSegment(segmentId);
        }
        _finishIfSettled();
        return true;
    }
  }

  void speechStarted(String segmentId) {
    final active = activeMemo;
    if (_disposed || segmentId.isEmpty) {
      return;
    }
    if (active == null) {
      _rememberPendingSpeechStart(segmentId);
      return;
    }
    if (active.status == VoiceMemoStatus.finalizing) {
      return;
    }
    _segmentOwners[segmentId] = active.id;
    _openSegments.add(segmentId);
    _awaitingRawSegments.add(segmentId);
    _setActive(
      active.copyWith(status: VoiceMemoStatus.listening, updatedAt: _now()),
    );
    log(
      'Memo',
      '[WorkBench][Memo] state=speech_started '
          'pending_segments=${_awaitingRawSegments.length}',
    );
  }

  void speechEnded(String segmentId) {
    final active = activeMemo;
    if (_disposed || segmentId.isEmpty) {
      return;
    }
    if (active == null) {
      _rememberPendingSpeechEnd(segmentId);
      return;
    }
    if (_segmentOwners[segmentId] != active.id) {
      return;
    }
    _openSegments.remove(segmentId);
    if (active.status == VoiceMemoStatus.finalizing) {
      _finishIfSettled();
    }
  }

  /// Releases tracking for a speech segment whose STT result was empty or
  /// overlap-only so memo finalization never waits on it.
  void discardSegment(String segmentId) {
    if (_disposed || segmentId.isEmpty) {
      return;
    }
    _openSegments.remove(segmentId);
    _awaitingRawSegments.remove(segmentId);
    _awaitingFinalSegments.remove(segmentId);
    _pendingControlRawTranscripts.remove(segmentId);
    _pendingSegments.remove(segmentId);
    final active = activeMemo;
    if (active != null && _segmentOwners[segmentId] == active.id) {
      _segmentOwners.remove(segmentId);
      if (active.status == VoiceMemoStatus.finalizing) {
        _finishIfSettled();
      }
    }
  }

  void requestFinalize({required String reason}) {
    final active = activeMemo;
    if (_disposed || active == null) {
      return;
    }
    _setActive(
      active.copyWith(status: VoiceMemoStatus.finalizing, updatedAt: _now()),
    );
    _finalizationTimer?.cancel();
    _finalizationTimer = Timer(finalizationTimeout, () {
      _finalizationTimer = null;
      _finalize(force: true, reason: 'finalization_timeout');
    });
    log(
      'Memo',
      '[WorkBench][Memo] state=finalizing reason=$reason '
          'pending_raw=${_awaitingRawSegments.length} '
          'pending_final=${_awaitingFinalSegments.length}',
    );
    if (_inputRevision > _generatedInputRevision &&
        active.sources.any((source) => source.memoText.trim().isNotEmpty)) {
      _requestGeneration();
    }
    _finishIfSettled();
  }

  void handleWearableDisconnect() {
    if (isActive) {
      requestFinalize(reason: 'wearable_disconnected');
    }
  }

  Future<MemoIntentClassification> _classifyIntent({
    required String utterance,
    required bool memoActive,
  }) async {
    final boundedUtterance = utterance.length <= maximumIntentInputCharacters
        ? utterance
        : utterance.substring(0, maximumIntentInputCharacters);
    final instructions = buildIntentClassificationInstructions(
      memoActive: memoActive,
    );
    try {
      final modelPath = await _modelPathProvider();
      if (modelPath == null) {
        throw StateError('memo_model_missing');
      }
      if (!promptFitsContextBudget(
        instructions: instructions,
        transcript: boundedUtterance,
      )) {
        throw StateError('prompt_too_long');
      }
      final result = await _client.correct(
        GemmaCorrectionRequest(
          modelPath: modelPath,
          modelId: gemma4E4bModel.id,
          instructions: instructions,
          transcript: boundedUtterance,
          timeoutMs: intentTimeout.inMilliseconds,
          task: GemmaTextTask.memoIntent,
        ),
      );
      final parsed = parseIntentClassification(
        result.correctedText,
        utterance: boundedUtterance,
      );
      log(
        'Memo',
        '[WorkBench][Memo] state=intent_classified '
            'intent=${parsed.intent.wireName} active=$memoActive '
            'provider=${result.provider} source=gemma '
            'has_content=${parsed.content.isNotEmpty} '
            'inference_ms=${result.inferenceMs}',
      );
      return parsed;
    } on Object catch (error) {
      final fallback = classifyIntentFallback(
        boundedUtterance,
        memoActive: memoActive,
      );
      log(
        'Memo',
        '[WorkBench][Memo] state=intent_fallback '
            'intent=${fallback.intent.wireName} active=$memoActive '
            'error_code=${_errorCode(error)}',
        isError: true,
      );
      return fallback;
    }
  }

  void _startMemo({
    required String segmentId,
    required String rawTranscript,
    required String initialContent,
    required String finalTranscript,
  }) {
    final now = _now();
    final id = _newMemoId(now);
    final trimmedContent = initialContent.trim();
    final sources = trimmedContent.isEmpty
        ? const <VoiceMemoSource>[]
        : <VoiceMemoSource>[
            VoiceMemoSource(
              segmentId: segmentId,
              rawTranscript: rawTranscript.trim(),
              memoText: trimmedContent,
              finalTranscript: finalTranscript.trim(),
            ),
          ];
    final record = VoiceMemoRecord(
      id: id,
      status: VoiceMemoStatus.listening,
      note: '',
      sources: sources,
      revision: 0,
      createdAt: now,
      updatedAt: now,
    );
    _records[id] = record;
    _activeId = id;
    _segmentOwners[segmentId] = id;
    _markCompletedSegment(segmentId);
    _inputRevision = sources.isEmpty ? 0 : 1;
    _generatedInputRevision = sources.isEmpty ? 0 : -1;
    _persist(record);
    onChanged();
    log(
      'Memo',
      '[WorkBench][Memo] state=started source=live '
          'has_initial_text=${trimmedContent.isNotEmpty}',
    );
    if (trimmedContent.isNotEmpty) {
      _requestGeneration();
    }
  }

  void _upsertSource({
    required String segmentId,
    required String rawTranscript,
    required String memoText,
    String? finalTranscript,
  }) {
    final active = activeMemo;
    if (active == null) {
      return;
    }
    final sources = active.sources.toList(growable: true);
    final index = sources.indexWhere((source) => source.segmentId == segmentId);
    final next = VoiceMemoSource(
      segmentId: segmentId,
      rawTranscript: rawTranscript.trim(),
      memoText: memoText.trim(),
      finalTranscript: finalTranscript?.trim(),
    );
    final previous = index < 0 ? null : sources[index];
    if (index < 0) {
      sources.add(next);
    } else {
      sources[index] = next;
    }
    final changed =
        previous == null ||
        previous.memoText != next.memoText ||
        previous.finalTranscript != next.finalTranscript;
    _setActive(active.copyWith(sources: sources, updatedAt: _now()));
    if (changed) {
      _inputRevision++;
    }
    if (changed && next.memoText.isNotEmpty && finalTranscript != null) {
      _requestGeneration();
    }
  }

  void _rememberPendingSpeechStart(String segmentId) {
    final now = _now();
    final pending = _pendingSegments.putIfAbsent(
      segmentId,
      () => _PendingMemoSegment(observedAt: now),
    );
    pending
      ..startedAt ??= now
      ..observedAt = now;
    _prunePendingSegments(now);
  }

  void _rememberPendingSpeechEnd(String segmentId) {
    final now = _now();
    final pending = _pendingSegments.putIfAbsent(
      segmentId,
      () => _PendingMemoSegment(observedAt: now),
    );
    pending
      ..endedAt = now
      ..observedAt = now;
    _prunePendingSegments(now);
  }

  void _rememberPendingRaw(String segmentId, String transcript) {
    final now = _now();
    final pending = _pendingSegments.putIfAbsent(
      segmentId,
      () => _PendingMemoSegment(observedAt: now),
    );
    pending
      ..rawTranscript = transcript.trim()
      ..observedAt = now;
    _prunePendingSegments(now);
  }

  void _rememberPendingFinal(
    String segmentId,
    String rawTranscript,
    String finalTranscript,
  ) {
    final now = _now();
    final pending = _pendingSegments.putIfAbsent(
      segmentId,
      () => _PendingMemoSegment(observedAt: now),
    );
    pending
      ..rawTranscript ??= rawTranscript.trim()
      ..finalTranscript = finalTranscript.trim()
      ..observedAt = now;
    _prunePendingSegments(now);
  }

  void _prunePendingSegments(DateTime now) {
    _pendingSegments.removeWhere(
      (_, pending) =>
          now.difference(pending.observedAt) > pendingSegmentRetention,
    );
    while (_pendingSegments.length > maximumPendingSegments) {
      _pendingSegments.remove(_pendingSegments.keys.first);
    }
  }

  Future<void> _claimPendingSegments(String activationSegmentId) async {
    final active = activeMemo;
    if (active == null) {
      return;
    }
    final entries = _pendingSegments.entries.toList(growable: false);
    final activationIndex = entries.indexWhere(
      (entry) => entry.key == activationSegmentId,
    );
    if (activationIndex < 0) {
      return;
    }

    final claimedFinals = <MapEntry<String, _PendingMemoSegment>>[];
    for (var index = activationIndex + 1; index < entries.length; index++) {
      final entry = entries[index];
      final segmentId = entry.key;
      final pending = entry.value;
      _segmentOwners[segmentId] = active.id;
      final rawTranscript = pending.rawTranscript;
      final finalTranscript = pending.finalTranscript;
      if (finalTranscript != null && finalTranscript.isNotEmpty) {
        claimedFinals.add(entry);
        continue;
      }
      if (pending.startedAt != null &&
          pending.endedAt == null &&
          (rawTranscript == null || rawTranscript.isEmpty)) {
        _openSegments.add(segmentId);
      }
      if (rawTranscript == null || rawTranscript.isEmpty) {
        _awaitingRawSegments.add(segmentId);
      } else {
        _awaitingFinalSegments.add(segmentId);
        if (_isActiveControlCandidate(rawTranscript)) {
          _pendingControlRawTranscripts[segmentId] = rawTranscript;
        } else {
          _upsertSource(
            segmentId: segmentId,
            rawTranscript: rawTranscript,
            memoText: rawTranscript,
          );
        }
      }
    }

    for (final entry in entries) {
      _pendingSegments.remove(entry.key);
    }

    log(
      'Memo',
      '[WorkBench][Memo] state=pending_claimed '
          'segments=${max(0, entries.length - activationIndex - 1)} '
          'pending_raw=${_awaitingRawSegments.length}',
    );

    for (final entry in claimedFinals) {
      final current = activeMemo;
      if (_disposed || current == null || current.id != active.id) {
        break;
      }
      await _handleActiveFinalTranscript(
        active: current,
        segmentId: entry.key,
        transcript: entry.value.finalTranscript!,
        rawTranscript: entry.value.rawTranscript,
      );
    }
  }

  void _requestGeneration() {
    if (_disposed || activeMemo == null) {
      return;
    }
    if (_generationActive) {
      _generationRequested = true;
      return;
    }
    unawaited(_generate());
  }

  Future<void> _generate() async {
    final active = activeMemo;
    if (_disposed || active == null || _generationActive) {
      return;
    }
    final utterances = active.sources
        .map((source) => source.memoText.trim())
        .where((text) => text.isNotEmpty)
        .toList(growable: false);
    if (utterances.isEmpty) {
      _generatedInputRevision = max(_generatedInputRevision, _inputRevision);
      _finishIfSettled();
      return;
    }
    _generationActive = true;
    _generationRequested = false;
    final inputRevision = _inputRevision;
    if (active.status != VoiceMemoStatus.finalizing) {
      _setActive(
        active.copyWith(status: VoiceMemoStatus.revising, updatedAt: _now()),
      );
    }
    try {
      final modelPath = await _modelPathProvider();
      if (modelPath == null) {
        throw StateError('memo_model_missing');
      }
      final current = activeMemo;
      if (current == null) {
        return;
      }
      final requestInput = _generationInput(current.note, utterances);
      if (!promptFitsContextBudget(
        instructions: memoInstructions,
        transcript: requestInput,
      )) {
        throw StateError('prompt_too_long');
      }
      final result = await _client.correct(
        GemmaCorrectionRequest(
          modelPath: modelPath,
          modelId: gemma4E4bModel.id,
          instructions: memoInstructions,
          transcript: requestInput,
          timeoutMs: 30000,
          task: GemmaTextTask.memoRevision,
        ),
      );
      if (_disposed || activeMemo?.id != current.id) {
        return;
      }
      final note = _validateNote(result.correctedText);
      final latest = activeMemo!;
      _setActive(
        latest.copyWith(
          status: latest.status == VoiceMemoStatus.finalizing
              ? VoiceMemoStatus.finalizing
              : VoiceMemoStatus.listening,
          note: note,
          revision: latest.revision + 1,
          updatedAt: _now(),
          clearError: true,
        ),
      );
      log(
        'Memo',
        '[WorkBench][Memo] state=revision_completed '
            'revision=${latest.revision + 1} provider=${result.provider} '
            'input_revision=$inputRevision characters=${note.length}',
      );
    } on Object catch (error) {
      final latest = activeMemo;
      if (latest != null) {
        _setActive(
          latest.copyWith(
            status: latest.status == VoiceMemoStatus.finalizing
                ? VoiceMemoStatus.finalizing
                : VoiceMemoStatus.listening,
            note: latest.note.isEmpty ? _fallbackNote(latest.sources) : null,
            updatedAt: _now(),
            errorCode: _errorCode(error),
          ),
        );
      }
      log(
        'Memo',
        '[WorkBench][Memo] state=revision_failed '
            'error_code=${_errorCode(error)} raw=preserved',
        isError: true,
      );
    } finally {
      _generatedInputRevision = max(_generatedInputRevision, inputRevision);
      _generationActive = false;
      final rerun = _generationRequested || inputRevision != _inputRevision;
      _generationRequested = false;
      if (rerun && activeMemo != null) {
        _requestGeneration();
      } else {
        _finishIfSettled();
      }
    }
  }

  String _generationInput(String currentNote, List<String> utterances) {
    var retained = utterances.toList(growable: true);
    var encoded = jsonEncode(<String, Object>{
      'currentNote': currentNote,
      'utterances': retained,
    });
    while (encoded.length > maximumGenerationInputCharacters &&
        retained.length > 1) {
      retained.removeAt(0);
      encoded = jsonEncode(<String, Object>{
        'currentNote': currentNote,
        'utterances': retained,
      });
    }
    if (encoded.length <= maximumGenerationInputCharacters) {
      return encoded;
    }
    var clippedNote = currentNote;
    var clippedUtterance = retained.last;
    while (encoded.length > maximumGenerationInputCharacters &&
        clippedUtterance.length > 1) {
      final excess = encoded.length - maximumGenerationInputCharacters;
      final cut = min(clippedUtterance.length - 1, max(1, excess));
      clippedUtterance = clippedUtterance.substring(cut);
      encoded = jsonEncode(<String, Object>{
        'currentNote': clippedNote,
        'utterances': <String>[clippedUtterance],
      });
    }
    while (encoded.length > maximumGenerationInputCharacters &&
        clippedNote.length > 1) {
      final excess = encoded.length - maximumGenerationInputCharacters;
      final cut = min(clippedNote.length - 1, max(1, excess));
      clippedNote = clippedNote.substring(cut);
      encoded = jsonEncode(<String, Object>{
        'currentNote': clippedNote,
        'utterances': <String>[clippedUtterance],
      });
    }
    return encoded;
  }

  void _finishIfSettled() {
    final active = activeMemo;
    if (active == null || active.status != VoiceMemoStatus.finalizing) {
      return;
    }
    final owned = active.id;
    final hasOpen = _openSegments.any(
      (segmentId) => _segmentOwners[segmentId] == owned,
    );
    final awaitsRaw = _awaitingRawSegments.any(
      (segmentId) => _segmentOwners[segmentId] == owned,
    );
    final awaitsFinal = _awaitingFinalSegments.any(
      (segmentId) => _segmentOwners[segmentId] == owned,
    );
    if (hasOpen ||
        awaitsRaw ||
        awaitsFinal ||
        _generationActive ||
        _generationRequested) {
      return;
    }
    _finalize(force: false, reason: 'settled');
  }

  void _finalize({required bool force, required String reason}) {
    final active = activeMemo;
    if (active == null) {
      return;
    }
    _finalizationTimer?.cancel();
    _finalizationTimer = null;
    final now = _now();
    final note = active.note.isEmpty
        ? _fallbackNote(active.sources)
        : active.note;
    final finalized = active.copyWith(
      status: VoiceMemoStatus.finalized,
      note: note,
      updatedAt: now,
      finalizedAt: now,
      errorCode: force && active.errorCode == null
          ? 'finalization_timeout'
          : null,
    );
    _records[active.id] = finalized;
    lastFinalizedId = active.id;
    _activeId = null;
    final completedSegments = _segmentOwners.entries
        .where((entry) => entry.value == active.id)
        .map((entry) => entry.key)
        .toList(growable: false);
    for (final segmentId in completedSegments) {
      _markCompletedSegment(segmentId);
    }
    _segmentOwners.removeWhere((_, memoId) => memoId == active.id);
    _openSegments.clear();
    _awaitingRawSegments.clear();
    _awaitingFinalSegments.clear();
    _pendingControlRawTranscripts.clear();
    _persist(finalized);
    onChanged();
    log(
      'Memo',
      '[WorkBench][Memo] state=finalized reason=$reason '
          'revision=${finalized.revision} sources=${finalized.sources.length} '
          'characters=${finalized.note.length}',
    );
  }

  void _markCompletedSegment(String segmentId) {
    _completedMemoSegments.add(segmentId);
    while (_completedMemoSegments.length > 256) {
      _completedMemoSegments.remove(_completedMemoSegments.first);
    }
  }

  bool _isActiveControlCandidate(String transcript) =>
      MemoInvocation.hasWakeEvidence(transcript) ||
      MemoInvocation.isStandaloneStopCandidate(transcript);

  void _setActive(VoiceMemoRecord record) {
    if (_activeId != record.id) {
      return;
    }
    _records[record.id] = record;
    _persist(record);
    onChanged();
  }

  void _persist(VoiceMemoRecord record) {
    final operation = _storageTail.then((_) async {
      final markdownPath = await _store.save(record);
      if (markdownPath != null && !_disposed) {
        onNoteSaved?.call(markdownPath);
      }
    });
    _storageTail = operation.then<void>(
      (_) {},
      onError: (Object error) {
        log(
          'Memo',
          '[WorkBench][Memo] state=storage_failed '
              'error_code=${_errorCode(error)}',
          isError: true,
        );
      },
    );
  }

  static String _newMemoId(DateTime utcNow) {
    String two(int value) => value.toString().padLeft(2, '0');
    final date = '${utcNow.year}${two(utcNow.month)}${two(utcNow.day)}';
    final time =
        '${two(utcNow.hour)}${two(utcNow.minute)}${two(utcNow.second)}';
    final micros = utcNow.microsecond.toString().padLeft(6, '0');
    return 'memo-$date-$time-$micros';
  }

  static VoiceMemoSource? _sourceFor(
    VoiceMemoRecord record,
    String segmentId,
  ) => record.sources
      .where((source) => source.segmentId == segmentId)
      .firstOrNull;

  static String _fallbackNote(Iterable<VoiceMemoSource> sources) => sources
      .map((source) => source.memoText.trim())
      .where((text) => text.isNotEmpty)
      .join('\n\n')
      .trim();

  static String _validateNote(String candidate) {
    final note = candidate
        .replaceAll(
          RegExp(r'[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]'),
          '',
        )
        .trim();
    if (note.isEmpty) {
      throw const FormatException('The memo revision is empty.');
    }
    if (note.length > maximumNoteCharacters) {
      throw const FormatException('The memo revision is too long.');
    }
    return note;
  }

  static String _errorCode(Object error) {
    final value = '$error';
    if (value.contains('memo_model_missing')) {
      return 'model_missing';
    }
    if (value.contains('prompt_too_long')) {
      return 'prompt_too_long';
    }
    return switch (error) {
      GemmaCorrectionClientException _ => error.code,
      FormatException _ => 'invalid_output',
      TimeoutException _ => 'timeout',
      StateError _ => 'invalid_state',
      _ => 'runtime_failure',
    };
  }

  DateTime _now() => _clock().toUtc();

  Future<void> handleMemoryPressure() async {
    if (!_disposed && !_generationActive) {
      await _client.releaseEngine();
    }
  }

  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _finalizationTimer?.cancel();
    _finalizationTimer = null;
    await _storageTail;
    final active = activeMemo;
    if (active != null) {
      final interrupted = active.copyWith(
        status: VoiceMemoStatus.interrupted,
        note: active.note.isEmpty ? _fallbackNote(active.sources) : null,
        updatedAt: _now(),
        errorCode: 'app_closed',
      );
      _records[active.id] = interrupted;
      await _store.save(interrupted);
    }
    await _client.releaseEngine();
  }
}

final class _PendingMemoSegment {
  _PendingMemoSegment({required this.observedAt});

  DateTime observedAt;
  DateTime? startedAt;
  DateTime? endedAt;
  String? rawTranscript;
  String? finalTranscript;
}
