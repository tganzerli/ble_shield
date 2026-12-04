import 'dart:async';

import 'package:ble_shield/ble_shield.dart';
import 'package:ble_shield/testing.dart';
import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_platform.dart';
import 'support/helpers.dart';

const x = 'aa:00:00:00:00:01';
const y = 'aa:00:00:00:00:02';
const z = 'aa:00:00:00:00:03';
const hr = '0000180d-0000-1000-8000-00805f9b34fb';
const fff0 = '0000fff0-0000-1000-8000-00805f9b34fb';

String uuid(int n) =>
    '0000${n.toRadixString(16).padLeft(4, '0')}-0000-1000-8000-00805f9b34fb';

Set<String> idsOf(List<ScanResult> results) =>
    {for (final r in results) r.remoteId};

void main() {
  late FakeBlePlatform fake;

  setUp(() => fake = FakeBlePlatform());

  BleShield build({TargetPlatform target = android, Duration? watchdog}) =>
      BleShield(platform: fake, targetPlatform: target, scanWatchdog: watchdog);

  Set<String> nativeServices() => fake.lastScanFilter!.withServices.toSet();

  group('clients', () {
    test('the same instance per name, listed until disposed', () async {
      final shield = build();
      final a = shield.client('a');
      expect(shield.client('a'), same(a));
      final b = shield.client('b');
      expect(shield.clients, [a, b]);
      await a.dispose();
      expect(shield.clients, [b]);
      expect(shield.client('a'), isNot(same(a)));
    });

    test('an empty name is an invalid argument', () {
      expect(() => build().client(''),
          throwsA(shieldError(ShieldErrorCode.invalidArgument)));
    });

    test('a disposed client refuses new work', () async {
      final a = build().client('a');
      await a.dispose();
      await expectLater(
          a.startScan(), throwsA(shieldError(ShieldErrorCode.invalidArgument)));
      await expectLater(
          a.connect(x), throwsA(shieldError(ShieldErrorCode.invalidArgument)));
    });
  });

  group('scan leases', () {
    test('one native scan with the union; each client gets only its matches',
        () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      final aResults = <List<ScanResult>>[];
      final bResults = <List<ScanResult>>[];
      a.scanResults.listen(aResults.add);
      b.scanResults.listen(bResults.add);

      await a.startScan(withServices: ['180D']);
      expect(nativeServices(), {hr});
      await b.startScan(withServices: ['fff0']);
      expect(nativeServices(), {hr, fff0});
      expect(fake.startScanCount, 2, reason: 'the wider union restarts once');
      expect(fake.stopScanCount, 1);

      fake.advertise(x, services: [hr]);
      fake.advertise(y, services: [fff0]);
      fake.advertise(z, services: [uuid(0xaaaa)]);
      await settle();
      expect(idsOf(aResults.last), {x});
      expect(idsOf(bResults.last), {y});
    });

    test('a client without a filter opens the native scan for everyone',
        () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.startScan(withServices: [hr]);
      await b.startScan();
      expect(nativeServices(), isEmpty);
      final aResults = <List<ScanResult>>[];
      final bResults = <List<ScanResult>>[];
      a.scanResults.listen(aResults.add);
      b.scanResults.listen(bResults.add);
      fake.advertise(x, services: [hr]);
      fake.advertise(y);
      await settle();
      expect(idsOf(aResults.last), {x});
      expect(idsOf(bResults.last), {x, y});
    });

    test('a stop ends only that client; a narrower union does not restart',
        () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.startScan(withServices: [hr]);
      await b.startScan(withServices: [fff0]);
      final starts = fake.startScanCount;
      final stops = fake.stopScanCount;

      await a.stopScan();
      expect(a.isScanningNow, isFalse);
      expect(b.isScanningNow, isTrue);
      expect(fake.nativeScanning, isTrue);
      expect(fake.startScanCount, starts);
      expect(fake.stopScanCount, stops);

      final bResults = <List<ScanResult>>[];
      b.scanResults.listen(bResults.add);
      fake.advertise(y, services: [fff0]);
      await settle();
      expect(idsOf(bResults.last), {y});
    });

    test('the last client to stop stops the native scanner', () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.startScan(withServices: [hr]);
      await b.startScan(withServices: [fff0]);
      await a.stopScan();
      await b.stopScan();
      expect(fake.nativeScanning, isFalse);
      expect(fake.calls.last, 'stopScan');
    });

    test('the most aggressive mode wins and is kept when its client leaves',
        () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.startScan(withServices: [hr]);
      expect(fake.lastScanConfig!.android!.scanMode, AndroidScanMode.lowPower);
      await b.startScan(withServices: [hr], mode: ScanMode.lowLatency);
      expect(
          fake.lastScanConfig!.android!.scanMode, AndroidScanMode.lowLatency);
      final starts = fake.startScanCount;
      await b.stopScan();
      expect(fake.startScanCount, starts);
    });

    test('startScan twice on one client fails; other clients are independent',
        () async {
      final shield = build();
      final a = shield.client('a');
      await a.startScan();
      await expectLater(a.startScan(),
          throwsA(shieldError(ShieldErrorCode.scanAlreadyStarted)));
      await shield.client('b').startScan();
      await shield.startScan();
      expect(shield.isScanningNow, isTrue);
    });

    test('pause leaves the union and delivery; resume brings both back',
        () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.startScan(withServices: [hr]);
      await b.startScan(withServices: [fff0]);
      final bResults = <List<ScanResult>>[];
      b.scanResults.listen(bResults.add);

      b.pauseScan();
      await settle();
      expect(b.isScanPaused, isTrue);
      expect(b.isScanningNow, isTrue, reason: 'the session survives a pause');
      fake.advertise(y, services: [fff0]);
      await settle();
      expect(idsOf(bResults.last), isEmpty);

      await b.resumeScan();
      fake.advertise(y, services: [fff0]);
      await settle();
      expect(idsOf(bResults.last), {y});
    });

    test('pausing the only scanning client stops native; resume restarts it',
        () async {
      final shield = build();
      final a = shield.client('a');
      await a.startScan(withServices: [hr]);
      a.pauseScan();
      await settle();
      expect(fake.nativeScanning, isFalse);
      await a.resumeScan();
      expect(fake.nativeScanning, isTrue);
      expect(nativeServices(), {hr});
    });

    test('a native scanner failure ends every client and reaches each one',
        () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      final errors = <String>[];
      a.scanErrors.listen((e) => errors.add('a:${e.code.name}'));
      b.scanErrors.listen((e) => errors.add('b:${e.code.name}'));
      shield.scanErrors.listen((e) => errors.add('default:${e.code.name}'));
      await a.startScan(withServices: [hr]);
      await b.startScan(withServices: [fff0]);

      fake.failScan(2);
      await settle();
      expect(a.isScanningNow, isFalse);
      expect(b.isScanningNow, isFalse);
      expect(fake.nativeScanning, isFalse);
      expect(
          errors,
          unorderedEquals(
              ['a:scanFailed', 'b:scanFailed', 'default:scanFailed']));
    });

    test('the adapter leaving "on" ends every client', () async {
      final shield = build();
      final a = shield.client('a');
      await a.startScan();
      await shield.startScan();
      fake.setAvailability(AvailabilityState.poweredOff);
      await settle();
      expect(a.isScanningNow, isFalse);
      expect(shield.isScanningNow, isFalse);
    });

    test('a failed restart is thrown to its caller and ends the others',
        () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.startScan(withServices: [hr]);
      fake.startScanError = PlatformException(
          code: '${BleShieldNativeErrorCode.scanFailed.index}');
      await expectLater(b.startScan(withServices: [fff0]),
          throwsA(shieldError(ShieldErrorCode.scanFailed)));
      expect(a.isScanningNow, isFalse);
      expect(b.isScanningNow, isFalse);
      expect(fake.nativeScanning, isFalse);
    });

    test('removeIfGone is per client', () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.startScan(removeIfGone: const Duration(milliseconds: 100));
      await b.startScan();
      final aResults = <List<ScanResult>>[];
      final bResults = <List<ScanResult>>[];
      a.scanResults.listen(aResults.add);
      b.scanResults.listen(bResults.add);
      fake.advertise(x);
      await settle();
      await wait(400);
      expect(idsOf(aResults.last), isEmpty);
      expect(idsOf(bResults.last), {x});
    });
  });

  group('the default client is unchanged', () {
    test('without named clients, the native calls are those of before',
        () async {
      final shield = build();
      await shield.startScan(withServices: ['180d'], mode: ScanMode.balanced);
      await shield.stopScan();
      await shield.startScan(withServices: ['180d'], mode: ScanMode.balanced);
      await shield.stopScan();
      await shield.stopScan();
      expect(fake.calls.where((c) => c.contains('Scan')).toList(), [
        'startScan', 'stopScan', 'startScan', 'stopScan', 'stopScan', //
      ]);
      expect(nativeServices(), {hr});
      expect(fake.lastScanConfig!.android!.scanMode, AndroidScanMode.balanced);
    });

    fakeTest('alone, it never waits for the Android start budget', () async {
      final shield = build();
      final started = clock.now();
      for (var i = 0; i < 7; i++) {
        await shield.startScan();
        await shield.stopScan();
      }
      expect(fake.startScanCount, 7);
      expect(clock.now().difference(started),
          lessThan(const Duration(seconds: 1)));
    });

    test('beside a named client it keeps its own filter', () async {
      final shield = build();
      final b = shield.client('b');
      await shield.startScan(withServices: [hr]);
      await b.startScan(withServices: [fff0]);
      final results = <List<ScanResult>>[];
      shield.scanResults.listen(results.add);
      fake.advertise(x, services: [hr]);
      fake.advertise(y, services: [fff0]);
      await settle();
      expect(idsOf(results.last), {x});
    });

    test('its stopScan leaves a named client scanning', () async {
      final shield = build();
      final b = shield.client('b');
      await shield.startScan(withServices: [hr]);
      await b.startScan(withServices: [fff0]);
      await shield.stopScan();
      expect(shield.isScanningNow, isFalse);
      expect(b.isScanningNow, isTrue);
      expect(fake.nativeScanning, isTrue);
    });
  });

  group('Android start budget', () {
    fakeTest('the sixth start within 30 s waits; native never sees more',
        () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      final started = clock.now();
      await a.startScan(withServices: [hr]); // start 1
      for (var i = 1; i <= 4; i++) {
        await b.startScan(withServices: [uuid(i)]); // starts 2-5
        await b.stopScan(); // narrower: no restart
      }
      expect(fake.startScanCount, 5);
      var done = false;
      unawaited(b.startScan(withServices: [uuid(9)]).then((_) => done = true));
      await wait(29000);
      expect(fake.startScanCount, 5);
      expect(done, isFalse);
      await wait(4000);
      expect(fake.startScanCount, 6);
      expect(done, isTrue);
      expect(clock.now().difference(started),
          greaterThanOrEqualTo(const Duration(seconds: 32)));
    });

    fakeTest('a client stopped while waiting does not start', () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.startScan(withServices: [hr]);
      for (var i = 1; i <= 4; i++) {
        await b.startScan(withServices: [uuid(i)]);
        await b.stopScan();
      }
      final pending = b.startScan(withServices: [uuid(9)]);
      await wait(1000);
      await b.stopScan();
      await pending;
      expect(b.isScanningNow, isFalse);
      expect(fake.startScanCount, 5);
      expect(a.isScanningNow, isTrue);
    });

    fakeTest('a pause or a stop during the wait is not held behind it',
        () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await shield.startScan(withServices: [fff0]);
      await a.startScan(withServices: [hr]);
      for (var i = 1; i <= 3; i++) {
        await b.startScan(withServices: [uuid(i)]);
        await b.stopScan();
      }
      expect(fake.startScanCount, 5);
      var bStarted = false;
      unawaited(
          b.startScan(withServices: [uuid(9)]).then((_) => bStarted = true));
      await wait(1000);

      // The default client's stop returns at once.
      final before = clock.now();
      await shield.stopScan();
      expect(
          clock.now().difference(before), lessThan(const Duration(seconds: 1)));

      // Pausing a and b leaves no lease wanting the scan: the radio is freed
      // now, not after the budget wait.
      a.pauseScan();
      b.pauseScan();
      await wait(100);
      expect(fake.nativeScanning, isFalse);
      expect(fake.startScanCount, 5);

      await a.resumeScan();
      await b.resumeScan();
      await wait(40000);
      expect(bStarted, isTrue);
      expect(fake.nativeScanning, isTrue);
      expect(nativeServices(), {hr, uuid(9)});
    });

    fakeTest('iOS has no budget', () async {
      final shield = build(target: iOS);
      final a = shield.client('a');
      final b = shield.client('b');
      final started = clock.now();
      await a.startScan(withServices: [hr]);
      for (var i = 1; i <= 6; i++) {
        await b.startScan(withServices: [uuid(i)]);
        await b.stopScan();
      }
      expect(fake.startScanCount, 7);
      expect(clock.now().difference(started),
          lessThan(const Duration(seconds: 1)));
    });
  });

  group('connection ownership', () {
    test('ownership is shared: a second connect makes no native call',
        () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      final da = await a.connect(x);
      final db = await b.connect(x);
      expect(db, same(da));
      expect(fake.connects.length, 1);
      expect(a.owns(x), isTrue);
      expect(b.owns(x.toUpperCase()), isTrue);
    });

    test('a connect running for another client is joined, not refused',
        () async {
      fake.connectDelay = const Duration(milliseconds: 50);
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      final results = await Future.wait([a.connect(x), b.connect(x)]);
      expect(results[0].isConnected, isTrue);
      expect(fake.connects.length, 1);
      expect(a.owns(x) && b.owns(x), isTrue);
    });

    test('disconnecting a device the client does not own is refused', () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.connect(x);
      await expectLater(
          b.disconnect(x), throwsA(shieldError(ShieldErrorCode.notOwner)));
      expect(shield.device(x).isConnected, isTrue);
      expect(fake.calls.where((c) => c.startsWith('disconnect')), isEmpty);
    });

    test('only the last owner disconnects the link', () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.connect(x);
      await b.connect(x);
      await a.disconnect(x);
      expect(shield.device(x).isConnected, isTrue);
      expect(a.owns(x), isFalse);
      expect(fake.calls.where((c) => c.startsWith('disconnect')), isEmpty);
      await b.disconnect(x);
      await settle();
      expect(shield.device(x).isConnected, isFalse);
      expect(fake.calls, contains('disconnect:$x'));
      expect(b.ownedIds, isEmpty);
    });

    test('a failed connect leaves no ownership', () async {
      fake.connectError = PlatformException(
          code: '${BleShieldNativeErrorCode.connectionFailed.index}');
      final a = build().client('a');
      await expectLater(a.connect(x), throwsA(isA<ShieldError>()));
      expect(a.owns(x), isFalse);
    });

    test('a link loss keeps ownership', () async {
      final a = build().client('a');
      await a.connect(x);
      fake.emitConnection(x, false);
      await settle();
      expect(a.owns(x), isTrue);
    });

    test('systemDevices: each client sees only its own; the default all',
        () async {
      BleDevice sys(String id) =>
          BleDevice(deviceId: id, name: null, services: const []);
      fake.systemDevices = [sys(x), sys(y)];
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.claim(x);
      expect(
          [for (final d in await a.systemDevices(withServices: [])) d.remoteId],
          [x]);
      expect(await b.systemDevices(withServices: []), isEmpty);
      expect((await shield.systemDevices(withServices: [])).length, 2);
    });

    test('restored devices are split by persisted owner; unowned go default',
        () async {
      final restored = InMemoryRestoredIdStore();
      await restored.save({x, y});
      final owners = InMemoryDeviceOwnershipStore();
      await owners.save({
        x: {'a'},
      });
      fake.states[x] = BleConnectionState.connected;
      final shield = BleShield(
        platform: fake,
        targetPlatform: iOS,
        restoredIdStore: restored,
        ownershipStore: owners,
      );
      final a = shield.client('a');
      final b = shield.client('b');
      expect([for (final d in await a.restoredDevices()) d.remoteId], [x]);
      expect(await b.restoredDevices(), isEmpty);
      expect(
          {for (final d in await shield.restoredDevices()) d.remoteId}, {x, y});
      await b.claim(y);
      expect([for (final d in await b.restoredDevices()) d.remoteId], [y]);
    });

    test('ownership is persisted and reloaded on the next launch', () async {
      final owners = InMemoryDeviceOwnershipStore();
      final first = BleShield(
          platform: fake, targetPlatform: android, ownershipStore: owners);
      await first.client('a').connect(x);
      await settle();
      expect(await owners.load(), {
        x: {'a'},
      });

      final second = BleShield(
          platform: FakeBlePlatform(),
          targetPlatform: android,
          ownershipStore: owners);
      final a = second.client('a');
      await a.restoredDevices();
      expect(a.owns(x), isTrue);
    });

    test('concurrent first calls all wait for the persisted owners', () async {
      final store = _SlowOwnershipStore({
        x: {'a'},
        y: {'b'},
      });
      final shield = BleShield(
          platform: fake, targetPlatform: android, ownershipStore: store);
      final a = shield.client('a');
      final b = shield.client('b');
      await Future.wait([
        b.connect(z),
        a.disconnect(x), // owned only in the store
      ]);
      expect(a.owns(x), isFalse);
      expect(b.owns(y), isTrue);
      await settle();
      expect(store.saved.last, {
        y: {'b'},
        z: {'b'},
      });
    });

    test('dispose stops the scan, releases ownership and drops sole links',
        () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.startScan(withServices: [hr]);
      await b.startScan(withServices: [fff0]);
      await a.connect(x);
      await a.connect(z);
      await b.connect(z);

      await a.dispose();
      await settle();
      expect(a.isScanPaused, isFalse);
      expect(fake.nativeScanning, isTrue, reason: 'b still scans');
      expect(shield.device(x).isConnected, isFalse);
      expect(fake.calls, contains('disconnect:$x'));
      expect(shield.device(z).isConnected, isTrue);
      expect(b.owns(z), isTrue);
      expect(shield.client('a').owns(z), isFalse);
    });
  });

  group('several subscribers', () {
    test('two subscribers per stream, cancelled in either order', () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.startScan();
      await b.startScan();

      for (final order in [
        [0, 1],
        [1, 0],
      ]) {
        final got = [<Set<String>>[], <Set<String>>[]];
        final subs = [
          a.scanResults.listen((r) => got[0].add(idsOf(r))),
          b.scanResults.listen((r) => got[1].add(idsOf(r))),
        ];
        final also = [
          a.scanResults.listen((_) {}),
          shield.adapterState.listen((_) {}),
        ];
        await subs[order[0]].cancel();
        fake.advertise(x);
        await settle();
        expect(got[order[1]].last, contains(x));
        await subs[order[1]].cancel();
        for (final s in also) {
          await s.cancel();
        }
      }

      // Re-subscribing after every listener left still delivers.
      final again = <Set<String>>[];
      a.scanResults.listen((r) => again.add(idsOf(r)));
      b.scanResults.listen((_) {});
      fake.advertise(y);
      await settle();
      expect(again.last, containsAll([x, y]));
    });
  });
}

class _SlowOwnershipStore implements DeviceOwnershipStore {
  _SlowOwnershipStore(this.stored);

  final Map<String, Set<String>> stored;
  final List<Map<String, Set<String>>> saved = [];

  @override
  Future<Map<String, Set<String>>> load() async {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    return stored;
  }

  @override
  Future<void> save(Map<String, Set<String>> owners) async => saved.add(owners);
}
