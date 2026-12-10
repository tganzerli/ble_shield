import 'dart:typed_data';

import 'package:ble_shield/ble_shield.dart';
import 'package:ble_shield/src/native/utils/cache_handler.dart';
import 'package:ble_shield/testing.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_platform.dart';
import 'support/helpers.dart';

// A device that repeats UUIDs.
//
//   service S #10
//     characteristic C #11  (descriptors D #0, D #1)
//     characteristic C #12
//     characteristic U #13
//   service S #20
//     characteristic C #21
const a = 'aa:00:00:00:00:01';
const s = 'a4d00001-0000-4000-8000-00000000a400';
const c = 'a4d00002-0000-4000-8000-00000000a400';
const u = 'a4d00003-0000-4000-8000-00000000a400';
const d = '00002901-0000-1000-8000-00805f9b34fb';

const rw = [
  CharacteristicProperty.read,
  CharacteristicProperty.write,
  CharacteristicProperty.notify,
];

/// GATT of the bench, with the instance ids shifted by [shift] (a new
/// connection may report other ids for the same attributes).
List<BleService> duplicated({int shift = 0, bool withSecondC = true}) => [
      BleService(
        s,
        [
          BleCharacteristic(
              c,
              rw,
              [
                BleDescriptor(d, instanceId: 0),
                BleDescriptor(d, instanceId: 1),
              ],
              instanceId: 11 + shift),
          if (withSecondC)
            BleCharacteristic(c, rw, const [], instanceId: 12 + shift),
          BleCharacteristic(u, const [CharacteristicProperty.read], const [],
              instanceId: 13 + shift),
        ],
        instanceId: 10 + shift,
      ),
      BleService(
        s,
        [BleCharacteristic(c, rw, const [], instanceId: 21 + shift)],
        instanceId: 20 + shift,
      ),
    ];

/// A platform with instance ids: it records the [BleAttributeRef] of every
/// `…Of` call and answers reads with the ids it was given.
class InstanceFake extends FakeBlePlatform {
  bool supported = true;
  final List<(String, BleAttributeRef)> refs = [];

  @override
  bool get supportsAttributeInstanceIds => supported;

  String _label(BleAttributeRef ref) => '${ref.serviceInstanceId}/'
      '${ref.characteristicInstanceId}'
      '${ref.descriptor == null ? '' : '/${ref.descriptorInstanceId}'}';

  @override
  Future<Uint8List> readValueOf(String deviceId, BleAttributeRef ref,
      {Duration? timeout}) async {
    refs.add(('read', ref));
    return Uint8List.fromList(_label(ref).codeUnits);
  }

  @override
  Future<void> writeValueOf(String deviceId, BleAttributeRef ref,
      Uint8List value, BleOutputProperty bleOutputProperty) async {
    refs.add(('write', ref));
  }

  @override
  Future<void> setNotifiableOf(String deviceId, BleAttributeRef ref,
      BleInputProperty bleInputProperty) async {
    refs.add(('notify:${bleInputProperty.name}', ref));
  }

  @override
  Future<Uint8List> readDescriptorValueOf(String deviceId, BleAttributeRef ref,
      {Duration? timeout}) async {
    refs.add(('readDescriptor', ref));
    return Uint8List.fromList(_label(ref).codeUnits);
  }

  @override
  Future<void> writeDescriptorValueOf(
      String deviceId, BleAttributeRef ref, Uint8List value) async {
    refs.add(('writeDescriptor', ref));
  }

  void emit(String characteristic, List<int> value,
          {String? service, int? serviceInstanceId, int? instanceId}) =>
      updateAttributeValue(BleCharacteristicValue(
        deviceId: a,
        characteristicId: characteristic,
        value: Uint8List.fromList(value),
        serviceId: service,
        serviceInstanceId: serviceInstanceId,
        characteristicInstanceId: instanceId,
      ));
}

void main() {
  late InstanceFake fake;
  late BleShield shield;

  setUp(() {
    fake = InstanceFake();
    fake.services[a] = duplicated();
    shield = BleShield(platform: fake, targetPlatform: android);
  });

  int discovers() => fake.calls.where((call) => call == 'discover:$a').length;

  /// S1C1, S1C2, S1U, S2C1 of the current discovery.
  Future<List<ShieldCharacteristic>> handles(
      {bool withDescriptors = false}) async {
    final device = shield.device(a);
    if (!device.isConnected) await device.connect();
    final services =
        await device.discoverServices(withDescriptors: withDescriptors);
    return [for (final x in services) ...x.characteristics];
  }

  String text(List<int> bytes) => String.fromCharCodes(bytes);

  group('discovery', () {
    test('exposes the instance ids of services, characteristics, descriptors',
        () async {
      final device = shield.device(a);
      await device.connect();
      final services = await device.discoverServices(withDescriptors: true);
      expect(services.map((x) => x.instanceId), [10, 20]);
      final [s1c1, s1c2, s1u] = services[0].characteristics;
      expect([s1c1.instanceId, s1c2.instanceId, s1u.instanceId], [11, 12, 13]);
      expect(s1c2.serviceInstanceId, 10);
      expect(services[1].characteristics.single.serviceInstanceId, 20);
      expect(s1c1.descriptors.map((x) => x.instanceId), [0, 1]);
    });

    test('without ids from the platform, instanceId is null', () async {
      fake.services[a] = [
        BleService(s, [BleCharacteristic(c, rw, const [])]),
      ];
      final [only] = await handles();
      expect(only.instanceId, isNull);
      expect(only.serviceInstanceId, isNull);
    });
  });

  group('operations reach their own attribute', () {
    test('read, write and setNotify send the ids of each duplicate', () async {
      final [s1c1, s1c2, s1u, s2c1] = await handles();

      expect(text(await s1c1.read()), '10/11');
      expect(text(await s1c2.read()), '10/12');
      expect(text(await s1u.read()), '10/13');
      expect(text(await s2c1.read()), '20/21');

      await s1c2.write([1]);
      await s2c1.setNotify(true);
      expect(fake.refs.skip(4).map((r) => (r.$1, _ids(r.$2))), [
        ('write', (10, 12)),
        ('notify:notification', (20, 21)),
      ]);
    });

    test('isNotifying is per instance', () async {
      final [s1c1, s1c2, _, s2c1] = await handles();
      await s1c2.setNotify(true);
      expect(s1c2.isNotifying, isTrue);
      expect(s1c1.isNotifying, isFalse);
      expect(s2c1.isNotifying, isFalse);
      await s1c2.setNotify(false);
      expect(s1c2.isNotifying, isFalse);
      expect(fake.refs.last.$1, 'notify:disabled');
      expect(_ids(fake.refs.last.$2), (10, 12));
    });

    test('descriptors that share a UUID send their own index', () async {
      final [s1c1, ...] = await handles(withDescriptors: true);
      final [d1, d2] = s1c1.descriptors;
      expect(text(await d1.read()), '10/11/0');
      expect(text(await d2.read()), '10/11/1');
      await d2.write([1]);
      expect(fake.refs.last.$1, 'writeDescriptor');
      expect(fake.refs.last.$2.descriptorInstanceId, 1);
    });
  });

  group('onValueReceived', () {
    test('values with ids reach only their own characteristic', () async {
      final [s1c1, s1c2, _, s2c1] = await handles();
      final got = <String, List<String>>{'s1c1': [], 's1c2': [], 's2c1': []};
      final subs = [
        s1c1.onValueReceived.listen((v) => got['s1c1']!.add(text(v))),
        s1c2.onValueReceived.listen((v) => got['s1c2']!.add(text(v))),
        s2c1.onValueReceived.listen((v) => got['s2c1']!.add(text(v))),
      ];

      fake.emit(c, 'x'.codeUnits,
          service: s, serviceInstanceId: 10, instanceId: 12);
      fake.emit(c, 'y'.codeUnits,
          service: s, serviceInstanceId: 20, instanceId: 21);
      await settle();
      expect(got, {
        's1c1': <String>[],
        's1c2': ['x'],
        's2c1': ['y'],
      });
      for (final sub in subs) {
        await sub.cancel();
      }
    });

    test('a value without ids (Windows, Linux) reaches every match', () async {
      final [s1c1, s1c2, ...] = await handles();
      final got = <String>[];
      final subs = [
        s1c1.onValueReceived.listen((v) => got.add('1:${text(v)}')),
        s1c2.onValueReceived.listen((v) => got.add('2:${text(v)}')),
      ];
      fake.emit(c, 'z'.codeUnits);
      await settle();
      expect(got, unorderedEquals(['1:z', '2:z']));
      for (final sub in subs) {
        await sub.cancel();
      }
    });

    test('a value of another service UUID is not ours', () async {
      final [s1c1, ...] = await handles();
      final got = <List<int>>[];
      final sub = s1c1.onValueReceived.listen(got.add);
      fake.emit(c, [1], service: '0000fff0-0000-1000-8000-00805f9b34fb');
      await settle();
      expect(got, isEmpty);
      await sub.cancel();
    });
  });

  group('across connections', () {
    test('an old handle re-resolves by position to the new ids', () async {
      final [_, oldS1c2, ...] = await handles();
      final device = shield.device(a);
      await device.disconnect();
      fake.services[a] = duplicated(shift: 100);
      await device.connect();
      await device.discoverServices();

      expect(text(await oldS1c2.read()), '110/112');
    });

    test(
        'an ambiguous handle discovers on demand when the new connection '
        'has not', () async {
      final [_, oldS1c2, ...] = await handles();
      final device = shield.device(a);
      await device.disconnect();
      fake.services[a] = duplicated(shift: 100);
      await device.connect();
      expect(discovers(), 1);

      expect(text(await oldS1c2.read()), '110/112');
      expect(discovers(), 2);
    });

    // Found on a device bench: an old handle with a unique path used to go by
    // UUID to a native side that had discovered nothing in this connection,
    // and failed with characteristicNotFound.
    test('a unique handle discovers after a reconnection without discovery',
        () async {
      fake.services[a] = [
        ...duplicated(),
        BleService('0000fff0-0000-1000-8000-00805f9b34fb',
            [BleCharacteristic(u, rw, const [], instanceId: 31)],
            instanceId: 30),
      ];
      final unique = (await handles()).last;
      final device = shield.device(a);
      await device.disconnect();
      await device.connect();

      fake.services[a] = [
        ...duplicated(shift: 100),
        BleService('0000fff0-0000-1000-8000-00805f9b34fb',
            [BleCharacteristic(u, rw, const [], instanceId: 131)],
            instanceId: 130),
      ];
      await device.connect();

      expect(text(await unique.read()), '130/131');
      expect(discovers(), 2);
    });

    test('a unique descriptor discovers with descriptors after a reconnection',
        () async {
      fake.services[a] = [
        BleService(
            s,
            [
              BleCharacteristic(c, rw, [BleDescriptor(d, instanceId: 0)],
                  instanceId: 2),
            ],
            instanceId: 1),
      ];
      final [only] = await handles(withDescriptors: true);
      final oldD = only.descriptors.single;
      final device = shield.device(a);
      await device.disconnect();
      await device.connect();
      await device.discoverServices(); // without descriptors

      expect(text(await oldD.read()), '1/2/0');
      expect(fake.discoverModes, [true, false, true]);
    });

    test('a handle under a repeated service UUID is ambiguous too', () async {
      final [_, _, oldS1u, _] = await handles();
      final device = shield.device(a);
      await device.disconnect();
      await device.connect();

      expect(text(await oldS1u.read()), '10/13');
      expect(discovers(), 2);
    });

    // Found on the bench: the native "connected" event may arrive after
    // connect() returned. It must not count as a new connection, or a
    // discovery running across it is thrown away and old handles find no
    // services to re-resolve in.
    test('a late "connected" event does not start a new connection', () async {
      final [_, oldS1c2, ...] = await handles();
      final device = shield.device(a);
      await device.disconnect();
      fake.services[a] = duplicated(shift: 100);
      await device.connect();
      final discovery = device.discoverServices();
      fake.emitConnection(a, true);
      await discovery;

      expect(text(await oldS1c2.read()), '110/112');
      expect(discovers(), 2);
    });

    test('a position the device no longer has: characteristicNotFound',
        () async {
      final [_, oldS1c2, ...] = await handles();
      final device = shield.device(a);
      await device.disconnect();
      fake.services[a] = duplicated(withSecondC: false);
      await device.connect();
      await device.discoverServices();

      await expectLater(oldS1c2.read(),
          throwsA(shieldError(ShieldErrorCode.characteristicNotFound)));
    });

    test('values after a reconnection match the re-resolved ids', () async {
      final [_, oldS1c2, ...] = await handles();
      final device = shield.device(a);
      await device.disconnect();
      fake.services[a] = duplicated(shift: 100);
      await device.connect();
      await device.discoverServices();
      final got = <List<int>>[];
      final sub = oldS1c2.onValueReceived.listen(got.add);

      fake.emit(c, [1], service: s, serviceInstanceId: 110, instanceId: 111);
      fake.emit(c, [2], service: s, serviceInstanceId: 110, instanceId: 112);
      await settle();
      expect(got, [
        [2]
      ]);
      await sub.cancel();
    });

    test('an old descriptor re-resolves, rediscovering with descriptors',
        () async {
      final [s1c1, ...] = await handles(withDescriptors: true);
      final oldD2 = s1c1.descriptors[1];
      final device = shield.device(a);
      await device.disconnect();
      fake.services[a] = duplicated(shift: 100);
      await device.connect();
      await device.discoverServices(); // without descriptors

      expect(text(await oldD2.read()), '110/111/1');
      expect(fake.discoverModes, [true, false, true]);
    });
    test(
        'a repeated descriptor under a unique characteristic re-resolves '
        'after a reconnection without discovery', () async {
      fake.services[a] = [
        BleService(
            s,
            [
              BleCharacteristic(
                  c,
                  rw,
                  [
                    BleDescriptor(d, instanceId: 0),
                    BleDescriptor(d, instanceId: 1),
                  ],
                  instanceId: 2),
            ],
            instanceId: 1),
      ];
      final [only] = await handles(withDescriptors: true);
      final oldD2 = only.descriptors[1];
      final device = shield.device(a);
      await device.disconnect();
      await device.connect();

      expect(text(await oldD2.read()), '1/2/1');
      expect(fake.discoverModes, [true, true]);
    });
  });

  group('values longer than an attribute', () {
    test('a write over 512 bytes throws invalidArgument and sends nothing',
        () async {
      final [s1c1, ...] = await handles(withDescriptors: true);
      await expectLater(s1c1.write(List.filled(513, 0)),
          throwsA(shieldError(ShieldErrorCode.invalidArgument)));
      await expectLater(s1c1.write(List.filled(513, 0), withoutResponse: true),
          throwsA(shieldError(ShieldErrorCode.invalidArgument)));
      await expectLater(s1c1.descriptors.first.write(List.filled(513, 0)),
          throwsA(shieldError(ShieldErrorCode.invalidArgument)));
      expect(fake.refs, isEmpty);

      await s1c1.write(List.filled(512, 0));
      await s1c1.descriptors.first.write(List.filled(512, 0));
      expect(fake.refs.map((r) => r.$1), ['write', 'writeDescriptor']);
    });
  });

  group('platform without instance ids', () {
    setUp(() => fake.supported = false);

    test('an operation on a repeated UUID throws unsupported', () async {
      final [s1c1, s1c2, _, s2c1] = await handles();
      for (final ShieldCharacteristic h in [s1c1, s1c2, s2c1]) {
        await expectLater(
            h.read(), throwsA(shieldError(ShieldErrorCode.unsupported)));
      }
      await expectLater(
          s1c2.write([1]), throwsA(shieldError(ShieldErrorCode.unsupported)));
      await expectLater(s1c2.setNotify(true),
          throwsA(shieldError(ShieldErrorCode.unsupported)));
      expect(fake.refs, isEmpty, reason: 'nothing reaches the platform');
    });

    test('a unique UUID still works, by UUID', () async {
      final [_, _, s1u, _] = await handles();
      // The service UUID is repeated: the path is ambiguous.
      await expectLater(
          s1u.read(), throwsA(shieldError(ShieldErrorCode.unsupported)));

      fake.services[a] = [
        BleService(s, [BleCharacteristic(u, rw, const [])]),
      ];
      final device = shield.device(a);
      await device.disconnect();
      await device.connect();
      final [only] = (await device.discoverServices()).single.characteristics;
      await only.read();
      expect(fake.refs.last.$2.hasInstanceIds, isFalse);

      // Reconnected without a discovery, the handle discovers first.
      await device.disconnect();
      await device.connect();
      await only.read();
      expect(discovers(), 3);
      expect(fake.refs.last.$2.hasInstanceIds, isFalse);
    });

    test('a repeated descriptor UUID throws unsupported', () async {
      fake.services[a] = [
        BleService(s, [
          BleCharacteristic(c, rw, [BleDescriptor(d), BleDescriptor(d)]),
        ]),
      ];
      final [only] = await handles(withDescriptors: true);
      await expectLater(only.descriptors[1].read(),
          throwsA(shieldError(ShieldErrorCode.unsupported)));
    });
  });

  group('platform interface defaults', () {
    test('the …Of methods fall back to the UUID methods', () async {
      final plain = FakeBlePlatform();
      const ref = BleAttributeRef(
        service: s,
        serviceInstanceId: 1,
        characteristic: c,
        characteristicInstanceId: 2,
        descriptor: d,
        descriptorInstanceId: 3,
      );
      await plain.readValueOf(a, ref);
      await plain.writeValueOf(
          a, ref, Uint8List(0), BleOutputProperty.withResponse);
      await plain.setNotifiableOf(a, ref, BleInputProperty.notification);
      await plain.readDescriptorValueOf(a, ref);
      await plain.writeDescriptorValueOf(a, ref, Uint8List(0));
      expect(plain.calls, [
        'read:$a:$c',
        'write:$a:$c',
        'notify:$a:$c:notification',
        'readDescriptor:$a:$c:$d',
        'writeDescriptor:$a:$c:$d',
      ]);
      expect(plain.supportsAttributeInstanceIds, isFalse);
    });

    test('a descriptor call without a descriptor is an ArgumentError', () {
      const ref = BleAttributeRef(service: s, characteristic: c);
      expect(() => FakeBlePlatform().readDescriptorValueOf(a, ref),
          throwsArgumentError);
    });

    test('updateCharacteristicValue still emits, without identity', () async {
      final plain = FakeBlePlatform();
      final values = <BleCharacteristicValue>[];
      final sub = plain.characteristicValues.listen(values.add);
      plain.emitValue(
          a.toUpperCase(), 'A4D00002-0000-4000-8000-00000000A400', [7]);
      await settle();
      expect(values.single.deviceId, a);
      expect(values.single.characteristicId, c);
      expect(values.single.serviceId, isNull);
      await sub.cancel();
    });
  });

  test('the subscription cache keeps two instances of a UUID apart', () {
    final cache = CacheHandler.instance;
    const one = BleAttributeRef(
        service: s,
        serviceInstanceId: 10,
        characteristic: c,
        characteristicInstanceId: 11);
    const two = BleAttributeRef(
        service: s,
        serviceInstanceId: 10,
        characteristic: c,
        characteristicInstanceId: 12);
    const id = 'cache-test';
    cache.updateSubscription(id, c, true, ref: one);
    cache.updateSubscription(id, c, true, ref: two);
    cache.updateSubscription(id, c, false, ref: two);
    expect(cache.isSubscribed(id, c), isTrue);
    expect(cache.getSubscribedCharacteristics(id), [c]);
    cache.updateSubscription(id, c, false, ref: one);
    expect(cache.isSubscribed(id, c), isFalse);
    cache.resetDeviceCache(id);
  });

  test('the subscription cache clears an entry stored in the other form', () {
    final cache = CacheHandler.instance;
    const byUuid = BleAttributeRef(service: s, characteristic: c);
    const byIds = BleAttributeRef(
        service: s,
        serviceInstanceId: 10,
        characteristic: c,
        characteristicInstanceId: 11);
    const id = 'cache-test-forms';
    // Subscribed by UUID (unique path, no discovery yet), unsubscribed by ids.
    cache.updateSubscription(id, c, true, ref: byUuid);
    cache.updateSubscription(id, c, false, ref: byIds);
    expect(cache.isSubscribed(id, c), isFalse);
    // And the other way round.
    cache.updateSubscription(id, c, true, ref: byIds);
    cache.updateSubscription(id, c, false, ref: byUuid);
    expect(cache.isSubscribed(id, c), isFalse);
    // An entry of another service is not touched.
    const other = BleAttributeRef(
        service: '0000fff0-0000-1000-8000-00805f9b34fb', characteristic: c);
    cache.updateSubscription(id, c, true, ref: other);
    cache.updateSubscription(id, c, true, ref: byIds);
    cache.updateSubscription(id, c, false, ref: byIds);
    expect(cache.isSubscribed(id, c), isTrue);
    cache.resetDeviceCache(id);
  });
}

(int?, int?) _ids(BleAttributeRef ref) =>
    (ref.serviceInstanceId, ref.characteristicInstanceId);
