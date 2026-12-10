/// A defensive BLE central layer for Flutter (Android, iOS, macOS, Windows,
/// Web).
library;

export 'src/ble_shield.dart'
    show
        BleShield,
        BleShieldClient,
        ShieldCharacteristic,
        ShieldDescriptor,
        ShieldDevice,
        ShieldService;
export 'src/errors.dart' show ShieldError, ShieldErrorCode;
export 'src/types.dart';
export 'src/uuid.dart' show canonicalUuid;
