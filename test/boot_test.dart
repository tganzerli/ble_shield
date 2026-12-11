import 'dart:async';

import 'package:ble_shield/ble_shield.dart';
import 'package:ble_shield/testing.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_platform.dart';
import 'support/helpers.dart';

const x = 'aa:00:00:00:00:01';
const y = 'aa:00:00:00:00:02';
const z = 'aa:00:00:00:00:03';
const svc = '0000fff0-0000-1000-8000-00805f9b34fb';

void main() {
  late FakeBlePlatform fake;

  setUp(() => fake = FakeBlePlatform());

  group('construction is inert (risk 6: eager singletons)', () {
    test('the constructor makes no platform call and installs nothing', () {
      var configured = 0;
      BleShield(
        platform: fake,
        targetPlatform: iOS,
        restorationConfigurator: (_) async => ++configured > 0,
      );
      expect(fake.calls, isEmpty);
      expect(fake.onConnectionChange, isNull,
          reason:
              'the platform instance was not even handed to the native layer');
      expect(configured, 0);
    });

    test('device() installs listeners but makes no native call', () {
      final shield = BleShield(platform: fake, targetPlatform: iOS);
      shield.device(x);
      expect(fake.calls, isEmpty);
      expect(fake.onConnectionChange, isNotNull);
    });
  });

  group('configureRestoration', () {
    test('listener installed first, then configure, then the first native call',
        () async {
      final order = <String>[];
      final shield = BleShield(
        platform: fake,
        targetPlatform: iOS,
        restorationConfigurator: (id) async {
          order.add('configure:$id');
          expect(fake.onConnectionChange, isNotNull,
              reason: 'restoration events may arrive while the manager is '
                  'created');
          expect(fake.calls, isEmpty,
              reason: 'nothing may create the manager before configure');
          return true;
        },
      );
      expect(await shield.configureRestoration('app.central'), isTrue);
      await settle();
      expect(order, ['configure:app.central']);
      expect(fake.calls.first, 'getAvailability');
    });

    test('a peripheral restored during configure is captured and persisted',
        () async {
      final store = InMemoryRestoredIdStore();
      final shield = BleShield(
        platform: fake,
        targetPlatform: iOS,
        restoredIdStore: store,
        restorationConfigurator: (_) async {
          fake.emitConnection('AA:00:00:00:00:01', true); // willRestoreState
          return true;
        },
      );
      await shield.configureRestoration('app.central');
      await settle();
      expect(shield.restoredIds, {x});
      expect(await store.load(), {x});
      expect(shield.device(x).isConnected, isTrue,
          reason: 'a device created after the event starts connected');
    });

    test(
        'granted: resolves after the first adapter state, with a peripheral '
        'restored after the native call already in restoredDevices', () async {
      final gate = Completer<void>();
      fake.availabilityGate = gate.future;
      final shield = BleShield(
          platform: fake,
          targetPlatform: iOS,
          restorationConfigurator: (_) async => true);
      var resolved = false;
      final call = shield
          .configureRestoration('app.central')
          .then((granted) => resolved = granted);
      await settle();
      expect(resolved, isFalse,
          reason: 'the adapter has not answered: iOS may still be about to '
              'hand over restored peripherals');

      // iOS order: willRestoreState, then the first centralManagerDidUpdateState.
      fake.emitConnection('AA:00:00:00:00:01', true);
      gate.complete();
      await call;
      expect(resolved, isTrue);
      expect(shield.restoredIds, {x});
      final restored = await shield.restoredDevices();
      expect(restored.map((d) => d.remoteId), [x]);
      expect(restored.single.isConnected, isTrue);
    });

    fakeTest(
        'granted: resolves after adapterStateTimeout if the adapter never '
        'answers', () async {
      fake.availabilityGate = Completer<void>().future; // never answers
      final shield = BleShield(
          platform: fake,
          targetPlatform: iOS,
          adapterStateTimeout: const Duration(milliseconds: 50),
          restorationConfigurator: (_) async => true);
      bool? granted;
      unawaited(shield.configureRestoration('app.central').then((g) {
        granted = g;
      }));
      await settle();
      expect(granted, isNull);
      await wait(80);
      await settle();
      expect(granted, isTrue);
    });

    test(
        'granted without Bluetooth permission (first launch, prompt on screen): '
        'resolves without waiting for the adapter', () async {
      fake.availabilityGate = Completer<void>().future; // held by the prompt
      fake.permissionsGranted = false;
      final shield = BleShield(
          platform: fake,
          targetPlatform: iOS,
          restorationConfigurator: (_) async => true);
      bool? granted;
      unawaited(shield.configureRestoration('app.central').then((g) {
        granted = g;
      }));
      await settle();
      expect(granted, isTrue,
          reason: 'must not hold main() for adapterStateTimeout behind the '
              'permission prompt');
    });

    test('not granted: resolves without waiting for the adapter', () async {
      fake.availabilityGate = Completer<void>().future; // never answers
      final shield = BleShield(
          platform: fake,
          targetPlatform: iOS,
          restorationConfigurator: (_) async => false);
      bool? granted;
      unawaited(shield.configureRestoration('app.central').then((g) {
        granted = g;
      }));
      await settle();
      expect(granted, isFalse);
    });

    test('not granted is returned as false', () async {
      final shield = BleShield(
          platform: fake,
          targetPlatform: iOS,
          restorationConfigurator: (_) async => false);
      expect(await shield.configureRestoration('app.central'), isFalse);
    });

    for (final target in [android, macOS]) {
      test('off iOS ($target): false, without calling the configurator',
          () async {
        var called = false;
        final shield = BleShield(
            platform: fake,
            targetPlatform: target,
            restorationConfigurator: (_) async => called = true);
        expect(await shield.configureRestoration('app.central'), isFalse);
        expect(called, isFalse);
        expect(fake.calls, isEmpty);
      });
    }

    test('an invalid identifier is a typed error', () async {
      final shield = BleShield(
          platform: fake,
          targetPlatform: iOS,
          restorationConfigurator: (id) async =>
              throw ArgumentError.value(id, 'restorationIdentifier'));
      await expectLater(shield.configureRestoration(' '),
          throwsA(shieldError(ShieldErrorCode.invalidArgument)));
    });
  });

  group('restored ids', () {
    test('connections ble_shield started are not "restored"', () async {
      final shield = BleShield(platform: fake, targetPlatform: iOS);
      await shield.device(x).connect();
      expect(shield.restoredIds, isEmpty);
    });

    // The native connect only returns on its own "connected" event, which
    // reaches the shield first; what can come after is the same link
    // reported again (connection events are not deduplicated).
    for (final target in [android, iOS]) {
      test(
          '$target: a "connected" repeated after connect returns is not '
          '"restored"', () async {
        final store = InMemoryRestoredIdStore();
        final shield = BleShield(
            platform: fake, targetPlatform: target, restoredIdStore: store);
        await shield.device(x).connect();
        fake.emitConnection(x, true); // the same link, reported again
        await settle();
        expect(shield.restoredIds, isEmpty);
        expect(await store.load(), isEmpty);
        expect(shield.device(x).isConnected, isTrue);
      });
    }

    test(
        'iOS: a restored device returned connected and then forgotten is not '
        'marked again by the same link reported again', () async {
      final store = InMemoryRestoredIdStore();
      await store.save({x});
      fake.states[x] = BleConnectionState.connected;
      final shield = BleShield(
          platform: fake, targetPlatform: iOS, restoredIdStore: store);
      final restored = await shield.restoredDevices();
      expect(restored.single.isConnected, isTrue,
          reason: 'Apple re-adopts it natively: the link is usable');
      expect(shield.restoredIds, {x});
      await shield.forgetRestoredId(x);
      fake.emitConnection(x, true); // the adopted link, reported again
      await settle();
      expect(shield.restoredIds, isEmpty);
      expect(await store.load(), isEmpty);
    });

    test('a connected event for a device that is not connected is "restored"',
        () async {
      final shield = BleShield(platform: fake, targetPlatform: iOS);
      final d = shield.device(x); // an instance, but no connect
      fake.emitConnection(x, true);
      await settle();
      expect(shield.restoredIds, {x});
      expect(d.isConnected, isTrue);
    });

    test(
        'a connected event for a device only seen through systemDevices is '
        '"restored"', () async {
      fake.systemDevices = [
        BleDevice(deviceId: x, name: null, services: const []),
      ];
      final shield = BleShield(platform: fake, targetPlatform: android);
      final found = await shield.systemDevices(withServices: const []);
      expect(found.single.isConnected, isTrue,
          reason: 'connected per the OS, without a GATT client of this engine');
      fake.emitConnection(x, true);
      await settle();
      expect(shield.restoredIds, {x});
    });

    test('persisted ids are hydrated with their current state on next launch',
        () async {
      final store = InMemoryRestoredIdStore();
      await store.save({x, y});
      fake.states[x] = BleConnectionState.connected;
      final shield = BleShield(
          platform: fake, targetPlatform: iOS, restoredIdStore: store);
      final devices = await shield.restoredDevices();
      final byId = {for (final d in devices) d.remoteId: d};
      expect(byId.keys.toSet(), {x, y});
      expect(byId[x]!.isConnected, isTrue);
      expect(byId[y]!.isConnected, isFalse,
          reason: 'returned so the app can turn auto-reconnect on');
      await shield.forgetRestoredId(y);
      expect(await store.load(), {x});
    });
  });

  group('systemDevices', () {
    BleDevice sys(String id, [List<String> services = const []]) =>
        BleDevice(deviceId: id, name: null, services: services);

    test(
        'Android: withServices is not passed to the platform; filtered in Dart',
        () async {
      fake.systemDevices = [sys(x), sys(y), sys(z)];
      final shield = BleShield(platform: fake, targetPlatform: android);
      // What ble_shield knows from advertisements: y offers svc, z does not.
      await shield.startScan();
      fake.advertise(y, services: ['FFF0']);
      fake.advertise(z, services: ['180D']);
      await settle();
      await shield.stopScan();

      final found = await shield.systemDevices(withServices: ['FFF0']);
      expect(fake.systemDevicesArgs.single, isNull);
      expect(found.map((d) => d.remoteId).toSet(), {x, y},
          reason: 'x has unknown services (kept); z offers others (dropped)');
      expect(found.every((d) => d.isConnected), isTrue);
    });

    test('Apple: withServices goes to the platform, canonicalised', () async {
      fake.systemDevices = [
        sys(x, ['FFF0'])
      ];
      final shield = BleShield(platform: fake, targetPlatform: iOS);
      final found = await shield.systemDevices(withServices: ['fff0']);
      expect(fake.systemDevicesArgs.single, [svc]);
      expect(found.single.remoteId, x);
    });

    test('connect attaches this engine to an already connected system device',
        () async {
      fake.systemDevices = [sys(x)];
      final shield = BleShield(platform: fake, targetPlatform: android);
      final d = (await shield.systemDevices(withServices: [svc])).single;
      expect(d.isConnected, isTrue);
      await d.connect();
      expect(fake.connects, [(x, false)]);
      await d.connect();
      expect(fake.connects, hasLength(1));
    });
  });
}
