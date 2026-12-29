import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:even_g2_r1_poc/src/audio/gemma_audio_transcription_supervisor.dart';
import 'package:even_g2_r1_poc/src/audio/gemma_correction_client.dart';
import 'package:even_g2_r1_poc/src/audio/speech_model.dart';
import 'package:even_g2_r1_poc/src/audio/transcription_worker.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory temp;
  late Directory speech;
  late _FakeAudioGemmaClient client;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('workbench-gemma-audio-test.');
    speech = Directory('${temp.path}/speech')..createSync(recursive: true);
    client = _FakeAudioGemmaClient();
  });

  tearDown(() {
    temp.deleteSync(recursive: true);
  });

  test('cleans quotes and normalizes no-speech markers to empty', () {
    expect(
      GemmaAudioTranscriptionSupervisor.cleanOutput('"Opening hours are 9 to 5."'),
      'Opening hours are 9 to 5.',
    );
    expect(GemmaAudioTranscriptionSupervisor.cleanOutput('[NO_SPEECH]'), '');
    expect(GemmaAudioTranscriptionSupervisor.cleanOutput('(silence)'), '');
    expect(GemmaAudioTranscriptionSupervisor.cleanOutput('[BLANK_AUDIO]'), '');
    expect(GemmaAudioTranscriptionSupervisor.cleanOutput('  no speech. '), '');
  });

  test(
    'prepares audio-enabled engine and translates WAV to English in one step',
    () async {
      final resultCompleter = Completer<TranscriptionResult>();
      final statuses = <String>[];
      client.scriptedResponses.add('"Meeting is tomorrow at 3 PM."');

      final supervisor = GemmaAudioTranscriptionSupervisor(
        model: const TranscriptionModelPaths(
          definition: gemma4E4bAudioModel,
          tokens: '',
          model: '/private/workbench/models/gemma-4-e4b-it/gemma-4-E4B-it.litertlm',
        ),
        speechPath: speech.path,
        client: client,
        onTranscript: resultCompleter.complete,
        onStatus: (message, {bool isError = false}) => statuses.add(message),
      );
      addTearDown(supervisor.dispose);

      final provider = await supervisor.start();
      expect(provider, 'gpu+cpu_audio');
      expect(client.prepareAudioFlags, <bool>[true]);

      final wav = File('${speech.path}/seg-1.wav');
      _writeSyntheticWav(wav, durationMs: 3000);
      supervisor.transcribe('seg-1', wav.path);

      final result = await resultCompleter.future.timeout(
        const Duration(seconds: 5),
      );
      expect(result.segmentId, 'seg-1');
      expect(result.text, 'Meeting is tomorrow at 3 PM.');
      expect(result.model, gemma4E4bAudioModel.id);
      expect(result.provider, 'gpu+cpu_audio');
      expect(result.detectedLanguage, 'en');
      expect(result.audioMs, 3000);
      expect(result.routeEligible, isTrue);

      expect(client.requests, hasLength(1));
      expect(
        client.requests.single.task,
        GemmaTextTask.audioTranslateToEn,
      );
      expect(client.requests.single.audioPath, wav.path);
      expect(
        File('${speech.path}/seg-1.raw.txt').readAsStringSync().trim(),
        'Meeting is tomorrow at 3 PM.',
      );
      expect(
        File('${speech.path}/transcripts.jsonl').readAsStringSync(),
        contains('"model":"gemma-4-e4b-audio"'),
      );
      // Logs must never include transcript text.
      expect(statuses.join('\n'), isNot(contains('Meeting is tomorrow')));
    },
  );

  test(
    'windows long WAV files into <=24s clips, merges overlaps, and cleans temp chunks',
    () async {
      final resultCompleter = Completer<TranscriptionResult>();
      client.scriptedResponses.addAll(<String>[
        'First part ends with shared words',
        'shared words continue into the second part.',
      ]);

      final supervisor = GemmaAudioTranscriptionSupervisor(
        model: const TranscriptionModelPaths(
          definition: gemma4E4bAudioModel,
          tokens: '',
          model: '/private/workbench/models/gemma-4-e4b-it/gemma-4-E4B-it.litertlm',
        ),
        speechPath: speech.path,
        client: client,
        onTranscript: resultCompleter.complete,
        onStatus: (_, {bool isError = false}) {},
      );
      addTearDown(supervisor.dispose);
      await supervisor.start();

      final wav = File('${speech.path}/seg-long.wav');
      _writeSyntheticWav(wav, durationMs: 30000);
      supervisor.transcribe('seg-long', wav.path);

      final result = await resultCompleter.future.timeout(
        const Duration(seconds: 5),
      );
      expect(client.requests, hasLength(2));
      expect(
        client.requests.every(
          (request) => request.audioPath!.endsWith('.part.wav'),
        ),
        isTrue,
      );
      expect(
        result.text,
        'First part ends with shared words continue into the second part.',
      );
      final remainingPartFiles = speech
          .listSync()
          .where((entity) => entity.path.endsWith('.part.wav'))
          .toList();
      expect(remainingPartFiles, isEmpty);
    },
  );

  test(
    'recovers untranscribed WAVs on start with routeEligible=false',
    () async {
      final wav = File('${speech.path}/recovered-1.wav');
      _writeSyntheticWav(wav, durationMs: 1000);
      client.scriptedResponses.add('Recovered speech.');
      final resultCompleter = Completer<TranscriptionResult>();

      final supervisor = GemmaAudioTranscriptionSupervisor(
        model: const TranscriptionModelPaths(
          definition: gemma4E4bAudioModel,
          tokens: '',
          model: '/private/workbench/models/gemma-4-e4b-it/gemma-4-E4B-it.litertlm',
        ),
        speechPath: speech.path,
        client: client,
        onTranscript: resultCompleter.complete,
        onStatus: (_, {bool isError = false}) {},
      );
      addTearDown(supervisor.dispose);
      await supervisor.start();

      final result = await resultCompleter.future.timeout(
        const Duration(seconds: 5),
      );
      expect(result.segmentId, 'recovered-1');
      expect(result.routeEligible, isFalse);
      expect(result.text, 'Recovered speech.');
    },
  );

  test(
    'builds anti-romaji translation prompts and applies language changes without reloading',
    () async {
      final autoPrompt = GemmaAudioTranscriptionSupervisor.buildUserPrompt(
        GemmaAudioLanguage.auto,
      );
      final autoInstructions =
          GemmaAudioTranscriptionSupervisor.buildInstructions(
            GemmaAudioLanguage.auto,
          );
      expect(autoPrompt, contains('Translate all speech'));
      expect(autoPrompt, contains('romaji'));
      expect(autoInstructions, contains('NEVER output non-English characters'));
      expect(autoInstructions, contains('romaji'));
      expect(autoInstructions, contains('pinyin'));

      final jaInstructions =
          GemmaAudioTranscriptionSupervisor.buildInstructions(
            GemmaAudioLanguage.japanese,
          );
      final jaPrompt = GemmaAudioTranscriptionSupervisor.buildUserPrompt(
        GemmaAudioLanguage.japanese,
      );
      expect(jaInstructions, contains('Japanese-to-English'));
      expect(jaInstructions, contains('NEVER output Japanese characters'));
      expect(jaPrompt, contains('spoken Japanese in this audio'));

      final enPrompt = GemmaAudioTranscriptionSupervisor.buildUserPrompt(
        GemmaAudioLanguage.english,
      );
      expect(enPrompt, contains('Transcribe the spoken English'));

      final results = <TranscriptionResult>[];
      final statuses = <String>[];
      var nextResult = Completer<TranscriptionResult>();
      client.scriptedResponses.addAll(<String>[
        'Is your computer working today?',
        'Good morning, where are you going?',
      ]);

      final supervisor = GemmaAudioTranscriptionSupervisor(
        model: const TranscriptionModelPaths(
          definition: gemma4E4bAudioModel,
          tokens: '',
          model: '/private/workbench/models/gemma-4-e4b-it/gemma-4-E4B-it.litertlm',
        ),
        speechPath: speech.path,
        client: client,
        audioLanguage: GemmaAudioLanguage.chinese,
        onTranscript: (result) {
          results.add(result);
          if (!nextResult.isCompleted) {
            nextResult.complete(result);
          }
        },
        onStatus: (message, {bool isError = false}) => statuses.add(message),
      );
      addTearDown(supervisor.dispose);
      await supervisor.start();

      final wav1 = File('${speech.path}/seg-zh.wav');
      _writeSyntheticWav(wav1, durationMs: 2000);
      supervisor.transcribe('seg-zh', wav1.path);
      await nextResult.future.timeout(const Duration(seconds: 5));

      expect(
        client.requests.first.instructions,
        contains('Mandarin Chinese-to-English'),
      );
      expect(
        client.requests.first.transcript,
        contains('spoken Mandarin Chinese in this audio'),
      );
      expect(statuses.join('\n'), contains('audio_lang=zh'));

      nextResult = Completer<TranscriptionResult>();
      supervisor.setAudioLanguage(GemmaAudioLanguage.japanese);
      expect(supervisor.audioLanguage, GemmaAudioLanguage.japanese);

      final wav2 = File('${speech.path}/seg-ja.wav');
      _writeSyntheticWav(wav2, durationMs: 2000);
      supervisor.transcribe('seg-ja', wav2.path);
      await nextResult.future.timeout(const Duration(seconds: 5));

      expect(client.prepareAudioFlags, <bool>[true]);
      expect(client.requests, hasLength(2));
      expect(client.requests.last.instructions, contains('Japanese-to-English'));
      expect(
        client.requests.last.transcript,
        contains('spoken Japanese in this audio'),
      );
      expect(statuses.join('\n'), contains('audio_lang=ja'));
      expect(results.map((r) => r.text), <String>[
        'Is your computer working today?',
        'Good morning, where are you going?',
      ]);
    },
  );
}

void _writeSyntheticWav(File target, {required int durationMs}) {
  const sampleRate = 16000;
  final samples = sampleRate * durationMs ~/ 1000;
  final dataBytes = samples * 2;
  final header = ByteData(44);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      header.setUint8(offset + i, value.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  header.setUint32(4, 36 + dataBytes, Endian.little);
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
  header.setUint32(40, dataBytes, Endian.little);

  final out = Uint8List(44 + dataBytes);
  out.setRange(0, 44, header.buffer.asUint8List());
  target.writeAsBytesSync(out, flush: true);
}

final class _FakeAudioGemmaClient implements GemmaCorrectionClient {
  final List<bool> prepareAudioFlags = <bool>[];
  final List<GemmaCorrectionRequest> requests = <GemmaCorrectionRequest>[];
  final List<String> scriptedResponses = <String>[];

  @override
  Future<void> prepareEngine({
    required String modelPath,
    required String modelId,
    bool enableAudio = false,
  }) async {
    prepareAudioFlags.add(enableAudio);
  }

  @override
  Future<GemmaCorrectionResult> correct(GemmaCorrectionRequest request) async {
    requests.add(request);
    final text = scriptedResponses.isNotEmpty
        ? scriptedResponses.removeAt(0)
        : '[NO_SPEECH]';
    return GemmaCorrectionResult(
      correctedText: text,
      provider: 'gpu+cpu_audio',
      engineLoadMs: 0,
      inferenceMs: 120,
      totalMs: 125,
      timeToFirstTokenMs: 40,
      prefillTokensPerSecond: 100,
      decodeTokensPerSecond: 20,
    );
  }

  @override
  Future<void> releaseEngine() async {}
}
