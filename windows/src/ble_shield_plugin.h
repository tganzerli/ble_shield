#ifndef FLUTTER_PLUGIN_BLE_SHIELD_PLUGIN_H_
#define FLUTTER_PLUGIN_BLE_SHIELD_PLUGIN_H_

#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>

#include <windows.h>
#include <winrt/Windows.Devices.Bluetooth.Advertisement.h>
#include <winrt/Windows.Devices.Bluetooth.GenericAttributeProfile.h>
#include <winrt/Windows.Devices.Bluetooth.h>
#include <winrt/Windows.Devices.Enumeration.h>
#include <winrt/Windows.Devices.Radios.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Storage.Streams.h>
#include <winrt/base.h>

#include "generated/ble_shield.g.h"
#include "async_operation_tracker.h"
#include "helper/ble_shield_base.h"
#include "helper/universal_enum.h"
#include "helper/utils.h"
#include "ui_thread_handler.hpp"
#include "ble_shield_thread_safe.h"
#include <atomic>
#include <memory>
#include <mutex>
#include <utility>
#include <unordered_set>
#include <vector>

namespace ble_shield {
struct GattCharacteristicObject {
  GattCharacteristic obj = nullptr;
  std::optional<event_token> subscription_token;
  bool notification_operation_in_progress = false;
};

struct GattServiceObject {
  GattDeviceService obj = nullptr;
  std::unordered_map<std::string, GattCharacteristicObject> characteristics;
};

struct GattSubscriptionSnapshot {
  uint64_t revision = 0;
  std::vector<std::pair<std::string, std::string>> characteristics;
};

struct GattCharacteristicLease {
  GattCharacteristicObject characteristic;
  AsyncOperationTracker::Lease operation;
};

struct GattMapLease {
  std::unordered_map<std::string, GattServiceObject> map;
  AsyncOperationTracker::Lease operation;
};

struct BluetoothDeviceAgent {
  const uint64_t bluetooth_address;
  // Assigned under connected_devices_mutex_ before removal, then moved into
  // the disposal coroutine by the caller that wins Deactivate().
  AsyncOperationTracker::Lease cleanup_reservation;
  BluetoothLEDevice device;
  event_token connection_status_changed_token;
  event_token gatt_services_changed_token;
  std::unordered_map<std::string, GattServiceObject> gatt_map;
  mutable std::mutex gatt_mutex;
  std::atomic<bool> active{true};
  bool gatt_refresh_in_progress = false;
  bool gatt_refresh_requested = false;
  uint64_t gatt_revision = 0;
  AsyncOperationTracker gatt_operations;
  // The session that reports MTU changes (onMtuChanged), and its handler.
  // Assigned under gatt_mutex while active; removed by DisposeConnectionAsync.
  GattSession session{nullptr};
  event_token max_pdu_size_changed_token{};

  BluetoothDeviceAgent(
      uint64_t bluetooth_address, const BluetoothLEDevice &device,
      const event_token connection_status_changed_token,
      const event_token gatt_services_changed_token,
      std::unordered_map<std::string, GattServiceObject> gatt_map)
      : bluetooth_address(bluetooth_address),
        device(device),
        connection_status_changed_token(connection_status_changed_token),
        gatt_services_changed_token(gatt_services_changed_token),
        gatt_map(std::move(gatt_map)) {}

  ~BluetoothDeviceAgent() { device = nullptr; }

  bool Deactivate() noexcept {
    std::lock_guard<std::mutex> lock(gatt_mutex);
    const bool was_active = active.exchange(false, std::memory_order_acq_rel);
    if (was_active) {
      gatt_operations.Close();
    }
    return was_active;
  }

  bool IsActive() const noexcept {
    return active.load(std::memory_order_acquire);
  }

  GattCharacteristicObject FetchCharacteristic(
      const std::string &service_uuid, const std::string &characteristic_uuid) {
    std::lock_guard<std::mutex> lock(gatt_mutex);
    if (!IsActive()) {
      throw create_flutter_error(BleShieldNativeErrorCode::kDeviceDisconnected,
                                 "Device disconnected");
    }
    const auto service = gatt_map.find(service_uuid);
    if (service == gatt_map.end()) {
      throw create_flutter_error(BleShieldNativeErrorCode::kServiceNotFound,
                                 "Service not found");
    }
    const auto characteristic =
        service->second.characteristics.find(characteristic_uuid);
    if (characteristic == service->second.characteristics.end()) {
      throw create_flutter_error(BleShieldNativeErrorCode::kCharacteristicNotFound,
                                 "Characteristic not found");
    }
    return characteristic->second;
  }

  GattCharacteristicLease FetchCharacteristicForOperation(
      const std::string &service_uuid, const std::string &characteristic_uuid) {
    std::lock_guard<std::mutex> lock(gatt_mutex);
    if (!IsActive()) {
      throw create_flutter_error(BleShieldNativeErrorCode::kDeviceDisconnected,
                                 "Device disconnected");
    }
    const auto service = gatt_map.find(service_uuid);
    if (service == gatt_map.end()) {
      throw create_flutter_error(BleShieldNativeErrorCode::kServiceNotFound,
                                 "Service not found");
    }
    const auto characteristic =
        service->second.characteristics.find(characteristic_uuid);
    if (characteristic == service->second.characteristics.end()) {
      throw create_flutter_error(BleShieldNativeErrorCode::kCharacteristicNotFound,
                                 "Characteristic not found");
    }
    const auto operation = gatt_operations.TryAcquire();
    if (!operation.has_value()) {
      throw create_flutter_error(BleShieldNativeErrorCode::kDeviceDisconnected,
                                 "Device disconnected");
    }
    return {characteristic->second, operation.value()};
  }

  std::vector<GattDeviceService> SnapshotGattServices() const {
    std::lock_guard<std::mutex> lock(gatt_mutex);
    std::vector<GattDeviceService> services;
    services.reserve(gatt_map.size());
    for (const auto &[service_id, service] : gatt_map) {
      (void)service_id;
      services.push_back(service.obj);
    }
    return services;
  }

  GattMapLease SnapshotGattMapForOperation() {
    std::lock_guard<std::mutex> lock(gatt_mutex);
    if (!IsActive()) {
      throw create_flutter_error(BleShieldNativeErrorCode::kDeviceDisconnected,
                                 "Device disconnected");
    }
    const auto operation = gatt_operations.TryAcquire();
    if (!operation.has_value()) {
      throw create_flutter_error(BleShieldNativeErrorCode::kDeviceDisconnected,
                                 "Device disconnected");
    }
    return {gatt_map, operation.value()};
  }

  std::unordered_map<std::string, GattServiceObject> TakeGattMap() {
    std::lock_guard<std::mutex> lock(gatt_mutex);
    std::unordered_map<std::string, GattServiceObject> result;
    result.swap(gatt_map);
    ++gatt_revision;
    return result;
  }

  std::optional<GattSubscriptionSnapshot> SnapshotSubscriptions() const {
    std::lock_guard<std::mutex> lock(gatt_mutex);
    if (!IsActive()) {
      return std::nullopt;
    }
    GattSubscriptionSnapshot snapshot;
    snapshot.revision = gatt_revision;
    for (const auto &[service_id, service] : gatt_map) {
      for (const auto &[characteristic_id, characteristic] :
           service.characteristics) {
        if (characteristic.notification_operation_in_progress) {
          return std::nullopt;
        }
        if (characteristic.subscription_token.has_value()) {
          snapshot.characteristics.emplace_back(service_id, characteristic_id);
        }
      }
    }
    return snapshot;
  }

  bool ReplaceGattMapIfUnchanged(
      std::unordered_map<std::string, GattServiceObject> &replacement,
      const uint64_t expected_revision,
      std::unordered_map<std::string, GattServiceObject> &previous) {
    std::lock_guard<std::mutex> lock(gatt_mutex);
    if (!IsActive() || gatt_revision != expected_revision ||
        !gatt_operations.IsIdle()) {
      return false;
    }
    for (const auto &[service_id, service] : gatt_map) {
      (void)service_id;
      for (const auto &[characteristic_id, characteristic] :
           service.characteristics) {
        (void)characteristic_id;
        if (characteristic.notification_operation_in_progress) {
          return false;
        }
      }
    }
    previous.swap(gatt_map);
    gatt_map.swap(replacement);
    ++gatt_revision;
    return true;
  }

  bool BeginGattRefresh() {
    std::lock_guard<std::mutex> lock(gatt_mutex);
    if (!IsActive()) {
      return false;
    }
    if (gatt_refresh_in_progress) {
      gatt_refresh_requested = true;
      return false;
    }
    gatt_refresh_in_progress = true;
    return true;
  }

  bool FinishGattRefresh() {
    std::lock_guard<std::mutex> lock(gatt_mutex);
    const bool repeat = gatt_refresh_requested;
    gatt_refresh_requested = false;
    gatt_refresh_in_progress = repeat;
    return repeat;
  }

  void RequestGattRefresh() {
    std::lock_guard<std::mutex> lock(gatt_mutex);
    if (IsActive()) {
      gatt_refresh_requested = true;
    }
  }

  bool BeginNotificationOperation(const std::string &service_uuid,
                                  const std::string &characteristic_uuid,
                                  GattCharacteristicObject &characteristic) {
    std::lock_guard<std::mutex> lock(gatt_mutex);
    if (!IsActive()) {
      return false;
    }
    const auto service = gatt_map.find(service_uuid);
    if (service == gatt_map.end()) {
      return false;
    }
    const auto found =
        service->second.characteristics.find(characteristic_uuid);
    if (found == service->second.characteristics.end() ||
        found->second.notification_operation_in_progress) {
      return false;
    }
    found->second.notification_operation_in_progress = true;
    ++gatt_revision;
    characteristic = found->second;
    return true;
  }

  bool UpdateNotificationOperationToken(
      const std::string &service_uuid, const std::string &characteristic_uuid,
      const std::optional<event_token> &subscription_token) {
    std::lock_guard<std::mutex> lock(gatt_mutex);
    if (!IsActive()) {
      return false;
    }
    const auto service = gatt_map.find(service_uuid);
    if (service == gatt_map.end()) {
      return false;
    }
    const auto found =
        service->second.characteristics.find(characteristic_uuid);
    if (found == service->second.characteristics.end() ||
        !found->second.notification_operation_in_progress) {
      return false;
    }
    found->second.subscription_token = subscription_token;
    ++gatt_revision;
    return true;
  }

  bool FinishNotificationOperation(
      const std::string &service_uuid, const std::string &characteristic_uuid,
      const std::optional<event_token> &subscription_token) {
    std::lock_guard<std::mutex> lock(gatt_mutex);
    if (!IsActive()) {
      return false;
    }
    const auto service = gatt_map.find(service_uuid);
    if (service == gatt_map.end()) {
      return false;
    }
    const auto found =
        service->second.characteristics.find(characteristic_uuid);
    if (found == service->second.characteristics.end() ||
        !found->second.notification_operation_in_progress) {
      return false;
    }
    found->second.subscription_token = subscription_token;
    found->second.notification_operation_in_progress = false;
    ++gatt_revision;
    return true;
  }
};

class BleShieldPlugin : public flutter::Plugin,
                           public BleShieldNativePlatformChannel {
public:
  static void RegisterWithRegistrar(flutter::PluginRegistrarWindows *registrar);

  BleShieldPlugin(flutter::PluginRegistrarWindows *registrar);

  ~BleShieldPlugin();

  // Disallow copy and assign.
  BleShieldPlugin(const BleShieldPlugin &) = delete;
  BleShieldPlugin &operator=(const BleShieldPlugin &) = delete;

private:
  static void SuccessCallback() {}
  static void ErrorCallback(const FlutterError &error) {
    // Ignore ChannelConnection Error, This might occur because of HotReload
    if (error.code() != "channel-error") {
      std::cout << "ErrorCode: " << error.code()
                << " Message: " << error.message() << std::endl;
    }
  }
  static int64_t GetCurrentTimestampMillis() {
    return std::chrono::duration_cast<std::chrono::milliseconds>(
               std::chrono::system_clock::now().time_since_epoch())
        .count();
  }
  static int64_t GetCurrentTimestampMicros() {
    return std::chrono::duration_cast<std::chrono::microseconds>(
               std::chrono::system_clock::now().time_since_epoch())
        .count();
  }

  flutter::PluginRegistrarWindows *registrar_;
  bool initialized_ = false;

  // Per plugin instance (one per FlutterEngine): the callback channels. Events
  // must go through this instance's messenger; a process-global channel would
  // be overwritten by the next engine's registration and reset on any engine's
  // teardown, dropping the surviving engine's callbacks.
  std::unique_ptr<BleShieldNativeCallbackChannel> callback_channel_;

  // PostCentralReport posts callbacks that capture this
  // instance's channel; the few posted directly capture `this` for other state.
  // Both are safe because the destructor shuts this handler down before it
  // resets the channels, and Shutdown drops still-queued callbacks instead of
  // running them.
  BleShieldNativeUiThreadHandler ui_thread_handler_;
  AsyncOperationTracker callback_operations_;
  AsyncOperationTracker initialization_operations_;
  AsyncOperationTracker cleanup_operations_;
  // Protected by connected_devices_mutex_; leases outlive map removal.
  std::unordered_map<uint64_t, AsyncOperationTracker> connection_cleanup_;
  Radio bluetooth_radio_{nullptr};
  RadioState old_radio_state_ = RadioState::Unknown;
  BluetoothLEAdvertisementWatcher bluetooth_le_watcher_{nullptr};
  DeviceWatcher device_watcher_{nullptr};

  std::unordered_map<uint64_t, std::shared_ptr<BluetoothDeviceAgent>>
      connected_devices_{};
  std::unordered_map<uint64_t, uint64_t> connect_generations_{};
  std::unordered_set<uint64_t> pending_connects_{};
  uint64_t next_connect_generation_ = 0;
  std::mutex connected_devices_mutex_;
  ThreadSafeMap<std::string, DeviceInformation> device_watcher_devices_{};
  ThreadSafeMap<std::string, BleShieldNativeScanResult> scan_results_{};
  // Addresses Windows has already handed over as a *connectable* packet. A scan
  // response arrives as its own, non-connectable event; this map tracks which
  // addresses were heard as connectable so scan responses preserve their
  // connectable state.
  ThreadSafeMap<std::string, bool> connectable_heard_{};
  // Maps DeviceInformation.Id() -> MAC address string used as key in
  // device_watcher_devices_
  ThreadSafeMap<std::string, std::string> device_watcher_id_to_mac_{};

  event_token bluetooth_le_watcher_received_token_;
  event_token bluetooth_le_watcher_stopped_token_;
  event_token device_watcher_added_token_;
  event_token device_watcher_updated_token_;
  event_token device_watcher_removed_token_;
  event_token device_watcher_enumeration_completed_token_;
  event_token device_watcher_stopped_token_;
  event_revoker<IRadio> radio_state_changed_revoker_;

  void InitializeAsync();
  // Post `report` to the UI thread with this instance's callback channel. Keeps
  // channel access in one place, and the callback never needs to capture
  // `this`. The caller must hold a `callback_operations_` lease: the channel
  // pointer is read here, on the caller's thread, and the destructor only
  // resets the channels once every lease has been released.
  void PostCentralReport(
      std::function<void(BleShieldNativeCallbackChannel *)> &&report);
  fire_and_forget ConnectAsync(uint64_t bluetooth_address,
                               uint64_t connect_generation);
  fire_and_forget TrackMtuAsync(
      std::shared_ptr<BluetoothDeviceAgent> device_agent);
  void ReportMtu(const std::weak_ptr<BluetoothDeviceAgent> &device_agent,
                 const std::string &device_id);
  fire_and_forget RefreshGattServicesAsync(
      uint64_t bluetooth_address,
      std::shared_ptr<BluetoothDeviceAgent> device_agent);
  fire_and_forget SetNotifiableAsync(
      std::string device_id, std::string service, std::string characteristic,
      BleInputProperty ble_input_property,
      std::function<void(std::optional<FlutterError> reply)> result);
  fire_and_forget PairAsync(const std::string &device_id,
                            std::function<void(ErrorOr<bool> reply)> result);
  fire_and_forget CustomPairAsync(
      const std::string &device_id,
      std::function<void(ErrorOr<bool> reply)> result);
  static fire_and_forget GetSystemDevicesAsync(
      std::vector<std::string> with_services,
      std::function<void(ErrorOr<flutter::EncodableList> reply)> result);
  static fire_and_forget IsPairedAsync(
      const std::string &device_id,
      std::function<void(ErrorOr<bool> reply)> result);
  fire_and_forget DiscoverServicesAsync(
      const std::string &device_id, bool with_descriptors,
      std::function<void(ErrorOr<flutter::EncodableList> reply)> result);

  void PairingRequestedHandler(
      DeviceInformationCustomPairing sender,
      const DevicePairingRequestedEventArgs &event_args);

  void RadioStateChanged(const Radio &sender, const IInspectable &);
  void SetupDeviceWatcher();
  void DisposeDeviceWatcher();
  void PushUniversalScanResult(BleShieldNativeScanResult scan_result,
                               bool is_connectable, bool is_scan_response);
  void BluetoothLeWatcherReceived(
      const BluetoothLEAdvertisementWatcher &sender,
      const BluetoothLEAdvertisementReceivedEventArgs &args);
  void OnDeviceInfoReceived(const DeviceInformation &device_info);
  void BluetoothLeDeviceConnectionStatusChanged(const BluetoothLEDevice &sender,
                                                const IInspectable &args);
  void BluetoothLeDeviceGattServicesChanged(const BluetoothLEDevice &sender,
                                            const IInspectable &args);
  std::shared_ptr<BluetoothDeviceAgent> GetConnectedDevice(
      uint64_t bluetooth_address);
  void InvalidateConnectAttempt(uint64_t bluetooth_address);
  std::shared_ptr<BluetoothDeviceAgent> RemoveConnectedDevice(
      uint64_t bluetooth_address,
      const BluetoothLEDevice *expected_device = nullptr,
      uint64_t *removed_generation = nullptr);
  bool InstallConnectedDevice(
      uint64_t bluetooth_address, uint64_t connect_generation,
      std::shared_ptr<BluetoothDeviceAgent> device_agent,
      std::shared_ptr<BluetoothDeviceAgent> &previous_device_agent);
  bool NotifyConnectedIfCurrent(uint64_t bluetooth_address,
                                uint64_t connect_generation,
                                const BluetoothLEDevice &expected_device);
  void NotifyConnectFailureIfCurrent(uint64_t bluetooth_address,
                                     uint64_t connect_generation,
                                     const std::string &error_message) noexcept;
  void NotifyConnectionChanged(
      uint64_t bluetooth_address, bool connected,
      std::optional<std::string> error = std::nullopt,
      std::optional<uint64_t> expected_generation = std::nullopt);
  void NotifyConnectionException(
      uint64_t bluetooth_address, const std::string &error_message,
      const BluetoothLEDevice *expected_device = nullptr);
  bool CleanConnection(uint64_t bluetooth_address,
                       const BluetoothLEDevice *expected_device = nullptr,
                       uint64_t *removed_generation = nullptr);
  void DisposeConnection(
      const std::shared_ptr<BluetoothDeviceAgent> &device_agent);
  // Requires connected_devices_mutex_. Also prunes idle entries of other
  // addresses.
  AsyncOperationTracker::Lease
  ReserveAddressCleanupLocked(uint64_t bluetooth_address);
  // Requires connected_devices_mutex_. Does not deactivate or close objects.
  void ReserveConnectionCleanupLocked(
      const std::shared_ptr<BluetoothDeviceAgent> &device_agent);
  static fire_and_forget DisposeConnectionAsync(
      std::shared_ptr<BluetoothDeviceAgent> device_agent,
      AsyncOperationTracker::Lease cleanup_lease,
      AsyncOperationTracker::Lease connection_cleanup_lease);
  // Disposes a connection attempt that never became a BluetoothDeviceAgent.
  // Like DisposeConnection, closes the WinRT objects off Flutter's UI thread
  // and holds the address's cleanup reservation until Close returns.
  void DisposePartialConnection(
      uint64_t bluetooth_address, BluetoothLEDevice device,
      std::unordered_map<std::string, GattServiceObject> gatt_map,
      std::optional<event_token> connection_status_changed_token,
      std::optional<event_token> gatt_services_changed_token);
  static fire_and_forget DisposePartialConnectionAsync(
      BluetoothLEDevice device,
      std::unordered_map<std::string, GattServiceObject> gatt_map,
      std::optional<event_token> connection_status_changed_token,
      std::optional<event_token> gatt_services_changed_token,
      AsyncOperationTracker::Lease cleanup_lease,
      AsyncOperationTracker::Lease connection_cleanup_lease);
  void ResetState();
  static void DisposeServices(
      const std::shared_ptr<BluetoothDeviceAgent> &device_agent);
  static void DisposeGattMap(
      std::unordered_map<std::string, GattServiceObject> gatt_map,
      const std::vector<GattDeviceService> *retained_services = nullptr);

  event_token RegisterGattValueChangedHandler(
      const std::shared_ptr<BluetoothDeviceAgent> &device_agent,
      const std::string &device_id, const std::string &characteristic_id,
      const GattCharacteristic &characteristic);
  void GattCharacteristicValueChanged(
      const std::weak_ptr<BluetoothDeviceAgent> &device_agent,
      const std::string &device_id, const std::string &characteristic_id,
      const GattValueChangedEventArgs &args);
  // BleShieldNativePlatformChannel implementation.
  void GetBluetoothAvailabilityState(
      std::function<void(ErrorOr<AvailabilityState> reply)> result) override;
  void EnableBluetooth(
      std::function<void(ErrorOr<bool> reply)> result) override;
  void DisableBluetooth(
      std::function<void(ErrorOr<bool> reply)> result) override;
  ErrorOr<BleConnectionState> GetConnectionState(
      const std::string &device_id) override;
  std::optional<FlutterError> SetLogLevel(
      const BleLogLevel &log_level) override;
  std::optional<FlutterError> StartScan(
      const UniversalScanFilter *filter,
      const UniversalScanConfig *config) override;
  std::optional<FlutterError> StopScan() override;
  ErrorOr<bool> IsScanning() override;
  void RequestDevice(
      const AppleAccessorySetupOptions &options,
      std::function<void(ErrorOr<UniversalDevicePickerResult> reply)> result)
      override;
  std::optional<FlutterError> Connect(
      const std::string &device_id, const bool *auto_connect,
      const ConnectionPlatformConfig *platform_config) override;
  std::optional<FlutterError> Disconnect(const std::string &device_id) override;
  ErrorOr<bool> HasPermissions(bool with_android_fine_location) override;
  void RequestPermissions(
      bool with_android_fine_location,
      std::function<void(std::optional<FlutterError> reply)> result) override;
  void DiscoverServices(
      const std::string &device_id, bool with_descriptors,
      const DiscoverServicesPlatformConfig *platform_config,
      std::function<void(ErrorOr<flutter::EncodableList> reply)> result)
      override;
  void SetNotifiable(
      const std::string &device_id, const std::string &service,
      const std::string &characteristic,
      const BleInputProperty &ble_input_property,
      const int64_t *service_instance_id,
      const int64_t *characteristic_instance_id,
      std::function<void(std::optional<FlutterError> reply)> result) override;
  // The instance ids of the GATT calls are accepted and ignored: Windows
  // resolves by UUID, and Dart reports no instance-id support here, so it
  // sends none.
  void ReadValue(
      const std::string &device_id, const std::string &service,
      const std::string &characteristic, const int64_t *service_instance_id,
      const int64_t *characteristic_instance_id,
      std::function<void(ErrorOr<std::vector<uint8_t>> reply)> result) override;
  void ReadDescriptorValue(
      const std::string &device_id, const std::string &service,
      const std::string &characteristic, const std::string &descriptor,
      const int64_t *service_instance_id,
      const int64_t *characteristic_instance_id,
      const int64_t *descriptor_instance_id,
      std::function<void(ErrorOr<std::vector<uint8_t>> reply)> result) override;
  void WriteValue(
      const std::string &device_id, const std::string &service,
      const std::string &characteristic, const std::vector<uint8_t> &value,
      const BleOutputProperty &ble_output_property,
      const int64_t *service_instance_id,
      const int64_t *characteristic_instance_id,
      std::function<void(std::optional<FlutterError> reply)> result) override;
  void WriteDescriptorValue(
      const std::string &device_id, const std::string &service,
      const std::string &characteristic, const std::string &descriptor,
      const std::vector<uint8_t> &value, const int64_t *service_instance_id,
      const int64_t *characteristic_instance_id,
      const int64_t *descriptor_instance_id,
      std::function<void(std::optional<FlutterError> reply)> result) override;
  void RequestMtu(const std::string &device_id, int64_t expected_mtu,
                  std::function<void(ErrorOr<int64_t> reply)> result) override;
  void RequestConnectionPriority(
      const std::string &device_id, const BleConnectionPriority &priority,
      std::function<void(std::optional<FlutterError> reply)> result) override;
  void ReadRssi(const std::string &device_id,
                std::function<void(ErrorOr<int64_t> reply)> result) override;
  void IsPaired(const std::string &device_id,
                std::function<void(ErrorOr<bool> reply)> result) override;
  void Pair(const std::string &device_id,
            std::function<void(ErrorOr<bool> reply)> result) override;
  void UnPair(
      const std::string &device_id,
      std::function<void(std::optional<FlutterError> reply)> result) override;
  void GetSystemDevices(
      const flutter::EncodableList &with_services,
      std::function<void(ErrorOr<flutter::EncodableList> reply)> result)
      override;
};

}  // namespace ble_shield

#endif  // FLUTTER_PLUGIN_BLE_SHIELD_PLUGIN_H_
