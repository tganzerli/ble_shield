import 'dart:async';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:ble_shield/src/native/utils/cache_handler.dart';
import 'package:ble_shield/src/native/utils/device_id.dart';
import 'package:ble_shield/src/native/utils/scan_deduplicator.dart';
import 'package:ble_shield/src/native/utils/ble_shield_native_stream_controller.dart';
import 'package:ble_shield/src/native/utils/universal_logger.dart';
import 'package:ble_shield/src/native/native.dart';

/// A native BLE platform: the Pigeon channel in apps, Web Bluetooth on the web,
/// or an implementation from another package registered with
/// `registerBleShieldPlatform` (`package:ble_shield/platform_interface.dart`).
///
/// Extend this class; do not implement it. The base class holds the stream
/// state the engine reads, and an implementation pushes events into it through
/// the `update*` methods.
abstract class BleShieldNativePlatform {
  // Do not use these directly to push updates
  OnScanResult? onScanResultUpdate;
  OnConnectionChange? onConnectionChange;
  OnValueChange? onValueChange;
  OnAvailabilityChange? onAvailabilityChange;
  OnPairingStateChange? onPairingStateChange;
  OnConnectionParametersChange? onConnectionParametersChange;
  OnMtuChange? onMtuChange;
  // Last pairing/bond state seen per canonical device id (see updatePairingState). Bond state outlives a
  // connection, so unlike _lastConnectionParametersMap this is not cleared on disconnect.
  final Map<String, bool> _lastPairStateMap = {};
  final Map<String, BleConnectionParametersChange>
      _lastConnectionParametersMap = {};

  late final _scanDeduplicator =
      ScanDeduplicator(isAddress: hasAddressDeviceIds);

  /// Whether scan de-duplication is currently active. Toggled by
  /// `BleShieldNative.startScan`/`stopScan`.
  bool get skipDuplicatesEnabled => _scanDeduplicator.enabled;

  /// Turns scan de-duplication on or off. Does not clear remembered results;
  /// call [resetScanDeduplication] to begin a fresh scan session.
  void setSkipDuplicates(bool enabled) => _scanDeduplicator.setEnabled(enabled);

  /// Forgets results remembered for de-duplication so a device seen in a
  /// previous scan session is not treated as a duplicate in a new one.
  void resetScanDeduplication() => _scanDeduplicator.reset();

  final _scanStreamController = BleShieldNativeStreamController<BleDevice>();

  @internal
  final bleConnectionChangeStreamController =
      BleShieldNativeStreamController<BleConnectionChange>();

  final _valueStreamController =
      BleShieldNativeStreamController<BleCharacteristicValue>();

  final _pairStateStreamController =
      BleShieldNativeStreamController<({String deviceId, bool isPaired})>();

  /// Send latest availability state upon subscribing
  late final _availabilityStreamController =
      BleShieldNativeStreamController<AvailabilityState>(
    initialEvent: getBluetoothAvailabilityState,
  );

  Future<AvailabilityState> getBluetoothAvailabilityState();

  Future<bool> enableBluetooth();

  Future<bool> disableBluetooth();

  Future<bool> hasPermissions({bool withAndroidFineLocation = false}) async {
    return true;
  }

  Future<void> requestPermissions({
    bool withAndroidFineLocation = false,
  }) async {}

  Future<void> startScan({
    ScanFilter? scanFilter,
    PlatformConfig? platformConfig,
  });

  Future<void> stopScan();

  Future<bool> isScanning();

  Future<BleDevice> requestDevice({
    ScanFilter? scanFilter,
    PickerPlatformConfig? platformConfig,
  }) async {
    throw BleShieldNativeException(
      code: BleShieldNativeErrorCode.notSupported,
      message: 'requestDevice is not supported on this platform',
    );
  }

  Future<void> connect(
    String deviceId, {
    Duration? connectionTimeout,
    bool autoConnect = false,
    ConnectionPlatformConfig? platformConfig,
  });

  Future<void> disconnect(String deviceId);

  Future<List<BleService>> discoverServices(
    String deviceId,
    bool withDescriptors, {
    DiscoverServicesPlatformConfig? platformConfig,
  });

  Future<void> setNotifiable(
    String deviceId,
    String service,
    String characteristic,
    BleInputProperty bleInputProperty,
  );

  Future<Uint8List> readValue(
    String deviceId,
    String service,
    String characteristic, {
    Duration? timeout,
  });

  Future<Uint8List> readDescriptorValue(
    String deviceId,
    String service,
    String characteristic,
    String descriptor, {
    Duration? timeout,
  });

  Future<void> writeValue(
    String deviceId,
    String service,
    String characteristic,
    Uint8List value,
    BleOutputProperty bleOutputProperty,
  );

  Future<void> writeDescriptorValue(
    String deviceId,
    String service,
    String characteristic,
    String descriptor,
    Uint8List value,
  );

  Future<int> requestMtu(String deviceId, int expectedMtu);

  Future<int> readRssi(String deviceId);

  Future<void> requestConnectionPriority(
    String deviceId,
    BleConnectionPriority priority,
  );

  Future<bool> isPaired(String deviceId);

  Future<bool> pair(String deviceId);

  Future<void> unpair(String deviceId);

  Future<BleConnectionState> getConnectionState(String deviceId);

  Future<List<BleDevice>> getSystemDevices(List<String>? withServices);

  Future<void> setLogLevel(BleLogLevel logLevel) async =>
      UniversalLogger.setLogLevel(logLevel);

  bool receivesAdvertisements(String deviceId) => true;

  /// Name attached to `ShieldError.platform` for errors from this platform,
  /// e.g. `linux`. `null` keeps the name ble_shield derives from the target
  /// platform (`android`, `apple`, `windows` or `web`).
  String? get platformName => null;

  /// Whether [enableBluetooth] turns the adapter on by itself, with no
  /// foreground Activity or user prompt (e.g. BlueZ on Linux). When true,
  /// `BleShield.turnOn` is allowed on this platform; Android is always allowed
  /// and does not need it. Defaults to false.
  bool get supportsEnableBluetooth => false;

  /// Whether this platform reports `instanceId` in [discoverServices] and
  /// honours the instance ids of a [BleAttributeRef] in the `…Of` methods, so
  /// attributes that share a UUID can be told apart. Defaults to false: the
  /// `…Of` methods then fall back to the UUID methods, and ble_shield refuses
  /// an operation on a UUID the device repeats instead of hitting the first.
  bool get supportsAttributeInstanceIds => false;

  /// [readValue] for the attribute [ref] names. The default ignores the
  /// instance ids; a platform that has them overrides this.
  Future<Uint8List> readValueOf(
    String deviceId,
    BleAttributeRef ref, {
    Duration? timeout,
  }) =>
      readValue(deviceId, ref.service, ref.characteristic, timeout: timeout);

  /// [writeValue] for the attribute [ref] names. See [readValueOf].
  Future<void> writeValueOf(
    String deviceId,
    BleAttributeRef ref,
    Uint8List value,
    BleOutputProperty bleOutputProperty,
  ) =>
      writeValue(
        deviceId,
        ref.service,
        ref.characteristic,
        value,
        bleOutputProperty,
      );

  /// [setNotifiable] for the attribute [ref] names. See [readValueOf].
  Future<void> setNotifiableOf(
    String deviceId,
    BleAttributeRef ref,
    BleInputProperty bleInputProperty,
  ) =>
      setNotifiable(
        deviceId,
        ref.service,
        ref.characteristic,
        bleInputProperty,
      );

  /// [readDescriptorValue] for the descriptor [ref] names; [ref] must set
  /// `descriptor`. See [readValueOf].
  Future<Uint8List> readDescriptorValueOf(
    String deviceId,
    BleAttributeRef ref, {
    Duration? timeout,
  }) =>
      readDescriptorValue(
        deviceId,
        ref.service,
        ref.characteristic,
        _descriptorOf(ref),
        timeout: timeout,
      );

  /// [writeDescriptorValue] for the descriptor [ref] names; [ref] must set
  /// `descriptor`. See [readValueOf].
  Future<void> writeDescriptorValueOf(
    String deviceId,
    BleAttributeRef ref,
    Uint8List value,
  ) =>
      writeDescriptorValue(
        deviceId,
        ref.service,
        ref.characteristic,
        _descriptorOf(ref),
        value,
      );

  static String _descriptorOf(BleAttributeRef ref) =>
      ref.descriptor ??
      (throw ArgumentError.value(ref, 'ref', 'names no descriptor'));

  /// Streams
  Stream<BleDevice> get scanStream => _scanStreamController.stream;

  Stream<AvailabilityState> get availabilityStream =>
      _availabilityStreamController.stream;

  /// Whether this platform reports device ids as Bluetooth *addresses* — a MAC on
  /// Android/Windows/Linux, a UUID on Apple — which are case-insensitive and which platforms
  /// report in different cases (Android upper-cases MACs, Windows/WinRT lower-cases them). Ids are
  /// therefore canonicalised: the update* handlers below canonicalise on ingestion, so every
  /// stream event, callback and per-device map key is canonical, and the stream filters
  /// canonicalise the query so consumers may still pass an id in any case. Native calls take the
  /// other form the same [DeviceId] carries; see that class for both conversions.
  ///
  /// Web overrides this to `false`: Web Bluetooth ids are opaque, case-sensitive browser tokens
  /// rather than addresses, so they are emitted and matched verbatim.
  bool get hasAddressDeviceIds => true;

  /// [deviceId] in the two forms this platform needs. Emission and matching both go through it, so
  /// an override of [hasAddressDeviceIds] cannot leave the two halves disagreeing.
  DeviceId _deviceId(String deviceId) =>
      DeviceId.of(deviceId, isAddress: hasAddressDeviceIds);

  Stream<bool> connectionStream(String deviceId) =>
      connectionChangeStream(deviceId).map((e) => e.isConnected);

  Stream<BleConnectionChange> connectionChangeStream(String deviceId) {
    final target = _deviceId(deviceId).canonical;
    return bleConnectionChangeStreamController.stream.where(
      (e) => e.deviceId == target,
    );
  }

  /// Every characteristic value, with the identity the platform reported
  /// (see [updateAttributeValue]).
  Stream<BleCharacteristicValue> get characteristicValues =>
      _valueStreamController.stream;

  Stream<Uint8List> characteristicValueStream(
    String deviceId,
    String characteristicId,
  ) {
    final target = _deviceId(deviceId).canonical;
    characteristicId = BleUuidParser.string(characteristicId);
    return _valueStreamController.stream
        .where((e) =>
            e.deviceId == target && e.characteristicId == characteristicId)
        .map((e) => e.value);
  }

  Stream<bool> pairingStateStream(String deviceId) {
    final target = _deviceId(deviceId).canonical;
    return _pairStateStreamController.stream
        .where((e) => e.deviceId == target)
        .map((e) => e.isPaired);
  }

  /// Update Handlers
  void updateScanResult(BleDevice bleDevice) {
    final canonicalId = _deviceId(bleDevice.deviceId).canonical;
    if (bleDevice.deviceId != canonicalId) {
      // Replace with a copy rather than mutating the caller's instance, so a platform
      // that retains or re-reads the device it reported keeps the id it passed in.
      bleDevice = bleDevice.copyWith(deviceId: canonicalId);
    }
    if (!_scanDeduplicator.shouldEmit(bleDevice)) return;
    _scanStreamController.add(bleDevice);

    try {
      onScanResultUpdate?.call(bleDevice);
    } catch (_) {}
  }

  /// The platform scanner failed and stopped (see the Pigeon
  /// `onScanFailed`). Surfaces as an error on [scanStream], carrying the raw
  /// platform code in `details`.
  void updateScanFailure(int errorCode) {
    _scanStreamController.addError(BleShieldNativeException(
      code: BleShieldNativeErrorCode.scanFailed,
      message: 'platform scanner failed (error code $errorCode)',
      details: errorCode,
    ));
  }

  void updateConnection(
    String deviceId,
    bool isConnected, [
    String? error,
    BleShieldNativeErrorCode? errorCode,
    int? nativeErrorCode,
  ]) {
    deviceId = _deviceId(deviceId).canonical;
    final update = BleConnectionChange(
      deviceId: deviceId,
      isConnected: isConnected,
      error: error,
      errorCode: errorCode,
      nativeErrorCode: nativeErrorCode,
    );
    bleConnectionChangeStreamController.add(update);

    try {
      onConnectionChange?.call(update);
    } catch (_) {}

    if (!isConnected) {
      // Clear per-device state (all keyed by the canonical id).
      CacheHandler.instance.resetDeviceCache(deviceId);
      // Connection parameters belong to this connection, so drop them. Pairing/bond state deliberately
      // outlives the connection (a bonded device stays bonded across reconnects) and is left in
      // _lastPairStateMap.
      _lastConnectionParametersMap.remove(deviceId);
    }
  }

  void updateCharacteristicValue(
    String deviceId,
    String characteristicId,
    Uint8List value,
    int? timestamp,
  ) =>
      updateAttributeValue(BleCharacteristicValue(
        deviceId: deviceId,
        characteristicId: characteristicId,
        value: value,
        timestamp: timestamp,
      ));

  /// Pushes a characteristic value, with the service and instance ids of the
  /// attribute that sent it when the platform has them, so values of
  /// attributes that share a UUID are told apart. Ids and UUIDs are
  /// normalized here.
  void updateAttributeValue(BleCharacteristicValue value) {
    final serviceId = value.serviceId;
    // StandardMessageCodec decodes typed data as a view into the complete
    // platform-message buffer. Normalize that view before exposing it so
    // consumers which pass `value.buffer` to another binary API cannot
    // accidentally include Pigeon envelope bytes.
    final bytes = value.value;
    final normalizedValue = bytes.offsetInBytes == 0 &&
            bytes.lengthInBytes == bytes.buffer.lengthInBytes
        ? bytes
        : Uint8List.fromList(bytes);
    final update = BleCharacteristicValue(
      deviceId: _deviceId(value.deviceId).canonical,
      characteristicId: BleUuidParser.string(value.characteristicId),
      value: normalizedValue,
      timestamp: value.timestamp,
      serviceId: serviceId == null ? null : BleUuidParser.string(serviceId),
      serviceInstanceId: value.serviceInstanceId,
      characteristicInstanceId: value.characteristicInstanceId,
    );
    _valueStreamController.add(update);
    try {
      onValueChange?.call(update);
    } catch (_) {}
  }

  void updateAvailability(AvailabilityState state) {
    _availabilityStreamController.add(state);

    try {
      onAvailabilityChange?.call(state);
    } catch (_) {}
  }

  void updatePairingState(String deviceId, bool isPaired) {
    final canonicalId = _deviceId(deviceId).canonical;
    if (_isDuplicateState(_lastPairStateMap, canonicalId, isPaired)) return;
    _emitPairingState(canonicalId, isPaired);
  }

  /// The ATT MTU the platform reported for [deviceId], requested or not.
  /// Not de-duplicated: the consumer keeps the last value.
  void updateMtu(String deviceId, int mtu) {
    try {
      onMtuChange?.call(_deviceId(deviceId).canonical, mtu);
    } catch (_) {}
  }

  /// A failed bond is an event, not a state: it reports `isPaired: false` regardless of what was cached before,
  /// so it must not go through [updatePairingState]'s dedup — otherwise every failure after the first is
  /// swallowed (#325). The cached value is still refreshed so later genuine transitions dedup as usual.
  void updatePairingFailure(String deviceId) {
    final canonicalId = _deviceId(deviceId).canonical;
    _lastPairStateMap[canonicalId] = false;
    _emitPairingState(canonicalId, false);
  }

  void _emitPairingState(String deviceId, bool isPaired) {
    _pairStateStreamController.add((deviceId: deviceId, isPaired: isPaired));

    try {
      onPairingStateChange?.call(deviceId, isPaired);
    } catch (_) {}
  }

  void updateConnectionParameters(BleConnectionParametersChange update) {
    update.deviceId = _deviceId(update.deviceId).canonical;
    final isDuplicate = _isDuplicateState(
      _lastConnectionParametersMap,
      update.deviceId,
      update,
      equals: (previous, next) =>
          previous.interval == next.interval &&
          previous.latency == next.latency &&
          previous.supervisionTimeout == next.supervisionTimeout &&
          previous.status == next.status,
    );
    if (isDuplicate) return;

    try {
      onConnectionParametersChange?.call(update);
    } catch (_) {}
  }

  /// True when [value] equals the last value cached for [deviceId] (matched case-insensitively), in which case
  /// the cache is left untouched. Otherwise [value] is cached under the canonical id and this returns false.
  /// [equals] defaults to `==`; pass a comparator for payloads whose identity is field-based.
  bool _isDuplicateState<T>(
    Map<String, T> cache,
    String deviceId,
    T value, {
    bool Function(T previous, T next)? equals,
  }) {
    final key = _deviceId(deviceId).canonical;
    final previous = cache[key];
    if (previous != null &&
        (equals == null ? previous == value : equals(previous, value))) {
      return true;
    }
    cache[key] = value;
    return false;
  }
}
