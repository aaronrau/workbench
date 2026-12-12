import 'dart:ffi' show Abi;

import 'package:even_g2_r1_poc/src/audio/speech_model.dart';
import 'package:even_g2_r1_poc/src/audio/speech_model_preferences.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const store = SpeechModelPreferences();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  test('chooses Nano for a fresh Android arm64 installation', () async {
    expect(
      await store.load(abi: Abi.androidArm64),
      same(cohereTranscribe2NanoModel),
    );
  });

  test(
    'preserves an explicit Parakeet choice across the default change',
    () async {
      await store.save(parakeet06bModel);
      expect(await store.load(abi: Abi.androidArm64), same(parakeet06bModel));
    },
  );

  test('persists and restores the selected model', () async {
    await store.save(tinyWhisperModel);

    expect(await store.load(), same(tinyWhisperModel));
  });

  test('restores an explicit Nano selection', () async {
    await store.save(cohereTranscribe2NanoModel);
    expect(await store.load(abi: Abi.androidX64), same(parakeet06bModel));
    expect(
      await store.load(abi: Abi.androidArm64),
      same(cohereTranscribe2NanoModel),
    );
  });

  test('falls back safely when a stored model id is unknown', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      speechModelPreferenceKey: 'removed-model',
    });

    expect(
      await store.load(abi: Abi.androidArm64),
      same(cohereTranscribe2NanoModel),
    );
  });
}
