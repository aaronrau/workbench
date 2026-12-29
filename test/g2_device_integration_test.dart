import 'dart:convert';
import 'dart:typed_data';

import 'package:even_g2_r1_poc/src/ble/ble_models.dart';
import 'package:even_g2_r1_poc/src/ble/g2_audio_stream.dart';
import 'package:even_g2_r1_poc/src/ble/g2_discovery.dart';
import 'package:even_g2_r1_poc/src/protocol/g2_firmware.dart';
import 'package:even_g2_r1_poc/src/protocol/g2_protocol.dart';
import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';
import 'package:flutter_test/flutter_test.dart';

import '../tool/check_g2_firmware.dart' as inspector;

const firstPair = 'TESTONLY000001';
const otherPair = 'TESTONLY000002';

DiscoveredDevice lens(String id, String side, [String? serial]) =>
    DiscoveredDevice(
      id: id,
      name: side.isEmpty ? '' : 'Even G2_TEST_${side}_TEST',
      serviceData: const {},
      manufacturerData: Uint8List.fromList([
        if (serial != null) ...[0x45, 0x52, ...ascii.encode(serial)],
      ]),
      rssi: -10,
      serviceUuids: const [],
    );

G2ReceivedMessage reply(
  String left,
  String right, {
  bool valid = true,
  int selector = 1,
  bool truncated = false,
}) {
  final inner = ProtoWriter()
    ..writeInt32(1, selector)
    ..writeString(5, left)
    ..writeString(6, right);
  final outer = ProtoWriter()
    ..writeInt32(1, 2)
    ..writeInt32(2, 190)
    ..writeMessage(4, inner.takeBytes());
  return G2ReceivedMessage(
    serviceId: G2Ids.serviceG2Settings,
    payload: Uint8List.fromList([...outer.takeBytes(), if (truncated) 0x80]),
    crcValid: valid,
  );
}

Uint8List testImage() {
  final bytes = Uint8List(233);
  final words = ByteData.sublistView(bytes);
  void text(int start, String text) => bytes.setAll(start, ascii.encode(text));
  void word(int offset, int value) =>
      words.setUint32(offset, value, Endian.little);
  text(0, 'EVENOTA');
  word(8, 1);
  text(48, 's200_2.6.0.1');
  word(68, 96);
  word(72, 137);
  word(76, 0xc052a8c8);
  text(80, 'evenota');
  word(104, 9);
  word(108, 0xc052a8c8);
  text(116, 'EVEN');
  text(224, '123456789');
  return bytes;
}

void main() {
  test('split responses upgrade each address once and preserve the serial', () {
    final scan = G2Discovery()
      ..observe(lens('left', 'L'))
      ..observe(lens('right', 'R', firstPair));
    expect(scan.candidates(null).any((pair) => pair.isComplete), isFalse);
    scan
      ..observe(lens('left', '', firstPair))
      ..observe(lens('left', 'L'));
    final pair = scan.candidates(null).single;
    expect(pair.serialNumber, firstPair);
    expect(pair.isComplete, isTrue);
    expect(pair.bondedSnapshot, isNotNull);
    scan.clear();
    expect(scan.candidates(null), isEmpty);
  });

  test(
    'one endpoint cannot own both sides and ambiguous groups are ignored',
    () {
      final scan = G2Discovery()
        ..observe(lens('device', 'L', firstPair))
        ..observe(lens('device', 'R', firstPair));
      expect(scan.candidates(null).single.isComplete, isFalse);
      scan
        ..observe(lens('second', 'L', firstPair))
        ..observe(lens('third', 'L', firstPair));
      expect(scan.candidates(null), isEmpty);
    },
  );

  test('prefer last known pair among complete groups', () {
    final scan = G2Discovery();
    for (final sn in [firstPair, otherPair]) {
      for (final side in ['L', 'R']) {
        scan.observe(lens('$sn-$side', side, sn));
      }
    }
    expect(scan.candidates(otherPair).first.serialNumber, otherPair);
  });

  test(
    'empty scan recovers both saved bonds and refuses conflicting evidence',
    () async {
      final scan = G2Discovery()
        ..observe(lens('left', 'L', firstPair))
        ..observe(lens('right', 'R', firstPair));
      final saved = scan.candidates(null).single.bondedSnapshot;
      scan.clear();
      Future<G2PairCandidate?> recover({
        String? missing,
        String remembered = firstPair,
      }) => scan.recoverBondedPair(
        saved: saved,
        remembered: remembered,
        bonded: (id) async => id != missing,
      );
      expect((await recover())?.fromBondCache, isTrue);
      expect(await recover(missing: 'right'), isNull);
      expect(await recover(remembered: otherPair), isNull);
      scan.observe(lens('left', 'L', otherPair));
      expect(await recover(), isNull);
      scan
        ..clear()
        ..observe(lens('new', 'R', firstPair));
      expect(await recover(), isNull);
    },
  );

  test('SDK packet layouts retain full frames and exclude metadata', () {
    final stream = G2AudioStream();
    final time = DateTime.utc(2026);
    for (final size in [40, 200, 240, 480, 204, 205]) {
      final data = Uint8List(size)..first = 0xf1;
      final result = stream.accept(data, 'R', time)!;
      expect(result.first, 0xf1);
      expect(result.length, size == 204 || size == 205 ? 200 : size);
    }
    for (final size in [0, 1, 39, 41, 199, 201, 202, 481, 520]) {
      expect(stream.accept(Uint8List(size), 'R', time), isNull);
    }
  });

  test(
    'duplicate sequence suppressed, silence retained and other lens takes over',
    () {
      final stream = G2AudioStream();
      final time = DateTime.utc(2026);
      final silent = Uint8List(202)..first = 0xf1;
      expect(stream.accept(silent, 'L', time)?.length, 200);
      expect(stream.accept(silent, 'L', time), isNull);
      silent[1]++;
      expect(stream.accept(silent, 'L', time), isNotNull);
      expect(stream.accept(silent, 'R', time), isNull);
      expect(
        stream.accept(silent, 'R', time.add(const Duration(seconds: 2))),
        isNotNull,
      );
      stream.reset();
      expect(stream.accept(silent, 'L', time), isNotNull);
    },
  );

  test(
    'firmware requires a complete correlated status and two valid versions',
    () {
      final valid = reply('V2.5', '2.5.0.0');
      expect(decodeG2Firmware(valid, 190)?.sameVersion, isTrue);
      expect(decodeG2Firmware(reply('2.5', '2.6'), 190)?.sameVersion, isFalse);
      expect(decodeG2Firmware(valid, 191), isNull);
      expect(decodeG2Firmware(valid, null), isNull);
      for (final invalid in [
        reply('2.5', ''),
        reply('2.5', '0.0'),
        reply('2.5', '2.5', valid: false),
        reply('2.5', '2.5', selector: 2),
        reply('2.5', '2.5', truncated: true),
      ]) {
        expect(decodeG2Firmware(invalid, 190), isNull);
      }
      expect(
        G2FirmwareVersion.parse(
          '2.10',
        )!.compareTo(G2FirmwareVersion.parse('2.9')!),
        greaterThan(0),
      );
    },
  );

  test(
    'offline package check verifies table, model, bounds and component CRC',
    () {
      final image = inspector.inspectFirmware(testImage());
      expect(image.version.label, '2.6.0.1');
      expect(image.components, 1);
      for (final offset in [0, 8, 48, 68, 72, 76, 80, 104, 108, 116, 232]) {
        final corrupt = testImage();
        corrupt[offset] ^= 1;
        expect(() => inspector.inspectFirmware(corrupt), throwsFormatException);
      }
      for (final size in [0, 79, 80, 95, 96, 224, 232]) {
        expect(
          () => inspector.inspectFirmware(
            Uint8List.sublistView(testImage(), 0, size),
          ),
          throwsFormatException,
        );
      }
      expect(
        () =>
            inspector.inspectFirmware(Uint8List.fromList([...testImage(), 0])),
        throwsFormatException,
      );
    },
  );
}
