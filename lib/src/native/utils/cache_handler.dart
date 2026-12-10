import 'package:ble_shield/src/native/models/model_exports.dart';

/// Manages an in-memory cache for Bluetooth devices.
///
/// Every entry is keyed by a CANONICAL device id: a device id is case-insensitive on platforms
/// that report addresses (Android upper-cases MACs, Windows lower-cases them), so services saved
/// when subscribing with one case must still be found and cleared when the platform reports
/// another (e.g. on the disconnect cleanup) — otherwise stale services linger and a reconnect
/// reuses them. Canonicalising is the caller's job, at the boundary where the platform's id kind
/// is known (`BleShieldNative.canonicalDeviceId`), so ids that are NOT case-insensitive — Web's
/// opaque tokens — are never folded together here.
class CacheHandler {
  static CacheHandler? _instance;
  static CacheHandler get instance => _instance ??= CacheHandler._();
  CacheHandler._();

  /// Internal cache to store discovered services for each device.
  final Map<String, List<BleService>> _servicesCache = {};

  /// Saves the discovered Bluetooth services for a specific device in the cache.
  void saveServices(String deviceId, List<BleService>? services) {
    if (services == null) {
      _servicesCache.remove(deviceId);
    } else {
      _servicesCache[deviceId] = services;
    }
  }

  /// Retrieves the cached Bluetooth services for a specific device.
  List<BleService>? getServices(String deviceId) => _servicesCache[deviceId];

  /// Device ids (canonical) for which [discoverServices] has completed at least
  /// once since the current connection. Unlike [_servicesCache] this is set by
  /// the public `BleShieldNative.discoverServices`, not only by the `BleDevice`
  /// extension, so capabilities that depend on discovery (see
  /// `BleCapabilities.mtuRequiresServiceDiscovery`) can rely on it.
  final Set<String> _servicesDiscovered = {};

  /// Records that services have been discovered for [deviceId].
  void markServicesDiscovered(String deviceId) =>
      _servicesDiscovered.add(deviceId);

  /// Whether [discoverServices] has run for [deviceId] since it connected.
  bool hasDiscoveredServices(String deviceId) =>
      _servicesDiscovered.contains(deviceId);

  /// Internal cache to store subscribed characteristics for each device: the
  /// characteristic UUID, or the attribute ref when the subscription named
  /// instance ids, so two characteristics that share a UUID are tracked apart.
  final Map<String, Set<Object>> _subscriptionsCache = {};

  /// Updates the subscription state of a characteristic for a specific device.
  /// [ref] names the attribute: its service, and with instance ids the
  /// instance, so characteristics that share a UUID are kept apart.
  ///
  /// A subscription by UUID and one by instance ids may name the same
  /// attribute (ble_shield addresses a characteristic by UUID when its path is
  /// unique), so an unsubscription by instance ids also removes the UUID entry
  /// of the same service and characteristic, and one by UUID also removes its
  /// instance entries. Entries of other services are left alone.
  void updateSubscription(
    String deviceId,
    String characteristicId,
    bool isSubscribed, {
    BleAttributeRef? ref,
  }) {
    final uuid = BleUuidParser.string(characteristicId);
    final Object key = ref == null
        ? uuid
        : BleAttributeRef(
            service: ref.service,
            serviceInstanceId: ref.serviceInstanceId,
            characteristic: uuid,
            characteristicInstanceId: ref.characteristicInstanceId,
          );
    if (isSubscribed) {
      (_subscriptionsCache[deviceId] ??= {}).add(key);
      return;
    }
    final keys = _subscriptionsCache[deviceId];
    if (keys == null) return;
    if (key is BleAttributeRef) {
      keys.removeWhere((k) =>
          k is BleAttributeRef &&
          k.service == key.service &&
          k.characteristic == uuid &&
          (k == key || !k.hasInstanceIds || !key.hasInstanceIds));
    } else {
      keys.remove(key);
    }
    if (keys.isEmpty) _subscriptionsCache.remove(deviceId);
  }

  static String _uuidOf(Object key) =>
      key is BleAttributeRef ? key.characteristic : key as String;

  /// Checks if a characteristic is subscribed to on a specific device: any
  /// instance of it, when the device repeats its UUID.
  bool isSubscribed(String deviceId, String characteristicId) {
    try {
      final normalizedCharId = BleUuidParser.string(characteristicId);
      return _subscriptionsCache[deviceId]
              ?.any((key) => _uuidOf(key) == normalizedCharId) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Retrieves the list of subscribed characteristic UUIDs for a specific
  /// device, each once.
  List<String> getSubscribedCharacteristics(String deviceId) =>
      _subscriptionsCache[deviceId]?.map(_uuidOf).toSet().toList() ?? [];

  /// Resets the cache for a specific device, removing all stored services and subscriptions.
  void resetDeviceCache(String deviceId) {
    _servicesCache.remove(deviceId);
    _subscriptionsCache.remove(deviceId);
    _servicesDiscovered.remove(deviceId);
  }
}
