/// One GATT attribute of a connected device: a characteristic, or a
/// descriptor when [descriptor] is set.
///
/// The UUIDs alone are ambiguous when a device repeats one (two services with
/// the same UUID, two characteristics with the same UUID in a service, two
/// descriptors with the same UUID in a characteristic). The instance ids pick
/// one of them: they are the `instanceId` values the discovery of the current
/// connection reported in [BleService], [BleCharacteristic] and
/// [BleDescriptor]. A `null` id resolves by UUID, which picks the first match.
class BleAttributeRef {
  const BleAttributeRef({
    required this.service,
    this.serviceInstanceId,
    required this.characteristic,
    this.characteristicInstanceId,
    this.descriptor,
    this.descriptorInstanceId,
  });

  /// Service UUID, canonical 128-bit lower-case.
  final String service;
  final int? serviceInstanceId;

  /// Characteristic UUID, canonical 128-bit lower-case.
  final String characteristic;
  final int? characteristicInstanceId;

  /// Descriptor UUID, canonical 128-bit lower-case, for descriptor operations.
  final String? descriptor;
  final int? descriptorInstanceId;

  /// Whether any instance id is set.
  bool get hasInstanceIds =>
      serviceInstanceId != null ||
      characteristicInstanceId != null ||
      descriptorInstanceId != null;

  @override
  bool operator ==(Object other) =>
      other is BleAttributeRef &&
      other.service == service &&
      other.serviceInstanceId == serviceInstanceId &&
      other.characteristic == characteristic &&
      other.characteristicInstanceId == characteristicInstanceId &&
      other.descriptor == descriptor &&
      other.descriptorInstanceId == descriptorInstanceId;

  @override
  int get hashCode => Object.hash(service, serviceInstanceId, characteristic,
      characteristicInstanceId, descriptor, descriptorInstanceId);

  @override
  String toString() => 'BleAttributeRef($service#$serviceInstanceId/'
      '$characteristic#$characteristicInstanceId'
      '${descriptor == null ? '' : '/$descriptor#$descriptorInstanceId'})';
}
