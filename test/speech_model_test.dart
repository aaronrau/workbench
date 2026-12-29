import 'dart:ffi' show Abi;

import 'package:even_g2_r1_poc/src/audio/speech_model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('lists Nano first and defaults to it on Android arm64', () {
    expect(defaultSpeechModelId, cohereTranscribe2NanoModel.id);
    expect(
      defaultSpeechModel(abi: Abi.androidArm64),
      same(cohereTranscribe2NanoModel),
    );
    expect(availableSpeechModels.first, same(cohereTranscribe2NanoModel));
  });

  test('keeps the previous default on runtimes without the Nano patch', () {
    expect(defaultSpeechModel(abi: Abi.androidX64), same(parakeet06bModel));
    expect(defaultSpeechModel(abi: Abi.linuxX64), same(parakeet06bModel));
  });

  test('resolves every selectable speech model', () {
    expect(speechModelForId('parakeet-0.6b'), same(parakeet06bModel));
    expect(speechModelForId('parakeet-110m'), same(parakeet110mModel));
    expect(speechModelForId('tiny-whisper'), same(tinyWhisperModel));
    expect(
      speechModelForId('cohere-transcribe-2-nano'),
      same(cohereTranscribe2NanoModel),
    );
    expect(speechModelForId('sense-voice-small'), same(senseVoiceSmallModel));
    expect(speechModelForId('sensevoice'), same(senseVoiceSmallModel));
    expect(speechModelForId('gemma-4-e4b-audio'), same(gemma4E4bAudioModel));
    expect(speechModelForId('gemma-audio'), same(gemma4E4bAudioModel));
  });

  test('Nano uses the pinned Android arm64 decoder and explicit CPU', () {
    const nano = cohereTranscribe2NanoModel;
    expect(availableSpeechModels, contains(nano));
    expect(nano.supportsAbi(Abi.androidArm64), isTrue);
    expect(nano.supportsAbi(Abi.androidX64), isFalse);
    expect(nano.supportsAbi(Abi.linuxX64), isFalse);
    const candidates = ['nnapi', 'cpu'];
    expect(nano.providersFor(candidates), ['cpu']);
    expect(parakeet06bModel.providersFor(candidates), candidates);
  });

  test('SenseVoice Small uses explicit CPU and stays selectable', () {
    const sv = senseVoiceSmallModel;
    expect(availableSpeechModels, contains(sv));
    expect(sv.supportsAbi(Abi.androidArm64), isTrue);
    const candidates = ['nnapi', 'cpu'];
    expect(sv.providersFor(candidates), ['cpu']);
  });

  test('Gemma 4 E4B Audio targets Android arm64 and reports explicit gpu+cpu_audio provider', () {
    const gemmaAudio = gemma4E4bAudioModel;
    expect(availableSpeechModels, contains(gemmaAudio));
    expect(gemmaAudio.supportsAbi(Abi.androidArm64), isTrue);
    expect(gemmaAudio.supportsAbi(Abi.linuxX64), isFalse);
    expect(gemmaAudio.providersFor(const ['nnapi', 'cpu']), ['gpu+cpu_audio']);
  });

  test('rejects an unknown persisted model id', () {
    expect(speechModelForId('not-a-model'), isNull);
    expect(speechModelForId(null), isNull);
  });

  test('resolves persisted Gemma audio language choices with auto fallback', () {
    expect(GemmaAudioLanguage.fromId('auto'), GemmaAudioLanguage.auto);
    expect(GemmaAudioLanguage.fromId('zh'), GemmaAudioLanguage.chinese);
    expect(GemmaAudioLanguage.fromId('Chinese'), GemmaAudioLanguage.chinese);
    expect(GemmaAudioLanguage.fromId('mandarin'), GemmaAudioLanguage.chinese);
    expect(GemmaAudioLanguage.fromId('ja'), GemmaAudioLanguage.japanese);
    expect(GemmaAudioLanguage.fromId('japanese'), GemmaAudioLanguage.japanese);
    expect(GemmaAudioLanguage.fromId('yue'), GemmaAudioLanguage.cantonese);
    expect(GemmaAudioLanguage.fromId('ko'), GemmaAudioLanguage.korean);
    expect(GemmaAudioLanguage.fromId('es'), GemmaAudioLanguage.spanish);
    expect(GemmaAudioLanguage.fromId('fr'), GemmaAudioLanguage.french);
    expect(GemmaAudioLanguage.fromId('en'), GemmaAudioLanguage.english);
    expect(GemmaAudioLanguage.fromId('unknown'), GemmaAudioLanguage.auto);
    expect(GemmaAudioLanguage.fromId(null), GemmaAudioLanguage.auto);
  });
}
