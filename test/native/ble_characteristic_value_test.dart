import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ble_shield/src/native/native.dart';

import 'ble_shield_native_test_mock.dart';

class _MockPlatform extends BleShieldNativePlatformMock {}

void main() {
  const deviceId = 'AA:BB:CC:DD:EE:FF';
  const charId = '0000fff1-0000-1000-8000-00805f9b34fb';

  test('onValueChange receives a BleCharacteristicValue with all fields',
      () async {
    final platform = _MockPlatform();
    final received = <BleCharacteristicValue>[];
    platform.onValueChange = received.add;
    platform.updateCharacteristicValue(
        deviceId, charId, Uint8List.fromList([1, 2, 3]), 1234567890);
    final update = received.single;
    expect(update.deviceId, deviceId.toLowerCase());
    expect(update.characteristicId, charId);
    expect(update.value, [1, 2, 3]);
    expect(update.timestamp, 1234567890);
  });

  test('a stored characteristic stream delivers after every listener cancelled',
      () async {
    final platform = _MockPlatform();
    final stream = platform.characteristicValueStream(deviceId, charId);
    final first = stream.listen((_) {});
    await first.cancel();
    final got = <List<int>>[];
    var done = false;
    stream.listen(got.add, onDone: () => done = true);
    platform.updateCharacteristicValue(
        deviceId, charId, Uint8List.fromList([7]), null);
    await Future<void>.delayed(Duration.zero);
    expect(got, [
      [7]
    ]);
    expect(done, isFalse);
  });

  test('onValueChange carries a null timestamp when the platform reports none',
      () async {
    final platform = _MockPlatform();
    final received = <BleCharacteristicValue>[];
    platform.onValueChange = received.add;
    platform.updateCharacteristicValue(
        deviceId, charId, Uint8List.fromList([1]), null);
    expect(received.single.timestamp, isNull);
  });
}
