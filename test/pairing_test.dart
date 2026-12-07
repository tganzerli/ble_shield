import 'dart:async';

import 'package:ble_shield/ble_shield.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_platform.dart';
import 'support/helpers.dart';

const x = 'aa:00:00:00:00:01';

void main() {
  late FakeBlePlatform fake;

  setUp(() => fake = FakeBlePlatform());

  BleShield build({TargetPlatform target = android}) =>
      BleShield(platform: fake, targetPlatform: target);

  test('pair, isPaired and unpair', () async {
    final device = build().device(x);
    expect(await device.isPaired(), isFalse);
    await device.pair();
    expect(await device.isPaired(), isTrue);
    await device.unpair();
    expect(await device.isPaired(), isFalse);
  });

  test('unpair without a pairing makes no native call', () async {
    await build().device(x).unpair();
    expect(fake.unpairCalls, isEmpty);
  });

  test('a declined pairing is pairingFailed', () async {
    fake.onPair = (_) async => false;
    await expectLater(build().device(x).pair(),
        throwsA(shieldError(ShieldErrorCode.pairingFailed)));
  });

  test('a native error is pairingFailed, and the next call tries again',
      () async {
    fake.onPair = (_) async => throw Exception('boom');
    final device = build().device(x);
    await expectLater(
        device.pair(), throwsA(shieldError(ShieldErrorCode.pairingFailed)));
    fake.onPair = null;
    await device.pair();
    expect(fake.pairCalls, hasLength(2));
  });

  for (final (native, code) in [
    ('bluetoothNotEnabled', ShieldErrorCode.adapterOff),
    ('bluetoothUnauthorized', ShieldErrorCode.unauthorized),
    ('deviceNotFound', ShieldErrorCode.deviceNotFound),
    ('notSupported', ShieldErrorCode.unsupported),
    ('operationInProgress', ShieldErrorCode.pairingFailed),
    ('connectionTerminated', ShieldErrorCode.pairingFailed),
  ]) {
    test('native $native becomes ${code.name}', () async {
      fake.onPair = (_) async => throw PlatformException(code: native);
      await expectLater(build().device(x).pair(), throwsA(shieldError(code)));
    });
  }

  test('on iOS unpair reaches the platform', () async {
    await build(target: iOS).device(x).unpair();
    expect(fake.unpairCalls, [x]);
  });

  test('a platform that forgets the device on unpair does not fail', () async {
    final device = build(target: TargetPlatform.linux).device(x);
    await device.pair();
    fake.isPairedError = PlatformException(code: 'deviceNotFound');
    // Only the read before the removal succeeds.
    fake.isPairedErrorAfterUnpair = true;
    await device.unpair();
    expect(fake.unpairCalls, [x]);
  });

  test('pair, unpair, pair reports every change', () async {
    final device = build(target: TargetPlatform.windows).device(x);
    final seen = <bool>[];
    final sub = device.pairingState.listen(seen.add);
    for (var i = 0; i < 2; i++) {
      await device.pair();
      fake.updatePairingState(x, true);
      await device.unpair();
    }
    await settle();
    expect(seen, [true, false, true, false]);
    await sub.cancel();
  });

  // The pairing is made outside the app, so the platform reports nothing and
  // the last state seen stays unpaired.
  for (final (target, expected) in [
    (TargetPlatform.windows, [false, false]),
    (TargetPlatform.linux, [false]),
    (TargetPlatform.android, <bool>[]),
  ]) {
    test('${target.name}: what unpair itself reports', () async {
      final device = build(target: target).device(x);
      final seen = <bool>[];
      final sub = device.pairingState.listen(seen.add);
      for (var i = 0; i < 2; i++) {
        fake.paired.add(x);
        await device.unpair();
      }
      await settle();
      expect(seen, expected);
      await sub.cancel();
    });
  }

  test('pauseGatt does not hold a pairing', () async {
    final a = build().client('a');
    await a.connect(x);
    await a.pauseGatt();
    await a.pair(x);
    expect(fake.pairCalls, hasLength(1));
  });

  fakeTest('no answer is operationTimeout', () async {
    fake.onPair = (_) => Completer<bool>().future;
    await expectLater(
        build().device(x).pair(timeout: const Duration(seconds: 1)),
        throwsA(shieldError(ShieldErrorCode.operationTimeout)));
  });

  test('concurrent calls share one native pairing', () async {
    final answer = Completer<bool>();
    fake.onPair = (_) => answer.future;
    final device = build().device(x);
    final both = Future.wait([device.pair(), device.pair()]);
    await settle();
    answer.complete(true);
    await both;
    expect(fake.pairCalls, hasLength(1));
  });

  for (final target in [iOS, macOS]) {
    test('$target: pair is unsupported and isPaired is null', () async {
      final device = build(target: target).device(x);
      await expectLater(
          device.pair(), throwsA(shieldError(ShieldErrorCode.unsupported)));
      expect(await device.isPaired(), isNull);
      expect(fake.pairCalls, isEmpty);
    });
  }

  group('named client', () {
    test('pairs and unpairs a device it owns', () async {
      final a = build().client('a');
      await a.connect(x);
      await a.pair(x.toUpperCase());
      expect(await a.isPaired(x), isTrue);
      await a.unpair(x);
      expect(await a.isPaired(x), isFalse);
    });

    test('another client is refused with notOwner', () async {
      final shield = build();
      await shield.client('a').connect(x);
      final b = shield.client('b');
      await expectLater(
          b.pair(x), throwsA(shieldError(ShieldErrorCode.notOwner)));
      await expectLater(
          b.unpair(x), throwsA(shieldError(ShieldErrorCode.notOwner)));
      expect(fake.pairCalls, isEmpty);
      expect(fake.unpairCalls, isEmpty);
    });

    test('a disposed client refuses', () async {
      final a = build().client('a');
      await a.dispose();
      await expectLater(
          a.pair(x), throwsA(shieldError(ShieldErrorCode.invalidArgument)));
    });
  });

  test('pairingState reports the changes of its device only', () async {
    final device = build().device(x);
    final seen = <bool>[];
    final sub = device.pairingState.listen(seen.add);
    fake.updatePairingState(x, true);
    fake.updatePairingState('aa:00:00:00:00:02', true);
    fake.updatePairingFailure(x);
    await settle();
    expect(seen, [true, false]);
    await sub.cancel();
  });
}
