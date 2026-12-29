import 'dart:async';
import 'dart:io';

import 'package:even_g2_r1_poc/src/audio/gemma_correction_client.dart';
import 'package:even_g2_r1_poc/src/audio/gemma_model.dart';
import 'package:even_g2_r1_poc/src/audio/transcript_correction_config.dart';
import 'package:even_g2_r1_poc/src/audio/transcript_correction_supervisor.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory temp;
  late Directory speech;
  late TranscriptCorrectionConfigStore configStore;
  late GemmaModelStore modelStore;
  late _FakeGemmaClient client;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync(
      'workbench-correction-supervisor-test-',
    );
    speech = Directory('${temp.path}/workbench/audio/speech')
      ..createSync(recursive: true);
    configStore = TranscriptCorrectionConfigStore(
      supportDirectory: () async => temp,
    );
    await configStore.initialize();
    modelStore = GemmaModelStore(supportDirectory: () async => temp);
    final modelDirectory = Directory(
      '${temp.path}/workbench/models/${gemma4E4bModel.id}',
    )..createSync(recursive: true);
    final model = File('${modelDirectory.path}/${gemma4E4bModel.fileName}');
    model.openSync(mode: FileMode.write)
      ..truncateSync(gemma4E4bModel.byteLength)
      ..closeSync();
    File(
      '${model.path}.verified',
    ).writeAsStringSync('${gemma4E4bModel.sha256}\n', flush: true);
    client = _FakeGemmaClient();
  });

  tearDown(() {
    configStore.dispose();
    temp.deleteSync(recursive: true);
  });

  test('prepares the verified correction engine during startup', () async {
    final supervisor = TranscriptCorrectionSupervisor(
      speechPath: speech.path,
      configStore: configStore,
      modelStore: modelStore,
      client: client,
      onCorrected: (_) {},
      onUncorrected: (_, _, _) {},
      onStatus: (_, {isError = false}) {},
    );
    addTearDown(supervisor.dispose);

    await supervisor.start();

    expect(client.preparedModelPaths, hasLength(1));
    expect(client.preparedModelPaths.single, endsWith(gemma4E4bModel.fileName));
  });

  test('does not prepare the engine when correction is disabled', () async {
    await configStore.setEnabled(false);
    final supervisor = TranscriptCorrectionSupervisor(
      speechPath: speech.path,
      configStore: configStore,
      modelStore: modelStore,
      client: client,
      onCorrected: (_) {},
      onUncorrected: (_, _, _) {},
      onStatus: (_, {isError = false}) {},
    );
    addTearDown(supervisor.dispose);

    await supervisor.start();

    expect(client.preparedModelPaths, isEmpty);
  });

  test('starts ready correction without a zero-duration timer', () async {
    final completed = Completer<CorrectedTranscriptResult>();
    final supervisor = TranscriptCorrectionSupervisor(
      speechPath: speech.path,
      configStore: configStore,
      modelStore: modelStore,
      client: client,
      onCorrected: completed.complete,
      onUncorrected: (_, _, _) {},
      onStatus: (_, {isError = false}) {},
    );
    addTearDown(supervisor.dispose);

    await runZoned(
      () async {
        await supervisor.start();
        await _queue(
          supervisor,
          speech,
          'immediate-pump',
          'Hey Flux run the timer-independent fixture',
        );
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          if (duration == Duration.zero) {
            return _InactiveTimer();
          }
          return parent.createTimer(zone, duration, callback);
        },
      ),
    );

    final result = await completed.future.timeout(const Duration(seconds: 5));
    expect(result.segmentId, 'immediate-pump');
    expect(supervisor.pendingCount, 0);
  });

  test(
    'explicit history correction works with automatic correction off',
    () async {
      await configStore.setEnabled(false);
      final completed = Completer<CorrectedTranscriptResult>();
      final supervisor = TranscriptCorrectionSupervisor(
        speechPath: speech.path,
        configStore: configStore,
        modelStore: modelStore,
        client: client,
        onCorrected: completed.complete,
        onUncorrected: (_, _, reason) =>
            completed.completeError(StateError(reason)),
        onStatus: (_, {isError = false}) {},
      );
      addTearDown(supervisor.dispose);
      await supervisor.start();
      final rawFile = File('${speech.path}/history.raw.txt');
      await rawFile.writeAsString('Please run the checks.');
      await supervisor.queue(
        TranscriptCorrectionJob(
          segmentId: 'history',
          rawPath: rawFile.path,
          sttModel: 'synthetic',
          sttProvider: 'cpu',
          audioMs: 0,
          sttDecodeMs: 0,
          sttTotalMs: 0,
          queuedAt: DateTime.now(),
          explicitlyRequested: true,
        ),
      );
      final result = await completed.future.timeout(const Duration(seconds: 5));
      expect(result.routeWhenCorrected, isFalse);
      expect(await rawFile.readAsString(), 'Please run the checks.');
      expect(configStore.config.enabled, isFalse);
    },
  );

  test('explicit agent selection makes a non-Hey transcript correctable', () {
    expect(
      isLiveTranscriptCorrectionEligible(
        'pull the ladies changes',
        explicitlyTargeted: true,
      ),
      isTrue,
    );
    expect(
      isLiveTranscriptCorrectionEligible(
        'pull the ladies changes',
        explicitlyTargeted: false,
      ),
      isFalse,
      reason: 'Unselected ambient speech remains wake-gated.',
    );
    expect(
      isLiveTranscriptCorrectionEligible(
        'Hey Flux, pull the ladies changes',
        explicitlyTargeted: false,
      ),
      isTrue,
    );
  });

  test(
    'persists corrected text separately with complete timing metadata',
    () async {
      final completed = Completer<CorrectedTranscriptResult>();
      final supervisor = TranscriptCorrectionSupervisor(
        speechPath: speech.path,
        configStore: configStore,
        modelStore: modelStore,
        client: client,
        onCorrected: completed.complete,
        onUncorrected: (_, _, _) {},
        onStatus: (_, {isError = false}) {},
      );
      addTearDown(supervisor.dispose);
      await supervisor.start();
      final raw = File('${speech.path}/sample.raw.txt')
        ..writeAsStringSync('run test 15 with --verbose\n');

      await supervisor.queue(
        TranscriptCorrectionJob(
          segmentId: 'sample',
          rawPath: raw.path,
          sttModel: 'parakeet-0.6b',
          sttProvider: 'cpu',
          audioMs: 1200,
          sttDecodeMs: 80,
          sttTotalMs: 100,
          queuedAt: DateTime.now().toUtc(),
        ),
      );
      final result = await completed.future.timeout(const Duration(seconds: 5));

      expect(result.correctedText, 'Run test 15 with --verbose.');
      expect(
        File('${speech.path}/sample.corrected.txt').readAsStringSync().trim(),
        result.correctedText,
      );
      final metadata = File(
        '${speech.path}/sample.transcript.json',
      ).readAsStringSync();
      expect(metadata, contains('"runtime":"litertlm-0.14.0"'));
      expect(metadata, contains('"decodeMs":80'));
      expect(
        File('${speech.path}/pending-corrections.json').readAsStringSync(),
        '{}',
      );
    },
  );

  test('corrects the overlap-deduplicated live transcript', () async {
    final completed = Completer<CorrectedTranscriptResult>();
    final supervisor = TranscriptCorrectionSupervisor(
      speechPath: speech.path,
      configStore: configStore,
      modelStore: modelStore,
      client: client,
      onCorrected: completed.complete,
      onUncorrected: (_, _, _) {},
      onStatus: (_, {isError = false}) {},
    );
    addTearDown(supervisor.dispose);
    await supervisor.start();
    final raw = File('${speech.path}/overlap.raw.txt')
      ..writeAsStringSync('boundary words Hey Flux check status\n');

    await supervisor.queue(
      TranscriptCorrectionJob(
        segmentId: 'overlap',
        rawPath: raw.path,
        sttModel: 'parakeet-0.6b',
        sttProvider: 'cpu',
        audioMs: 18000,
        sttDecodeMs: 80,
        sttTotalMs: 100,
        queuedAt: DateTime.now().toUtc(),
        liveTranscript: 'Hey Flux check status',
      ),
    );
    final result = await completed.future.timeout(const Duration(seconds: 5));

    expect(client.transcripts.single, 'Hey Flux check status');
    expect(result.originalText, 'Hey Flux check status');
  });

  test(
    'uses a newly saved instruction on the next queued transcript',
    () async {
      final completions =
          StreamController<CorrectedTranscriptResult>.broadcast();
      addTearDown(completions.close);
      final supervisor = TranscriptCorrectionSupervisor(
        speechPath: speech.path,
        configStore: configStore,
        modelStore: modelStore,
        client: client,
        onCorrected: completions.add,
        onUncorrected: (_, _, _) {},
        onStatus: (_, {isError = false}) {},
      );
      addTearDown(supervisor.dispose);
      await supervisor.start();
      await configStore.saveInstructions('First validated instruction.');
      final firstCompletion = completions.stream.first;
      await _queue(supervisor, speech, 'first', 'first transcript');
      await firstCompletion.timeout(const Duration(seconds: 5));
      await configStore.saveInstructions('Second validated instruction.');
      final secondCompletion = completions.stream.first;
      await _queue(supervisor, speech, 'second', 'second transcript');
      await secondCompletion.timeout(const Duration(seconds: 5));

      expect(client.instructions, <String>[
        'First validated instruction.',
        'Second validated instruction.',
      ]);
    },
  );

  test('rejects correction output that removes protected values', () {
    expect(
      () => TranscriptCorrectionSupervisor.validateCorrectedTranscript(
        original: 'Run version 15 with --verbose.',
        candidate: 'Run the version.',
      ),
      throwsFormatException,
    );
    expect(
      TranscriptCorrectionSupervisor.validateCorrectedTranscript(
        original: 'run version 15 with --verbose',
        candidate: 'Run version 15 with --verbose.',
      ),
      'Run version 15 with --verbose.',
    );
  });

  test('adds conservative Hey Memo correction guidance', () {
    final instructions =
        TranscriptCorrectionSupervisor.buildCorrectionInstructions(
          'Correct only clear ASR errors.',
          const <String>['Hey Memo'],
        );

    expect(instructions, contains('exactly "Hey Memo"'));
    expect(instructions, contains('hey me mo'));
    expect(instructions, contains('I wrote a memo yesterday'));
    expect(instructions, contains('standalone "Hey"'));
    expect(instructions, contains('memo-like second word'));
    expect(instructions, contains('Never rewrite an ordinary use'));
  });

  test(
    'adds known command names and marks a live correction routable',
    () async {
      final completed = Completer<CorrectedTranscriptResult>();
      final supervisor = TranscriptCorrectionSupervisor(
        speechPath: speech.path,
        configStore: configStore,
        modelStore: modelStore,
        client: client,
        onCorrected: completed.complete,
        onUncorrected: (_, _, _) {},
        onStatus: (_, {isError = false}) {},
      );
      addTearDown(supervisor.dispose);
      await supervisor.start();
      final raw = File('${speech.path}/live.raw.txt')
        ..writeAsStringSync('Hey flex, pull the latest changes.\n');

      await supervisor.queue(
        TranscriptCorrectionJob(
          segmentId: 'live',
          rawPath: raw.path,
          sttModel: 'parakeet-0.6b',
          sttProvider: 'nnapi',
          audioMs: 5000,
          sttDecodeMs: 500,
          sttTotalMs: 550,
          queuedAt: DateTime.now().toUtc(),
          correctionTerms: const <String>['Flux', 'Brock', 'Flux'],
          routeWhenCorrected: true,
        ),
      );
      final result = await completed.future.timeout(const Duration(seconds: 5));

      expect(result.correctedText, 'Flux, pull the latest changes.');
      expect(result.routeWhenCorrected, isTrue);
      expect(client.instructions.single, contains('["Flux","Brock"]'));
      expect(
        client.instructions.single,
        contains('"Flux":["plus","plux","flex","flax","fox"]'),
      );
      expect(
        client.instructions.single,
        contains('source begins with "Hey" followed by that alias'),
      );
      expect(
        client.instructions.single,
        contains('Never promote a bare alias such as "Plus"'),
      );
    },
  );

  test(
    'corrects ladies to latest before routing selected-agent speech',
    () async {
      final completed = Completer<CorrectedTranscriptResult>();
      final supervisor = TranscriptCorrectionSupervisor(
        speechPath: speech.path,
        configStore: configStore,
        modelStore: modelStore,
        client: client,
        onCorrected: completed.complete,
        onUncorrected: (_, _, _) {
          fail('Selected-agent speech should use the corrected result.');
        },
        onStatus: (_, {isError = false}) {},
      );
      addTearDown(supervisor.dispose);
      await supervisor.start();
      final raw = File('${speech.path}/selected-agent.raw.txt')
        ..writeAsStringSync('pull the ladies changes\n');

      await supervisor.queue(
        TranscriptCorrectionJob(
          segmentId: 'selected-agent',
          rawPath: raw.path,
          sttModel: 'parakeet-0.6b',
          sttProvider: 'nnapi',
          audioMs: 3000,
          sttDecodeMs: 400,
          sttTotalMs: 450,
          queuedAt: DateTime.now().toUtc(),
          correctionTerms: const <String>['Flux'],
          routeWhenCorrected: true,
          liveTranscript: 'pull the ladies changes',
        ),
      );
      final result = await completed.future.timeout(const Duration(seconds: 5));

      expect(client.transcripts.single, 'pull the ladies changes');
      expect(result.originalText, 'pull the ladies changes');
      expect(result.correctedText, 'Pull the latest changes.');
      expect(result.routeWhenCorrected, isTrue);
      expect(
        client.instructions.single,
        contains('rewrite "ladies changes" as "latest changes"'),
      );
    },
  );

  test('a restored correction job can never route an old command', () {
    final original = TranscriptCorrectionJob(
      segmentId: 'pending',
      rawPath: '/private/app/pending.raw.txt',
      sttModel: 'parakeet-0.6b',
      sttProvider: 'nnapi',
      audioMs: 5000,
      sttDecodeMs: 500,
      sttTotalMs: 550,
      queuedAt: DateTime.now().toUtc(),
      correctionTerms: const <String>['Flux'],
      routeWhenCorrected: true,
    );

    final restored = TranscriptCorrectionJob.fromJson(
      original.segmentId,
      original.toJson(),
    );

    expect(restored, isNotNull);
    expect(restored!.routeWhenCorrected, isFalse);
    expect(restored.correctionTerms, isEmpty);
  });

  test(
    'disabled correction returns the live raw transcript explicitly',
    () async {
      await configStore.setEnabled(false);
      final bypassed = Completer<(TranscriptCorrectionJob, String, String)>();
      final supervisor = TranscriptCorrectionSupervisor(
        speechPath: speech.path,
        configStore: configStore,
        modelStore: modelStore,
        client: client,
        onCorrected: (_) {},
        onUncorrected: (job, transcript, reason) {
          bypassed.complete((job, transcript, reason));
        },
        onStatus: (_, {isError = false}) {},
      );
      addTearDown(supervisor.dispose);
      await supervisor.start();
      final raw = File('${speech.path}/disabled.raw.txt')
        ..writeAsStringSync('Flux, pull the latest changes.\n');

      await supervisor.queue(
        TranscriptCorrectionJob(
          segmentId: 'disabled',
          rawPath: raw.path,
          sttModel: 'parakeet-0.6b',
          sttProvider: 'nnapi',
          audioMs: 5000,
          sttDecodeMs: 500,
          sttTotalMs: 550,
          queuedAt: DateTime.now().toUtc(),
          routeWhenCorrected: true,
        ),
      );
      final result = await bypassed.future.timeout(const Duration(seconds: 5));

      expect(result.$1.routeWhenCorrected, isTrue);
      expect(result.$2, 'Flux, pull the latest changes.');
      expect(result.$3, 'correction_disabled');
    },
  );

  test('oversize correction input reports a terminal raw fallback', () async {
    final statuses = <String>[];
    final fallback = Completer<(String, String)>();
    final supervisor = TranscriptCorrectionSupervisor(
      speechPath: speech.path,
      configStore: configStore,
      modelStore: modelStore,
      client: client,
      onCorrected: (_) {},
      onUncorrected: (_, transcript, reason) {
        fallback.complete((transcript, reason));
      },
      onStatus: (message, {isError = false}) {
        statuses.add(message);
      },
    );
    addTearDown(supervisor.dispose);
    await supervisor.start();
    final text =
        'a' * (TranscriptCorrectionSupervisor.maximumTranscriptCharacters + 1);
    final raw = File('${speech.path}/oversize.raw.txt')
      ..writeAsStringSync('$text\n');

    await supervisor.queue(
      TranscriptCorrectionJob(
        segmentId: 'oversize',
        rawPath: raw.path,
        sttModel: 'parakeet-0.6b',
        sttProvider: 'nnapi',
        audioMs: 5000,
        sttDecodeMs: 500,
        sttTotalMs: 550,
        queuedAt: DateTime.now().toUtc(),
        routeWhenCorrected: true,
      ),
    );
    await _waitFor(() => supervisor.pendingCount == 0);
    final fallbackResult = await fallback.future;

    expect(client.instructions, isEmpty);
    expect(fallbackResult.$1, text);
    expect(fallbackResult.$2, 'input_too_long');
    expect(supervisor.pendingCount, 0);
    expect(statuses, contains(contains('state=skipped_oversize')));
    expect(
      File(
        '${speech.path}/oversize.correction-skipped.json',
      ).readAsStringSync(),
      contains('"reason":"input_too_long"'),
    );
    expect(
      File('${speech.path}/pending-corrections.json').readAsStringSync(),
      '{}',
    );
  });

  test('abandons invalid model output after the retry ceiling', () async {
    final statuses = <String>[];
    final invalidClient = _InvalidGemmaClient();
    final fallback = Completer<(String, String)>();
    final supervisor = TranscriptCorrectionSupervisor(
      speechPath: speech.path,
      configStore: configStore,
      modelStore: modelStore,
      client: invalidClient,
      onCorrected: (_) {
        fail('Invalid correction output must not complete.');
      },
      onUncorrected: (_, transcript, reason) {
        fallback.complete((transcript, reason));
      },
      onStatus: (message, {isError = false}) {
        statuses.add(message);
      },
    );
    addTearDown(supervisor.dispose);
    await supervisor.start();
    final raw = File('${speech.path}/invalid.raw.txt')
      ..writeAsStringSync('Keep protected value 15.\n');

    await supervisor.queue(
      TranscriptCorrectionJob(
        segmentId: 'invalid',
        rawPath: raw.path,
        sttModel: 'parakeet-0.6b',
        sttProvider: 'nnapi',
        audioMs: 5000,
        sttDecodeMs: 500,
        sttTotalMs: 550,
        queuedAt: DateTime.now().toUtc(),
        routeWhenCorrected: true,
        attempts: TranscriptCorrectionSupervisor.maximumCorrectionAttempts - 1,
      ),
    );
    await _waitFor(() => supervisor.pendingCount == 0);
    final fallbackResult = await fallback.future;

    expect(invalidClient.calls, 1);
    expect(fallbackResult.$1, 'Keep protected value 15.');
    expect(fallbackResult.$2, 'retry_exhausted');
    expect(statuses, contains(contains('state=abandoned')));
    expect(statuses, contains(contains('error_code=invalid_output')));
    expect(
      File('${speech.path}/invalid.correction-skipped.json').readAsStringSync(),
      contains('"reason":"retry_exhausted"'),
    );
    expect(
      File('${speech.path}/pending-corrections.json').readAsStringSync(),
      '{}',
    );
  });

  test('keeps a live request queued across Gemma process restarts', () async {
    final statuses = <String>[];
    final completed = Completer<CorrectedTranscriptResult>();
    final restartingClient = _RestartingGemmaClient(
      disconnectsBeforeSuccess: 4,
    );
    final supervisor = TranscriptCorrectionSupervisor(
      speechPath: speech.path,
      configStore: configStore,
      modelStore: modelStore,
      client: restartingClient,
      transientRetryDelayOverride: Duration.zero,
      onCorrected: completed.complete,
      onUncorrected: (_, _, _) {
        fail('A transient service restart must keep the request queued.');
      },
      onStatus: (message, {isError = false}) {
        statuses.add(message);
      },
    );
    addTearDown(supervisor.dispose);
    await supervisor.start();
    final raw = File('${speech.path}/service-restart.raw.txt')
      ..writeAsStringSync('Flux, pull the latest changes.\n');

    await supervisor.queue(
      TranscriptCorrectionJob(
        segmentId: 'service-restart',
        rawPath: raw.path,
        sttModel: 'parakeet-0.6b',
        sttProvider: 'nnapi',
        audioMs: 5000,
        sttDecodeMs: 500,
        sttTotalMs: 550,
        queuedAt: DateTime.now().toUtc(),
        routeWhenCorrected: true,
        attempts: TranscriptCorrectionSupervisor.maximumCorrectionAttempts - 1,
      ),
    );
    final result = await completed.future.timeout(const Duration(seconds: 5));

    expect(result.correctedText, 'Flux, pull the latest changes.');
    expect(restartingClient.calls, 5);
    expect(
      statuses.where((status) => status.contains('state=deferred')),
      hasLength(4),
    );
    expect(statuses, isNot(contains(contains('state=abandoned'))));
    expect(supervisor.pendingCount, 0);
    expect(
      File(
        '${speech.path}/service-restart.correction-skipped.json',
      ).existsSync(),
      isFalse,
    );
  });

  test('the prompt budget leaves room for the model response', () {
    const terms = <String>['Flux', 'Brock', 'Pike', 'Wolf', 'Hey Memo'];
    const command = 'Hey Flux, pull the latest changes.';
    expect(
      promptFitsContextBudget(
        instructions:
            TranscriptCorrectionSupervisor.buildCorrectionInstructions(
              'W' * 3000,
              terms,
            ),
        transcript: command,
      ),
      isTrue,
    );
    // The documented maximum editable prompt plus its appended vocabulary
    // cannot fit, so it has to be refused in Dart instead of aborting the
    // Gemma process from nativeCreateConversation.
    expect(
      promptFitsContextBudget(
        instructions:
            TranscriptCorrectionSupervisor.buildCorrectionInstructions(
              'W' * TranscriptCorrectionConfig.maximumInstructionCharacters,
              terms,
            ),
        transcript: command,
      ),
      isFalse,
    );
    // A long prompt paired with the longest accepted transcript also overruns.
    expect(
      promptFitsContextBudget(
        instructions: 'W' * 6000,
        transcript:
            'W' * TranscriptCorrectionSupervisor.maximumTranscriptCharacters,
      ),
      isFalse,
    );
  });

  test('refuses a prompt that cannot fit the model context budget', () async {
    // LiteRT-LM 0.14.0 aborts its own process on an overrun, so the request
    // must never leave Dart.
    await configStore.saveInstructions(
      'W' * TranscriptCorrectionConfig.maximumInstructionCharacters,
    );
    final uncorrected = Completer<String>();
    final statuses = <String>[];
    final supervisor = TranscriptCorrectionSupervisor(
      speechPath: speech.path,
      configStore: configStore,
      modelStore: modelStore,
      client: client,
      onCorrected: (_) {
        fail('An over-budget prompt must not reach Gemma.');
      },
      onUncorrected: (_, _, reason) => uncorrected.complete(reason),
      onStatus: (message, {isError = false}) => statuses.add(message),
    );
    addTearDown(supervisor.dispose);
    await supervisor.start();
    final raw = File('${speech.path}/oversize-prompt.raw.txt')
      ..writeAsStringSync('Hey Flux, pull the latest changes.\n');

    await supervisor.queue(
      TranscriptCorrectionJob(
        segmentId: 'oversize-prompt',
        rawPath: raw.path,
        sttModel: 'parakeet-0.6b',
        sttProvider: 'nnapi',
        audioMs: 5000,
        sttDecodeMs: 500,
        sttTotalMs: 550,
        queuedAt: DateTime.now().toUtc(),
        correctionTerms: const <String>['Flux', 'Brock', 'Pike', 'Wolf'],
        routeWhenCorrected: true,
      ),
    );

    expect(
      await uncorrected.future.timeout(const Duration(seconds: 5)),
      'prompt_too_long',
    );
    expect(client.transcripts, isEmpty);
    expect(statuses, contains(contains('state=skipped_oversize_prompt')));
    expect(
      File(
        '${speech.path}/oversize-prompt.correction-skipped.json',
      ).readAsStringSync(),
      contains('"reason":"prompt_too_long"'),
    );
  });

  test('stops deferring once the Gemma process stays unreachable', () async {
    final uncorrected = Completer<String>();
    final statuses = <String>[];
    final supervisor = TranscriptCorrectionSupervisor(
      speechPath: speech.path,
      configStore: configStore,
      modelStore: modelStore,
      // A crash loop never succeeds, so nothing resets the outage window.
      client: _RestartingGemmaClient(disconnectsBeforeSuccess: 1000),
      transientRetryDelayOverride: Duration.zero,
      transientServiceOutageOverride: Duration.zero,
      onCorrected: (_) {
        fail('An unreachable Gemma process cannot produce a correction.');
      },
      onUncorrected: (_, _, reason) {
        if (!uncorrected.isCompleted) {
          uncorrected.complete(reason);
        }
      },
      onStatus: (message, {isError = false}) => statuses.add(message),
    );
    addTearDown(supervisor.dispose);
    await supervisor.start();
    final raw = File('${speech.path}/service-down.raw.txt')
      ..writeAsStringSync('Hey Flux, pull the latest changes.\n');

    await supervisor.queue(
      TranscriptCorrectionJob(
        segmentId: 'service-down',
        rawPath: raw.path,
        sttModel: 'parakeet-0.6b',
        sttProvider: 'nnapi',
        audioMs: 5000,
        sttDecodeMs: 500,
        sttTotalMs: 550,
        queuedAt: DateTime.now().toUtc(),
        routeWhenCorrected: true,
      ),
    );

    expect(
      await uncorrected.future.timeout(const Duration(seconds: 5)),
      'service_unavailable',
    );
    expect(statuses, contains(contains('state=abandoned')));
    expect(supervisor.pendingCount, 0);
  });

  test('persists no-wake skips without invoking Gemma', () async {
    final uncorrected = Completer<String>();
    final supervisor = TranscriptCorrectionSupervisor(
      speechPath: speech.path,
      configStore: configStore,
      modelStore: modelStore,
      client: client,
      onCorrected: (_) {
        fail('A transcript without Hey must not be corrected.');
      },
      onUncorrected: (_, transcript, reason) {
        expect(reason, 'no_wake_word');
        uncorrected.complete(transcript);
      },
      onStatus: (_, {isError = false}) {},
    );
    addTearDown(supervisor.dispose);
    await supervisor.start();
    final raw = File('${speech.path}/ambient.raw.txt')
      ..writeAsStringSync('ordinary ambient conversation\n');
    final job = TranscriptCorrectionJob(
      segmentId: 'ambient',
      rawPath: raw.path,
      sttModel: 'parakeet-0.6b',
      sttProvider: 'cpu',
      audioMs: 15000,
      sttDecodeMs: 100,
      sttTotalMs: 120,
      queuedAt: DateTime.now().toUtc(),
      routeWhenCorrected: true,
    );

    await supervisor.skipIneligible(
      job,
      raw.readAsStringSync().trim(),
      reason: 'no_wake_word',
    );

    expect(await uncorrected.future, 'ordinary ambient conversation');
    expect(client.instructions, isEmpty);
    expect(
      File('${speech.path}/ambient.correction-skipped.json').readAsStringSync(),
      contains('"reason":"no_wake_word"'),
    );
    expect(
      File('${speech.path}/pending-corrections.json').readAsStringSync(),
      '{}',
    );
  });

  test(
    'prioritizes a tapped correction behind only active inference',
    () async {
      final blockingClient = _BlockingGemmaClient();
      final statuses = <String>[];
      final supervisor = TranscriptCorrectionSupervisor(
        speechPath: speech.path,
        configStore: configStore,
        modelStore: modelStore,
        client: blockingClient,
        onCorrected: (_) {},
        onUncorrected: (_, _, _) {},
        onStatus: (message, {isError = false}) => statuses.add(message),
      );
      addTearDown(supervisor.dispose);
      await supervisor.start();

      await _queue(supervisor, speech, 'first', 'Hey Flux, first task');
      await blockingClient.firstStarted.future;
      await _queue(supervisor, speech, 'second', 'Hey Flux, second task');
      await _queue(supervisor, speech, 'third', 'Hey Flux, tapped task');

      expect(await supervisor.prioritize('third'), isTrue);
      blockingClient.releaseFirst.complete();
      await _waitFor(() => supervisor.pendingCount == 0);

      expect(blockingClient.transcripts, <String>[
        'Hey Flux, first task',
        'Hey Flux, tapped task',
        'Hey Flux, second task',
      ]);
      expect(statuses, contains(contains('state=prioritized segment=third')));
    },
  );

  test(
    'queues a selected-agent correction behind only active inference',
    () async {
      final blockingClient = _BlockingGemmaClient();
      final statuses = <String>[];
      final supervisor = TranscriptCorrectionSupervisor(
        speechPath: speech.path,
        configStore: configStore,
        modelStore: modelStore,
        client: blockingClient,
        onCorrected: (_) {},
        onUncorrected: (_, _, _) {},
        onStatus: (message, {isError = false}) => statuses.add(message),
      );
      addTearDown(supervisor.dispose);
      await supervisor.start();

      await _queue(supervisor, speech, 'first', 'Hey Flux, first task');
      await blockingClient.firstStarted.future;
      await _queue(supervisor, speech, 'second', 'Hey Flux, second task');
      await _queue(
        supervisor,
        speech,
        'selected',
        'selected agent task',
        prioritize: true,
      );

      blockingClient.releaseFirst.complete();
      await _waitFor(() => supervisor.pendingCount == 0);

      expect(blockingClient.transcripts, <String>[
        'Hey Flux, first task',
        'selected agent task',
        'Hey Flux, second task',
      ]);
      expect(statuses, contains(contains('priority=selected_agent')));
    },
  );

  test('does not restore a transcript with a durable skip marker', () async {
    File(
      '${speech.path}/terminal.raw.txt',
    ).writeAsStringSync('Keep the durable raw transcript.\n');
    File(
      '${speech.path}/terminal.correction-skipped.json',
    ).writeAsStringSync('{"version":1,"reason":"retry_exhausted"}');
    final supervisor = TranscriptCorrectionSupervisor(
      speechPath: speech.path,
      configStore: configStore,
      modelStore: modelStore,
      client: client,
      onCorrected: (_) {
        fail('A terminal correction must not be restored.');
      },
      onUncorrected: (_, _, _) {},
      onStatus: (_, {isError = false}) {},
    );
    addTearDown(supervisor.dispose);

    await supervisor.start();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(supervisor.pendingCount, 0);
    expect(client.instructions, isEmpty);
    expect(
      File('${speech.path}/pending-corrections.json').readAsStringSync(),
      '{}',
    );
  });

  test('wake-gates an unmarked ambient transcript during recovery', () async {
    File(
      '${speech.path}/unmarked.raw.txt',
    ).writeAsStringSync('Ambient words from before process restart.\n');
    final supervisor = TranscriptCorrectionSupervisor(
      speechPath: speech.path,
      configStore: configStore,
      modelStore: modelStore,
      client: client,
      onCorrected: (_) {
        fail('Recovered ambient text must not reach Gemma.');
      },
      onUncorrected: (_, _, _) {},
      onStatus: (_, {isError = false}) {},
    );
    addTearDown(supervisor.dispose);

    await supervisor.start();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(supervisor.pendingCount, 0);
    expect(client.instructions, isEmpty);
    expect(
      File(
        '${speech.path}/unmarked.correction-skipped.json',
      ).readAsStringSync(),
      contains('"reason":"no_wake_word"'),
    );
  });

  test('extracts hey plus four trailing words cleanly', () {
    expect(
      extractLeadingWakeWindow(
        'Hey flex, pull the latest changes and run all end-to-end checks now.',
      ),
      'Hey flex, pull the latest',
    );
    expect(
      extractLeadingWakeWindow('  HEY, uh, Agent One, check the logs please'),
      'HEY, uh, Agent One, check',
    );
    expect(
      extractLeadingWakeWindow('Hey\nFlux\ncheck\nstatus\nnow\nlater'),
      'Hey Flux check status now',
    );
    expect(extractLeadingWakeWindow('Hey Flux'), 'Hey Flux');
    expect(extractLeadingWakeWindow('Hey'), isNull);
    expect(extractLeadingWakeWindow('Hey... !!!'), isNull);
    expect(extractLeadingWakeWindow('Please, hey Flux check status'), isNull);
    expect(extractLeadingWakeWindow('Heyday Flux check status'), isNull);
  });

  test('fast-paths only direct leading exact command names after hey', () {
    const terms = <String>['Hey Memo', 'Flux', 'Agent', 'Agent One', 'Wolf'];
    expect(exactDirectWakeTerm('Hey Flux, pull the latest', terms), 'Flux');
    expect(
      exactDirectWakeTerm('Hey, Agent One, check the', terms),
      'Agent One',
    );
    expect(
      exactDirectWakeTerm('Hey Memo, capture this note', terms),
      'Hey Memo',
    );
    expect(
      exactDirectWakeTerm('Hey, uh, Flux, pull the', terms),
      isNull,
      reason: 'Filler words defer to the lightweight Stage 1 wake check.',
    );
    expect(
      exactDirectWakeTerm('Hey, I saw a wolf', terms),
      isNull,
      reason: 'Ordinary prose mentioning a name later must not fast-path.',
    );
    expect(exactDirectWakeTerm('Hey flex, pull the latest', terms), isNull);
  });

  test(
    'runs lightweight wake check on hey + 4 words and skips full LLM when unmatched',
    () async {
      final uncorrected = Completer<(String, String)>();
      final wakeClient = _TwoStageGemmaClient(wakeResponse: 'NONE');
      final supervisor = TranscriptCorrectionSupervisor(
        speechPath: speech.path,
        configStore: configStore,
        modelStore: modelStore,
        client: wakeClient,
        targetConnectedProvider: (_) => true,
        onCorrected: (_) {
          fail('Unmatched casual hey conversation must not run full Gemma.');
        },
        onUncorrected: (_, transcript, reason) {
          uncorrected.complete((transcript, reason));
        },
        onStatus: (_, {isError = false}) {},
      );
      addTearDown(supervisor.dispose);
      await supervisor.start();
      const longConversation =
          'Hey everyone, let us talk about lunch plans and mention Flux way '
          'later after many ordinary conversational words in this session.';
      final raw = File('${speech.path}/casual-hey.raw.txt')
        ..writeAsStringSync('$longConversation\n');

      await supervisor.queue(
        TranscriptCorrectionJob(
          segmentId: 'casual-hey',
          rawPath: raw.path,
          sttModel: 'cohere-transcribe-2-nano',
          sttProvider: 'cpu',
          audioMs: 12000,
          sttDecodeMs: 150,
          sttTotalMs: 180,
          queuedAt: DateTime.now().toUtc(),
          correctionTerms: const <String>['Hey Memo', 'Flux', 'Pike'],
          routeWhenCorrected: true,
          requireWakeMatch: true,
          liveTranscript: longConversation,
        ),
      );

      final result = await uncorrected.future.timeout(
        const Duration(seconds: 5),
      );
      expect(result.$1, longConversation);
      expect(result.$2, 'wake_no_match');
      expect(wakeClient.requests, hasLength(1));
      expect(wakeClient.requests.single.task, GemmaTextTask.wakeMatch);
      expect(
        wakeClient.requests.single.transcript,
        'Hey everyone, let us talk',
      );
      expect(
        File('${speech.path}/casual-hey.corrected.txt').existsSync(),
        isFalse,
      );
      expect(
        File(
          '${speech.path}/casual-hey.correction-skipped.json',
        ).readAsStringSync(),
        contains('"reason":"wake_no_match"'),
      );
    },
  );

  test(
    'runs Stage 1 wake check on hey + 4 words and then full Gemma on entire conversation when matched',
    () async {
      final completed = Completer<CorrectedTranscriptResult>();
      final wakeClient = _TwoStageGemmaClient(
        wakeResponse: 'Flux',
        fullResponse:
            'Flux, pull the latest changes and verify every synthetic suite.',
      );
      final supervisor = TranscriptCorrectionSupervisor(
        speechPath: speech.path,
        configStore: configStore,
        modelStore: modelStore,
        client: wakeClient,
        targetConnectedProvider: (target) => target == 'Flux',
        onCorrected: completed.complete,
        onUncorrected: (_, _, reason) {
          fail('Matched connected wake command should complete: $reason');
        },
        onStatus: (_, {isError = false}) {},
      );
      addTearDown(supervisor.dispose);
      await supervisor.start();
      const longCommand =
          'Hey flex, pull the ladies changes and verify every synthetic suite.';
      final raw = File('${speech.path}/matched-hey.raw.txt')
        ..writeAsStringSync('$longCommand\n');

      await supervisor.queue(
        TranscriptCorrectionJob(
          segmentId: 'matched-hey',
          rawPath: raw.path,
          sttModel: 'cohere-transcribe-2-nano',
          sttProvider: 'cpu',
          audioMs: 8000,
          sttDecodeMs: 120,
          sttTotalMs: 150,
          queuedAt: DateTime.now().toUtc(),
          correctionTerms: const <String>['Hey Memo', 'Flux', 'Pike'],
          routeWhenCorrected: true,
          requireWakeMatch: true,
          liveTranscript: longCommand,
        ),
      );

      final result = await completed.future.timeout(const Duration(seconds: 5));
      expect(wakeClient.requests, hasLength(2));
      expect(wakeClient.requests[0].task, GemmaTextTask.wakeMatch);
      expect(wakeClient.requests[0].transcript, 'Hey flex, pull the ladies');
      expect(wakeClient.requests[1].task, GemmaTextTask.transcriptCorrection);
      expect(wakeClient.requests[1].transcript, longCommand);
      expect(
        result.correctedText,
        'Flux, pull the latest changes and verify every synthetic suite.',
      );
      expect(
        File('${speech.path}/matched-hey.transcript.json').readAsStringSync(),
        contains('"wakeCheckMs":'),
      );
    },
  );

  test(
    'skips full Gemma correction when Stage 1 matches a disconnected agent',
    () async {
      final uncorrected = Completer<String>();
      final wakeClient = _TwoStageGemmaClient(wakeResponse: 'Pike');
      final supervisor = TranscriptCorrectionSupervisor(
        speechPath: speech.path,
        configStore: configStore,
        modelStore: modelStore,
        client: wakeClient,
        targetConnectedProvider: (target) => target == 'Flux',
        onCorrected: (_) {
          fail('Disconnected target must not run full Gemma correction.');
        },
        onUncorrected: (_, _, reason) => uncorrected.complete(reason),
        onStatus: (_, {isError = false}) {},
      );
      addTearDown(supervisor.dispose);
      await supervisor.start();
      const command =
          'Hey pipe, inspect the logs and summarize the full build output.';
      final raw = File('${speech.path}/disconnected-alias.raw.txt')
        ..writeAsStringSync('$command\n');

      await supervisor.queue(
        TranscriptCorrectionJob(
          segmentId: 'disconnected-alias',
          rawPath: raw.path,
          sttModel: 'cohere-transcribe-2-nano',
          sttProvider: 'cpu',
          audioMs: 6000,
          sttDecodeMs: 100,
          sttTotalMs: 120,
          queuedAt: DateTime.now().toUtc(),
          correctionTerms: const <String>['Hey Memo', 'Flux', 'Pike'],
          routeWhenCorrected: true,
          requireWakeMatch: true,
          liveTranscript: command,
        ),
      );

      expect(
        await uncorrected.future.timeout(const Duration(seconds: 5)),
        'agent_disconnected',
      );
      expect(wakeClient.requests, hasLength(1));
      expect(wakeClient.requests.single.task, GemmaTextTask.wakeMatch);
      expect(
        File('${speech.path}/disconnected-alias.corrected.txt').existsSync(),
        isFalse,
      );
    },
  );

  test(
    'fast-paths direct exact agent match with one Gemma call when connected and zero calls when disconnected',
    () async {
      final wakeClient = _TwoStageGemmaClient(
        fullResponse: 'Flux, pull the latest changes.',
      );
      var fluxConnected = false;
      final skipped = Completer<String>();
      final completed = Completer<CorrectedTranscriptResult>();
      final supervisor = TranscriptCorrectionSupervisor(
        speechPath: speech.path,
        configStore: configStore,
        modelStore: modelStore,
        client: wakeClient,
        targetConnectedProvider: (target) => target == 'Flux' && fluxConnected,
        onCorrected: completed.complete,
        onUncorrected: (_, _, reason) => skipped.complete(reason),
        onStatus: (_, {isError = false}) {},
      );
      addTearDown(supervisor.dispose);
      await supervisor.start();

      final offlineRaw = File('${speech.path}/direct-offline.raw.txt')
        ..writeAsStringSync('Hey Flux, pull the latest changes.\n');
      await supervisor.queue(
        TranscriptCorrectionJob(
          segmentId: 'direct-offline',
          rawPath: offlineRaw.path,
          sttModel: 'cohere-transcribe-2-nano',
          sttProvider: 'cpu',
          audioMs: 4000,
          sttDecodeMs: 80,
          sttTotalMs: 100,
          queuedAt: DateTime.now().toUtc(),
          correctionTerms: const <String>['Hey Memo', 'Flux'],
          routeWhenCorrected: true,
          requireWakeMatch: true,
          liveTranscript: 'Hey Flux, pull the latest changes.',
        ),
      );
      expect(
        await skipped.future.timeout(const Duration(seconds: 5)),
        'agent_disconnected',
      );
      expect(wakeClient.requests, isEmpty);

      fluxConnected = true;
      final onlineRaw = File('${speech.path}/direct-online.raw.txt')
        ..writeAsStringSync('Hey Flux, pull the latest changes.\n');
      await supervisor.queue(
        TranscriptCorrectionJob(
          segmentId: 'direct-online',
          rawPath: onlineRaw.path,
          sttModel: 'cohere-transcribe-2-nano',
          sttProvider: 'cpu',
          audioMs: 4000,
          sttDecodeMs: 80,
          sttTotalMs: 100,
          queuedAt: DateTime.now().toUtc(),
          correctionTerms: const <String>['Hey Memo', 'Flux'],
          routeWhenCorrected: true,
          requireWakeMatch: true,
          liveTranscript: 'Hey Flux, pull the latest changes.',
        ),
      );
      final result = await completed.future.timeout(const Duration(seconds: 5));
      expect(result.correctedText, 'Flux, pull the latest changes.');
      expect(wakeClient.requests, hasLength(1));
      expect(
        wakeClient.requests.single.task,
        GemmaTextTask.transcriptCorrection,
      );
    },
  );

  test(
    'skips both Gemma passes when every configured agent is disconnected and transcript is not a memo',
    () async {
      final uncorrected = Completer<String>();
      final wakeClient = _TwoStageGemmaClient(wakeResponse: 'Flux');
      final supervisor = TranscriptCorrectionSupervisor(
        speechPath: speech.path,
        configStore: configStore,
        modelStore: modelStore,
        client: wakeClient,
        targetConnectedProvider: (target) => target == 'Hey Memo',
        onCorrected: (_) {
          fail('No Gemma call should run when no target is reachable.');
        },
        onUncorrected: (_, _, reason) => uncorrected.complete(reason),
        onStatus: (_, {isError = false}) {},
      );
      addTearDown(supervisor.dispose);
      await supervisor.start();
      final raw = File('${speech.path}/all-offline.raw.txt')
        ..writeAsStringSync('Hey flex, run the checks when ready.\n');

      await supervisor.queue(
        TranscriptCorrectionJob(
          segmentId: 'all-offline',
          rawPath: raw.path,
          sttModel: 'cohere-transcribe-2-nano',
          sttProvider: 'cpu',
          audioMs: 4000,
          sttDecodeMs: 80,
          sttTotalMs: 100,
          queuedAt: DateTime.now().toUtc(),
          correctionTerms: const <String>['Hey Memo', 'Flux', 'Pike'],
          routeWhenCorrected: true,
          requireWakeMatch: true,
          liveTranscript: 'Hey flex, run the checks when ready.',
        ),
      );

      expect(
        await uncorrected.future.timeout(const Duration(seconds: 5)),
        'agent_disconnected',
      );
      expect(wakeClient.requests, isEmpty);
    },
  );

  test(
    'keeps offline Hey Memo acoustic variants working when agent servers are disconnected',
    () async {
      final completed = Completer<CorrectedTranscriptResult>();
      final wakeClient = _TwoStageGemmaClient(
        wakeResponse: 'Hey Memo',
        fullResponse: 'Hey Memo, remember to inspect the synthetic logs.',
      );
      final supervisor = TranscriptCorrectionSupervisor(
        speechPath: speech.path,
        configStore: configStore,
        modelStore: modelStore,
        client: wakeClient,
        targetConnectedProvider: (target) => target == 'Hey Memo',
        onCorrected: completed.complete,
        onUncorrected: (_, _, reason) {
          fail('Offline memo should stay eligible: $reason');
        },
        onStatus: (_, {isError = false}) {},
      );
      addTearDown(supervisor.dispose);
      await supervisor.start();
      const utterance = 'Hey me mo, remember to inspect the synthetic logs.';
      final raw = File('${speech.path}/offline-memo.raw.txt')
        ..writeAsStringSync('$utterance\n');

      await supervisor.queue(
        TranscriptCorrectionJob(
          segmentId: 'offline-memo',
          rawPath: raw.path,
          sttModel: 'cohere-transcribe-2-nano',
          sttProvider: 'cpu',
          audioMs: 4000,
          sttDecodeMs: 80,
          sttTotalMs: 100,
          queuedAt: DateTime.now().toUtc(),
          correctionTerms: const <String>['Hey Memo', 'Flux'],
          routeWhenCorrected: true,
          requireWakeMatch: true,
          liveTranscript: utterance,
        ),
      );

      final result = await completed.future.timeout(const Duration(seconds: 5));
      expect(
        result.correctedText,
        'Hey Memo, remember to inspect the synthetic logs.',
      );
      expect(wakeClient.requests, hasLength(2));
      expect(wakeClient.requests[0].task, GemmaTextTask.wakeMatch);
      expect(wakeClient.requests[1].task, GemmaTextTask.transcriptCorrection);
    },
  );

  test('rejects hallucinated Hey Memo match without memo wake evidence', () {
    expect(
      TranscriptCorrectionSupervisor.parseWakeMatchResult(
        'Hey Memo',
        const <String>['Hey Memo', 'Flux'],
        rawWindow: 'Hey guys, check this out',
      ),
      isNull,
    );
    expect(
      TranscriptCorrectionSupervisor.parseWakeMatchResult(
        'None of Flux or Pike matched.',
        const <String>['Flux', 'Pike'],
        rawWindow: 'Hey guys, check this out',
      ),
      isNull,
    );
    expect(
      TranscriptCorrectionSupervisor.parseWakeMatchResult(
        '"Flux."',
        const <String>['Flux', 'Pike'],
        rawWindow: 'Hey flex, pull the latest',
      ),
      'Flux',
    );
  });

  test('detects Chinese, Japanese, Cantonese, and Korean translation eligibility', () {
    expect(resolveTranslationSourceLanguage('开放时间早上九点至下午五点。'), 'zh');
    expect(
      resolveTranslationSourceLanguage('うちの中学は弁当制で、持っていけない場合は50円の学校販売のパンを買う。'),
      'ja',
    );
    expect(
      resolveTranslationSourceLanguage(
        '呢几个字都表达唔到我想讲嘅意思。',
        detectedLanguage: '<|yue|>',
      ),
      'yue',
    );
    expect(resolveTranslationSourceLanguage('내일 오후 세 시에 회의가 있습니다.'), 'ko');
    expect(
      resolveTranslationSourceLanguage(
        'Bonjour tout le monde',
        detectedLanguage: '<|fr|>',
      ),
      'fr',
    );
    expect(
      needsEnglishTranslation('The tribal chieftain called for the boy.'),
      isFalse,
    );
    expect(
      needsEnglishTranslation(
        'The tribal chieftain called for the boy.',
        detectedLanguage: '<|en|>',
      ),
      isFalse,
    );
  });

  test(
    'explicitly requested memo translation runs even when automatic correction is disabled',
    () async {
      await configStore.setEnabled(false);
      final completed = Completer<CorrectedTranscriptResult>();
      final translateClient = _TwoStageGemmaClient(
        fullResponse: 'The meeting starts at 3:00 PM tomorrow.',
      );
      final supervisor = TranscriptCorrectionSupervisor(
        speechPath: speech.path,
        configStore: configStore,
        modelStore: modelStore,
        client: translateClient,
        onCorrected: completed.complete,
        onUncorrected: (_, _, reason) {
          fail('Explicit memo translation should complete: $reason');
        },
        onStatus: (_, {isError = false}) {},
      );
      addTearDown(supervisor.dispose);
      await supervisor.start();
      const koText = '내일 오후 세 시에 회의가 시작됩니다.';
      final raw = File('${speech.path}/ko-memo-turn.raw.txt')
        ..writeAsStringSync('$koText\n');

      await supervisor.queue(
        TranscriptCorrectionJob(
          segmentId: 'ko-memo-turn',
          rawPath: raw.path,
          sttModel: 'sense-voice-small',
          sttProvider: 'cpu',
          audioMs: 3200,
          sttDecodeMs: 110,
          sttTotalMs: 120,
          queuedAt: DateTime.now().toUtc(),
          routeWhenCorrected: false,
          explicitlyRequested: true,
          task: GemmaTextTask.translateToEn,
          sourceLanguage: 'ko',
          liveTranscript: koText,
        ),
      );

      final result = await completed.future.timeout(const Duration(seconds: 5));
      expect(result.isTranslation, isTrue);
      expect(result.sourceLanguage, 'ko');
      expect(result.correctedText, 'The meeting starts at 3:00 PM tomorrow.');
      expect(
        translateClient.requests.single.instructions,
        contains('spoken Korean'),
      );
    },
  );

  test(
    'translates Chinese and Japanese VAD transcripts via translate_to_en without agent routing',
    () async {
      final completed = Completer<CorrectedTranscriptResult>();
      final translateClient = _TwoStageGemmaClient(
        fullResponse: '"Opening hours are 9:00 AM to 5:00 PM."',
      );
      final supervisor = TranscriptCorrectionSupervisor(
        speechPath: speech.path,
        configStore: configStore,
        modelStore: modelStore,
        client: translateClient,
        onCorrected: completed.complete,
        onUncorrected: (_, _, reason) {
          fail('Translation job should complete cleanly: $reason');
        },
        onStatus: (_, {isError = false}) {},
      );
      addTearDown(supervisor.dispose);
      await supervisor.start();
      const zhText = '开放时间早上九点至下午五点。';
      final raw = File('${speech.path}/zh-turn.raw.txt')
        ..writeAsStringSync('$zhText\n');

      await supervisor.queue(
        TranscriptCorrectionJob(
          segmentId: 'zh-turn',
          rawPath: raw.path,
          sttModel: 'sense-voice-small',
          sttProvider: 'cpu',
          audioMs: 5592,
          sttDecodeMs: 148,
          sttTotalMs: 155,
          queuedAt: DateTime.now().toUtc(),
          routeWhenCorrected: false,
          task: GemmaTextTask.translateToEn,
          sourceLanguage: 'zh',
          liveTranscript: zhText,
        ),
      );

      final result = await completed.future.timeout(const Duration(seconds: 5));
      expect(result.isTranslation, isTrue);
      expect(result.routeWhenCorrected, isFalse);
      expect(result.sourceLanguage, 'zh');
      expect(result.originalText, zhText);
      expect(result.correctedText, 'Opening hours are 9:00 AM to 5:00 PM.');
      expect(translateClient.requests, hasLength(1));
      expect(translateClient.requests.single.task, GemmaTextTask.translateToEn);
      expect(
        File('${speech.path}/zh-turn.raw.txt').readAsStringSync().trim(),
        zhText,
      );
      expect(
        File('${speech.path}/zh-turn.corrected.txt').readAsStringSync().trim(),
        'Opening hours are 9:00 AM to 5:00 PM.',
      );
      expect(
        File('${speech.path}/zh-turn.transcript.json').readAsStringSync(),
        contains('"task":"translate_to_en"'),
      );
    },
  );
}

Future<void> _waitFor(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for asynchronous correction state.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _queue(
  TranscriptCorrectionSupervisor supervisor,
  Directory speech,
  String id,
  String text, {
  bool prioritize = false,
}) async {
  final raw = File('${speech.path}/$id.raw.txt')..writeAsStringSync('$text\n');
  await supervisor.queue(
    TranscriptCorrectionJob(
      segmentId: id,
      rawPath: raw.path,
      sttModel: 'parakeet-0.6b',
      sttProvider: 'cpu',
      audioMs: 1000,
      sttDecodeMs: 50,
      sttTotalMs: 60,
      queuedAt: DateTime.now().toUtc(),
    ),
    prioritize: prioritize,
  );
}

final class _FakeGemmaClient implements GemmaCorrectionClient {
  final List<String> instructions = <String>[];
  final List<String> preparedModelPaths = <String>[];
  final List<String> transcripts = <String>[];

  @override
  Future<void> prepareEngine({
    required String modelPath,
    required String modelId,
    bool enableAudio = false,
  }) async {
    preparedModelPaths.add(modelPath);
  }

  @override
  Future<GemmaCorrectionResult> correct(GemmaCorrectionRequest request) async {
    instructions.add(request.instructions);
    final source = request.transcript;
    transcripts.add(source);
    final corrected = switch (source) {
      'run test 15 with --verbose' => 'Run test 15 with --verbose.',
      'Plus, for the latest changes.'
          when request.instructions.contains('"Flux"') =>
        'Flux, pull the latest changes.',
      'Hey flex, pull the latest changes.'
          when request.instructions.contains('"Flux"') =>
        'Flux, pull the latest changes.',
      'pull the ladies changes'
          when request.instructions.contains(
            'rewrite "ladies changes" as "latest changes"',
          ) =>
        'Pull the latest changes.',
      _ => '${source[0].toUpperCase()}${source.substring(1)}.',
    };
    return GemmaCorrectionResult(
      correctedText: corrected,
      provider: 'gpu',
      engineLoadMs: 500,
      inferenceMs: 40,
      totalMs: 550,
      timeToFirstTokenMs: 20,
      prefillTokensPerSecond: 100,
      decodeTokensPerSecond: 20,
    );
  }

  @override
  Future<void> releaseEngine() async {}
}

final class _InactiveTimer implements Timer {
  @override
  bool get isActive => false;

  @override
  int get tick => 0;

  @override
  void cancel() {}
}

final class _BlockingGemmaClient implements GemmaCorrectionClient {
  final Completer<void> firstStarted = Completer<void>();
  final Completer<void> releaseFirst = Completer<void>();
  final List<String> transcripts = <String>[];

  @override
  Future<void> prepareEngine({
    required String modelPath,
    required String modelId,
    bool enableAudio = false,
  }) async {}

  @override
  Future<GemmaCorrectionResult> correct(GemmaCorrectionRequest request) async {
    transcripts.add(request.transcript);
    if (transcripts.length == 1) {
      firstStarted.complete();
      await releaseFirst.future;
    }
    return GemmaCorrectionResult(
      correctedText: '${request.transcript}.',
      provider: 'gpu',
      engineLoadMs: 0,
      inferenceMs: 1,
      totalMs: 1,
      timeToFirstTokenMs: 1,
      prefillTokensPerSecond: 100,
      decodeTokensPerSecond: 20,
    );
  }

  @override
  Future<void> releaseEngine() async {}
}

final class _InvalidGemmaClient implements GemmaCorrectionClient {
  int calls = 0;

  @override
  Future<void> prepareEngine({
    required String modelPath,
    required String modelId,
    bool enableAudio = false,
  }) async {}

  @override
  Future<GemmaCorrectionResult> correct(GemmaCorrectionRequest request) async {
    calls++;
    return const GemmaCorrectionResult(
      correctedText: 'Protected value was removed.',
      provider: 'gpu',
      engineLoadMs: 500,
      inferenceMs: 40,
      totalMs: 550,
      timeToFirstTokenMs: 20,
      prefillTokensPerSecond: 100,
      decodeTokensPerSecond: 20,
    );
  }

  @override
  Future<void> releaseEngine() async {}
}

final class _RestartingGemmaClient implements GemmaCorrectionClient {
  _RestartingGemmaClient({required this.disconnectsBeforeSuccess});

  final int disconnectsBeforeSuccess;
  int calls = 0;

  @override
  Future<void> prepareEngine({
    required String modelPath,
    required String modelId,
    bool enableAudio = false,
  }) async {}

  @override
  Future<GemmaCorrectionResult> correct(GemmaCorrectionRequest request) async {
    calls++;
    if (calls <= disconnectsBeforeSuccess) {
      throw const GemmaCorrectionClientException('service_disconnected');
    }
    return GemmaCorrectionResult(
      correctedText: request.transcript,
      provider: 'gpu',
      engineLoadMs: 500,
      inferenceMs: 40,
      totalMs: 550,
      timeToFirstTokenMs: 20,
      prefillTokensPerSecond: 100,
      decodeTokensPerSecond: 20,
    );
  }

  @override
  Future<void> releaseEngine() async {}
}

final class _TwoStageGemmaClient implements GemmaCorrectionClient {
  _TwoStageGemmaClient({this.wakeResponse = 'NONE', this.fullResponse});

  final String wakeResponse;
  final String? fullResponse;
  final List<GemmaCorrectionRequest> requests = <GemmaCorrectionRequest>[];

  @override
  Future<void> prepareEngine({
    required String modelPath,
    required String modelId,
    bool enableAudio = false,
  }) async {}

  @override
  Future<GemmaCorrectionResult> correct(GemmaCorrectionRequest request) async {
    requests.add(request);
    final text = request.task == GemmaTextTask.wakeMatch
        ? wakeResponse
        : (fullResponse ?? request.transcript);
    return GemmaCorrectionResult(
      correctedText: text,
      provider: 'gpu',
      engineLoadMs: 0,
      inferenceMs: request.task == GemmaTextTask.wakeMatch ? 20 : 80,
      totalMs: request.task == GemmaTextTask.wakeMatch ? 25 : 90,
      timeToFirstTokenMs: 10,
      prefillTokensPerSecond: 150,
      decodeTokensPerSecond: 30,
    );
  }

  @override
  Future<void> releaseEngine() async {}
}
