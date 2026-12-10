part of 'ble_shield.dart';

/// A discovered GATT service.
class ShieldService {
  ShieldService._(this.uuid, this.characteristics, {this.instanceId});

  /// Canonical 128-bit lower-case UUID.
  final String uuid;
  final List<ShieldCharacteristic> characteristics;

  /// Tells this service apart from others with the same [uuid] on the device,
  /// in the connection whose discovery produced it. `null` where the platform
  /// gives none (Windows, Linux).
  final int? instanceId;

  @override
  String toString() => 'ShieldService($uuid, ${characteristics.length} chars)';
}

/// A descriptor as discovery reports it, before it becomes a handle.
typedef _DescriptorInfo = ({String uuid, int? instanceId});

/// Position of each item among the earlier items sharing its key, and whether
/// its key appears more than once.
List<({int ordinal, bool repeated})> _ordinals<T>(
  List<T> items,
  String Function(T) keyOf,
) {
  final counts = <String, int>{};
  for (final item in items) {
    counts.update(keyOf(item), (n) => n + 1, ifAbsent: () => 1);
  }
  final seen = <String, int>{};
  return [
    for (final item in items)
      (
        ordinal: seen.update(keyOf(item), (n) => n + 1, ifAbsent: () => 0),
        repeated: counts[keyOf(item)]! > 1,
      ),
  ];
}

/// A GATT characteristic of a discovered service.
///
/// It is a handle (device + UUIDs, and the position among attributes sharing
/// those UUIDs): it keeps working after a reconnection, but
/// [ShieldDevice.discoverServices] returns fresh objects per connection.
///
/// A device may repeat a UUID: two services, two characteristics of a service
/// or two descriptors of a characteristic. Each handle reaches its own
/// attribute where the platform tells them apart (Android, iOS, macOS, Web).
/// Elsewhere (Windows, Linux) an operation on a repeated UUID throws
/// [ShieldErrorCode.unsupported] instead of reaching the first one.
class ShieldCharacteristic {
  ShieldCharacteristic._(
    this._device,
    this.serviceUuid,
    this.uuid,
    Iterable<CharacteristicProperty> properties, {
    Iterable<_DescriptorInfo> descriptors = const [],
    this.instanceId,
    this.serviceInstanceId,
    int serviceOrdinal = 0,
    int ordinal = 0,
    bool ambiguous = false,
    int epoch = 0,
  })  : _properties = properties.toSet(),
        _serviceOrdinal = serviceOrdinal,
        _ordinal = ordinal,
        _ambiguous = ambiguous,
        _epoch = epoch {
    final infos = descriptors.toList();
    final positions = _ordinals(infos, (d) => d.uuid);
    this.descriptors = List.unmodifiable([
      for (var i = 0; i < infos.length; i++)
        ShieldDescriptor._(
          this,
          infos[i].uuid,
          instanceId: infos[i].instanceId,
          ordinal: positions[i].ordinal,
          ambiguous: ambiguous || positions[i].repeated,
        ),
    ]);
  }

  final ShieldDevice _device;
  final Set<CharacteristicProperty> _properties;

  /// Tells this characteristic apart from others with the same [uuid] in its
  /// service, in the connection whose discovery produced it. `null` where the
  /// platform gives none (Windows, Linux).
  final int? instanceId;

  /// [ShieldService.instanceId] of the service of this characteristic.
  final int? serviceInstanceId;

  /// Position among the services with [serviceUuid], and among the
  /// characteristics with [uuid] of that service. Unlike the instance ids,
  /// they hold across connections to an unchanged device.
  final int _serviceOrdinal;
  final int _ordinal;

  /// Whether another attribute had the same service and characteristic UUIDs
  /// in the discovery that produced this handle.
  final bool _ambiguous;

  /// [ShieldDevice._connectionEpoch] of that discovery.
  final int _epoch;

  /// Descriptors of this characteristic. Empty unless the services were
  /// discovered with `withDescriptors: true`
  /// ([ShieldDevice.discoverServices]).
  late final List<ShieldDescriptor> descriptors;

  /// Canonical 128-bit lower-case UUIDs.
  final String uuid;
  final String serviceUuid;

  String get remoteId => _device.remoteId;

  bool get canRead => _properties.contains(CharacteristicProperty.read);

  /// Write with or without response.
  bool get canWrite =>
      _properties.contains(CharacteristicProperty.write) ||
      _properties.contains(CharacteristicProperty.writeWithoutResponse);

  bool get canWriteWithResponse =>
      _properties.contains(CharacteristicProperty.write);

  bool get canWriteWithoutResponse =>
      _properties.contains(CharacteristicProperty.writeWithoutResponse);

  /// Notify OR indicate. [setNotify] picks the mode.
  bool get canNotify => supportsNotify || supportsIndicate;

  bool get supportsNotify =>
      _properties.contains(CharacteristicProperty.notify);

  bool get supportsIndicate =>
      _properties.contains(CharacteristicProperty.indicate);

  /// True after a successful `setNotify(true)` on the current connection.
  bool get isNotifying => _device._notifying.contains(_key);

  String get _key => '$serviceUuid#$_serviceOrdinal/$uuid#$_ordinal';

  /// The handle of the current connection whose instance ids an operation on
  /// this one sends, or `null` to address it by UUID. A handle of an earlier
  /// connection first discovers the services of this one when it has none.
  /// Throws [ShieldErrorCode.unsupported] for a repeated UUID on a platform
  /// without instance ids, and [ShieldErrorCode.characteristicNotFound] when
  /// the current connection has no attribute in this position.
  Future<ShieldCharacteristic?> _target({bool withDescriptors = false}) async {
    final ids = BleShieldNative.supportsAttributeInstanceIds;
    if (!ids && _ambiguous) throw _ambiguity();
    final stale = _epoch != _device._connectionEpoch;
    if (stale && _device._services == null) {
      // The native side knows no attribute of this connection until a
      // discovery, and positions need its services.
      await _device.discoverServices(withDescriptors: withDescriptors);
    }
    if (!ids) return null;
    if (!stale) return this;
    final match = _device._match(this);
    if (match == null) {
      throw ShieldError(ShieldErrorCode.characteristicNotFound,
          '$this is not on the device in this connection');
    }
    return match;
  }

  ShieldError _ambiguity() => ShieldError(
        ShieldErrorCode.unsupported,
        '$remoteId repeats a UUID in the path of characteristic $uuid of '
        '$serviceUuid (its service or the characteristic), and this '
        'platform cannot tell attributes with the same UUID apart',
      );

  /// Reads the value. Runs under the global GATT lock.
  Future<List<int>> read({Duration? timeout}) async {
    final t = timeout ?? _device._shield.gattTimeout;
    final target = await _target();
    final value = await _device._gatt(
      ShieldOperation.read,
      () => BleShieldNative.read(remoteId, serviceUuid, uuid,
          timeout: t,
          serviceInstanceId: target?.serviceInstanceId,
          characteristicInstanceId: target?.instanceId),
    );
    return value.toList();
  }

  /// Writes [value], with response unless [withoutResponse]. Throws
  /// [ShieldErrorCode.invalidArgument] for more than 512 bytes, the longest
  /// value an attribute holds.
  Future<void> write(
    List<int> value, {
    bool withoutResponse = false,
    Duration? timeout,
  }) async {
    _checkLength(value, 'characteristic $uuid');
    final t = timeout ?? _device._shield.gattTimeout;
    final target = await _target();
    return _device._gatt(
      ShieldOperation.write,
      () => BleShieldNative.write(
        remoteId,
        serviceUuid,
        uuid,
        Uint8List.fromList(value),
        withoutResponse: withoutResponse,
        timeout: t,
        serviceInstanceId: target?.serviceInstanceId,
        characteristicInstanceId: target?.instanceId,
      ),
    );
  }

  /// Subscribes or unsubscribes. Uses notifications when the characteristic
  /// supports them, otherwise indications. Throws
  /// [ShieldErrorCode.unsupported] when it supports neither, and
  /// [ShieldErrorCode.operationTimeout] after [timeout].
  Future<void> setNotify(
    bool enabled, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    if (enabled && !canNotify) {
      throw ShieldError(
        ShieldErrorCode.unsupported,
        'characteristic $uuid supports neither notify nor indicate',
      );
    }
    final target = await _target();
    final serviceInstanceId = target?.serviceInstanceId;
    final characteristicInstanceId = target?.instanceId;
    if (!enabled) {
      await _device._gatt(
        ShieldOperation.notify,
        () => BleShieldNative.unsubscribe(remoteId, serviceUuid, uuid,
            timeout: timeout,
            serviceInstanceId: serviceInstanceId,
            characteristicInstanceId: characteristicInstanceId),
      );
      _device._notifying.remove(_key);
      return;
    }
    await _device._gatt(
      ShieldOperation.notify,
      () => supportsNotify
          ? BleShieldNative.subscribeNotifications(remoteId, serviceUuid, uuid,
              timeout: timeout,
              serviceInstanceId: serviceInstanceId,
              characteristicInstanceId: characteristicInstanceId)
          : BleShieldNative.subscribeIndications(remoteId, serviceUuid, uuid,
              timeout: timeout,
              serviceInstanceId: serviceInstanceId,
              characteristicInstanceId: characteristicInstanceId),
    );
    _device._notifying.add(_key);
  }

  /// Values received for this characteristic of this device only.
  ///
  /// Where the platform reports instance ids (Android, iOS, macOS, Web), a
  /// characteristic whose UUID the device repeats receives only its own
  /// values. Elsewhere values are matched by service and characteristic UUID.
  Stream<List<int>> get onValueReceived {
    final deviceId = BleShieldNative.canonicalDeviceId(remoteId);
    return BleShieldNative.characteristicValues
        .where((v) => v.deviceId == deviceId && _receives(v))
        .map((v) => v.value.toList());
  }

  bool _receives(BleCharacteristicValue v) {
    if (v.characteristicId != uuid) return false;
    final serviceId = v.serviceId;
    if (serviceId != null && serviceId != serviceUuid) return false;
    final instance = v.characteristicInstanceId;
    if (instance == null) return true;
    final ShieldCharacteristic current;
    if (_epoch == _device._connectionEpoch) {
      current = this;
    } else {
      final match = _device._match(this);
      // Not discovered in this connection yet: only a unique UUID is safe.
      if (match == null) return !_ambiguous;
      current = match;
    }
    if (current.instanceId == null) return true;
    if (current.instanceId != instance) return false;
    final serviceInstance = v.serviceInstanceId;
    return serviceInstance == null ||
        current.serviceInstanceId == null ||
        current.serviceInstanceId == serviceInstance;
  }

  @override
  String toString() => 'ShieldCharacteristic($uuid of $serviceUuid)';
}

/// The Client Characteristic Configuration descriptor, which
/// [ShieldCharacteristic.setNotify] owns.
const String _cccdUuid = '00002902-0000-1000-8000-00805f9b34fb';

/// The longest attribute value the ATT protocol allows (Core Specification,
/// Vol 3, Part F, 3.2.9).
const int _maxAttributeLength = 512;

void _checkLength(List<int> value, String what) {
  if (value.length > _maxAttributeLength) {
    throw ShieldError(
      ShieldErrorCode.invalidArgument,
      '${value.length} bytes for $what: an attribute value holds at most '
      '$_maxAttributeLength',
    );
  }
}

/// A GATT descriptor of a discovered characteristic. Present only when the
/// services were discovered with `withDescriptors: true`.
///
/// Like [ShieldCharacteristic], it is a handle (device + UUIDs + position): it
/// keeps working after a reconnection, and reaches its own descriptor when
/// its characteristic repeats the descriptor UUID.
class ShieldDescriptor {
  ShieldDescriptor._(
    this._characteristic,
    this.uuid, {
    this.instanceId,
    int ordinal = 0,
    bool ambiguous = false,
  })  : _ordinal = ordinal,
        _ambiguous = ambiguous;

  final ShieldCharacteristic _characteristic;

  /// Canonical 128-bit lower-case UUID.
  final String uuid;

  /// Tells this descriptor apart from others with the same [uuid] in its
  /// characteristic, in the connection whose discovery produced it. `null`
  /// where the platform gives none (Windows, Linux).
  final int? instanceId;

  /// Position among the descriptors with [uuid] of the characteristic.
  final int _ordinal;

  /// Whether the service, characteristic and descriptor UUIDs were repeated in
  /// the discovery that produced this handle.
  final bool _ambiguous;

  /// Canonical UUID of the characteristic this descriptor belongs to.
  String get characteristicUuid => _characteristic.uuid;

  /// Canonical UUID of the service of [characteristicUuid].
  String get serviceUuid => _characteristic.serviceUuid;

  String get remoteId => _characteristic.remoteId;

  ShieldDevice get _device => _characteristic._device;

  /// Instance ids to send for this descriptor, or `null` to address it by
  /// UUID. See [ShieldCharacteristic._target].
  Future<BleAttributeRef?> _target() async {
    final stale = _characteristic._epoch != _device._connectionEpoch;
    if (!BleShieldNative.supportsAttributeInstanceIds) {
      if (_ambiguous) {
        throw ShieldError(
          ShieldErrorCode.unsupported,
          '$remoteId repeats descriptor $uuid of $characteristicUuid, and '
          'this platform cannot tell attributes with the same UUID apart',
        );
      }
      await _characteristic._target(withDescriptors: stale);
      return null;
    }
    if (stale && !_device._servicesHaveDescriptors) {
      // A handle of an earlier connection needs the descriptors of this one.
      await _device.discoverServices(withDescriptors: true);
    }
    final characteristic =
        await _characteristic._target(withDescriptors: stale);
    if (characteristic == null) return null;
    final match = _in(characteristic);
    if (match == null) {
      throw ShieldError(ShieldErrorCode.characteristicNotFound,
          '$this is not on the device in this connection');
    }
    return BleAttributeRef(
      service: serviceUuid,
      serviceInstanceId: characteristic.serviceInstanceId,
      characteristic: characteristicUuid,
      characteristicInstanceId: characteristic.instanceId,
      descriptor: uuid,
      descriptorInstanceId: match.instanceId,
    );
  }

  /// The descriptor in this position among [characteristic]'s descriptors.
  ShieldDescriptor? _in(ShieldCharacteristic characteristic) {
    if (identical(characteristic, _characteristic)) return this;
    final same =
        characteristic.descriptors.where((d) => d.uuid == uuid).toList();
    return _ordinal < same.length ? same[_ordinal] : null;
  }

  /// Reads the value. Runs under the global GATT lock. A descriptor the
  /// device no longer has fails with [ShieldErrorCode.characteristicNotFound].
  Future<List<int>> read({Duration? timeout}) async {
    final t = timeout ?? _device._shield.gattTimeout;
    final target = await _target();
    final value = await _device._gatt(
      ShieldOperation.read,
      () => BleShieldNative.readDescriptor(
        remoteId,
        serviceUuid,
        characteristicUuid,
        uuid,
        timeout: t,
        serviceInstanceId: target?.serviceInstanceId,
        characteristicInstanceId: target?.characteristicInstanceId,
        descriptorInstanceId: target?.descriptorInstanceId,
      ),
    );
    return value.toList();
  }

  /// Writes [value]. Runs under the global GATT lock.
  ///
  /// Throws [ShieldErrorCode.invalidArgument] for the Client Characteristic
  /// Configuration descriptor (0x2902): subscribe with
  /// [ShieldCharacteristic.setNotify], which keeps
  /// [ShieldCharacteristic.isNotifying] right, and for more than 512 bytes, the
  /// longest value an attribute holds.
  Future<void> write(List<int> value, {Duration? timeout}) async {
    _checkLength(value, 'descriptor $uuid');
    if (uuid == _cccdUuid) {
      throw ShieldError(
        ShieldErrorCode.invalidArgument,
        'write the CCCD of $characteristicUuid with setNotify',
      );
    }
    final t = timeout ?? _device._shield.gattTimeout;
    final target = await _target();
    return _device._gatt(
      ShieldOperation.write,
      () => BleShieldNative.writeDescriptor(
        remoteId,
        serviceUuid,
        characteristicUuid,
        uuid,
        Uint8List.fromList(value),
        timeout: t,
        serviceInstanceId: target?.serviceInstanceId,
        characteristicInstanceId: target?.characteristicInstanceId,
        descriptorInstanceId: target?.descriptorInstanceId,
      ),
    );
  }

  @override
  String toString() => 'ShieldDescriptor($uuid of $characteristicUuid)';
}
