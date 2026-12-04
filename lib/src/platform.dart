import 'native/native.dart';

/// The native platform ble_shield runs on: the Pigeon channel in apps, Web
/// Bluetooth on the web, an implementation registered with
/// [registerBleShieldPlatform], or a fake in tests.
typedef BleShieldPlatform = BleShieldNativePlatform;

/// Makes [platform] the native platform for every `BleShield` in this isolate.
///
/// Call it from a plugin's `registerWith()`, before the app builds a
/// `BleShield`: registering after the first API call leaves the engine's
/// listeners on the previous platform. A `BleShield(platform: ...)` (the test
/// seam), once used, replaces the platform for the whole isolate.
void registerBleShieldPlatform(BleShieldPlatform platform) =>
    BleShieldNative.setInstance(platform);
