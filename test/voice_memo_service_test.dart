import 'dart:convert';
import 'dart:io';

import 'package:even_g2_r1_poc/src/audio/gemma_correction_client.dart';
import 'package:even_g2_r1_poc/src/audio/voice_memo_models.dart';
import 'package:even_g2_r1_poc/src/audio/voice_memo_service.dart';
import 'package:even_g2_r1_poc/src/audio/voice_memo_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory temp;
  late _FakeGemmaClient client;
  late List<String> logs;
  late VoiceMemoService service;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('workbench-voice-memo-test.');
    client = _FakeGemmaClient();
    logs = <String>[];
    service = VoiceMemoService(
      log: (_, message, {bool isError = false}) => logs.add(message),
      onChanged: () {},
      store: VoiceMemoStore(supportDirectory: () async => temp),
      client: client,
      modelPathProvider: () async => '/private/synthetic-model.litertlm',
      finalizationTimeout: const Duration(milliseconds: 500),
    );
    await service.initialize();
  });

  tearDown(() async {
    await service.dispose();
    temp.deleteSync(recursive: true);
  });

  test('recognizes leading memo wake evidence and standalone stop phrases', () {
    expect(
      MemoInvocation.parse('Hey Memo, take a note')?.body,
      'take a note',
    );
    expect(
      MemoInvocation.parse('hey, memo: stop taking note')?.body,
      'stop taking note',
    );
    expect(MemoInvocation.parse('I wrote a memo yesterday.'), isNull);
    expect(MemoInvocation.parse('Hey me mo, take a note'), isNull);
    expect(
      MemoInvocation.parseAcousticVariant('Hey me mo, take a note')?.body,
      'take a note',
    );
    expect(
      MemoInvocation.parseAcousticVariant('Hey mimo, stop')?.body,
      'stop',
    );
    expect(MemoInvocation.hasWakeEvidence('Hey Memo, take a note'), isTrue);
    expect(MemoInvocation.hasWakeEvidence('Hey me mo, take a note'), isTrue);
    expect(MemoInvocation.hasWakeEvidence('Hey mimo, stop'), isTrue);
    expect(MemoInvocation.hasWakeEvidence('Hey'), isFalse);
    expect(MemoInvocation.hasWakeEvidence('Hey, capture this'), isFalse);

    expect(MemoInvocation.isStandaloneStopCandidate('end taking note'), isTrue);
    expect(
      MemoInvocation.isStandaloneStopCandidate('End taking notes.'),
      isTrue,
    );
    expect(
      MemoInvocation.isStandaloneStopCandidate('Stop taking note please.'),
      isTrue,
    );
    expect(
      MemoInvocation.isStandaloneStopCandidate('finish taking a note'),
      isTrue,
    );
    expect(MemoInvocation.isStandaloneStopCandidate('stop'), isFalse);
    expect(
      MemoInvocation.isStandaloneStopCandidate(
        'We should stop taking notes after the budget review.',
      ),
      isFalse,
    );
  });

  test('parses JSON, fenced JSON, and bare intent classification outputs', () {
    final startJson = VoiceMemoService.parseIntentClassification(
      '{"intent":"start_note","content":""}',
      utterance: 'Hey Memo, take a note',
    );
    expect(startJson.intent, MemoIntent.startNote);
    expect(startJson.content, isEmpty);

    final fencedWithContent = VoiceMemoService.parseIntentClassification(
      '```json\n{"intent":"start_note","content":"buy milk tomorrow"}\n```',
      utterance: 'Hey Memo, take a note: buy milk tomorrow',
    );
    expect(fencedWithContent.intent, MemoIntent.startNote);
    expect(fencedWithContent.content, 'buy milk tomorrow');

    final echoedCommand = VoiceMemoService.parseIntentClassification(
      '{"intent":"start_note","content":"take a note"}',
      utterance: 'Hey Memo, take a note',
    );
    expect(echoedCommand.intent, MemoIntent.startNote);
    expect(echoedCommand.content, isEmpty);

    final stopBare = VoiceMemoService.parseIntentClassification(
      'STOP_NOTE',
      utterance: 'Hey Memo, stop',
    );
    expect(stopBare.intent, MemoIntent.stopNote);
    expect(stopBare.content, isEmpty);

    final noneBare = VoiceMemoService.parseIntentClassification(
      'NONE',
      utterance: 'Hey Memo, what time is it?',
    );
    expect(noneBare.intent, MemoIntent.none);

    expect(
      () => VoiceMemoService.parseIntentClassification(
        'not a valid response',
        utterance: 'Hey Memo, hello',
      ),
      throwsFormatException,
    );
  });

  test(
    'starts continuous note via intent classification, stays open across silence, translates/adds utterances, and stops on Hey Memo stop',
    () async {
      client.scriptedNotes.addAll(const <String>[
        'Weekend visit plan\n'
            '- Consider a weekend trip next month; the exact weekend is open.',
        'Weekend visit plan\n'
            '- Saturday morning: visit the city museum.\n'
            '- Saturday afternoon: browse the food market.',
        'Weekend visit plan\n'
            '- Saturday morning: visit the city museum.\n'
            '- Sunday: browse the food market.\n'
            '- Budget cap: keep total under \$800.',
      ]);

      // Raw arrival alone does not start before intent classification.
      expect(
        service.acceptRawTranscript('segment-start', 'Hey Memo, take a note'),
        isFalse,
      );
      expect(service.isActive, isFalse);

      expect(
        await service.acceptFinalTranscript(
          'segment-start',
          'Hey Memo, take a note',
          rawTranscript: 'Hey Memo, take a note',
        ),
        isTrue,
      );
      expect(service.isActive, isTrue);
      expect(service.activeMemo?.status, VoiceMemoStatus.listening);
      expect(service.activeMemo?.sources, isEmpty);
      expect(client.intentRequests, hasLength(1));
      expect(client.intentRequests.single.task, GemmaTextTask.memoIntent);
      expect(client.revisionRequests, isEmpty);

      // Silence passes without auto-finalizing.
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(service.isActive, isTrue);

      service.speechStarted('segment-1');
      expect(
        service.acceptRawTranscript(
          'segment-1',
          'I want to plan a weekend visit next month',
        ),
        isTrue,
      );
      expect(
        await service.acceptFinalTranscript(
          'segment-1',
          'I want to plan a weekend visit next month; not sure which weekend yet.',
        ),
        isTrue,
      );
      service.speechEnded('segment-1');
      await _waitFor(() => service.activeMemo?.revision == 1);

      // Another long pause still keeps continuous note open.
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(service.isActive, isTrue);

      // Translated non-English utterance updates the same note while keeping
      // raw source text on the source record.
      service.speechStarted('segment-2');
      expect(
        service.acceptRawTranscript('segment-2', '周六上午去城市博物馆，下午逛美食市场。'),
        isTrue,
      );
      expect(
        await service.acceptFinalTranscript(
          'segment-2',
          'Visit the city museum Saturday morning and browse the food market in the afternoon.',
          rawTranscript: '周六上午去城市博物馆，下午逛美食市场。',
        ),
        isTrue,
      );
      service.speechEnded('segment-2');
      await _waitFor(() => service.activeMemo?.revision == 2);

      // Ordinary prose containing "stop taking notes" does not stop the note.
      service.speechStarted('segment-3');
      expect(
        service.acceptRawTranscript(
          'segment-3',
          'Actually move the food market to Sunday, keep it under \$800, and we can stop taking notes on hotels later.',
        ),
        isTrue,
      );
      expect(
        await service.acceptFinalTranscript(
          'segment-3',
          'Actually move the food market to Sunday, keep it under \$800, and we can stop taking notes on hotels later.',
        ),
        isTrue,
      );
      service.speechEnded('segment-3');
      await _waitFor(() => service.activeMemo?.revision == 3);

      // Explicit voice stop via intent classification finalizes cleanly without
      // polluting the note or sources with the stop phrase.
      service.speechStarted('segment-stop');
      expect(
        service.acceptRawTranscript('segment-stop', 'Hey Memo, stop'),
        isTrue,
      );
      service.speechEnded('segment-stop');
      expect(
        await service.acceptFinalTranscript(
          'segment-stop',
          'Hey Memo, stop',
          rawTranscript: 'Hey Memo, stop',
        ),
        isTrue,
      );
      await _waitFor(() => !service.isActive);

      expect(client.intentRequests, hasLength(2));
      expect(client.revisionRequests, hasLength(3));
      expect(
        client.revisionRequests.every(
          (request) =>
              request.task == GemmaTextTask.memoRevision &&
              request.instructions.contains('Never invent a fact') &&
              request.instructions.contains('translate it accurately'),
        ),
        isTrue,
      );

      final secondInput =
          jsonDecode(client.revisionRequests[1].transcript)
              as Map<String, Object?>;
      expect(secondInput['currentNote'], client.scriptedNotesUsed.first);

      final memo = service.records.single;
      expect(memo.status, VoiceMemoStatus.finalized);
      expect(memo.revision, 3);
      expect(memo.sources, hasLength(3));
      expect(memo.sources[1].rawTranscript, '周六上午去城市博物馆，下午逛美食市场。');
      expect(
        memo.sources[1].memoText,
        'Visit the city museum Saturday morning and browse the food market in the afternoon.',
      );
      expect(memo.note, client.scriptedNotesUsed.last);
      expect(
        memo.sources.any((s) => s.memoText.toLowerCase().contains('stop')),
        isTrue, // segment-3 prose, NOT segment-stop
      );
      expect(
        memo.sources.any((s) => s.segmentId == 'segment-stop'),
        isFalse,
      );

      // Logs must never contain transcript or memo content.
      final combinedLogs = logs.join('\n');
      expect(combinedLogs, isNot(contains('museum')));
      expect(combinedLogs, isNot(contains('周六')));
      expect(combinedLogs, isNot(contains('Weekend visit plan')));
    },
  );

  test(
    'stops on Hey Memo stop taking note, Hey Memo end taking note, and standalone end taking note',
    () async {
      for (final stopPhrase in const <String>[
        'Hey Memo, stop taking note',
        'Hey Memo, end taking note',
        'End taking note.',
        'Stop taking notes',
      ]) {
        expect(
          await service.acceptFinalTranscript(
            'start-$stopPhrase',
            'Hey Memo, take a note',
            rawTranscript: 'Hey Memo, take a note',
          ),
          isTrue,
        );
        expect(service.isActive, isTrue);

        service.acceptRawTranscript('item-$stopPhrase', 'Check the build');
        await service.acceptFinalTranscript(
          'item-$stopPhrase',
          'Check the build.',
        );
        await _waitFor(() => service.activeMemo?.revision == 1);

        expect(service.acceptRawTranscript('stop-$stopPhrase', stopPhrase), isTrue);
        expect(
          await service.acceptFinalTranscript(
            'stop-$stopPhrase',
            stopPhrase,
            rawTranscript: stopPhrase,
          ),
          isTrue,
        );
        await _waitFor(() => !service.isActive);

        final latest = service.records.first;
        expect(latest.status, VoiceMemoStatus.finalized);
        expect(latest.sources, hasLength(1));
        expect(latest.sources.single.memoText, 'Check the build.');
      }
    },
  );

  test(
    'captures optional initial content spoken right after Hey Memo take a note',
    () async {
      expect(
        await service.acceptFinalTranscript(
          'segment-1',
          'Hey Memo, take a note: buy tea and coffee tomorrow',
          rawTranscript: 'Hey Memo, take a note: buy tea and coffee tomorrow',
        ),
        isTrue,
      );
      await _waitFor(() => service.activeMemo?.revision == 1);

      expect(service.isActive, isTrue);
      expect(service.activeMemo?.sources, hasLength(1));
      expect(
        service.activeMemo?.sources.single.memoText,
        'buy tea and coffee tomorrow',
      );
      expect(
        service.activeMemo?.note,
        contains('buy tea and coffee tomorrow'),
      );
    },
  );

  test('ignores non-start Hey Memo intents when no memo is active', () async {
    for (final utterance in const <String>[
      'Hey Memo, stop',
      'Hey Memo, stop taking note',
      'Hey Memo, what did I write earlier?',
      'Hey Memo',
    ]) {
      expect(
        await service.acceptFinalTranscript(
          'seg-$utterance',
          utterance,
          rawTranscript: utterance,
        ),
        isFalse,
      );
    }

    expect(service.isActive, isFalse);
    expect(service.records, isEmpty);
    expect(client.revisionRequests, isEmpty);
  });

  test('corrected text cannot expand standalone Hey into Hey Memo', () async {
    expect(service.acceptRawTranscript('segment-1', 'Hey'), isFalse);
    expect(
      await service.acceptFinalTranscript(
        'segment-1',
        'Hey Memo, take a note.',
        rawTranscript: 'Hey',
      ),
      isFalse,
    );

    expect(
      service.acceptRawTranscript('segment-2', 'Hey, capture this'),
      isFalse,
    );
    expect(
      await service.acceptFinalTranscript(
        'segment-2',
        'Hey Memo, take a note: capture this.',
        rawTranscript: 'Hey, capture this',
      ),
      isFalse,
    );

    expect(service.isActive, isFalse);
    expect(service.records, isEmpty);
    expect(client.requests, isEmpty);
  });

  test('acoustic wake variants start and stop via intent classification', () async {
    expect(
      service.acceptRawTranscript('segment-1', 'Hey me mo, take a note'),
      isFalse,
    );
    expect(
      await service.acceptFinalTranscript(
        'segment-1',
        'Hey Memo, take a note.',
        rawTranscript: 'Hey me mo, take a note',
      ),
      isTrue,
    );
    expect(service.isActive, isTrue);

    expect(service.acceptRawTranscript('segment-2', 'Buy green tea'), isTrue);
    expect(
      await service.acceptFinalTranscript('segment-2', 'Buy green tea.'),
      isTrue,
    );
    await _waitFor(() => service.activeMemo?.revision == 1);

    expect(
      service.acceptRawTranscript('segment-3', 'Hey mimo, stop taking note'),
      isTrue,
    );
    expect(
      await service.acceptFinalTranscript(
        'segment-3',
        'Hey mimo, stop taking note',
        rawTranscript: 'Hey mimo, stop taking note',
      ),
      isTrue,
    );
    await _waitFor(() => !service.isActive);

    expect(service.records.single.status, VoiceMemoStatus.finalized);
    expect(service.records.single.note, contains('Buy green tea.'));
  });

  test(
    'claims later pending utterances (raw and already-finalized) when start_note activates',
    () async {
      service.speechStarted('segment-1');
      service.speechEnded('segment-1');
      expect(
        service.acceptRawTranscript('segment-1', 'Hey me mo, take a note'),
        isFalse,
      );

      // segment-2 finishes before segment-1's correction/intent completes.
      service.speechStarted('segment-2');
      service.speechEnded('segment-2');
      expect(
        service.acceptRawTranscript(
          'segment-2',
          'Plan a weekend visit next month',
        ),
        isFalse,
      );
      expect(
        await service.acceptFinalTranscript(
          'segment-2',
          'Plan a weekend visit next month.',
        ),
        isFalse,
      );

      // segment-3 only has raw so far (for example, awaiting translation).
      service.speechStarted('segment-3');
      service.speechEnded('segment-3');
      expect(service.acceptRawTranscript('segment-3', '周日去美食市场'), isFalse);

      expect(
        await service.acceptFinalTranscript(
          'segment-1',
          'Hey Memo, take a note.',
          rawTranscript: 'Hey me mo, take a note',
        ),
        isTrue,
      );
      expect(service.isActive, isTrue);
      expect(service.activeMemo?.sources, hasLength(2));

      expect(
        await service.acceptFinalTranscript(
          'segment-3',
          'Go to the food market on Sunday.',
          rawTranscript: '周日去美食市场',
        ),
        isTrue,
      );
      await _waitFor(() => service.activeMemo?.revision == 2);

      expect(
        await service.acceptFinalTranscript('segment-4', 'Hey Memo, stop'),
        isTrue,
      );
      await _waitFor(() => !service.isActive);

      final memo = service.records.single;
      expect(memo.status, VoiceMemoStatus.finalized);
      expect(memo.sources, hasLength(2));
      expect(memo.note, contains('Plan a weekend visit next month.'));
      expect(memo.note, contains('Go to the food market on Sunday.'));
    },
  );

  test(
    'voice stop waits for pending translation and revision before finalizing',
    () async {
      await service.acceptFinalTranscript('seg-start', 'Hey Memo, take a note');
      expect(service.isActive, isTrue);

      service.speechStarted('seg-zh');
      service.acceptRawTranscript('seg-zh', '明天三点开会');
      service.speechEnded('seg-zh');

      // User says stop while seg-zh is still awaiting English translation.
      service.speechStarted('seg-stop');
      service.acceptRawTranscript('seg-stop', 'Hey Memo, stop taking note');
      service.speechEnded('seg-stop');
      await service.acceptFinalTranscript(
        'seg-stop',
        'Hey Memo, stop taking note',
      );
      expect(service.isFinalizing, isTrue);
      expect(service.isActive, isTrue);

      // Now seg-zh's translation completes.
      await service.acceptFinalTranscript(
        'seg-zh',
        'Meeting tomorrow at 3 PM.',
        rawTranscript: '明天三点开会',
      );
      await _waitFor(() => !service.isActive);

      final memo = service.records.single;
      expect(memo.status, VoiceMemoStatus.finalized);
      expect(memo.note, contains('Meeting tomorrow at 3 PM.'));
      expect(memo.sources, hasLength(1));
    },
  );

  test(
    'discardSegment releases empty noise segments so finalization settles cleanly',
    () async {
      await service.acceptFinalTranscript('seg-start', 'Hey Memo, take a note');
      service.acceptRawTranscript('seg-1', 'First item');
      await service.acceptFinalTranscript('seg-1', 'First item.');
      await _waitFor(() => service.activeMemo?.revision == 1);

      service.speechStarted('seg-noise');
      service.speechEnded('seg-noise');

      await service.acceptFinalTranscript('seg-stop', 'Hey Memo, stop');
      expect(service.isFinalizing, isTrue);

      service.discardSegment('seg-noise');
      await _waitFor(() => !service.isActive);
      expect(service.records.single.status, VoiceMemoStatus.finalized);
    },
  );

  test(
    'uses Gemma intent classification for natural start and stop phrasing beyond literal keywords',
    () async {
      client.scriptedIntents.addAll(const <String>[
        '{"intent":"start_note","content":""}',
        '{"intent":"start_note","content":""}',
        '{"intent":"none","content":""}',
        '{"intent":"stop_note","content":""}',
      ]);

      expect(
        await service.acceptFinalTranscript(
          'seg-1',
          'Hey Memo, could you jot everything down for me?',
          rawTranscript: 'Hey Memo, could you jot everything down for me?',
        ),
        isTrue,
      );
      expect(service.isActive, isTrue);
      expect(service.activeMemo?.sources, isEmpty);

      // Repeating a start_note intent while active keeps the session open
      // without polluting the note.
      expect(
        await service.acceptFinalTranscript(
          'seg-2',
          'Hey Memo, keep taking notes',
          rawTranscript: 'Hey Memo, keep taking notes',
        ),
        isTrue,
      );
      expect(service.isActive, isTrue);
      expect(service.activeMemo?.sources, isEmpty);

      // A non-stop Hey Memo remark while active continues into the note.
      expect(
        await service.acceptFinalTranscript(
          'seg-3',
          'Hey Memo, actually move the deadline to Friday',
          rawTranscript: 'Hey Memo, actually move the deadline to Friday',
        ),
        isTrue,
      );
      await _waitFor(() => service.activeMemo?.revision == 1);
      expect(
        service.activeMemo?.sources.single.memoText,
        'actually move the deadline to Friday',
      );

      // Natural stop phrasing classified by Gemma stops the note cleanly.
      expect(
        await service.acceptFinalTranscript(
          'seg-4',
          'Hey Memo, we are all wrapped up',
          rawTranscript: 'Hey Memo, we are all wrapped up',
        ),
        isTrue,
      );
      await _waitFor(() => !service.isActive);

      expect(client.intentRequests, hasLength(4));
      final memo = service.records.single;
      expect(memo.status, VoiceMemoStatus.finalized);
      expect(memo.sources, hasLength(1));
      expect(
        memo.note,
        contains('actually move the deadline to Friday'),
      );
      expect(memo.note, isNot(contains('wrapped up')));
    },
  );

  test(
    'falls back to deterministic intent classification when Gemma model is missing',
    () async {
      await service.dispose();
      service = VoiceMemoService(
        log: (_, message, {bool isError = false}) => logs.add(message),
        onChanged: () {},
        store: VoiceMemoStore(supportDirectory: () async => temp),
        client: client,
        modelPathProvider: () async => null,
        finalizationTimeout: const Duration(milliseconds: 500),
      );
      await service.initialize();

      expect(
        await service.acceptFinalTranscript(
          'seg-start',
          'Hey Memo, take a note',
        ),
        isTrue,
      );
      expect(service.isActive, isTrue);

      service.acceptRawTranscript('seg-1', 'Remember to call Alex');
      await service.acceptFinalTranscript('seg-1', 'Remember to call Alex.');

      expect(
        await service.acceptFinalTranscript('seg-stop', 'End taking note'),
        isTrue,
      );
      await _waitFor(() => !service.isActive);

      final memo = service.records.single;
      expect(memo.status, VoiceMemoStatus.finalized);
      expect(memo.note, 'Remember to call Alex.');
      expect(memo.errorCode, 'model_missing');
    },
  );

  test('manual double-tap finalization saves the current note immediately', () async {
    await service.acceptFinalTranscript('segment-start', 'Hey Memo, take a note');
    service.acceptRawTranscript('segment-1', 'save this');
    await service.acceptFinalTranscript('segment-1', 'Save this.');
    await _waitFor(() => service.activeMemo?.revision == 1);

    service.requestFinalize(reason: 'double_tap');
    await _waitFor(() => !service.isActive);

    expect(service.records.single.status, VoiceMemoStatus.finalized);
    expect(service.lastFinalizedId, service.records.single.id);
  });

  test(
    'displayText is empty on memo trigger and separates each new transcript with a newline',
    () async {
      client.scriptedNotes.addAll(const <String>[
        'Meeting notes\n- First point from Gemma',
        'Meeting notes\n- First point from Gemma\n- Second point from Gemma',
      ]);

      await service.acceptFinalTranscript(
        'seg-start',
        'Hey Memo, take a note',
      );
      expect(service.isActive, isTrue);
      expect(service.displayText, isEmpty);

      service.acceptRawTranscript('seg-1', 'First spoken line');
      expect(service.displayText, 'First spoken line');

      await service.acceptFinalTranscript('seg-1', 'First spoken line.');
      await _waitFor(() => service.activeMemo?.revision == 1);
      expect(service.displayText, 'First spoken line.');

      // A new raw transcript appears immediately on a new line even while
      // active.note already holds an earlier Gemma revision.
      service.acceptRawTranscript('seg-2', 'Second spoken line');
      expect(service.displayText, 'First spoken line.\nSecond spoken line');

      await service.acceptFinalTranscript('seg-2', 'Second spoken line.');
      await _waitFor(() => service.activeMemo?.revision == 2);
      expect(service.displayText, 'First spoken line.\nSecond spoken line.');

      service.acceptRawTranscript('seg-3', 'Third spoken line');
      expect(
        service.displayText,
        'First spoken line.\nSecond spoken line.\nThird spoken line',
      );
    },
  );

  test('formats and exports notes as stable Markdown .md files', () async {
    final now = DateTime.utc(2026, 12, 29, 8, 26, 2, 0, 42);
    expect(
      VoiceMemoStore.formatMarkdown(
        VoiceMemoRecord(
          id: 'memo-heading',
          status: VoiceMemoStatus.finalized,
          note: 'Weekend plan\n- Museum Saturday\n- Market Sunday',
          sources: const <VoiceMemoSource>[],
          revision: 1,
          createdAt: now,
          updatedAt: now,
        ),
      ),
      '# Weekend plan\n\n- Museum Saturday\n- Market Sunday\n',
    );
    expect(
      VoiceMemoStore.formatMarkdown(
        VoiceMemoRecord(
          id: 'memo-existing-heading',
          status: VoiceMemoStatus.finalized,
          note: '# Existing Title\n\n- Already formatted',
          sources: const <VoiceMemoSource>[],
          revision: 1,
          createdAt: now,
          updatedAt: now,
        ),
      ),
      '# Existing Title\n\n- Already formatted\n',
    );
    expect(
      VoiceMemoStore.formatMarkdown(
        VoiceMemoRecord(
          id: 'memo-fallback',
          status: VoiceMemoStatus.finalized,
          note: 'Single fallback sentence.',
          sources: const <VoiceMemoSource>[],
          revision: 0,
          createdAt: now,
          updatedAt: now,
        ),
      ),
      '# Voice Note\n\nSingle fallback sentence.\n',
    );
    expect(
      VoiceMemoStore.formatMarkdown(
        VoiceMemoRecord(
          id: 'memo-empty',
          status: VoiceMemoStatus.listening,
          note: '',
          sources: const <VoiceMemoSource>[],
          revision: 0,
          createdAt: now,
          updatedAt: now,
        ),
      ),
      isEmpty,
    );

    final exportedPaths = <String>[];
    await service.dispose();
    service = VoiceMemoService(
      log: (_, message, {bool isError = false}) => logs.add(message),
      onChanged: () {},
      onNoteSaved: exportedPaths.add,
      store: VoiceMemoStore(supportDirectory: () async => temp),
      client: client,
      modelPathProvider: () async => '/private/synthetic-model.litertlm',
      clock: () => now,
    );
    await service.initialize();

    await service.acceptFinalTranscript('seg-start', 'Hey Memo, take a note');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(exportedPaths, isEmpty);

    await service.acceptFinalTranscript('seg-1', 'Buy green tea.');
    await _waitFor(() => service.activeMemo?.revision == 1);
    await service.acceptFinalTranscript('seg-2', 'Book train tickets.');
    await _waitFor(() => service.activeMemo?.revision == 2);
    await service.acceptFinalTranscript('seg-stop', 'Hey Memo, stop');
    await _waitFor(() => !service.isActive);

    final paths = await service.savedMarkdownPaths();
    expect(paths, hasLength(1));
    final mdPath = paths.single;
    final expectedFileName = VoiceMemoStore.markdownFileName(
      service.records.single,
    );
    expect(expectedFileName, endsWith('-20261229-082602.md'));
    expect(mdPath, endsWith(expectedFileName));
    expect(exportedPaths, isNotEmpty);
    expect(exportedPaths.toSet(), <String>{mdPath});

    final markdown = File(mdPath).readAsStringSync();
    expect(markdown, startsWith('# Project note\n\n'));
    expect(markdown, contains('- Buy green tea.'));
    expect(markdown, contains('- Book train tickets.'));
    expect(
      File(mdPath.replaceFirst(RegExp(r'\.md$'), '.memo.txt')).existsSync(),
      isFalse,
    );

    // Backfills descending .md for a legacy .memo.json record, removes obsolete
    // ascending <id>.md files, and sorts newer memos before older memos A-Z.
    final earlier = now.subtract(const Duration(minutes: 5));
    final legacyRecord = VoiceMemoRecord(
      id: 'memo-legacy-123',
      status: VoiceMemoStatus.finalized,
      note: 'Legacy title\n- Migrated item',
      sources: const <VoiceMemoSource>[],
      revision: 1,
      createdAt: earlier,
      updatedAt: earlier,
    );
    File('${temp.path}/workbench/memos/memo-legacy-123.memo.json')
        .writeAsStringSync('${legacyRecord.encode()}\n');
    File('${temp.path}/workbench/memos/memo-legacy-123.md')
        .writeAsStringSync('# Stale ascending copy\n');
    await service.dispose();
    service = VoiceMemoService(
      log: (_, _, {bool isError = false}) {},
      onChanged: () {},
      store: VoiceMemoStore(supportDirectory: () async => temp),
      client: client,
      modelPathProvider: () async => '/private/synthetic-model.litertlm',
    );
    await service.initialize();
    final migratedPaths = await service.savedMarkdownPaths();
    final legacyFileName = VoiceMemoStore.markdownFileName(legacyRecord);
    expect(legacyFileName, endsWith('-20261229-082102.md'));
    expect(expectedFileName.compareTo(legacyFileName), lessThan(0));
    expect(migratedPaths, hasLength(2));
    expect(migratedPaths.first, endsWith(expectedFileName));
    expect(migratedPaths.last, endsWith(legacyFileName));
    expect(
      File('${temp.path}/workbench/memos/memo-legacy-123.md').existsSync(),
      isFalse,
    );
    expect(
      File('${temp.path}/workbench/memos/$legacyFileName').readAsStringSync(),
      '# Legacy title\n\n- Migrated item\n',
    );
  });

  test('restores an unfinished memo as interrupted without resuming', () async {
    final store = VoiceMemoStore(supportDirectory: () async => temp);
    await store.initialize();
    final now = DateTime.utc(2026, 1, 1);
    await store.save(
      VoiceMemoRecord(
        id: 'memo-synthetic',
        status: VoiceMemoStatus.listening,
        note: '',
        sources: const <VoiceMemoSource>[
          VoiceMemoSource(
            segmentId: 'segment-synthetic',
            rawTranscript: 'Synthetic source',
            memoText: 'Synthetic source',
          ),
        ],
        revision: 0,
        createdAt: now,
        updatedAt: now,
      ),
    );
    await service.dispose();
    service = VoiceMemoService(
      log: (_, _, {bool isError = false}) {},
      onChanged: () {},
      store: VoiceMemoStore(supportDirectory: () async => temp),
      client: client,
      modelPathProvider: () async => '/private/synthetic-model.litertlm',
    );

    await service.initialize();

    expect(service.isActive, isFalse);
    expect(service.records.single.status, VoiceMemoStatus.interrupted);
    expect(service.records.single.note, 'Synthetic source');
  });
}

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 2),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for the memo state.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

final class _FakeGemmaClient implements GemmaCorrectionClient {
  final List<GemmaCorrectionRequest> requests = <GemmaCorrectionRequest>[];
  final List<String> scriptedIntents = <String>[];
  final List<String> scriptedNotes = <String>[];
  final List<String> scriptedNotesUsed = <String>[];

  List<GemmaCorrectionRequest> get intentRequests => requests
      .where((request) => request.task == GemmaTextTask.memoIntent)
      .toList(growable: false);

  List<GemmaCorrectionRequest> get revisionRequests => requests
      .where((request) => request.task == GemmaTextTask.memoRevision)
      .toList(growable: false);

  @override
  Future<void> prepareEngine({
    required String modelPath,
    required String modelId,
    bool enableAudio = false,
  }) async {}

  @override
  Future<GemmaCorrectionResult> correct(GemmaCorrectionRequest request) async {
    requests.add(request);
    if (request.task == GemmaTextTask.memoIntent) {
      final responseText = scriptedIntents.isNotEmpty
          ? scriptedIntents.removeAt(0)
          : () {
              final memoActive = request.instructions.contains(
                'currently ACTIVE',
              );
              final classified = VoiceMemoService.classifyIntentFallback(
                request.transcript,
                memoActive: memoActive,
              );
              return jsonEncode(<String, Object>{
                'intent': classified.intent.wireName,
                'content': classified.content,
              });
            }();
      return GemmaCorrectionResult(
        correctedText: responseText,
        provider: 'gpu',
        engineLoadMs: 1,
        inferenceMs: 1,
        totalMs: 2,
        timeToFirstTokenMs: 1,
        prefillTokensPerSecond: 1,
        decodeTokensPerSecond: 1,
      );
    }
    final input = jsonDecode(request.transcript) as Map<String, Object?>;
    final utterances = (input['utterances']! as List<Object?>).cast<String>();
    final note = scriptedNotes.isEmpty
        ? <String>[
            'Project note',
            for (final utterance in utterances) '- $utterance',
          ].join('\n')
        : scriptedNotes.removeAt(0);
    scriptedNotesUsed.add(note);
    return GemmaCorrectionResult(
      correctedText: note,
      provider: 'gpu',
      engineLoadMs: 1,
      inferenceMs: 1,
      totalMs: 2,
      timeToFirstTokenMs: 1,
      prefillTokensPerSecond: 1,
      decodeTokensPerSecond: 1,
    );
  }

  @override
  Future<void> releaseEngine() async {}
}
