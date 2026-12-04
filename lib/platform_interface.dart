/// Types for implementing a ble_shield platform outside this package (for
/// example a Linux implementation), registered with
/// [registerBleShieldPlatform] from the plugin's `registerWith()`.
///
/// Versioned with the public contract: a breaking change here is a MAJOR
/// contract change. Extend [BleShieldPlatform]; do not implement it, because
/// the base class holds the stream state the engine reads.
///
/// The `encode`/`decode` methods of the Pigeon-generated option classes are
/// not part of this contract.
library;

export 'src/native/native.dart'
    hide BleShieldNative, BleShieldNativeDarwinCentral;
export 'src/platform.dart';
