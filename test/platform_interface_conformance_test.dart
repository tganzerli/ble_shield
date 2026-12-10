// Contract 3.4 (and 3.6): everything an out-of-package platform needs comes from
// package:ble_shield/platform_interface.dart. This file imports no test
// support and nothing from testing.dart, so a member the implementation
// needs but the library does not export fails to compile here.
import 'package:ble_shield/ble_shield.dart';
import 'package:ble_shield/platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

/// Every abstract member, written against the public library only.
class _MinimalPlatform extends BleShieldPlatform {
  final List<String> calls = [];

  @override
  String? get platformName => 'linux';

  // 3.6: optional, with a default; overridden here to prove it is public.
  @override
  bool get supportsEnableBluetooth => true;

  @override
  Future<AvailabilityState> getBluetoothAvailabilityState() async =>
      AvailabilityState.poweredOn;
  @override
  Future<bool> enableBluetooth() async => true;
  @override
  Future<bool> disableBluetooth() async => false;
  @override
  Future<void> startScan(
      {ScanFilter? scanFilter, PlatformConfig? platformConfig}) async {
    calls.add('startScan');
  }

  @override
  Future<void> stopScan() async => calls.add('stopScan');
  @override
  Future<bool> isScanning() async => false;
  @override
  Future<void> connect(String deviceId,
          {Duration? connectionTimeout,
          bool autoConnect = false,
          ConnectionPlatformConfig? platformConfig}) async =>
      throw BleShieldNativeException(
          code: BleShieldNativeErrorCode.connectionFailed, message: 'no link');
  @override
  Future<void> disconnect(String deviceId) async {}
  @override
  Future<List<BleService>> discoverServices(
          String deviceId, bool withDescriptors,
          {DiscoverServicesPlatformConfig? platformConfig}) async =>
      [];
  @override
  Future<void> setNotifiable(String deviceId, String service,
      String characteristic, BleInputProperty bleInputProperty) async {}
  @override
  Future<Uint8List> readValue(
          String deviceId, String service, String characteristic,
          {Duration? timeout}) async =>
      Uint8List(0);
  @override
  Future<Uint8List> readDescriptorValue(String deviceId, String service,
          String characteristic, String descriptor,
          {Duration? timeout}) async =>
      Uint8List(0);
  @override
  Future<void> writeValue(
      String deviceId,
      String service,
      String characteristic,
      Uint8List value,
      BleOutputProperty bleOutputProperty) async {}
  @override
  Future<void> writeDescriptorValue(String deviceId, String service,
      String characteristic, String descriptor, Uint8List value) async {}
  @override
  Future<int> requestMtu(String deviceId, int expectedMtu) async => 23;
  @override
  Future<int> readRssi(String deviceId) async => -60;
  @override
  Future<void> requestConnectionPriority(
      String deviceId, BleConnectionPriority priority) async {}
  @override
  Future<bool> isPaired(String deviceId) async => false;
  @override
  Future<bool> pair(String deviceId) async => false;
  @override
  Future<void> unpair(String deviceId) async {}
  @override
  Future<BleConnectionState> getConnectionState(String deviceId) async =>
      BleConnectionState.disconnected;
  @override
  Future<List<BleDevice>> getSystemDevices(List<String>? withServices) async =>
      [];
}

void main() {
  test(
      'a platform written against platform_interface.dart alone plugs in: '
      'calls, events and the error platform name', () async {
    final platform = _MinimalPlatform();
    registerBleShieldPlatform(platform);
    final shield = BleShield(targetPlatform: TargetPlatform.linux);
    final lists = <List<ScanResult>>[];
    shield.scanResults.listen(lists.add);

    await shield.startScan();
    platform.updateScanResult(
        BleDevice(deviceId: 'AA:00:00:00:00:01', name: 'dev', rssi: -60));
    for (var i = 0; i < 5; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    await shield.stopScan();

    expect(platform.calls, containsAllInOrder(['startScan', 'stopScan']));
    expect(lists.last.single.remoteId, 'aa:00:00:00:00:01');
    await expectLater(
        shield.device('aa:00:00:00:00:01').connect(),
        throwsA(
            isA<ShieldError>().having((e) => e.platform, 'platform', 'linux')));
  });

  // 3.15: the instance-id surface is public and optional.
  test('an instance-aware platform builds from the public library', () async {
    final platform = _InstancePlatform();
    const ref = BleAttributeRef(
      service: 'a4d00001-0000-4000-8000-00000000a400',
      serviceInstanceId: 1,
      characteristic: 'a4d00002-0000-4000-8000-00000000a400',
      characteristicInstanceId: 2,
    );
    expect(platform.supportsAttributeInstanceIds, isTrue);
    expect(await platform.readValueOf('AA:00:00:00:00:01', ref), [1, 2]);

    final values = <BleCharacteristicValue>[];
    final sub = platform.characteristicValues.listen(values.add);
    platform.updateAttributeValue(BleCharacteristicValue(
      deviceId: 'AA:00:00:00:00:01',
      characteristicId: ref.characteristic,
      value: Uint8List(0),
      serviceId: ref.service,
      serviceInstanceId: 1,
      characteristicInstanceId: 2,
    ));
    await Future<void>.delayed(Duration.zero);
    expect(values.single.characteristicInstanceId, 2);
    expect(values.single.deviceId, 'aa:00:00:00:00:01');
    await sub.cancel();

    final service = BleService(ref.service, const [], instanceId: 1);
    expect(service.instanceId, 1);
    expect(BleDescriptor('2901', instanceId: 0).instanceId, 0);
  });
}

class _InstancePlatform extends _MinimalPlatform {
  @override
  bool get supportsAttributeInstanceIds => true;

  @override
  Future<Uint8List> readValueOf(String deviceId, BleAttributeRef ref,
          {Duration? timeout}) async =>
      Uint8List.fromList(
          [ref.serviceInstanceId!, ref.characteristicInstanceId!]);
}
