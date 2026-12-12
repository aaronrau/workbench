import 'dart:ffi' show Abi;

import 'package:shared_preferences/shared_preferences.dart';

import 'speech_model.dart';

const speechModelPreferenceKey = 'speech_model_id';

final class SpeechModelPreferences {
  const SpeechModelPreferences();

  Future<SpeechModelDefinition> load({Abi? abi}) async {
    final preferences = await SharedPreferences.getInstance();
    final stored = speechModelForId(
      preferences.getString(speechModelPreferenceKey),
    );
    final target = abi ?? Abi.current();
    if (stored != null && stored.supportsAbi(target)) return stored;
    return defaultSpeechModel(abi: target);
  }

  Future<void> save(SpeechModelDefinition model) async {
    final preferences = await SharedPreferences.getInstance();
    final saved = await preferences.setString(
      speechModelPreferenceKey,
      model.id,
    );
    if (!saved) {
      throw StateError('Could not save the transcription model setting.');
    }
  }
}
