import 'package:ble_shield/src/native/ble_shield_native_pigeon/ble_shield_native_pigeon_channel.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

// The platforms whose native
// layer reports instance ids, so Dart sends them and trusts them.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() => debugDefaultTargetPlatformOverride = null);

  for (final (platform, supported) in [
    (TargetPlatform.android, true),
    (TargetPlatform.iOS, true),
    (TargetPlatform.macOS, true),
    (TargetPlatform.windows, false),
    (TargetPlatform.linux, false),
  ]) {
    test('${platform.name}: supportsAttributeInstanceIds is $supported', () {
      debugDefaultTargetPlatformOverride = platform;
      expect(BleShieldNativePigeonChannel.instance.supportsAttributeInstanceIds,
          supported);
    });
  }
}
