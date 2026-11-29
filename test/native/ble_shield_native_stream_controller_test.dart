import 'package:flutter_test/flutter_test.dart';
import 'package:ble_shield/src/native/utils/ble_shield_native_stream_controller.dart';

Future<void> _tick() => Future<void>.delayed(Duration.zero);

void main() {
  group("Test BleShieldNativeStreamController", () {
    test('stays open after the last listener cancels', () async {
      var streamController = BleShieldNativeStreamController<int>();
      expect(true, streamController.isClosed);

      // Stream should initialize lazily on first use
      var subscription = streamController.stream.listen((data) {});
      expect(false, streamController.isClosed);

      streamController.add(1);

      await subscription.cancel();
      expect(false, streamController.isClosed);
    });

    test('a stream obtained once delivers to a new listener after cancel',
        () async {
      final streamController = BleShieldNativeStreamController<int>();
      final stream = streamController.stream.where((_) => true);

      final first = stream.listen((_) {});
      streamController.add(1);
      await _tick();
      await first.cancel();

      final got = <int>[];
      var done = false;
      stream.listen(got.add, onDone: () => done = true);
      streamController.add(2);
      await _tick();

      expect(got, [2]);
      expect(done, isFalse);
    });

    test('events added with no listener are dropped', () async {
      final streamController = BleShieldNativeStreamController<int>();
      final stream = streamController.stream;
      await stream.listen((_) {}).cancel();

      streamController.add(1);
      final got = <int>[];
      stream.listen(got.add);
      await _tick();

      expect(got, isEmpty);
    });

    test('Get InitialEvent on listen', () async {
      var streamController = BleShieldNativeStreamController<int>(
        initialEvent: () async => 1,
      );
      expect(true, streamController.isClosed);

      var firstValue = await streamController.stream.first;
      expect(false, streamController.isClosed);
      expect(1, firstValue);
    });

    test('InitialEvent reaches every new first listener', () async {
      var calls = 0;
      final streamController = BleShieldNativeStreamController<int>(
        initialEvent: () async => ++calls,
      );
      final stream = streamController.stream;

      expect(await stream.first, 1);
      expect(await stream.first, 2);
    });

    test('close ends the stream', () async {
      final streamController = BleShieldNativeStreamController<int>();
      var done = false;
      streamController.stream.listen((_) {}, onDone: () => done = true);

      streamController.close();
      await _tick();

      expect(done, isTrue);
      expect(true, streamController.isClosed);
    });
  });
}
