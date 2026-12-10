import 'dart:math';

import 'package:ble_shield/ble_shield.dart';
import 'package:ble_shield/testing.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_platform.dart';
import 'support/helpers.dart';

const a = 'aa:00:00:00:00:01';
const b = 'aa:00:00:00:00:02';
const svc = '0000fff0-0000-1000-8000-00805f9b34fb';
const notifyChr = '0000fff1-0000-1000-8000-00805f9b34fb';
const indicateChr = '0000fff2-0000-1000-8000-00805f9b34fb';
const plainChr = '0000fff3-0000-1000-8000-00805f9b34fb';
const cccd = '00002902-0000-1000-8000-00805f9b34fb';
const userDesc = '00002901-0000-1000-8000-00805f9b34fb';

void main() {
  late FakeBlePlatform fake;
  late BleShield shield;

  setUp(() {
    fake = FakeBlePlatform();
    for (final id in [a, b]) {
      fake.services[id] = [
        service('FFF0', [
          characteristic('FFF1', [
            CharacteristicProperty.read,
            CharacteristicProperty.write,
            CharacteristicProperty.notify,
          ], descriptors: [
            '2902',
            '2901'
          ]),
          characteristic('FFF2', [CharacteristicProperty.indicate]),
          characteristic('FFF3', [CharacteristicProperty.writeWithoutResponse]),
        ]),
      ];
    }
    shield = BleShield(platform: fake, targetPlatform: android);
  });

  Future<ShieldCharacteristic> chr(String id, String uuid) async {
    final d = shield.device(id);
    if (!d.isConnected) await d.connect();
    final services = await d.discoverServices();
    return services.single.characteristics.firstWhere((c) => c.uuid == uuid);
  }

  int discovers(String id) =>
      fake.calls.where((c) => c == 'discover:$id').length;

  group('discovery', () {
    test('canonical UUIDs and property flags; canNotify = notify OR indicate',
        () async {
      final d = shield.device(a);
      await d.connect();
      final s = (await d.discoverServices()).single;
      expect(s.uuid, svc);
      final byUuid = {for (final c in s.characteristics) c.uuid: c};
      expect(byUuid[notifyChr]!.canRead, isTrue);
      expect(byUuid[notifyChr]!.canNotify, isTrue);
      expect(byUuid[indicateChr]!.canNotify, isTrue);
      expect(byUuid[indicateChr]!.canRead, isFalse);
      expect(byUuid[plainChr]!.canWrite, isTrue);
      expect(byUuid[plainChr]!.canNotify, isFalse);
      expect(byUuid[notifyChr]!.serviceUuid, svc);
    });

    test('cached within one connection; concurrent calls share one discovery',
        () async {
      final d = shield.device(a);
      await d.connect();
      await Future.wait([d.discoverServices(), d.discoverServices()]);
      await d.discoverServices();
      expect(discovers(a), 1);
    });

    test('no cache across connections: every reconnection rediscovers',
        () async {
      final d = shield.device(a);
      await d.connect();
      final first = await d.discoverServices();
      fake.emitConnection(a, false); // drop
      fake.services[a] = [service('FFE0', [])]; // firmware changed meanwhile
      await d.connect();
      final second = await d.discoverServices();
      expect(discovers(a), 2);
      expect(first.single.uuid, svc);
      expect(second.single.uuid, '0000ffe0-0000-1000-8000-00805f9b34fb');
    });

    test('a result that lands after a drop is not cached', () async {
      fake.gattDelay = const Duration(milliseconds: 50);
      final d = shield.device(a);
      await d.connect();
      final pending = d.discoverServices();
      await wait(10);
      fake.emitConnection(a, false);
      await pending;
      await d.connect();
      await d.discoverServices();
      expect(discovers(a), 2);
    });

    test('discoverServices on a disconnected device is notConnected', () {
      expect(shield.device(a).discoverServices(),
          throwsA(shieldError(ShieldErrorCode.notConnected)));
    });
  });

  group('read / write / notify', () {
    test('read returns the value', () async {
      fake.readValues[notifyChr] = Uint8List.fromList([1, 2, 3]);
      expect(await (await chr(a, notifyChr)).read(), [1, 2, 3]);
    });

    test('write is with response by default', () async {
      final c = await chr(a, notifyChr);
      await c.write([9]);
      await c.write([8], withoutResponse: true);
      expect(fake.writes.map((w) => w.$4), [
        BleOutputProperty.withResponse,
        BleOutputProperty.withoutResponse,
      ]);
      expect(fake.writes.first.$3, [9]);
    });

    test('setNotify picks notification or indication from properties',
        () async {
      final n = await chr(a, notifyChr);
      final i = await chr(a, indicateChr);
      await n.setNotify(true);
      await i.setNotify(true);
      expect(fake.notifyCalls.map((c) => c.$3), [
        BleInputProperty.notification,
        BleInputProperty.indication,
      ]);
      expect(n.isNotifying && i.isNotifying, isTrue);
      await n.setNotify(false);
      expect(fake.notifyCalls.last.$3, BleInputProperty.disabled);
      expect(n.isNotifying, isFalse);
    });

    test('setNotify on a characteristic without notify/indicate', () async {
      final p = await chr(a, plainChr);
      await expectLater(
          p.setNotify(true), throwsA(shieldError(ShieldErrorCode.unsupported)));
    });

    test('setNotify times out', () async {
      final n = await chr(a, notifyChr);
      fake.gattDelay = const Duration(milliseconds: 200);
      await expectLater(
          n.setNotify(true, timeout: const Duration(milliseconds: 50)),
          throwsA(shieldError(ShieldErrorCode.operationTimeout)));
    });

    test('isNotifying is reset by a disconnection', () async {
      final n = await chr(a, notifyChr);
      await n.setNotify(true);
      fake.emitConnection(a, false);
      expect(n.isNotifying, isFalse);
    });

    test('onValueReceived only delivers this characteristic of this device',
        () async {
      final n = await chr(a, notifyChr);
      final got = <List<int>>[];
      n.onValueReceived.listen(got.add);
      await settle();
      fake.emitValue(a, notifyChr, [1]);
      fake.emitValue(a, indicateChr, [2]);
      fake.emitValue(b, notifyChr, [3]);
      await settle();
      expect(got, [
        [1]
      ]);
    });

    test('a stored onValueReceived stream delivers after every listener left',
        () async {
      final n = await chr(a, notifyChr);
      final stream = n.onValueReceived;
      final first = stream.listen((_) {});
      await settle();
      await first.cancel();
      final got = <List<int>>[];
      var done = false;
      stream.listen(got.add, onDone: () => done = true);
      await settle();
      fake.emitValue(a, notifyChr, [1]);
      await settle();
      expect(got, [
        [1]
      ]);
      expect(done, isFalse);
    });

    test('native errors are typed', () async {
      final c = await chr(a, notifyChr);
      fake.gattError = PlatformException(
          code: '${BleShieldNativeErrorCode.writeFailed.index}',
          message: 'busy');
      await expectLater(
          c.write([1]), throwsA(shieldError(ShieldErrorCode.gattFailed)));
    });

    test('operations on a disconnected device are notConnected', () async {
      final c = await chr(a, notifyChr);
      fake.emitConnection(a, false);
      await expectLater(
          c.read(), throwsA(shieldError(ShieldErrorCode.notConnected)));
    });
  });

  test('GATT operations of different devices never overlap', () async {
    final ca = await chr(a, notifyChr);
    final cb = await chr(b, notifyChr);
    var active = 0, maxActive = 0;
    fake
      ..gattDelay = const Duration(milliseconds: 30)
      ..onGattStart = ((_) => maxActive = max(maxActive, ++active))
      ..onGattEnd = ((_) => active--);
    await Future.wait([
      ca.read(),
      cb.write([1]),
      ca.write([2]),
      cb.read(),
      ca.setNotify(true),
    ]);
    expect(maxActive, 1);
  });

  group('descriptors', () {
    Future<ShieldDescriptor> desc(String uuid) async {
      final d = shield.device(a);
      if (!d.isConnected) await d.connect();
      final services = await d.discoverServices(withDescriptors: true);
      return services.single.characteristics
          .firstWhere((c) => c.uuid == notifyChr)
          .descriptors
          .firstWhere((x) => x.uuid == uuid);
    }

    test('only with withDescriptors; canonical UUIDs and owner UUIDs',
        () async {
      final d = shield.device(a);
      await d.connect();
      final plain = await d.discoverServices();
      expect(plain.single.characteristics.every((c) => c.descriptors.isEmpty),
          isTrue);
      final full = await d.discoverServices(withDescriptors: true);
      final c =
          full.single.characteristics.firstWhere((c) => c.uuid == notifyChr);
      expect(c.descriptors.map((x) => x.uuid), [cccd, userDesc]);
      expect(c.descriptors.first.characteristicUuid, notifyChr);
      expect(c.descriptors.first.serviceUuid, svc);
      expect(c.descriptors.first.remoteId, a);
      expect(fake.discoverModes, [false, true]);
    });

    test('a cache with descriptors answers both modes; one without is replaced',
        () async {
      final d = shield.device(a);
      await d.connect();
      await d.discoverServices();
      await d.discoverServices(withDescriptors: true);
      final again = await d.discoverServices();
      expect(again.single.characteristics.first.descriptors, isNotEmpty);
      await d.discoverServices(withDescriptors: true);
      expect(discovers(a), 2);
    });

    test('concurrent calls share one discovery per mode', () async {
      final d = shield.device(a);
      await d.connect();
      await Future.wait([
        d.discoverServices(withDescriptors: true),
        d.discoverServices(withDescriptors: true),
        d.discoverServices(),
      ]);
      expect(fake.discoverModes, [true]);
    });

    test('a discovery without descriptors in flight does not answer one with',
        () async {
      final d = shield.device(a);
      await d.connect();
      final results = await Future.wait([
        d.discoverServices(),
        d.discoverServices(withDescriptors: true),
      ]);
      expect(fake.discoverModes, [false, true]);
      expect(results[1].single.characteristics.first.descriptors, isNotEmpty);
      // The later, plain discovery never replaced the cache with descriptors.
      final cached = await d.discoverServices();
      expect(cached.single.characteristics.first.descriptors, isNotEmpty);
    });

    test('read and write go to the native descriptor', () async {
      final x = await desc(userDesc);
      fake.descriptorValues[userDesc] = Uint8List.fromList([0x41, 0x42]);
      expect(await x.read(), [0x41, 0x42]);
      await x.write([1, 2]);
      final (id, chr, dsc, bytes) = fake.descriptorWrites.single;
      expect((id, chr, dsc), (a, notifyChr, userDesc));
      expect(bytes, [1, 2]);
    });

    test('writing the CCCD is invalidArgument and reaches no native call',
        () async {
      final x = await desc(cccd);
      await expectLater(x.write([1, 0]),
          throwsA(shieldError(ShieldErrorCode.invalidArgument)));
      expect(fake.descriptorWrites, isEmpty);
      fake.descriptorValues[cccd] = Uint8List.fromList([1, 0]);
      expect(await x.read(), [1, 0]);
    });

    test('a missing descriptor is characteristicNotFound', () async {
      final x = await desc(userDesc);
      fake.gattError = PlatformException(
          code: '${BleShieldNativeErrorCode.characteristicNotFound.index}',
          message: 'Descriptor not found');
      await expectLater(x.read(),
          throwsA(shieldError(ShieldErrorCode.characteristicNotFound)));
    });

    test('disconnected is notConnected', () async {
      final x = await desc(userDesc);
      fake.emitConnection(a, false);
      await expectLater(
          x.read(), throwsA(shieldError(ShieldErrorCode.notConnected)));
      await expectLater(
          x.write([1]), throwsA(shieldError(ShieldErrorCode.notConnected)));
    });
    test('a disconnect during a discovery with descriptors caches nothing',
        () async {
      final d = shield.device(a);
      await d.connect();
      // The link drops once the native discovery has started: its result
      // arrives after the disconnect.
      fake.onGattStart = (op) {
        if (op == 'discover:$a') fake.emitConnection(a, false);
      };
      await d
          .discoverServices(withDescriptors: true)
          .catchError((_) => <ShieldService>[]);
      fake.onGattStart = null;
      await d.connect();
      await d.discoverServices(withDescriptors: true);
      expect(discovers(a), 2);
    });

    test('a CCCD reported in short or upper-case form is still blocked',
        () async {
      fake.services[a] = [
        service('FFF0', [
          characteristic('FFF1', [CharacteristicProperty.notify],
              descriptors: ['2902']),
        ]),
        service('FFE0', [
          characteristic('FFE1', [CharacteristicProperty.notify],
              descriptors: ['00002902-0000-1000-8000-00805F9B34FB']),
        ]),
      ];
      final d = shield.device(a);
      await d.connect();
      final services = await d.discoverServices(withDescriptors: true);
      for (final s in services) {
        final x = s.characteristics.single.descriptors.single;
        expect(x.uuid, cccd);
        await expectLater(x.write([1, 0]),
            throwsA(shieldError(ShieldErrorCode.invalidArgument)));
      }
      expect(fake.descriptorWrites, isEmpty);
    });
  });

  group('requestMtu', () {
    test('returns the MTU in use and publishes it on mtu', () async {
      final d = shield.device(a);
      await d.connect();
      fake.mtuResult = 185;
      expect(await d.requestMtu(247), 185);
      expect(d.mtuNow, 185);
      expect(fake.calls, contains('mtu:$a:247'));
    });

    test('an MTU that arrives after a disconnect is not published', () async {
      final d = shield.device(a);
      await d.connect();
      fake.onGattStart = (op) {
        if (op.startsWith('mtu:')) fake.emitConnection(a, false);
      };
      expect(await d.requestMtu(247), 247);
      expect(d.mtuNow, isNull);
    });

    test('a disposed device fails as disposed before the MTU is checked',
        () async {
      final d = shield.device(a);
      await d.dispose();
      await expectLater(
          d.requestMtu(1),
          throwsA(isA<ShieldError>()
              .having((e) => e.message, 'message', contains('disposed'))));
    });

    test('outside 23..517 is invalidArgument, with no native call', () async {
      final d = shield.device(a);
      await d.connect();
      for (final bad in [22, 518]) {
        await expectLater(d.requestMtu(bad),
            throwsA(shieldError(ShieldErrorCode.invalidArgument)));
      }
      expect(fake.calls.where((c) => c.startsWith('mtu:')), isEmpty);
    });

    test('native notSupported is unsupported; disconnected is notConnected',
        () async {
      final d = shield.device(a);
      await d.connect();
      fake.gattError = PlatformException(
          code: '${BleShieldNativeErrorCode.notSupported.index}');
      await expectLater(
          d.requestMtu(247), throwsA(shieldError(ShieldErrorCode.unsupported)));
      expect(d.mtuNow, isNull);
      fake.gattError = null;
      fake.emitConnection(a, false);
      await expectLater(d.requestMtu(247),
          throwsA(shieldError(ShieldErrorCode.notConnected)));
    });
  });

  group('readRssi', () {
    test('returns the native RSSI', () async {
      final d = shield.device(a);
      await d.connect();
      fake.rssiResult = -61;
      expect(await d.readRssi(), -61);
    });

    test('native notImplemented is unsupported', () async {
      final d = shield.device(a);
      await d.connect();
      fake.gattError = PlatformException(
          code: '${BleShieldNativeErrorCode.notImplemented.index}');
      await expectLater(
          d.readRssi(), throwsA(shieldError(ShieldErrorCode.unsupported)));
    });
  });

  test('descriptor, MTU and RSSI calls never overlap other GATT operations',
      () async {
    final c = await chr(a, notifyChr);
    final x = (await shield.device(a).discoverServices(withDescriptors: true))
        .single
        .characteristics
        .firstWhere((c) => c.uuid == notifyChr)
        .descriptors
        .last;
    var running = 0;
    var maxRunning = 0;
    fake.onGattStart = (_) => maxRunning = max(maxRunning, ++running);
    fake.onGattEnd = (_) => running--;
    fake.gattDelay = const Duration(milliseconds: 5);
    await Future.wait([
      c.read(),
      x.read(),
      x.write([1]),
      shield.device(a).requestMtu(100),
      shield.device(a).readRssi(),
    ]);
    expect(maxRunning, 1);
  });
}
