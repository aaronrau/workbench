// GATT packet shapes adapted from Even Devices SDK G2EvenHubCoordinator.kt.
// Work Bench keeps compressed audio durable before decoding. See
// third_party/even_devices/NOTICE and LICENSE.
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;

/// Nominate one microphone feed so simultaneous temple notifications don't
/// double the recording speed. Allow the other live feed to take over if the
/// selected feed stops. Never use payload equality as a clock for silence.
final class G2AudioStream {
  String? _source;
  int? _sequence;
  Uint8List? _previous;
  DateTime? _received;

  void reset() {
    _source = null;
    _sequence = null;
    _previous = null;
    _received = null;
  }

  Uint8List? accept(Uint8List bytes, String source, DateTime now) {
    final length = bytes.length;
    int? sequence;
    final Uint8List frames;
    if (length == 204 || length == 205) {
      // Five frames, then energy/direction metadata and an optional index.
      frames = Uint8List.sublistView(bytes, 0, 200);
    } else if ((length == 202 || length == 206 || length == 207) &&
        bytes.first == 0xf1) {
      sequence = bytes[1];
      frames = Uint8List.sublistView(bytes, 2, 202);
    } else if (length >= 40 && length <= 480 && length % 40 == 0) {
      frames = bytes;
    } else {
      return null;
    }
    final recent =
        _received != null &&
        now.difference(_received!) < const Duration(seconds: 1);
    if (recent &&
        (source != _source ||
            (sequence != null &&
                sequence == _sequence &&
                listEquals(frames, _previous)))) {
      return null;
    }
    _source = source;
    _sequence = sequence;
    _previous = sequence == null ? null : frames;
    _received = now;
    return frames;
  }
}
