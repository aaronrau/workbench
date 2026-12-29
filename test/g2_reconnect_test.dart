import 'dart:typed_data';

import 'package:even_g2_r1_poc/src/ble/ble_models.dart';
import 'package:even_g2_r1_poc/src/ble/g2_connection.dart';
import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('radio off pauses retries and manual disconnect cancels them', (
    tester,
  ) async {
    final ble = _UnavailableLenses();
    final connection = G2Connection(
      ble: ble,
      log: (_, _, {bool isError = false}) {},
      onChanged: () {},
      onAudioChanged: () {},
      onLc3Audio: (_) {},
      onUnexpectedDisconnect: (_) {},
    );
    DiscoveredDevice lens(String side) => DiscoveredDevice(
      id: side,
      name: 'Test lens',
      serviceData: const {},
      manufacturerData: Uint8List(0),
      rssi: -50,
      serviceUuids: const [],
    );
    final pair = G2PairCandidate(
      key: 'test',
      serialNumber: '<g2-serial>',
      left: lens('left'),
      right: lens('right'),
    );
    await expectLater(connection.connect(pair), throwsStateError);
    expect(ble.attempts, 1);
    connection.handleAdapterStatus(BleStatus.poweredOff);
    await tester.pump(const Duration(seconds: 10));
    expect(ble.attempts, 1);
    connection.handleAdapterStatus(BleStatus.ready);
    connection.handleAdapterStatus(BleStatus.ready);
    await tester.pump(const Duration(seconds: 3));
    expect(ble.attempts, 2);
    connection.handleAdapterStatus(BleStatus.poweredOff);
    await connection.disconnect();
    connection.handleAdapterStatus(BleStatus.ready);
    await tester.pump(const Duration(seconds: 6));
    expect(ble.attempts, 2);
    await tester.runAsync(connection.dispose);
  });
}

class _UnavailableLenses extends Fake implements FlutterReactiveBle {
  int attempts = 0;

  @override
  Stream<ConnectionStateUpdate> connectToDevice({
    required String id,
    Map<Uuid, List<Uuid>>? servicesWithCharacteristicsToDiscover,
    Duration? connectionTimeout,
  }) {
    attempts++;
    throw StateError('Synthetic link failure');
  }
}
