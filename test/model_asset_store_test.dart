import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:even_g2_r1_poc/src/audio/model_asset_store.dart';
import 'package:even_g2_r1_poc/src/audio/speech_model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;
  late Directory inbox;
  late ModelAssetStore store;
  final model = SpeechModelDefinition(
    id: 'test-nano',
    displayName: 'Test Nano',
    architecture: SpeechModelArchitecture.cohereTranscribe,
    tokensFile: 'tokens.txt',
    tokensSha256: sha256.convert(utf8.encode('test tokens')).toString(),
    encoderFile: 'encoder.onnx',
    encoderSha256: sha256.convert(utf8.encode('test encoder')).toString(),
    decoderFile: 'decoder.onnx',
    decoderSha256: sha256.convert(utf8.encode('test decoder')).toString(),
  );

  Future<TranscriptionModelPaths> prepare() =>
      store.prepareTranscriptionModel(definition: model, onStatus: (_) {});

  setUp(() async {
    root = await Directory.systemTemp.createTemp('model-test-');
    final external = Directory('${root.path}/external');
    inbox = await Directory(
      '${external.path}/model-import/${model.id}',
    ).create(recursive: true);
    store = ModelAssetStore(
      supportDirectory: () async => Directory('${root.path}/private'),
      modelInbox: () async => external,
    );
    await File('${inbox.path}/tokens.txt').writeAsString('test tokens');
    await File('${inbox.path}/encoder.onnx').writeAsString('test encoder');
    await File('${inbox.path}/decoder.onnx').writeAsString('test decoder');
  });

  tearDown(() => root.delete(recursive: true));

  test('startup finds Nano in the inbox and during a resumed import', () async {
    const nano = cohereTranscribe2NanoModel;
    final source = await Directory('${inbox.parent.path}/${nano.id}').create();
    final private = await Directory(
      '${root.path}/private/workbench/models/${nano.id}',
    ).create(recursive: true);
    final files = [nano.tokensFile, nano.encoderFile!, nano.decoderFile!];
    for (final name in files) {
      await File('${source.path}/$name').create();
    }
    expect(await store.startupModel(nano), same(nano));
    for (final name in files) {
      await File('${source.path}/$name').rename('${private.path}/$name');
      expect(await store.startupModel(nano), same(nano));
    }
    expect(await store.startupModel(tinyWhisperModel), same(tinyWhisperModel));
  });

  test('an upgrade without Nano keeps a complete local model usable', () async {
    const nano = cohereTranscribe2NanoModel;
    expect(await store.startupModel(nano), same(tinyWhisperModel));
    for (final fallback in [parakeet110mModel, parakeet06bModel]) {
      final dir = await Directory(
        '${root.path}/private/workbench/models/${fallback.id}',
      ).create(recursive: true);
      for (final name in [
        fallback.tokensFile,
        ?fallback.modelFile,
        ?fallback.encoderFile,
        ?fallback.decoderFile,
        ?fallback.joinerFile,
      ]) {
        await File('${dir.path}/$name').create();
      }
      expect(await store.startupModel(nano), same(fallback));
    }
    final pending = await Directory('${inbox.parent.path}/${nano.id}').create();
    await File('${pending.path}/${nano.tokensFile}').create();
    await File('${pending.path}/${nano.encoderFile}.part').create();
    expect(await store.startupModel(nano), same(parakeet06bModel));
  });

  test(
    'imports verified graphs once and sends only private paths to the worker',
    () async {
      final paths = await prepare();
      expect(paths.toMessage()['architecture'], 'cohereTranscribe');
      for (final path in [paths.tokens, paths.encoder!, paths.decoder!]) {
        expect(path, startsWith('${root.path}/private/'));
        expect(await File(path).exists(), isTrue);
      }
      expect(await inbox.list().isEmpty, isTrue);
      await inbox.delete();
      expect((await prepare()).toMessage(), paths.toMessage());
    },
  );

  test('rejects a corrupt graph before publishing and can retry', () async {
    final source = File('${inbox.path}/encoder.onnx');
    await source.writeAsString('wrong');
    await expectLater(prepare(), throwsStateError);
    final path =
        '${root.path}/private/workbench/models/${model.id}/encoder.onnx';
    for (final suffix in ['', '.part', '.verified']) {
      expect(await File('$path$suffix').exists(), isFalse);
    }
    await source.writeAsString('test encoder');
    expect((await prepare()).encoder, path);
  });

  test('ignores an incomplete transfer', () async {
    await File(
      '${inbox.path}/decoder.onnx',
    ).rename('${inbox.path}/decoder.onnx.part');
    await expectLater(prepare(), throwsStateError);
  });

  test('imports verified SenseVoice files from the release inbox', () async {
    final svModel = SpeechModelDefinition(
      id: 'test-sensevoice',
      displayName: 'Test SenseVoice',
      architecture: SpeechModelArchitecture.senseVoice,
      modelFile: 'model.int8.onnx',
      modelSha256: sha256.convert(utf8.encode('sv model')).toString(),
      tokensFile: 'tokens.txt',
      tokensSha256: sha256.convert(utf8.encode('sv tokens')).toString(),
    );
    final svInbox = await Directory(
      '${inbox.parent.path}/${svModel.id}',
    ).create(recursive: true);
    await File('${svInbox.path}/model.int8.onnx').writeAsString('sv model');
    await File('${svInbox.path}/tokens.txt').writeAsString('sv tokens');

    final paths = await store.prepareTranscriptionModel(
      definition: svModel,
      onStatus: (_) {},
    );
    expect(paths.toMessage()['architecture'], 'senseVoice');
    expect(paths.model, startsWith('${root.path}/private/'));
    expect(await File(paths.model!).exists(), isTrue);
    expect(await File(paths.tokens).exists(), isTrue);
    expect(await svInbox.list().isEmpty, isTrue);
  });
}
