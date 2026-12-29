// Read-only Dart adaptation of G2OtaWire.parse and imageCrc from the
// Even Devices SDK. See third_party/even_devices/NOTICE and LICENSE.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'package:even_g2_r1_poc/src/protocol/g2_firmware.dart';

const _maximumBytes = 64 * 1024 * 1024;

final _crcTable = Uint32List.fromList(
  List.generate(256, (index) {
    var current = index << 24;
    for (var bit = 0; bit < 8; bit++) {
      final feedback = current & 0x80000000 == 0 ? 0 : 0x1edc6f41;
      current = ((current << 1) ^ feedback) & 0xffffffff;
    }
    return current;
  }),
);

/// EVENOTA uses unreflected Castagnoli CRC with initial and final XOR zero.
int _crc(Uint8List body) {
  var value = 0;
  for (final byte in body) {
    value = ((value << 8) & 0xffffffff) ^ _crcTable[(value >> 24) ^ byte];
  }
  return value;
}

({G2FirmwareVersion version, int components}) inspectFirmware(Uint8List bytes) {
  void require(bool valid, String message) {
    if (!valid) throw FormatException(message);
  }

  final data = ByteData.sublistView(bytes);
  int word(int offset) => data.getUint32(offset, Endian.little);
  bool marker(int offset, String tag) =>
      latin1.decoder.convert(bytes, offset, offset + tag.length) == tag;
  require(
    bytes.length >= 80 &&
        bytes.length <= _maximumBytes &&
        marker(0, 'EVENOTA\x00'),
    'Expected a complete EVENOTA file up to 64 MiB.',
  );
  final count = word(8);
  require(
    count > 0 && count <= (bytes.length - 80) ~/ 144,
    'Invalid component count.',
  );
  final footer = 64 + 16 * count;
  require(marker(footer, 'evenota\x00'), 'Invalid component table.');
  final tag = latin1.decoder
      .convert(bytes, 48, 64)
      .replaceFirst(RegExp(r'\x00+$'), '');
  final version = tag.startsWith('s200_')
      ? G2FirmwareVersion.parse(tag.substring(5))
      : null;
  if (version == null) {
    throw const FormatException('Expected G2 s200 firmware.');
  }
  var cursor = footer + 16;
  for (var index = 0; index < count; index++) {
    final entry = 64 + index * 16;
    final size = word(entry + 8);
    final checksum = word(entry + 12);
    require(
      word(entry + 4) == cursor && size >= 128 && size <= bytes.length - cursor,
      'Invalid component range.',
    );
    require(
      marker(cursor + 20, 'EVEN') &&
          word(cursor + 8) == size - 128 &&
          word(cursor + 12) == checksum,
      'Invalid component header.',
    );
    final payload = Uint8List.sublistView(bytes, cursor + 128, cursor + size);
    require(_crc(payload) == checksum, 'Component checksum mismatch.');
    cursor += size;
  }
  require(cursor == bytes.length, 'Unexpected trailing data.');
  return (version: version, components: count);
}

Future<void> main(List<String> args) async {
  if (args.length != 1 && args.length != 3) {
    stderr.writeln(
      'Usage: dart run tool/check_g2_firmware.dart <package> [<left-version> <right-version>]',
    );
    exitCode = 64;
    return;
  }
  try {
    final versions = args.skip(1).map(G2FirmwareVersion.parse).toList();
    if (versions.contains(null)) {
      throw const FormatException('Invalid lens version.');
    }
    final file = File(args.first);
    if (await file.length() > _maximumBytes) {
      throw const FormatException('Package exceeds 64 MiB.');
    }
    final contents = BytesBuilder(copy: false);
    await for (final part in file.openRead(0, _maximumBytes + 1)) {
      contents.add(part);
    }
    final bytes = contents.takeBytes();
    final image = inspectFirmware(bytes);
    stdout.writeln(
      'G2 s200 ${image.version.label} • ${image.components} components',
    );
    stdout.writeln('SHA-256 ${sha256.convert(bytes)}');
    for (final (index, current) in versions.indexed) {
      final comparison = image.version.compareTo(current!);
      final state = comparison > 0
          ? 'newer than'
          : comparison < 0
          ? 'older than'
          : 'the same as';
      stdout.writeln(
        'Package is $state the ${index == 0 ? "left" : "right"} lens.',
      );
    }
    stdout.writeln(
      'Structure and checksums passed. Publisher and installation compatibility remain unverified.',
    );
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    exitCode = 65;
  } on FileSystemException {
    stderr.writeln('Could not read the package.');
    exitCode = 66;
  }
}
