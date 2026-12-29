import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'gemma_correction_client.dart';
import 'gemma_model.dart';
import 'speech_model.dart';
import 'transcription_chunking.dart';
import 'transcription_worker.dart';

/// Direct 1-step Audio -> English transcription/translation backed by the
/// isolated on-device Gemma 4 E4B LiteRT-LM process (`audio_translate_to_en`).
final class GemmaAudioTranscriptionSupervisor
    implements AudioTranscriptionSupervisor {
  GemmaAudioTranscriptionSupervisor({
    required this.model,
    required this.speechPath,
    required this.onTranscript,
    required this.onStatus,
    GemmaCorrectionClient? client,
    GemmaAudioLanguage audioLanguage = GemmaAudioLanguage.auto,
    this.requestTimeout = const Duration(seconds: 45),
    this.retryDelayOverride,
  }) : _client = client ?? PlatformGemmaCorrectionClient(),
       _audioLanguage = audioLanguage;

  static const Duration maximumAudioWindow = Duration(seconds: 24);
  static const Duration audioWindowOverlap = Duration(milliseconds: 500);
  static const int _wavHeaderBytes = 44;

  static String buildInstructions(GemmaAudioLanguage language) {
    if (language == GemmaAudioLanguage.english) {
      return 'You transcribe spoken English audio from smart glasses '
          'accurately. Preserve wake phrases such as "Hey Memo", exact names, '
          'numbers, and commands. Output ONLY the English transcript on a '
          'single line with no notes, speaker labels, or quotes. If there is '
          'no intelligible speech, output exactly: [NO_SPEECH]';
    }
    if (language == GemmaAudioLanguage.auto) {
      return 'You are an expert multilingual speech-to-English translator. '
          'The audio may be Mandarin Chinese, Cantonese, Japanese, Korean, '
          'English, or another language. Always translate any non-English '
          'speech directly into fluent, natural English. NEVER output '
          'non-English characters, Chinese/Japanese/Korean script, romaji, '
          'pinyin, or phonetic transliteration. If the speaker is speaking '
          'English, write their exact English words (preserving commands such '
          'as "Hey Memo, take a note" or "Hey Memo, stop"). Output ONLY the '
          'English text on a single line with no notes, speaker labels, or '
          'quotes. If there is no intelligible speech, output exactly: '
          '[NO_SPEECH]';
    }
    final name = language.languageName!;
    return 'You are an expert $name-to-English speech translator. Listen to '
        'the spoken $name audio and translate its meaning directly into '
        'fluent, natural English. Output ONLY the English translation on a '
        'single line. NEVER output $name characters, romaji, pinyin, phonetic '
        'spelling, speaker labels, quotes, or notes. If the speaker says an '
        'English voice command such as "Hey Memo, take a note" or "Hey Memo, '
        'stop", output that English command verbatim. If there is no '
        'intelligible speech, output exactly: [NO_SPEECH]';
  }

  static String buildUserPrompt(GemmaAudioLanguage language) {
    if (language == GemmaAudioLanguage.english) {
      return 'Transcribe the spoken English in this audio verbatim. Output '
          'only the transcript, or [NO_SPEECH] if there is no speech.';
    }
    if (language == GemmaAudioLanguage.auto) {
      return 'Translate all speech in this audio directly into natural '
          'English. Output ONLY English (never non-English script, romaji, or '
          'pinyin), or [NO_SPEECH] if there is no speech.';
    }
    final name = language.languageName!;
    return 'Translate the spoken $name in this audio directly into natural '
        'English. Output ONLY the English translation (never $name text, '
        'romaji, or pinyin), or [NO_SPEECH] if there is no speech.';
  }

  static final RegExp _noSpeechPattern = RegExp(
    r'^[\[\(\s*_]*(?:no[\s_-]*speech|silence|blank[\s_-]*audio|inaudible|'
    r'music|noise|background[\s_-]*noise)[\]\)\s*_.,!?]*$',
    caseSensitive: false,
  );

  final TranscriptionModelPaths model;
  final String speechPath;
  final TranscriptSink onTranscript;
  final TranscriptionStatusSink onStatus;
  final GemmaCorrectionClient _client;
  final Duration requestTimeout;
  final Duration? retryDelayOverride;

  final LinkedHashMap<String, String> _pending =
      LinkedHashMap<String, String>();
  final Map<String, Timer> _jobRetryTimers = <String, Timer>{};
  final Map<String, int> _jobRetryAttempts = <String, int>{};
  final Map<String, DateTime> _jobQueuedAt = <String, DateTime>{};
  final TranscriptionRecoveryTracker _recoveryTracker =
      TranscriptionRecoveryTracker();

  bool _disposed = false;
  bool _processing = false;
  String? _activeJobId;
  GemmaAudioLanguage _audioLanguage;

  GemmaAudioLanguage get audioLanguage => _audioLanguage;

  void setAudioLanguage(GemmaAudioLanguage language) {
    _audioLanguage = language;
  }

  @override
  String? activeProvider;

  static String cleanOutput(String raw) {
    var cleaned = raw.trim();
    if (cleaned.length >= 2 &&
        ((cleaned.startsWith('"') && cleaned.endsWith('"')) ||
            (cleaned.startsWith('“') && cleaned.endsWith('”')))) {
      cleaned = cleaned.substring(1, cleaned.length - 1).trim();
    }
    if (cleaned.isEmpty || _noSpeechPattern.hasMatch(cleaned)) {
      return '';
    }
    return cleaned;
  }

  @override
  Future<String> start() async {
    final modelPath = model.model;
    if (modelPath == null || modelPath.isEmpty) {
      throw StateError('The verified Gemma 4 E4B model path is missing.');
    }
    _restorePending();
    onStatus(
      '[WorkBench][Transcription] state=loading '
      'model=${model.definition.id} provider=gpu+cpu_audio',
    );
    await _client.prepareEngine(
      modelPath: modelPath,
      modelId: gemma4E4bModel.id,
      enableAudio: true,
    );
    if (_disposed) {
      return 'gpu+cpu_audio';
    }
    activeProvider = 'gpu+cpu_audio';
    onStatus(
      '[WorkBench][Transcription] state=ready '
      'model=${model.definition.id} provider=$activeProvider recovered=false',
    );
    _dispatchNext();
    return activeProvider!;
  }

  @override
  void transcribe(String segmentId, String wavPath) {
    if (_disposed) {
      return;
    }
    _recoveryTracker.markLive(segmentId);
    _pending[segmentId] = wavPath;
    _jobQueuedAt.putIfAbsent(segmentId, () => DateTime.now().toUtc());
    _persistPending();
    onStatus(
      '[WorkBench][Transcription] state=queued segment=$segmentId '
      'pending=${_pending.length}',
    );
    _dispatchNext();
  }

  @override
  Future<void> restartForTest() async {
    if (_disposed) {
      return;
    }
    onStatus('[WorkBench][Transcription] state=restarting reason=diagnostic');
    await _client.releaseEngine();
    final modelPath = model.model;
    if (modelPath != null && modelPath.isNotEmpty) {
      await _client.prepareEngine(
        modelPath: modelPath,
        modelId: gemma4E4bModel.id,
        enableAudio: true,
      );
      activeProvider = 'gpu+cpu_audio';
      onStatus(
        '[WorkBench][Transcription] state=ready '
        'model=${model.definition.id} provider=$activeProvider recovered=true',
      );
      _dispatchNext();
    }
  }

  void _dispatchNext() {
    if (_disposed || _processing || _activeJobId != null) {
      return;
    }
    MapEntry<String, String>? next;
    for (final entry in _pending.entries) {
      if (!_jobRetryTimers.containsKey(entry.key)) {
        next = entry;
        break;
      }
    }
    if (next == null) {
      return;
    }
    _activeJobId = next.key;
    _processing = true;
    unawaited(_processJob(next.key, next.value));
  }

  Future<void> _processJob(String id, String wavPath) async {
    onStatus('[WorkBench][Transcription] state=processing segment=$id');
    final tempFiles = <File>[];
    try {
      final modelPath = model.model;
      if (modelPath == null || modelPath.isEmpty) {
        throw StateError('The verified Gemma 4 E4B model path is missing.');
      }
      final wavInfo = await _readWavInfo(wavPath);
      final windowPaths = await _prepareAudioWindows(
        id: id,
        wavPath: wavPath,
        wavInfo: wavInfo,
        tempFiles: tempFiles,
      );

      final stopwatch = Stopwatch()..start();
      final language = _audioLanguage;
      final instructions = buildInstructions(language);
      final userPrompt = buildUserPrompt(language);
      final windowOutputs = <String>[];
      var lastProvider = activeProvider ?? 'gpu+cpu_audio';
      for (final windowPath in windowPaths) {
        if (_disposed) {
          return;
        }
        final result = await _client.correct(
          GemmaCorrectionRequest(
            modelPath: modelPath,
            modelId: gemma4E4bModel.id,
            instructions: instructions,
            transcript: userPrompt,
            audioPath: windowPath,
            timeoutMs: requestTimeout.inMilliseconds,
            task: GemmaTextTask.audioTranslateToEn,
          ),
        );
        lastProvider = result.provider;
        final cleaned = cleanOutput(result.correctedText);
        if (cleaned.isNotEmpty) {
          windowOutputs.add(cleaned);
        }
      }
      stopwatch.stop();
      await _cleanupTempFiles(tempFiles);
      if (_disposed) {
        return;
      }
      activeProvider = lastProvider;
      final text = windowOutputs.length <= 1
          ? (windowOutputs.isEmpty ? '' : windowOutputs.first)
          : mergeTranscriptionWindows(windowOutputs);
      final transcriptPath = _transcriptPathForAudio(wavPath);
      await _atomicWriteText(transcriptPath, text);
      final jsonl = File('${File(wavPath).parent.path}/transcripts.jsonl');
      await jsonl.writeAsString(
        '${jsonEncode(<String, Object>{'segment': id, 'audio': wavPath, 'text': text, 'model': model.definition.id, 'provider': lastProvider, 'lang': 'en', 'audioMs': wavInfo.audioMs, 'decodeMs': stopwatch.elapsedMilliseconds, 'completedAt': DateTime.now().toUtc().toIso8601String()})}\n',
        mode: FileMode.append,
        flush: true,
      );
      final routeEligible = _recoveryTracker.takeRouteEligibility(id);
      final queuedAt = _jobQueuedAt.remove(id) ?? DateTime.now().toUtc();
      final totalMs = DateTime.now()
          .toUtc()
          .difference(queuedAt)
          .inMilliseconds;
      _jobRetryTimers.remove(id)?.cancel();
      _jobRetryAttempts.remove(id);
      _pending.remove(id);
      _persistPending();
      onStatus(
        '[WorkBench][Transcription] state=completed segment=$id '
        'model=${model.definition.id} provider=$lastProvider '
        'audio_ms=${wavInfo.audioMs} decode_ms=${stopwatch.elapsedMilliseconds} '
        'windows=${windowPaths.length} total_ms=$totalMs lang=en '
        'audio_lang=${language.id}',
      );
      onTranscript(
        TranscriptionResult(
          segmentId: id,
          text: text,
          transcriptPath: transcriptPath,
          model: model.definition.id,
          provider: lastProvider,
          audioMs: wavInfo.audioMs,
          decodeMs: stopwatch.elapsedMilliseconds,
          totalMs: totalMs,
          queuedAt: queuedAt,
          routeEligible: routeEligible,
          detectedLanguage: 'en',
        ),
      );
    } on Object catch (error) {
      if (!_disposed) {
        onStatus(
          '[WorkBench][Transcription] state=job_failed '
          'segment=$id error=${_oneLine(error)}',
          isError: true,
        );
        _scheduleJobRetry(id);
      }
    } finally {
      await _cleanupTempFiles(tempFiles);
      if (_activeJobId == id) {
        _activeJobId = null;
      }
      _processing = false;
      if (!_disposed) {
        _dispatchNext();
      }
    }
  }

  Future<void> _cleanupTempFiles(List<File> tempFiles) async {
    for (final file in tempFiles) {
      try {
        if (await file.exists()) {
          await file.delete();
        }
      } on Object {
        // Best-effort cleanup of transient audio window chunks.
      }
    }
    tempFiles.clear();
  }

  Future<_WavAudioInfo> _readWavInfo(String wavPath) async {
    final file = File(wavPath);
    if (!await file.exists()) {
      throw StateError('Speech WAV file is missing.');
    }
    final bytes = await file.readAsBytes();
    if (bytes.length <= _wavHeaderBytes ||
        String.fromCharCodes(bytes.sublist(0, 4)) != 'RIFF' ||
        String.fromCharCodes(bytes.sublist(8, 12)) != 'WAVE') {
      throw const FormatException('Expected a valid PCM WAV file.');
    }
    final header = ByteData.sublistView(bytes);
    final channels = header.getUint16(22, Endian.little);
    final sampleRate = header.getUint32(24, Endian.little);
    final bitsPerSample = header.getUint16(34, Endian.little);
    if (channels != 1 || sampleRate != 16000 || bitsPerSample != 16) {
      throw FormatException(
        'Expected 16 kHz mono 16-bit PCM WAV; got '
        '${sampleRate}Hz ${channels}ch ${bitsPerSample}bit.',
      );
    }
    // Locate the 'data' chunk robustly in case optional metadata chunks exist.
    var offset = 12;
    while (offset + 8 <= bytes.length) {
      final chunkId = String.fromCharCodes(bytes.sublist(offset, offset + 4));
      final chunkSize = header.getUint32(offset + 4, Endian.little);
      final dataStart = offset + 8;
      if (chunkId == 'data') {
        final dataEnd = min(bytes.length, dataStart + chunkSize);
        final pcmBytes = max(0, dataEnd - dataStart);
        final totalSamples = pcmBytes ~/ 2;
        if (totalSamples == 0) {
          throw StateError('Expected non-empty 16 kHz PCM WAV.');
        }
        final audioMs = totalSamples * 1000 ~/ sampleRate;
        return _WavAudioInfo(
          bytes: bytes,
          dataStart: dataStart,
          dataLength: totalSamples * 2,
          sampleRate: sampleRate,
          totalSamples: totalSamples,
          audioMs: audioMs,
        );
      }
      final step = 8 + chunkSize + (chunkSize.isOdd ? 1 : 0);
      if (step <= 8) {
        break;
      }
      offset += step;
    }
    throw const FormatException('WAV file has no PCM data chunk.');
  }

  Future<List<String>> _prepareAudioWindows({
    required String id,
    required String wavPath,
    required _WavAudioInfo wavInfo,
    required List<File> tempFiles,
  }) async {
    final maxWindowSamples =
        wavInfo.sampleRate *
        maximumAudioWindow.inMilliseconds ~/
        Duration.millisecondsPerSecond;
    if (wavInfo.totalSamples <= maxWindowSamples) {
      return <String>[wavPath];
    }
    final overlapSamples =
        wavInfo.sampleRate *
        audioWindowOverlap.inMilliseconds ~/
        Duration.millisecondsPerSecond;
    final parent = File(wavPath).parent.path;
    final safeId = id.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final paths = <String>[];
    var start = 0;
    var index = 0;
    while (start < wavInfo.totalSamples) {
      final end = min(wavInfo.totalSamples, start + maxWindowSamples);
      final pcmSlice = Uint8List.sublistView(
        wavInfo.bytes,
        wavInfo.dataStart + start * 2,
        wavInfo.dataStart + end * 2,
      );
      final windowFile = File('$parent/.gemma-window-$safeId-$index.part.wav');
      tempFiles.add(windowFile);
      await _writePcm16Wav(windowFile, pcmSlice, sampleRate: wavInfo.sampleRate);
      paths.add(windowFile.path);
      if (end == wavInfo.totalSamples) {
        break;
      }
      start = end - overlapSamples;
      index++;
    }
    return paths;
  }

  Future<void> _writePcm16Wav(
    File target,
    Uint8List pcmBytes, {
    required int sampleRate,
  }) async {
    final header = ByteData(_wavHeaderBytes);
    void ascii(int offset, String value) {
      for (var i = 0; i < value.length; i++) {
        header.setUint8(offset + i, value.codeUnitAt(i));
      }
    }

    ascii(0, 'RIFF');
    header.setUint32(4, 36 + pcmBytes.length, Endian.little);
    ascii(8, 'WAVE');
    ascii(12, 'fmt ');
    header.setUint32(16, 16, Endian.little);
    header.setUint16(20, 1, Endian.little);
    header.setUint16(22, 1, Endian.little);
    header.setUint32(24, sampleRate, Endian.little);
    header.setUint32(28, sampleRate * 2, Endian.little);
    header.setUint16(32, 2, Endian.little);
    header.setUint16(34, 16, Endian.little);
    ascii(36, 'data');
    header.setUint32(40, pcmBytes.length, Endian.little);

    final out = Uint8List(_wavHeaderBytes + pcmBytes.length);
    out.setRange(0, _wavHeaderBytes, header.buffer.asUint8List());
    out.setRange(_wavHeaderBytes, out.length, pcmBytes);
    await target.writeAsBytes(out, flush: true);
  }

  void _restorePending() {
    final directory = Directory(speechPath);
    if (!directory.existsSync()) {
      directory.createSync(recursive: true);
    }
    final ledger = File('$speechPath/pending-transcription.json');
    if (ledger.existsSync()) {
      try {
        final decoded = jsonDecode(ledger.readAsStringSync());
        if (decoded is Map<String, dynamic>) {
          for (final entry in decoded.entries) {
            final path = entry.value;
            if (path is String &&
                File(path).existsSync() &&
                !_hasTranscriptForAudio(path)) {
              _pending[entry.key] = path;
              _jobQueuedAt.putIfAbsent(
                entry.key,
                () => File(path).lastModifiedSync().toUtc(),
              );
            }
          }
        }
      } on Object catch (error) {
        onStatus(
          '[WorkBench][Transcription] state=ledger_rebuild '
          'error=${_oneLine(error)}',
          isError: true,
        );
      }
    }
    for (final entity in directory.listSync()) {
      if (entity is! File ||
          !entity.path.endsWith('.wav') ||
          entity.path.endsWith('.part.wav')) {
        continue;
      }
      if (_hasTranscriptForAudio(entity.path)) {
        continue;
      }
      final id = entity.uri.pathSegments.last.replaceFirst(
        RegExp(r'\.(?:recovered\.)?wav$'),
        '',
      );
      _pending.putIfAbsent(id, () => entity.path);
      _jobQueuedAt.putIfAbsent(id, () => entity.lastModifiedSync().toUtc());
    }
    _recoveryTracker.restore(_pending.keys);
    _persistPending();
    if (_pending.isNotEmpty) {
      onStatus(
        '[WorkBench][Transcription] state=jobs_recovered '
        'pending=${_pending.length}',
      );
    }
  }

  void _persistPending() {
    final ledger = File('$speechPath/pending-transcription.json');
    final partial = File('${ledger.path}.part');
    partial.writeAsStringSync(jsonEncode(_pending), flush: true);
    if (ledger.existsSync()) {
      ledger.deleteSync();
    }
    partial.renameSync(ledger.path);
  }

  void _scheduleJobRetry(String id) {
    if (_disposed || !_pending.containsKey(id)) {
      return;
    }
    final attempt = (_jobRetryAttempts[id] ?? 0) + 1;
    _jobRetryAttempts[id] = attempt;
    if (attempt > 3) {
      onStatus(
        '[WorkBench][Transcription] state=job_preserved '
        'segment=$id action=manual_restart',
        isError: true,
      );
      return;
    }
    final delay =
        retryDelayOverride ??
        switch (attempt) {
          1 => const Duration(seconds: 1),
          2 => const Duration(seconds: 5),
          _ => const Duration(seconds: 30),
        };
    _jobRetryTimers[id] = Timer(delay, () {
      _jobRetryTimers.remove(id);
      if (!_disposed && _pending.containsKey(id)) {
        onStatus(
          '[WorkBench][Transcription] state=job_retry '
          'segment=$id attempt=$attempt',
        );
        _dispatchNext();
      }
    });
  }

  static Future<void> _atomicWriteText(String path, String value) async {
    final partial = File('$path.part');
    await partial.writeAsString('$value\n', flush: true);
    final target = File(path);
    if (await target.exists()) {
      await target.delete();
    }
    await partial.rename(path);
  }

  static String _transcriptPathForAudio(String path) =>
      path.replaceFirst(RegExp(r'\.(?:recovered\.)?wav$'), '.raw.txt');

  static bool _hasTranscriptForAudio(String path) {
    if (File(_transcriptPathForAudio(path)).existsSync()) {
      return true;
    }
    final legacy = path.replaceFirst(RegExp(r'\.(?:recovered\.)?wav$'), '.txt');
    return File(legacy).existsSync();
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    for (final timer in _jobRetryTimers.values) {
      timer.cancel();
    }
    _jobRetryTimers.clear();
    _activeJobId = null;
  }

  String _oneLine(Object? value) =>
      '$value'.replaceAll(RegExp(r'\s+'), ' ').trim();
}

final class _WavAudioInfo {
  const _WavAudioInfo({
    required this.bytes,
    required this.dataStart,
    required this.dataLength,
    required this.sampleRate,
    required this.totalSamples,
    required this.audioMs,
  });

  final Uint8List bytes;
  final int dataStart;
  final int dataLength;
  final int sampleRate;
  final int totalSamples;
  final int audioMs;
}
