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

    test('when the unfiltered client stops, the scan restarts with the filter',
        () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.startScan(withServices: [hr]);
      await b.startScan();
      expect(nativeServices(), isEmpty);
      final starts = fake.startScanCount;

      await b.stopScan();
      await settle();
      expect(fake.startScanCount, starts + 1);
      expect(nativeServices(), {hr});
      expect(a.isScanningNow, isTrue);
    });

    test('an unfiltered union that stays unfiltered does not restart',
        () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.startScan();
      await b.startScan();
      final starts = fake.startScanCount;
      await b.stopScan();
      await settle();
      expect(fake.startScanCount, starts);
      expect(nativeServices(), isEmpty);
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

    fakeTest('the restart back to a filter waits for the budget', () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.startScan(withServices: [hr]);
      for (var i = 1; i <= 3; i++) {
        await b.startScan(withServices: [uuid(i)]);
        await b.stopScan();
      }
      await b.startScan();
      expect(fake.startScanCount, 5);
      expect(nativeServices(), isEmpty);

      await b.stopScan();
      await wait(1000);
      expect(fake.startScanCount, 5);
      await wait(40000);
      expect(fake.startScanCount, 6);
      expect(nativeServices(), {hr});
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

  group('namedClientsWantScan', () {
    test('false without named clients, even while the default client scans',
        () async {
      final shield = build();
      expect(shield.namedClientsWantScan, isFalse);
      await shield.startScan(withServices: [hr]);
      expect(shield.namedClientsWantScan, isFalse);
    });

    test('follows a named client scan, stop and pause', () async {
      final shield = build();
      final a = shield.client('a');
      expect(shield.namedClientsWantScan, isFalse, reason: 'not scanning');
      await a.startScan(withServices: [hr]);
      expect(shield.namedClientsWantScan, isTrue);
      a.pauseScan();
      expect(shield.namedClientsWantScan, isFalse, reason: 'paused');
      await a.resumeScan();
      expect(shield.namedClientsWantScan, isTrue);
      await a.stopScan();
      expect(shield.namedClientsWantScan, isFalse);
    });

    fakeTest(
        'true while a start waits for the Android budget, before the client '
        'reports scanning', () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.startScan(withServices: [hr]); // start 1
      for (var i = 1; i <= 4; i++) {
        await b.startScan(withServices: [uuid(i)]); // starts 2-5
        await b.stopScan();
      }
      await a.stopScan();
      expect(shield.namedClientsWantScan, isFalse);

      final c = shield.client('c');
      unawaited(c.startScan(withServices: [fff0])); // sixth: waits
      await wait(1000);
      expect(fake.startScanCount, 5, reason: 'still within the budget');
      expect(c.isScanningNow, isFalse);
      expect(shield.namedClientsWantScan, isTrue,
          reason: 'the pending start already keeps the native scanner on');
      await wait(32000);
      expect(c.isScanningNow, isTrue);
      expect(shield.namedClientsWantScan, isTrue);
    });

    test('false after the scanning client is disposed', () async {
      final shield = build();
      final a = shield.client('a');
      await a.startScan(withServices: [hr]);
      await a.dispose();
      expect(shield.namedClientsWantScan, isFalse);
    });
  });

  group('restartScan', () {
    test('restarts the native scanner under a named client, without a blip',
        () async {
      final shield = build();
      final a = shield.client('a');
      await shield.startScan(withServices: [fff0]);
      await a.startScan(withServices: [hr]);
      fake.advertise(x, services: [hr]);
      await settle();
      final scanning = <bool>[];
      final aScanning = <bool>[];
      shield.isScanning.listen(scanning.add);
      a.isScanning.listen(aScanning.add);
      await settle();
      final starts = fake.startScanCount;
      final stops = fake.stopScanCount;

      // The default client's own stop+start does not touch the native scan.
      await shield.stopScan();
      await shield.startScan(withServices: [fff0]);
      expect(fake.startScanCount, starts);
      expect(fake.stopScanCount, stops);

      await shield.restartScan();
      expect(fake.stopScanCount, stops + 1);
      expect(fake.startScanCount, starts + 1);
      expect(nativeServices(), {hr, fff0});
      expect(fake.nativeScanning, isTrue);
      expect(a.isScanningNow, isTrue);
      expect(aScanning, everyElement(isTrue));
      expect(idsOf(await a.scanResults.first), {x});
      expect(scanning.last, isTrue);
    });

    test('with only the default client: stop then start, results kept',
        () async {
      final shield = build();
      await shield.startScan(withServices: [hr]);
      fake.advertise(x, services: [hr]);
      await settle();
      fake.calls.clear();
      await shield.restartScan();
      expect(fake.calls.where((c) => c.endsWith('Scan')),
          ['stopScan', 'startScan']);
      expect(nativeServices(), {hr});
      expect(shield.isScanningNow, isTrue);
      expect(idsOf(await shield.scanResults.first), {x});
    });

    test('does nothing when no client scans or every scan is paused', () async {
      final shield = build();
      await shield.restartScan();
      expect(fake.calls.where((c) => c.endsWith('Scan')), isEmpty);

      final a = shield.client('a');
      await a.startScan(withServices: [hr]);
      a.pauseScan();
      await settle();
      final calls = fake.calls.length;
      await shield.restartScan();
      expect(fake.calls.length, calls);
    });

    test('repeated calls and a running start coalesce into one start',
        () async {
      final shield = build();
      final a = shield.client('a');
      await a.startScan(withServices: [hr]);
      final starts = fake.startScanCount;
      fake.startScanDelay = const Duration(milliseconds: 30);
      await Future.wait([shield.restartScan(), shield.restartScan()]);
      expect(fake.startScanCount, starts + 1);
      expect(a.isScanningNow, isTrue);
    });

    fakeTest('waits for the Android budget under a named client', () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.startScan(withServices: [hr]); // start 1
      for (var i = 1; i <= 4; i++) {
        await b.startScan(withServices: [uuid(i)]); // starts 2-5
        await b.stopScan();
      }
      var done = false;
      unawaited(shield.restartScan().then((_) => done = true));
      await wait(29000);
      expect(fake.startScanCount, 5);
      expect(fake.nativeScanning, isTrue); // the old scan runs while waiting
      expect(done, isFalse);
      await wait(4000);
      expect(fake.startScanCount, 6);
      expect(done, isTrue);
      expect(a.isScanningNow, isTrue);
    });

    fakeTest('iOS restarts at once, with no budget', () async {
      final shield = build(target: iOS);
      final a = shield.client('a');
      final b = shield.client('b');
      final started = clock.now();
      await a.startScan(withServices: [hr]);
      for (var i = 1; i <= 6; i++) {
        await b.startScan(withServices: [uuid(i)]);
        await b.stopScan();
      }
      await shield.restartScan();
      expect(fake.startScanCount, 8);
      expect(clock.now().difference(started),
          lessThan(const Duration(seconds: 1)));
    });

    fakeTest('a pause during the budget wait releases it without a start',
        () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.startScan(withServices: [hr]);
      for (var i = 1; i <= 4; i++) {
        await b.startScan(withServices: [uuid(i)]);
        await b.stopScan();
      }
      var done = false;
      unawaited(shield.restartScan().then((_) => done = true));
      await wait(1000);
      a.pauseScan();
      await wait(100);
      expect(done, isTrue);
      expect(fake.startScanCount, 5);
      expect(fake.nativeScanning, isFalse);
    });

    test('a failed restart is thrown, emitted and ends every session',
        () async {
      final shield = build();
      final a = shield.client('a');
      await a.startScan(withServices: [hr]);
      final aErrors = <ShieldError>[];
      a.scanErrors.listen(aErrors.add);
      fake.startScanError = PlatformException(
          code: '${BleShieldNativeErrorCode.scanFailed.index}');
      await expectLater(shield.restartScan(),
          throwsA(shieldError(ShieldErrorCode.scanFailed)));
      await settle();
      expect(a.isScanningNow, isFalse);
      expect(fake.nativeScanning, isFalse);
      expect(aErrors.single.client, isNull); // the default client asked
    });
  });

  group('the client that asked for a failed start', () {
    test("a named client's start failure carries its name", () async {
      final shield = build();
      final a = shield.client('a');
      final errors = <ShieldError>[];
      shield.scanErrors.listen(errors.add);
      fake.startScanError = PlatformException(
          code: '${BleShieldNativeErrorCode.scanFailed.index}');
      await expectLater(
          a.startScan(withServices: [hr]),
          throwsA(isA<ShieldError>()
              .having((e) => e.client, 'client', 'a')
              .having((e) => e.code, 'code', ShieldErrorCode.scanFailed)));
      await settle();
      expect(errors.single.client, 'a');
      expect(errors.single.toString(), contains('client=a'));
    });

    test("the default client's start failure has none", () async {
      fake.startScanError = PlatformException(
          code: '${BleShieldNativeErrorCode.scanFailed.index}');
      await expectLater(build().startScan(),
          throwsA(isA<ShieldError>().having((e) => e.client, 'client', null)));
    });

    test('a resume whose start fails names the resumed client', () async {
      final shield = build();
      final a = shield.client('a');
      await a.startScan(withServices: [hr]);
      a.pauseScan();
      await settle();
      final errors = <ShieldError>[];
      shield.scanErrors.listen(errors.add);
      fake.startScanError = PlatformException(
          code: '${BleShieldNativeErrorCode.scanFailed.index}');
      await a.resumeScan();
      await settle();
      expect(errors.single.client, 'a');
      expect(a.isScanningNow, isFalse);
    });
  });

  group("the default client's devices", () {
    test('a named client cannot connect or claim them', () async {
      final shield = build();
      final a = shield.client('a');
      await shield.device(x).connect();
      await expectLater(
          a.connect(x), throwsA(shieldError(ShieldErrorCode.notOwner)));
      await expectLater(a.claim(x.toUpperCase()),
          throwsA(shieldError(ShieldErrorCode.notOwner)));
      expect(a.owns(x), isFalse);
      expect(fake.connects.length, 1);
    });

    test('an explicit disconnect gives them back', () async {
      final shield = build();
      final a = shield.client('a');
      await shield.device(x).connect();
      await shield.device(x).disconnect();
      await settle();
      await a.connect(x);
      expect(a.owns(x), isTrue);

      await shield.device(y).connect();
      await shield.device(y).disconnect(rearm: false);
      await settle();
      await a.claim(y);
      expect(a.owns(y), isTrue);
    });

    test('a drop keeps them while auto-reconnect is on, not when it is off',
        () async {
      final shield = build();
      final a = shield.client('a');
      final dx = shield.device(x);
      dx.setAutoReconnect(true);
      await dx.connect();
      fake.emitConnection(x, false);
      await settle();
      await expectLater(
          a.claim(x), throwsA(shieldError(ShieldErrorCode.notOwner)));

      await shield.device(y).connect();
      fake.emitConnection(y, false);
      await settle();
      await a.claim(y);
      expect(a.owns(y), isTrue);
    });

    test('turning auto-reconnect off after a drop gives them back', () async {
      final shield = build();
      final a = shield.client('a');
      final dx = shield.device(x);
      dx.setAutoReconnect(true, delay: const Duration(hours: 1));
      await dx.connect();
      fake.emitConnection(x, false);
      await settle();
      await expectLater(
          a.claim(x), throwsA(shieldError(ShieldErrorCode.notOwner)));
      dx.setAutoReconnect(false);
      await a.claim(x);
      expect(a.owns(x), isTrue);
    });

    fakeTest(
        'a pending attempt that fails after auto-reconnect is off gives them back',
        () async {
      final shield = build();
      final a = shield.client('a');
      final dx = shield.device(x);
      dx.setAutoReconnect(true, delay: const Duration(milliseconds: 10));
      await dx.connect();
      final attempt = Completer<void>();
      fake.onConnect = (_, __) => attempt.future;
      fake.emitConnection(x, false);
      await wait(50); // the attempt is pending in the OS
      dx.setAutoReconnect(false);
      await expectLater(
          a.claim(x), throwsA(shieldError(ShieldErrorCode.notOwner)));
      attempt.completeError(PlatformException(
          code: '${BleShieldNativeErrorCode.connectionFailed.index}'));
      await settle();
      await a.claim(x);
      expect(a.owns(x), isTrue);
    });

    fakeTest('an adapter off that ends a pending attempt gives them back',
        () async {
      final shield = build();
      final a = shield.client('a');
      final dx = shield.device(x);
      dx.setAutoReconnect(true, delay: const Duration(milliseconds: 10));
      await dx.connect();
      fake.onConnect = (_, __) => Completer<void>().future;
      fake.emitConnection(x, false);
      await wait(50);
      dx.setAutoReconnect(false);
      await expectLater(
          a.claim(x), throwsA(shieldError(ShieldErrorCode.notOwner)));
      fake.setAvailability(AvailabilityState.poweredOff);
      await settle();
      await a.claim(x);
      expect(a.owns(x), isTrue);
    });

    test(
        "a named owner's connect failing after auto-reconnect is off gives them back",
        () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      final dx = shield.device(x);
      dx.setAutoReconnect(true, delay: const Duration(hours: 1));
      await a.connect(x);
      await dx.connect(); // marks; a stays an owner
      fake.emitConnection(x, false);
      await settle(); // armed: the mark stays
      fake.onConnect = (_, __) async {
        await wait(20);
        throw PlatformException(
            code: '${BleShieldNativeErrorCode.connectionFailed.index}');
      };
      final connecting = a.connect(x);
      await wait(5);
      dx.setAutoReconnect(false); // a's connect still runs: the mark stays
      await expectLater(
          b.claim(x), throwsA(shieldError(ShieldErrorCode.notOwner)));
      await expectLater(connecting, throwsA(isA<ShieldError>()));
      await b.claim(x);
      expect(b.owns(x), isTrue);
    });

    test(
        'a failed connect of the default client keeps an earlier mark while '
        'auto-reconnect is on', () async {
      final shield = build();
      final a = shield.client('a');
      final dx = shield.device(x);
      dx.setAutoReconnect(true, delay: const Duration(hours: 1));
      await dx.connect();
      fake.emitConnection(x, false);
      await settle();
      fake.connectError = PlatformException(
          code: '${BleShieldNativeErrorCode.connectionFailed.index}');
      await expectLater(dx.connect(), throwsA(isA<ShieldError>()));
      await expectLater(
          a.claim(x), throwsA(shieldError(ShieldErrorCode.notOwner)));
    });

    test('a disposed device does not clear the mark of its successor',
        () async {
      var calls = 0;
      fake.onConnect = (id, _) async {
        if (calls++ == 0) {
          await wait(30); // the old instance's attempt fails late
          throw PlatformException(
              code: '${BleShieldNativeErrorCode.connectionFailed.index}');
        }
        fake.emitConnection(id, true);
      };
      final shield = build();
      final a = shield.client('a');
      final first = shield.device(x);
      final stale = first.connect().then((_) {}, onError: (_) {});
      await settle(); // its native connect is running
      await first.dispose();
      final next = shield.device(x).connect(); // marks at once
      await stale;
      await next;
      await settle();
      await expectLater(
          a.claim(x), throwsA(shieldError(ShieldErrorCode.notOwner)));
    });

    test('turning auto-reconnect off while connected keeps them', () async {
      final shield = build();
      final a = shield.client('a');
      final dx = shield.device(x);
      dx.setAutoReconnect(true);
      await dx.connect();
      dx.setAutoReconnect(false);
      await expectLater(
          a.claim(x), throwsA(shieldError(ShieldErrorCode.notOwner)));
    });

    test('a connect of the default client in flight is seen', () async {
      fake.connectDelay = const Duration(milliseconds: 50);
      final shield = build();
      final a = shield.client('a');
      final results = await Future.wait([
        shield.device(x).connect().then((_) => 'ok'),
        a.connect(x).then((_) => 'ok', onError: (Object e) => '$e'),
      ]);
      expect(results[0], 'ok');
      expect(results[1], contains('notOwner'));
      expect(a.owns(x), isFalse);
      expect(fake.connects.length, 1);
    });

    test("a failed connect of the default client leaves no mark", () async {
      fake.connectError = PlatformException(
          code: '${BleShieldNativeErrorCode.connectionFailed.index}');
      final shield = build();
      final a = shield.client('a');
      await expectLater(
          shield.device(x).connect(), throwsA(isA<ShieldError>()));
      fake.connectError = null;
      await a.connect(x);
      expect(a.owns(x), isTrue);
    });

    test('an owner from before keeps its device; another client does not',
        () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.connect(x);
      await shield.device(x).connect(); // already connected: no native call
      await a.connect(x);
      expect(a.owns(x), isTrue);
      await expectLater(
          b.connect(x), throwsA(shieldError(ShieldErrorCode.notOwner)));
      expect(fake.connects.length, 1);
    });

    test('a restored device is not marked: a named client may claim it',
        () async {
      final shield = build();
      final a = shield.client('a');
      fake.emitConnection(x, true);
      await settle();
      await a.claim(x);
      expect(a.owns(x), isTrue);
    });

    test('disposing the device, or the shield, drops the mark', () async {
      final shield = build();
      final a = shield.client('a');
      await shield.device(x).connect();
      await shield.device(x).dispose();
      await a.claim(x);
      expect(a.owns(x), isTrue);
    });

    test('the mark is not persisted', () async {
      final store = InMemoryDeviceOwnershipStore();
      final first = BleShield(
          platform: fake, targetPlatform: android, ownershipStore: store);
      await first.device(x).connect();
      await first.dispose();
      final second = BleShield(
          platform: fake, targetPlatform: android, ownershipStore: store);
      final a = second.client('a');
      await a.claim(x);
      expect(a.owns(x), isTrue);
    });
  });

  group('pauseGatt', () {
    // A connect that stays connecting until [connectNow] or a disconnect.
    void holdConnects(Set<String> ids) {
      fake.onConnect = (id, _) async {
        if (!ids.contains(id.toLowerCase())) {
          fake.emitConnection(id, true);
          return;
        }
        fake.states[id.toLowerCase()] = BleConnectionState.connecting;
      };
    }

    List<String> discovers() => [
          for (final c in fake.calls)
            if (c.startsWith('discover:')) c
        ];

    test("a paused client's device waits; the default client goes first",
        () async {
      final shield = build();
      final a = shield.client('a');
      await a.connect(x);
      await shield.device(y).connect();
      await a.pauseGatt();
      expect(a.isGattPaused, isTrue);

      final held = shield.device(x).discoverServices();
      await shield.device(y).discoverServices();
      await settle();
      expect(discovers(), ['discover:$y']);

      await a.resumeGatt();
      expect(a.isGattPaused, isFalse);
      await held;
      expect(discovers(), ['discover:$y', 'discover:$x']);
    });

    test("a paused client's device holds descriptor, MTU and RSSI calls",
        () async {
      fake.services[x] = [
        service('FFF0', [
          characteristic('FFF1', [CharacteristicProperty.read],
              descriptors: ['2901']),
        ]),
      ];
      final shield = build();
      final a = shield.client('a');
      final dev = await a.connect(x);
      final descriptor = (await dev.discoverServices(withDescriptors: true))
          .single
          .characteristics
          .single
          .descriptors
          .single;
      await a.pauseGatt();
      final held = Future.wait([
        dev.requestMtu(100),
        dev.readRssi(),
        descriptor.read(),
      ]);
      await settle();
      bool sent(String prefix) => fake.calls.any((c) => c.startsWith(prefix));
      expect(sent('mtu:'), isFalse);
      expect(sent('rssi:'), isFalse);
      expect(sent('readDescriptor:'), isFalse);
      await a.resumeGatt();
      await held;
      expect(sent('mtu:') && sent('rssi:') && sent('readDescriptor:'), isTrue);
    });

    fakeTest('an operation already waiting is held; the one running finishes',
        () async {
      final shield = build();
      final a = shield.client('a');
      await a.connect(x);
      await a.connect(z);
      await shield.device(y).connect();
      fake.gattDelay = const Duration(seconds: 1);
      final running = shield.device(z).discoverServices();
      await settle();
      final queued = shield.device(x).discoverServices();
      final behind = shield.device(y).discoverServices();
      await a.pauseGatt();
      await running;
      await behind;
      await wait(5000);
      expect(discovers(), ['discover:$z', 'discover:$y']);
      await a.resumeGatt();
      await queued;
      expect(discovers().last, 'discover:$x');
    });

    test(
        'a device the default client also has, or another running client, is '
        'not held', () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.connect(x);
      await shield.device(x).connect(); // the default client's too
      await a.connect(y);
      await b.connect(y);
      await a.pauseGatt();
      await shield.device(x).discoverServices();
      await shield.device(y).discoverServices();
      expect(discovers(), ['discover:$x', 'discover:$y']);

      await b.pauseGatt();
      final held = shield.device(y).disconnect(); // never held
      await held;
      expect(shield.device(y).isConnected, isFalse);
    });

    test('every owner paused holds the device; one resuming frees it',
        () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.connect(x);
      await b.connect(x);
      await a.pauseGatt();
      await b.pauseGatt();
      final held = shield.device(x).discoverServices();
      await settle();
      expect(discovers(), isEmpty);
      await b.resumeGatt();
      await held;
      expect(discovers(), ['discover:$x']);
    });

    test("the client's own connect waits, and disconnect never does", () async {
      final shield = build();
      final a = shield.client('a');
      await a.connect(x);
      await a.pauseGatt();
      await a.disconnect(x);
      expect(shield.device(x).isConnected, isFalse);

      final connecting = a.connect(y);
      await settle();
      expect(fake.connects.map((c) => c.$1), [x]);
      await a.resumeGatt();
      await connecting;
      expect(shield.device(y).isConnected, isTrue);
    });

    test('pause and resume are idempotent; dispose resumes after the owners',
        () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.connect(x);
      await b.connect(x);
      await a.resumeGatt();
      await a.pauseGatt();
      await a.pauseGatt();
      await b.pauseGatt();
      final held = shield.device(x).discoverServices();
      await settle();
      expect(discovers(), isEmpty);
      // b leaves while still paused: x keeps one owner, paused, and stays
      // held, as after b.disconnect(x).
      await b.dispose();
      await settle();
      expect(discovers(), isEmpty);
      await a.resumeGatt();
      await held;
      expect(discovers(), ['discover:$x']);
      await a.resumeGatt();
      expect(a.isGattPaused, isFalse);

      await a.pauseGatt();
      final c = shield.client('c');
      await c.connect(z);
      await c.pauseGatt();
      final heldZ = shield.device(z).discoverServices();
      await settle();
      final failed =
          expectLater(heldZ, throwsA(shieldError(ShieldErrorCode.cancelled)));
      await c.dispose();
      await failed; // failed by the dispose, never sent
      expect(discovers(), ['discover:$x']);
      expect(shield.device(z).isConnected, isFalse);
      expect(shield.clients, [a]);
    });

    test('abortConnect aborts the connect holding the lock with cancelled',
        () async {
      holdConnects({x});
      final shield = build();
      final a = shield.client('a');
      final connecting = a.connect(x);
      await settle();
      expect(fake.connects.map((c) => c.$1), [x]);
      final aborted = expectLater(
          connecting,
          throwsA(isA<ShieldError>()
              .having((e) => e.code, 'code', ShieldErrorCode.cancelled)
              .having((e) => e.client, 'client', 'a')));
      await a.pauseGatt(abortConnect: true);
      await aborted;
      expect(a.owns(x), isFalse);
      expect(fake.calls, contains('disconnect:$x'));

      // The lock is free for the default client while a stays paused.
      await shield.device(y).connect();
      expect(shield.device(y).isConnected, isTrue);

      await a.resumeGatt();
      fake.onConnect = null;
      await a.connect(x);
      expect(a.owns(x), isTrue);
    });

    test('abortConnect leaves a waiting connect held, and other clients alone',
        () async {
      holdConnects({x, y});
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      final bConnect = b.connect(x); // holds the lock
      await settle();
      final aConnect = a.connect(y); // waits
      await settle();
      await a.pauseGatt(abortConnect: true);
      expect(fake.calls.where((c) => c.startsWith('disconnect')), isEmpty);

      fake.emitConnection(x, true);
      await bConnect;
      await settle();
      expect(fake.connects.map((c) => c.$1), [x], reason: 'a is held');

      await a.resumeGatt();
      await settle();
      fake.emitConnection(y, true);
      await aConnect;
      expect(a.owns(y), isTrue);
    });

    test('a connect cancelled by disconnect still fails with connectFailed',
        () async {
      holdConnects({x});
      final shield = build();
      final a = shield.client('a');
      final connecting = a.connect(x);
      await settle();
      final aborted = expectLater(
          connecting, throwsA(shieldError(ShieldErrorCode.cancelled)));
      await a.pauseGatt(abortConnect: true);
      await aborted;
      await a.resumeGatt();
      final again = shield.device(x).connect();
      await settle();
      await shield.device(x).disconnect();
      await expectLater(
          again, throwsA(shieldError(ShieldErrorCode.connectFailed)));
    });

    test('a held connect counts as running; disconnect fails it at once',
        () async {
      final shield = build();
      final a = shield.client('a');
      await a.pauseGatt();
      final held = a.connect(x);
      final failed = expectLater(
          held, throwsA(shieldError(ShieldErrorCode.connectFailed)));
      await settle();
      await expectLater(shield.device(x).connect(),
          throwsA(shieldError(ShieldErrorCode.connectInProgress)));
      await a.disconnect(x).catchError((_) {});
      await failed;
      expect(a.owns(x), isFalse);
      expect(fake.connects, isEmpty, reason: 'it never reached the native');
      await shield.device(x).connect();
      expect(shield.device(x).isConnected, isTrue);
      await a.resumeGatt();
    });

    test(
        "a client's disconnect fails its held connect; a joined client "
        'connects on its own', () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.pauseGatt();
      final held = a.connect(x);
      final failed = expectLater(
          held, throwsA(shieldError(ShieldErrorCode.connectFailed)));
      await settle();
      final joined = b.connect(x); // waits for a's connect
      await settle();
      await a.disconnect(x); // b stays an owner
      await failed;
      await joined;
      expect(shield.device(x).isConnected, isTrue);
      expect(a.owns(x), isFalse);
      expect(b.owns(x), isTrue);
      expect(fake.connects.map((c) => c.$1), [x], reason: "only b's connect");
      await a.resumeGatt();
      await settle();
      expect(fake.connects, hasLength(1));
    });

    test('a joined client that disconnects while waiting does not connect',
        () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.pauseGatt();
      final aConnect = a.connect(x);
      final aFailed = expectLater(
          aConnect, throwsA(shieldError(ShieldErrorCode.connectFailed)));
      await settle();
      final bConnect = b.connect(x); // joins a's held connect
      final bFailed = expectLater(
          bConnect, throwsA(shieldError(ShieldErrorCode.connectFailed)));
      await settle();
      await b.disconnect(x); // a still owns it
      await a.disconnect(x);
      await aFailed;
      await bFailed;
      await a.resumeGatt();
      await settle();
      expect(fake.connects, isEmpty);
      expect(shield.device(x).isConnected, isFalse);
      expect(a.owns(x) || b.owns(x), isFalse);
    });

    test("a client's dispose and ShieldDevice.dispose fail a held connect",
        () async {
      final shield = build();
      final a = shield.client('a');
      await a.pauseGatt();
      final heldX = a.connect(x);
      final failedX = expectLater(
          heldX, throwsA(shieldError(ShieldErrorCode.connectFailed)));
      await settle();
      await shield.device(x).dispose();
      await failedX;

      final heldY = a.connect(y);
      final failedY = expectLater(
          heldY, throwsA(shieldError(ShieldErrorCode.connectFailed)));
      await settle();
      await a.dispose();
      await failedY;
      await settle();
      expect(fake.connects, isEmpty, reason: 'neither reached the native');
    });

    test('the default client marking a device frees its held operation',
        () async {
      final shield = build();
      final a = shield.client('a');
      await a.connect(x);
      await a.pauseGatt();
      final held = shield.device(x).discoverServices();
      await settle();
      expect(discovers(), isEmpty);
      await shield.device(x).connect(); // already connected: only marks
      await held;
      expect(discovers(), ['discover:$x']);
    });

    test('a running owner added by claim frees a held operation', () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.connect(x);
      await a.pauseGatt();
      final held = shield.device(x).discoverServices();
      await settle();
      expect(discovers(), isEmpty);
      await b.claim(x);
      await held;
      expect(discovers(), ['discover:$x']);
    });

    test(
        "a failed disconnect giving the default client's mark back frees a "
        'held operation', () async {
      final shield = build();
      final a = shield.client('a');
      await a.connect(x);
      await shield.device(x).connect(); // the default client's too
      await a.pauseGatt();
      fake.disconnectError = PlatformException(code: 'boom');
      final disconnecting = shield.device(x).disconnect(rearm: false);
      final queued = shield.device(x).discoverServices(); // behind it
      await expectLater(disconnecting, throwsA(isA<ShieldError>()));
      await queued;
      expect(discovers(), ['discover:$x']);
    });

    fakeTest("a paused client's auto-reconnect waits and is not aborted",
        () async {
      final shield = build();
      final a = shield.client('a');
      final dx = shield.device(x);
      dx.setAutoReconnect(true, delay: const Duration(milliseconds: 10));
      await a.connect(x);
      await a.pauseGatt(abortConnect: true);
      fake.emitConnection(x, false);
      await wait(1000);
      expect(fake.connects.where((c) => c.$2), isEmpty,
          reason: 'the attempt is held');
      expect(fake.calls.where((c) => c.startsWith('disconnect')), isEmpty);
      await a.resumeGatt();
      await wait(1000);
      expect(fake.connects.where((c) => c.$2), hasLength(1));
      expect(dx.isConnected, isTrue);
    });

    test('a held operation fails when its paused client disconnects', () async {
      final shield = build();
      final a = shield.client('a');
      await a.connect(x);
      await a.pauseGatt();
      final held = shield.device(x).discoverServices();
      await settle();
      final disconnected = a.disconnect(x);
      await expectLater(
          held,
          throwsA(isA<ShieldError>()
              .having((e) => e.code, 'code', ShieldErrorCode.cancelled)
              .having((e) => e.client, 'client', 'a')));
      await disconnected;
      expect(discovers(), isEmpty);
      expect(fake.calls, contains('disconnect:$x'));
    });

    test("a held write never reaches the device its paused client leaves",
        () async {
      fake.services[x] = [
        service('FFF0', [
          characteristic('FFF1', [CharacteristicProperty.write]),
        ]),
      ];
      final shield = build();
      final a = shield.client('a');
      final dev = await a.connect(x);
      final c = (await dev.discoverServices()).single.characteristics.single;
      await a.pauseGatt();
      final held = c.write([1, 2, 3]);
      await settle();
      final failed =
          expectLater(held, throwsA(shieldError(ShieldErrorCode.cancelled)));
      await a.disconnect(x);
      await failed;
      expect(fake.calls.where((c) => c.startsWith('write:')), isEmpty);
      expect(dev.isConnected, isFalse);
    });

    test('a device left to other paused owners stays held', () async {
      final shield = build();
      final a = shield.client('a');
      final b = shield.client('b');
      await a.connect(x);
      await b.connect(x);
      await a.pauseGatt();
      await b.pauseGatt();
      final held = shield.device(x).discoverServices();
      await settle();
      await a.disconnect(x);
      await settle();
      expect(discovers(), isEmpty, reason: 'b still owns x, paused');
      expect(shield.device(x).isConnected, isTrue);
      await b.resumeGatt();
      await held;
      expect(discovers(), ['discover:$x']);
    });

    test("only the left device's held operations fail", () async {
      final shield = build();
      final a = shield.client('a');
      await a.connect(x);
      await a.connect(y);
      await a.pauseGatt();
      final onX = shield.device(x).discoverServices();
      final onY = shield.device(y).discoverServices();
      await settle();
      final failed =
          expectLater(onX, throwsA(shieldError(ShieldErrorCode.cancelled)));
      await a.disconnect(x);
      await failed;
      await settle();
      expect(discovers(), isEmpty, reason: 'y is still held');
      await a.resumeGatt();
      await onY;
      expect(discovers(), ['discover:$y']);
    });

    fakeTest('the operation holding the lock finishes before the disconnect',
        () async {
      final shield = build();
      final a = shield.client('a');
      await a.connect(x);
      fake.gattDelay = const Duration(seconds: 1);
      final running = shield.device(x).discoverServices();
      await settle();
      await a.pauseGatt();
      final queued = shield.device(x).readRssi();
      await settle();
      final failed =
          expectLater(queued, throwsA(shieldError(ShieldErrorCode.cancelled)));
      final disconnecting = a.disconnect(x);
      await failed;
      expect(fake.calls.where((c) => c.startsWith('disconnect:')), isEmpty,
          reason: 'waits for the running operation');
      await wait(2000);
      await running;
      await disconnecting;
      expect(discovers(), ['discover:$x']);
      expect(fake.calls.where((c) => c.startsWith('rssi:')), isEmpty);
      expect(fake.calls.last, 'disconnect:$x');
    });

    test(
        'a failed disconnect keeps the ownership; the held operation stays '
        'failed', () async {
      final shield = build();
      final a = shield.client('a');
      await a.connect(x);
      await a.pauseGatt();
      final held = shield.device(x).discoverServices();
      await settle();
      final failed =
          expectLater(held, throwsA(shieldError(ShieldErrorCode.cancelled)));
      fake.disconnectError = PlatformException(code: 'boom');
      await expectLater(a.disconnect(x), throwsA(isA<ShieldError>()));
      await failed;
      expect(a.owns(x), isTrue);
      fake.disconnectError = null;
      final next = shield.device(x).discoverServices();
      await settle();
      expect(discovers(), isEmpty, reason: 'held again: a owns x, paused');
      await a.resumeGatt();
      await next;
      expect(discovers(), ['discover:$x']);
    });

    fakeTest(
        "a held auto-reconnect attempt follows disconnect's rearm, not the "
        'withdraw', () async {
      final shield = build();
      final a = shield.client('a');
      final dx = shield.device(x);
      dx.setAutoReconnect(true, delay: const Duration(milliseconds: 10));
      await a.connect(x);
      final b = shield.client('b');
      final dy = shield.device(y);
      dy.setAutoReconnect(true, delay: const Duration(milliseconds: 10));
      await b.connect(y);
      await a.pauseGatt();
      await b.pauseGatt();
      fake.emitConnection(x, false);
      fake.emitConnection(y, false);
      await wait(1000);
      expect(fake.connects.where((c) => c.$2), isEmpty,
          reason: 'both attempts are held');

      // Default rearm on a dropped device: the link-loss attempt runs.
      await a.disconnect(x);
      await wait(1000);
      expect(fake.connects.where((c) => c.$2).map((c) => c.$1), [x]);

      // rearm: false cancels it before it runs.
      await b.disconnect(y, rearm: false);
      await wait(1000);
      expect(fake.connects.where((c) => c.$2).map((c) => c.$1), [x]);
    });

    test('a held operation fails when its paused client is disposed', () async {
      final shield = build();
      final a = shield.client('a');
      await a.connect(x);
      await a.pauseGatt();
      final held = shield.device(x).discoverServices();
      await settle();
      final disposed = a.dispose();
      await expectLater(
          held,
          throwsA(isA<ShieldError>()
              .having((e) => e.code, 'code', ShieldErrorCode.cancelled)
              .having((e) => e.client, 'client', 'a')));
      await disposed;
      expect(discovers(), isEmpty);
      expect(fake.calls, contains('disconnect:$x'));
    });
  });

  group('dispose with queued GATT operations', () {
    List<String> rssis() => [
          for (final c in fake.calls)
            if (c.startsWith('rssi:')) c
        ];

    final disposed = isA<ShieldError>()
        .having((e) => e.code, 'code', ShieldErrorCode.invalidArgument)
        .having((e) => e.message, 'message', contains('disposed'));

    test('ShieldDevice.dispose fails a held operation of the device', () async {
      final shield = build();
      final a = shield.client('a');
      await a.connect(x);
      await a.pauseGatt();
      final held = shield.device(x).readRssi();
      await settle();
      final failed = expectLater(held, throwsA(disposed));
      await shield.device(x).dispose();
      await a.resumeGatt();
      await failed;
      await settle();
      expect(rssis(), isEmpty);
    });

    fakeTest('ShieldDevice.dispose fails an operation waiting behind another',
        () async {
      final shield = build();
      await shield.device(x).connect();
      await shield.device(y).connect();
      fake.gattDelay = const Duration(seconds: 1);
      final running = shield.device(y).readRssi();
      await settle();
      final waiting = shield.device(x).readRssi();
      final failed = expectLater(waiting, throwsA(disposed));
      await shield.device(x).dispose();
      await failed;
      await wait(2000);
      await running; // another device's operation is not touched
      expect(rssis(), ['rssi:$y']);
    });

    fakeTest(
        "ShieldDevice.dispose lets the device's running operation finish; a "
        'new instance works', () async {
      final shield = build();
      final old = shield.device(x);
      await old.connect();
      fake.gattDelay = const Duration(seconds: 1);
      final running = old.readRssi();
      await settle();
      final behind = old.readRssi();
      final failed = expectLater(behind, throwsA(disposed));
      await old.dispose();
      await failed;
      await wait(2000);
      expect(await running, -50);
      expect(rssis(), ['rssi:$x']);

      final fresh = shield.device(x);
      expect(fresh, isNot(same(old)));
      expect(fresh.isConnected, isTrue);
      final read = fresh.readRssi();
      await wait(2000);
      expect(await read, -50);
      expect(rssis(), ['rssi:$x', 'rssi:$x']);
    });

    test('BleShield.dispose fails a held operation', () async {
      final shield = build();
      final a = shield.client('a');
      await a.connect(x);
      await a.pauseGatt();
      final held = shield.device(x).readRssi();
      await settle();
      final failed = expectLater(held, throwsA(disposed));
      await shield.dispose();
      await failed;
      await settle();
      expect(rssis(), isEmpty);
    });

    test(
        'BleShield.dispose with a named client: nothing queued runs while the '
        'teardown yields', () async {
      final shield = build();
      final a = shield.client('a');
      await a.connect(z);
      await shield.device(x).connect();
      // No await in between. z's operation is handed the lock at once, but its
      // body only runs in a microtask; x's waits behind it. Before the fix,
      // the client's teardown yielded first: z's ran, then handed the lock to
      // x's, and both reached the native layer.
      final granted = shield.device(z).readRssi();
      final waiting = shield.device(x).readRssi(); // not held: just queued
      final failed = Future.wait([
        expectLater(granted, throwsA(disposed)), // the body's own check
        expectLater(waiting, throwsA(disposed)), // taken out of the queue
      ]);
      await shield.dispose();
      await failed;
      await settle();
      expect(rssis(), isEmpty);
    });

    fakeTest('BleShield.dispose fails the operations waiting on every device',
        () async {
      final shield = build();
      await shield.device(x).connect();
      await shield.device(y).connect();
      await shield.device(z).connect();
      fake.gattDelay = const Duration(seconds: 1);
      final running = shield.device(z).readRssi();
      await settle();
      final onX = shield.device(x).readRssi();
      final onY = shield.device(y).readRssi();
      final failed = Future.wait([
        expectLater(onX, throwsA(disposed)),
        expectLater(onY, throwsA(disposed)),
      ]);
      // Not awaited: its stream cancels complete in the root zone, which fake
      // time never drains (see fakeTest); the real-time tests await it. Its
      // error, if any, is still checked.
      Object? disposeError;
      unawaited(shield.dispose().catchError((Object e) {
        disposeError = e;
      }));
      await failed;
      await wait(2000);
      await running; // the one holding the lock finishes
      expect(rssis(), ['rssi:$z']);
      expect(disposeError, isNull);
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
