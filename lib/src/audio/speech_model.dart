import 'dart:ffi' show Abi;

enum SpeechModelArchitecture {
  whisper,
  nemoCtc,
  transducer,
  cohereTranscribe,
  senseVoice,
  gemmaAudio,
}

enum GemmaAudioLanguage {
  auto('auto', 'Auto → English', null),
  chinese('zh', 'Mandarin → English', 'Mandarin Chinese'),
  cantonese('yue', 'Cantonese → English', 'Cantonese'),
  japanese('ja', 'Japanese → English', 'Japanese'),
  korean('ko', 'Korean → English', 'Korean'),
  spanish('es', 'Spanish → English', 'Spanish'),
  french('fr', 'French → English', 'French'),
  english('en', 'English only', 'English');

  const GemmaAudioLanguage(this.id, this.displayName, this.languageName);

  final String id;
  final String displayName;
  final String? languageName;

  static GemmaAudioLanguage fromId(String? id) =>
      switch (id?.trim().toLowerCase()) {
        'zh' || 'chinese' || 'mandarin' => GemmaAudioLanguage.chinese,
        'ja' || 'japanese' => GemmaAudioLanguage.japanese,
        'yue' || 'cantonese' => GemmaAudioLanguage.cantonese,
        'ko' || 'korean' => GemmaAudioLanguage.korean,
        'es' || 'spanish' => GemmaAudioLanguage.spanish,
        'fr' || 'french' => GemmaAudioLanguage.french,
        'en' || 'english' => GemmaAudioLanguage.english,
        _ => GemmaAudioLanguage.auto,
      };
}

final class SpeechModelDefinition {
  const SpeechModelDefinition({
    required this.id,
    required this.displayName,
    required this.architecture,
    required this.tokensFile,
    required this.tokensSha256,
    this.modelFile,
    this.modelSha256,
    this.encoderFile,
    this.encoderSha256,
    this.decoderFile,
    this.decoderSha256,
    this.joinerFile,
    this.joinerSha256,
    this.bundledAssetDirectory,
  });

  final String id;
  final String displayName;
  final SpeechModelArchitecture architecture;
  final String tokensFile;
  final String tokensSha256;
  final String? modelFile;
  final String? modelSha256;
  final String? encoderFile;
  final String? encoderSha256;
  final String? decoderFile;
  final String? decoderSha256;
  final String? joinerFile;
  final String? joinerSha256;
  final String? bundledAssetDirectory;

  // Only the vendored Android arm64 runtime understands the v2 prompt, and
  // Gemma 4 E4B LiteRT-LM audio is packaged for Android arm64.
  bool supportsAbi(Abi abi) =>
      (architecture != SpeechModelArchitecture.cohereTranscribe &&
          architecture != SpeechModelArchitecture.gemmaAudio) ||
      abi == Abi.androidArm64;

  List<String> providersFor(List<String> candidates) =>
      architecture == SpeechModelArchitecture.cohereTranscribe ||
          architecture == SpeechModelArchitecture.senseVoice
      ? const ['cpu']
      : architecture == SpeechModelArchitecture.gemmaAudio
      ? const ['gpu+cpu_audio']
      : candidates;
}

const tinyWhisperModel = SpeechModelDefinition(
  id: 'tiny-whisper',
  displayName: 'Tiny Whisper',
  architecture: SpeechModelArchitecture.whisper,
  encoderFile: 'tiny.en-encoder.onnx',
  encoderSha256:
      'dc7de696432d97a3d64387800b230ac69d18e5e4efea0eec0613209dd8b7b0c9',
  decoderFile: 'tiny.en-decoder.onnx',
  decoderSha256:
      '54d5a5fd2a757175aeb70a837a8404fc9c31b659610724694f5a0e2c51715f94',
  tokensFile: 'tiny.en-tokens.txt',
  tokensSha256:
      '306cd27f03c1a714eca7108e03d66b7dc042abe8c258b44c199a7ed9838dd930',
  bundledAssetDirectory: 'assets/models/whisper',
);

const parakeet110mModel = SpeechModelDefinition(
  id: 'parakeet-110m',
  displayName: 'Parakeet 110M',
  architecture: SpeechModelArchitecture.nemoCtc,
  modelFile: 'model.int8.onnx',
  modelSha256:
      '9177a9146cf32ee0cc8152276ef95116f312018d316be37ccf57f7efea81fc1a',
  tokensFile: 'tokens.txt',
  tokensSha256:
      '450e56bd2f036fe5b6aa821865838cc5aa9d8b0106134ce9a9ba0664abe6cd10',
);

const parakeet06bModel = SpeechModelDefinition(
  id: 'parakeet-0.6b',
  displayName: 'Parakeet 0.6B',
  architecture: SpeechModelArchitecture.transducer,
  encoderFile: 'encoder.int8.onnx',
  encoderSha256:
      'acfc2b4456377e15d04f0243af540b7fe7c992f8d898d751cf134c3a55fd2247',
  decoderFile: 'decoder.int8.onnx',
  decoderSha256:
      '179e50c43d1a9de79c8a24149a2f9bac6eb5981823f2a2ed88d655b24248db4e',
  joinerFile: 'joiner.int8.onnx',
  joinerSha256:
      '3164c13fc2821009440d20fcb5fdc78bff28b4db2f8d0f0b329101719c0948b3',
  tokensFile: 'tokens.txt',
  tokensSha256:
      'd58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d',
);

const cohereTranscribe2NanoModel = SpeechModelDefinition(
  id: 'cohere-transcribe-2-nano',
  displayName: 'Cohere Transcribe 2 Nano',
  architecture: SpeechModelArchitecture.cohereTranscribe,
  encoderFile: 'cohere-encoder.int8.onnx',
  encoderSha256:
      '7625f9d004119645e2060e4838ac89eeece62b7908d69b210a4d33af56723104',
  decoderFile: 'cohere-decoder.int8.onnx',
  decoderSha256:
      '2cf352c3c11f894d5bee528a5adbaa66751dd541655996085e3fb0d7a52ed706',
  tokensFile: 'tokens.txt',
  tokensSha256:
      '21ab6cd6f8e45f78021764f2e904e66434ff3a82508463a7f0a218eada320899',
);

const senseVoiceSmallModel = SpeechModelDefinition(
  id: 'sense-voice-small',
  displayName: 'SenseVoice Small (EN/ZH/JA)',
  architecture: SpeechModelArchitecture.senseVoice,
  modelFile: 'model.int8.onnx',
  modelSha256:
      'c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51',
  tokensFile: 'tokens.txt',
  tokensSha256:
      'f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc',
);

const gemma4E4bAudioModel = SpeechModelDefinition(
  id: 'gemma-4-e4b-audio',
  displayName: 'Gemma 4 E4B Audio (1-step EN)',
  architecture: SpeechModelArchitecture.gemmaAudio,
  modelFile: 'gemma-4-E4B-it.litertlm',
  modelSha256:
      '0b2a8980ce155fd97673d8e820b4d29d9c7d99b8fa6806f425d969b145bd52e0',
  tokensFile: '',
  tokensSha256: '',
);

const availableSpeechModels = <SpeechModelDefinition>[
  cohereTranscribe2NanoModel,
  gemma4E4bAudioModel,
  senseVoiceSmallModel,
  parakeet06bModel,
  parakeet110mModel,
  tinyWhisperModel,
];

const defaultSpeechModelId = 'cohere-transcribe-2-nano';

const configuredSpeechModelId = String.fromEnvironment(
  'WORKBENCH_STT_MODEL',
  defaultValue: defaultSpeechModelId,
);

SpeechModelDefinition configuredSpeechModel() {
  final model = speechModelForId(configuredSpeechModelId);
  if (model != null) {
    return model;
  }
  throw UnsupportedError(
    'Unsupported WORKBENCH_STT_MODEL "$configuredSpeechModelId".',
  );
}

SpeechModelDefinition defaultSpeechModel({Abi? abi}) {
  final configured = configuredSpeechModel();
  return configured.supportsAbi(abi ?? Abi.current())
      ? configured
      : parakeet06bModel;
}

SpeechModelDefinition? speechModelForId(String? id) {
  return switch (id?.trim().toLowerCase()) {
    'tiny-whisper' || 'tiny' || 'whisper' => tinyWhisperModel,
    'parakeet-110m' || 'parakeet110m' || '110m' => parakeet110mModel,
    'parakeet-0.6b' || 'parakeet-06b' || '0.6b' => parakeet06bModel,
    'cohere-transcribe-2-nano' => cohereTranscribe2NanoModel,
    'sense-voice-small' ||
    'sensevoice-small' ||
    'sensevoice' => senseVoiceSmallModel,
    'gemma-4-e4b-audio' ||
    'gemma-audio' ||
    'gemma4-audio' => gemma4E4bAudioModel,
    _ => null,
  };
}

final class TranscriptionModelPaths {
  const TranscriptionModelPaths({
    required this.definition,
    required this.tokens,
    this.model,
    this.encoder,
    this.decoder,
    this.joiner,
  });

  final SpeechModelDefinition definition;
  final String tokens;
  final String? model;
  final String? encoder;
  final String? decoder;
  final String? joiner;

  Map<String, Object> toMessage() => <String, Object>{
    'id': definition.id,
    'displayName': definition.displayName,
    'architecture': definition.architecture.name,
    'tokens': tokens,
    'model': model ?? '',
    'encoder': encoder ?? '',
    'decoder': decoder ?? '',
    'joiner': joiner ?? '',
  };
}
