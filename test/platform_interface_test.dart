// Contract 3.4: behaviour of a platform registered through
// package:ble_shield/platform_interface.dart. That the library alone is
// enough to write one is proven by platform_interface_conformance_test.dart.
import 'package:ble_shield/ble_shield.dart';
import 'package:ble_shield/platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_platform.dart';
import 'support/helpers.dart';

const a = 'aa:00:00:00:00:01';

/// Stands in for an out-of-package implementation (e.g. BlueZ).
class _LinuxPlatform extends FakeBlePlatform {
  bool enables = true;

  @override
  String? get platformName => 'linux';

  @override
  bool get supportsEnableBluetooth => enables;
}

void main() {
  late _LinuxPlatform linux;

  setUp(() {
    linux = _LinuxPlatform();
    registerBleShieldPlatform(linux);
  });

  // The registered platform is isolate-global: leave a neutral one behind so
  // no other test in this isolate inherits this file's platform.
  tearDown(() => registerBleShieldPlatform(FakeBlePlatform()));

  BleShield build() => BleShield(targetPlatform: TargetPlatform.linux);

  test(
      'a registered platform receives the scan and its results reach BleShield',
      () async {
    final shield = build();
    final lists = <List<ScanResult>>[];
    shield.scanResults.listen(lists.add);

    await shield.startScan();
    linux.advertise('AA:00:00:00:00:01', name: 'dev');
    await settle();

    expect(linux.calls, contains(startsWith('startScan')));
    expect(lists.last.single.remoteId, a);
    await shield.stopScan();
  });

  test('connect goes to the registered platform and its events drive state',
      () async {
    final shield = build();
    final d = shield.device(a);

    await d.connect();

    expect(linux.calls, contains('connect:$a'));
    expect(await d.connectionState.first, ConnectionState.connected);
  });

  test('errors from a registered platform carry the name it reports', () async {
    linux.connectError = PlatformException(
        code: '${BleShieldNativeErrorCode.connectionFailed.index}');
    final d = build().device(a);

    await expectLater(
        d.connect(),
        throwsA(isA<ShieldError>()
            .having((e) => e.code, 'code', ShieldErrorCode.connectFailed)
            .having((e) => e.platform, 'platform', 'linux')));
  });

  test('BleShield(platform:) wins over the registration once used', () async {
    final other = FakeBlePlatform();
    final d = BleShield(platform: other, targetPlatform: TargetPlatform.linux)
        .device(a);

    await d.connect();

    expect(other.calls, contains('connect:$a'));
    expect(linux.calls, isNot(contains('connect:$a')));
  });

  test('without a reported name the target mapping still applies', () async {
    final plain = FakeBlePlatform()
      ..connectError = PlatformException(
          code: '${BleShieldNativeErrorCode.connectionFailed.index}');
    registerBleShieldPlatform(plain);
    final d = BleShield(targetPlatform: TargetPlatform.android).device(a);

    await expectLater(
        d.connect(),
        throwsA(isA<ShieldError>()
            .having((e) => e.platform, 'platform', 'android')));
  });

  test('the Windows target maps to "windows"', () async {
    final plain = FakeBlePlatform()
      ..connectError = PlatformException(
          code: '${BleShieldNativeErrorCode.connectionFailed.index}');
    registerBleShieldPlatform(plain);
    final d = BleShield(targetPlatform: TargetPlatform.windows).device(a);

    await expectLater(
        d.connect(),
        throwsA(isA<ShieldError>()
            .having((e) => e.platform, 'platform', 'windows')));
  });

  group('turnOn on a platform that enables Bluetooth by itself (3.6)', () {
    test('accepted: enableBluetooth runs through the registered platform',
        () async {
      linux.availability = AvailabilityState.poweredOff;
      await build().turnOn();
      expect(linux.calls, contains('enableBluetooth'));
    });

    test('declined by the OS (polkit, rfkill): adapterOff, platform linux',
        () async {
      linux
        ..availability = AvailabilityState.poweredOff
        ..onEnableBluetooth = () async => false;
      final shield = build();
      await settle();
      await expectLater(
          shield.turnOn(),
          throwsA(isA<ShieldError>()
              .having((e) => e.code, 'code', ShieldErrorCode.adapterOff)));
    });

    test('canTurnOn: false still wins', () async {
      final shield =
          BleShield(targetPlatform: TargetPlatform.linux, canTurnOn: false);
      await expectLater(
          shield.turnOn(), throwsA(shieldError(ShieldErrorCode.unsupported)));
      expect(linux.calls, isNot(contains('enableBluetooth')));
    });

    test('BleShield(platform:) reads the override, not the registration',
        () async {
      final other = _LinuxPlatform()
        ..enables = false
        ..availability = AvailabilityState.poweredOff;
      final shield =
          BleShield(platform: other, targetPlatform: TargetPlatform.linux);
      await expectLater(
          shield.turnOn(), throwsA(shieldError(ShieldErrorCode.unsupported)));
      expect(other.calls, isNot(contains('enableBluetooth')));
    });

    test('a platform that does not opt in stays unsupported', () async {
      linux.enables = false;
      await expectLater(
          build().turnOn(), throwsA(shieldError(ShieldErrorCode.unsupported)));
      expect(linux.calls, isNot(contains('enableBluetooth')));
    });

    test('Windows (Pigeon, no opt-in) stays unsupported', () async {
      registerBleShieldPlatform(FakeBlePlatform());
      final shield = BleShield(targetPlatform: TargetPlatform.windows);
      await expectLater(
          shield.turnOn(), throwsA(shieldError(ShieldErrorCode.unsupported)));
    });
  });
}
