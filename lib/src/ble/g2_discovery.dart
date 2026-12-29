// Scan response handling adapted from BleScanPipeline.kt for Work Bench's
// device model. See third_party/even_devices for source and license details.
import 'dart:typed_data';

import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';

import 'ble_models.dart';

/// Keep one observation per physical endpoint for the duration of a scan.
/// A scan response can supply a serial after a name-only advertisement.
/// Rebuild groups from the latest evidence so an upgraded address cannot
/// remain in a second, name-only pair.
final class G2Discovery {
  final _devices = <String, DiscoveredDevice>{};

  void clear() => _devices.clear();

  bool observe(DiscoveredDevice device) {
    final old = _devices[device.id];
    if (old != null && device.name.isEmpty) {
      device = DiscoveredDevice(
        id: device.id,
        name: old.name,
        serviceData: device.serviceData,
        manufacturerData: device.manufacturerData,
        rssi: device.rssi,
        serviceUuids: device.serviceUuids,
      );
    }
    if (G2PairCandidate.fromDevice(device) == null) return false;
    if (old != null) {
      final known = extractG2Serial(old.manufacturerData);
      final incoming = extractG2Serial(device.manufacturerData);
      if (known != null &&
          (incoming == null ||
              incoming == known &&
                  device.manufacturerData.length <
                      old.manufacturerData.length)) {
        return true;
      }
    }
    _devices[device.id] = device;
    return true;
  }

  List<G2PairCandidate> candidates(String? remembered) {
    final groups = <String, G2PairCandidate>{};
    final ambiguous = <String>{};
    for (final device in _devices.values) {
      final pair = G2PairCandidate.fromDevice(device)!;
      final key = extractG2Serial(device.manufacturerData) == null
          ? 'name:${pair.key}'
          : 'serial:${pair.key}';
      final old = groups[key];
      if (old != null &&
          (old.left != null && pair.left != null ||
              old.right != null && pair.right != null)) {
        ambiguous.add(key);
      }
      groups[key] = old?.merge(device) ?? pair;
    }
    final pairs = [
      for (final entry in groups.entries)
        if (!ambiguous.contains(entry.key)) entry.value,
    ];
    pairs.sort((a, b) {
      if (a.isComplete != b.isComplete) return a.isComplete ? -1 : 1;
      if ((a.serialNumber == remembered) != (b.serialNumber == remembered)) {
        return a.serialNumber == remembered ? -1 : 1;
      }
      return a.serialNumber.compareTo(b.serialNumber);
    });
    return pairs;
  }

  /// Android can keep both GATT devices connected after advertisements stop.
  /// Reuse only the last complete, serial-identified pair. Never assemble a
  /// pair from one fresh device and an unrelated saved endpoint.
  Future<G2PairCandidate?> recoverBondedPair({
    required List<String>? saved,
    required String? remembered,
    required Future<bool> Function(String address) bonded,
  }) async {
    if (saved == null ||
        saved.length != 5 ||
        saved.first != remembered ||
        saved.first.length != 14 ||
        saved[1] == saved[2]) {
      return null;
    }
    final serial = saved.first;
    for (final device in _devices.values) {
      final sn = extractG2Serial(device.manufacturerData);
      final side = g2SideFromName(device.name);
      final expected = side == G2Side.left ? saved[1] : saved[2];
      if (device.id == saved[1] || device.id == saved[2]) {
        if (device.id != expected || sn != null && sn != serial) return null;
      } else if (sn == serial) {
        return null;
      }
    }
    if (!await bonded(saved[1]) || !await bonded(saved[2])) return null;
    DiscoveredDevice endpoint(String address) => DiscoveredDevice(
      id: address,
      name: '',
      serviceData: const {},
      manufacturerData: Uint8List(0),
      rssi: 0,
      serviceUuids: const [],
    );
    return G2PairCandidate(
      key: serial,
      fromBondCache: true,
      serialNumber: serial,
      left: endpoint(saved[1]),
      right: endpoint(saved[2]),
      leftMac: saved[3].isEmpty ? null : saved[3],
      rightMac: saved[4].isEmpty ? null : saved[4],
    );
  }
}

extension RememberedPair on G2PairCandidate {
  List<String>? get bondedSnapshot {
    if (!isComplete ||
        serialNumber.length != 14 ||
        extractG2Serial(left!.manufacturerData) != serialNumber ||
        extractG2Serial(right!.manufacturerData) != serialNumber) {
      return null;
    }
    return [serialNumber, left!.id, right!.id, leftMac ?? '', rightMac ?? ''];
  }
}
