// Adapted from Even Devices SDK G2OtaVersionWire.kt, with independent Dart
// parsing and status reporting. See third_party/even_devices/NOTICE and LICENSE.
import 'dart:convert';
import 'dart:typed_data';

/// Firmware compares dotted numbers with optional V and implicit trailing
/// zeroes. All-zero versions are placeholders, never evidence of a match.
final class G2FirmwareVersion implements Comparable<G2FirmwareVersion> {
  G2FirmwareVersion._(this.label, this._parts);
  final String label;
  final List<int> _parts;

  static G2FirmwareVersion? parse(String value) {
    if (value.length > 11 || !RegExp(r'^[vV]?\d+(?:\.\d+)*$').hasMatch(value)) {
      return null;
    }
    final label = value.replaceFirst(RegExp('^[vV]'), '');
    final parts = label.split('.').map(int.parse).toList();
    while (parts.isNotEmpty && parts.last == 0) {
      parts.removeLast();
    }
    return parts.isEmpty ? null : G2FirmwareVersion._(label, parts);
  }

  static G2FirmwareVersion? fromField(Object? field) {
    if (field is! Uint8List ||
        field.isEmpty ||
        field.length > 11 ||
        field.any((byte) => byte > 127)) {
      return null;
    }
    return parse(ascii.decode(field));
  }

  @override
  int compareTo(G2FirmwareVersion other) {
    for (var i = 0; i < _parts.length && i < other._parts.length; i++) {
      final result = _parts[i].compareTo(other._parts[i]);
      if (result != 0) return result;
    }
    return _parts.length.compareTo(other._parts.length);
  }
}

final class G2Firmware {
  const G2Firmware(this.left, this.right);
  final G2FirmwareVersion left;
  final G2FirmwareVersion right;
  bool get sameVersion => left.compareTo(right) == 0;
  String get summary => sameVersion
      ? 'G2 firmware ${left.label} on both lenses'
      : 'G2 firmware differs • Left ${left.label} • Right ${right.label}';
}
