import 'dart:typed_data';

/// A characteristic value update, delivered by notifications, indications or
/// reads that report their value through the value callback.
class BleCharacteristicValue {
  /// Device id as reported by the platform.
  final String deviceId;

  /// Characteristic id, normalized (short UUIDs expanded to their 128-bit form).
  final String characteristicId;

  /// The characteristic value.
  final Uint8List value;

  /// Platform timestamp of the update in milliseconds since the Unix epoch,
  /// where the platform provides one. `null` where it does not.
  final int? timestamp;

  /// Service of the characteristic, normalized like [characteristicId].
  /// `null` where the platform does not report it.
  final String? serviceId;

  /// Instance ids of the service and characteristic that sent the value (see
  /// `BleAttributeRef`). `null` where the platform has no instance ids.
  final int? serviceInstanceId;
  final int? characteristicInstanceId;

  const BleCharacteristicValue({
    required this.deviceId,
    required this.characteristicId,
    required this.value,
    this.timestamp,
    this.serviceId,
    this.serviceInstanceId,
    this.characteristicInstanceId,
  });

  @override
  String toString() => 'BleCharacteristicValue(deviceId: $deviceId, '
      'characteristicId: $characteristicId, value: $value, '
      'timestamp: $timestamp, serviceId: $serviceId, '
      'serviceInstanceId: $serviceInstanceId, '
      'characteristicInstanceId: $characteristicInstanceId)';
}
