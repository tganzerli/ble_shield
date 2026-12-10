// ReSharper disable CppTooWideScopeInitStatement
// ReSharper disable CppTooWideScope
#include "ble_shield_plugin.h"
#include <windows.h>

#include <flutter/plugin_registrar_windows.h>

#include <algorithm>
#include <cctype>
#include <iomanip>
#include <memory>
#include <regex>
#include <sstream>
#include <utility>

#include "advertisement_uuid.h"
#include "enum_parser.h"
#include "callback_drain.h"
#include "generated/ble_shield.g.h"
#include "helper/ble_shield_logger.h"
#include "helper/universal_enum.h"
#include "helper/utils.h"
#include "pin_entry.h"
#include "scan_result_merge.h"
#include "ble_shield_filter_util.h"

namespace ble_shield {
using ble_shield::ErrorOr;
using ble_shield::BleShieldNativeCallbackChannel;
using ble_shield::BleShieldNativePlatformChannel;
using ble_shield::BleShieldNativeScanResult;

const auto is_connectable_key =
    L"System.Devices.Aep.Bluetooth.Le.IsConnectable";
const auto is_connected_key = L"System.Devices.Aep.IsConnected";
const auto is_paired_key = L"System.Devices.Aep.IsPaired";
const auto is_present_key = L"System.Devices.Aep.IsPresent";
const auto device_address_key = L"System.Devices.Aep.DeviceAddress";
const auto signal_strength_key = L"System.Devices.Aep.SignalStrength";

namespace {
template <typename Reply, typename Value>
void safe_reply(const char *context, const Reply &reply,
                Value &&value) noexcept {
  try {
    reply(std::forward<Value>(value));
  } catch (const hresult_error &err) {
    try {
      BleShieldNativeLogger::LogError(
          std::string(context) + " reply hresult_error hr=" +
          std::to_string(err.code()) + " msg=" + to_string(err.message()));
    } catch (...) {
    }
  } catch (const std::exception &err) {
    try {
      BleShieldNativeLogger::LogError(std::string(context) +
                                   " reply std::exception: " + err.what());
    } catch (...) {
    }
  } catch (...) {
    try {
      BleShieldNativeLogger::LogError(std::string(context) +
                                   " reply unknown exception");
    } catch (...) {
    }
  }
}

IPropertyValue lookup_i_property_value(
    const IMapView<hstring, IInspectable> &properties, const hstring &key,
    const char *property_name, const char *context) {
  try {
    auto value = properties.Lookup(key).try_as<IPropertyValue>();
    if (!value) {
      BleShieldNativeLogger::LogError(std::string(context) +
                                   ": unexpected type for " + property_name +
                                   " property");
    }
    return value;
  } catch (const hresult_error &err) {
    BleShieldNativeLogger::LogError(
        std::string(context) + ": failed to lookup " + property_name +
        " property (hr=" + std::to_string(err.code()) + ")");
    return nullptr;
  }
}
}  // namespace

void BleShieldPlugin::RegisterWithRegistrar(
    flutter::PluginRegistrarWindows *registrar) {
  auto plugin = std::make_unique<BleShieldPlugin>(registrar);
  BleShieldNativePlatformChannel::SetUp(registrar->messenger(), plugin.get());
  registrar->AddPlugin(std::move(plugin));
}

BleShieldPlugin::BleShieldPlugin(
    flutter::PluginRegistrarWindows *registrar)
    : registrar_(registrar),
      callback_channel_(std::make_unique<BleShieldNativeCallbackChannel>(
          registrar->messenger())),
      ui_thread_handler_(registrar) {
  InitializeAsync();
}

void BleShieldPlugin::PostCentralReport(
    std::function<void(BleShieldNativeCallbackChannel *)> &&report) {
  auto *channel = callback_channel_.get();
  ui_thread_handler_.Post(
      [channel, report = std::move(report)] { report(channel); });
}

BleShieldPlugin::~BleShieldPlugin() {
  // Stop new WinRT callbacks from entering, let callbacks which already hold a
  // lease finish while every member is still alive, then release owned state.
  callback_operations_.Close();
  initialization_operations_.Close();
  // Invariant: the raw system-operation Completed handler finishes
  // independently of this UI apartment and only queues publication. Do not
  // replace it with an apartment-affine continuation: this drain deliberately
  // does not pump. Teardown must wait for every acquired lease to avoid
  // destroying live state.
  while (!initialization_operations_.WaitUntilIdleFor(
      std::chrono::milliseconds(10))) {
  }
  WaitForCallbacksWithMessagePump(callback_operations_);
  ResetState();
  cleanup_operations_.Close();
  // Disposal owns its agent/lease and finishes on MTA without a UI
  // continuation. Pumping here would re-enter application code during engine
  // teardown.
  WaitForCallbacksWithoutMessagePump(cleanup_operations_);
  ui_thread_handler_.Shutdown();
  callback_channel_.reset();
}

// BleShieldNativePlatformChannel implementation.
void BleShieldPlugin::GetBluetoothAvailabilityState(
    std::function<void(ErrorOr<AvailabilityState> reply)> result) {
  if (!bluetooth_radio_) {
    if (!initialized_) {
      result(AvailabilityState::kUnknown);
    } else {
      result(AvailabilityState::kUnsupported);
    }
  } else {
    result(get_availability_state_from_radio(bluetooth_radio_.State()));
  }
};

void BleShieldPlugin::EnableBluetooth(
    std::function<void(ErrorOr<bool> reply)> result) {
  if (!bluetooth_radio_) {
    result(create_flutter_error(BleShieldNativeErrorCode::kBluetoothNotAvailable,
                                "Bluetooth is not available"));
    return;
  }

  if (bluetooth_radio_.State() == RadioState::On) {
    result(true);
    return;
  }

  bluetooth_radio_.SetStateAsync(RadioState::On)
      .Completed([result](const IAsyncOperation<RadioAccessStatus> &sender,
                          const AsyncStatus args) {
        try {
          if (args != AsyncStatus::Completed) {
            safe_reply(
                "EnableBluetooth", result,
                create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                     args == AsyncStatus::Canceled
                                         ? "Enable bluetooth was cancelled"
                                         : "Failed to enable bluetooth"));
            return;
          }
          if (const auto radio_access_status = sender.GetResults();
              radio_access_status == RadioAccessStatus::Allowed) {
            safe_reply("EnableBluetooth", result, true);
          } else {
            safe_reply("EnableBluetooth", result,
                       create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                            "Failed to enable bluetooth"));
          }
        } catch (const hresult_error &err) {
          safe_reply("EnableBluetooth", result,
                     create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                          to_string(err.message()),
                                          std::to_string(err.code())));
        } catch (...) {
          safe_reply("EnableBluetooth", result, create_flutter_unknown_error());
        }
      });
}

void BleShieldPlugin::RequestDevice(
    const AppleAccessorySetupOptions &,
    std::function<void(ErrorOr<UniversalDevicePickerResult> reply)> result) {
  result(create_flutter_error(BleShieldNativeErrorCode::kNotSupported,
                              "AccessorySetupKit is only supported on iOS 18+"));
}

void BleShieldPlugin::DisableBluetooth(
    std::function<void(ErrorOr<bool> reply)> result) {
  if (!bluetooth_radio_) {
    result(create_flutter_error(BleShieldNativeErrorCode::kBluetoothNotAvailable,
                                "Bluetooth is not available"));
    return;
  }

  if (bluetooth_radio_.State() == RadioState::Off) {
    result(true);
    return;
  }

  bluetooth_radio_.SetStateAsync(RadioState::Off)
      .Completed([result](IAsyncOperation<RadioAccessStatus> const &sender,
                          AsyncStatus const args) {
        try {
          if (args != AsyncStatus::Completed) {
            safe_reply(
                "DisableBluetooth", result,
                create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                     args == AsyncStatus::Canceled
                                         ? "Disable bluetooth was cancelled"
                                         : "Failed to disable bluetooth"));
            return;
          }
          if (const auto radio_access_status = sender.GetResults();
              radio_access_status == RadioAccessStatus::Allowed) {
            safe_reply("DisableBluetooth", result, true);
          } else {
            safe_reply("DisableBluetooth", result,
                       create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                            "Failed to disable bluetooth"));
          }
        } catch (const hresult_error &err) {
          safe_reply("DisableBluetooth", result,
                     create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                          to_string(err.message()),
                                          std::to_string(err.code())));
        } catch (...) {
          safe_reply("DisableBluetooth", result,
                     create_flutter_unknown_error());
        }
      });
}

ErrorOr<bool> BleShieldPlugin::HasPermissions(
    bool with_android_fine_location) {
  // Windows does not require runtime permissions for Bluetooth
  return true;
}

void BleShieldPlugin::RequestPermissions(
    bool with_android_fine_location,
    std::function<void(std::optional<FlutterError> reply)> result) {
  // Windows does not require runtime permissions for Bluetooth
  result(std::nullopt);
  return;
}

std::optional<FlutterError> BleShieldPlugin::StartScan(
    const UniversalScanFilter *filter, const UniversalScanConfig *config) {
  if (!bluetooth_radio_ || bluetooth_radio_.State() != RadioState::On) {
    return create_flutter_error(BleShieldNativeErrorCode::kBluetoothNotAvailable,
                                "Bluetooth is not available");
  }

  try {
    SetupDeviceWatcher();
    scan_results_.clear();
    connectable_heard_.clear();
    const DeviceWatcherStatus device_watcher_status = device_watcher_.Status();
    // std::cout << "DeviceWatcherState: " <<
    // DeviceWatcherStatusToString(deviceWatcherStatus) << std::endl;
    // DeviceWatcher can only start if its in Created, Stopped, or Aborted state
    if (device_watcher_status == DeviceWatcherStatus::Created ||
        device_watcher_status == DeviceWatcherStatus::Stopped ||
        device_watcher_status == DeviceWatcherStatus::Aborted) {
      device_watcher_.Start();
    } else if (device_watcher_status == DeviceWatcherStatus::Stopping) {
      return create_flutter_error(
          BleShieldNativeErrorCode::kStoppingScanInProgress,
          "StoppingScan in progress");
    }

    // Setup LeWatcher and apply filters
    if (!bluetooth_le_watcher_) {
      bluetooth_le_watcher_ = BluetoothLEAdvertisementWatcher();
      bluetooth_le_watcher_.ScanningMode(BluetoothLEScanningMode::Active);
      try {
        bluetooth_le_watcher_.AllowExtendedAdvertisements(true);
      } catch (const hresult_error &err) {
        // Expected on Windows builds before 10.0.19041 (the property requires
        // UniversalApiContract v10) or on adapters without Bluetooth 5 support.
        // Scans continue with legacy advertisements only.
        BleShieldNativeLogger::LogWarning(
            "Extended advertisements unavailable hr=" +
            std::to_string(err.code()) + " msg=" + to_string(err.message()));
      } catch (...) {
        log_and_swallow_unknown("StartScan AllowExtendedAdvertisements");
      }
      resetScanFilter();

      if (filter != nullptr) {
        BleShieldNativeLogger::LogInfo("Using Custom Scan Filter");
        setScanFilter(*filter);
      }

      const auto callback_operations = callback_operations_;
      bluetooth_le_watcher_received_token_ = bluetooth_le_watcher_.Received(
          [this, callback_operations](const auto &sender, const auto &args) {
            const auto callback = callback_operations.TryAcquire();
            if (!callback.has_value())
              return;
            BluetoothLeWatcherReceived(sender, args);
          });
      // The watcher stops by itself on a radio or adapter error: report it
      // (onScanFailed) with the raw BluetoothError. A requested stop removes
      // this handler before Stop(), and a clean stop reports Success.
      bluetooth_le_watcher_stopped_token_ = bluetooth_le_watcher_.Stopped(
          [this, callback_operations](
              const auto &,
              const BluetoothLEAdvertisementWatcherStoppedEventArgs &args) {
            const auto callback = callback_operations.TryAcquire();
            if (!callback.has_value())
              return;
            const auto error = args.Error();
            if (error == BluetoothError::Success)
              return;
            const auto error_code = static_cast<int64_t>(error);
            BleShieldNativeLogger::LogError(
                "Advertisement watcher stopped with BluetoothError " +
                std::to_string(error_code));
            PostCentralReport(
                [error_code](BleShieldNativeCallbackChannel *channel) {
                  channel->OnScanFailed(error_code, SuccessCallback,
                                        ErrorCallback);
                });
          });
    }
    bluetooth_le_watcher_.Start();
    return std::nullopt;
  } catch (const hresult_error &err) {
    StopScan();
    BleShieldNativeLogger::LogError(
        "StartScan hresult_error hr=" + std::to_string(err.code()) +
        " msg=" + to_string(err.message()));
    return create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                to_string(err.message()),
                                std::to_string(err.code()));
  } catch (...) {
    StopScan();
    BleShieldNativeLogger::LogError("Unknown error StartScan");
    return create_flutter_error(BleShieldNativeErrorCode::kUnknownError,
                                "Unknown error");
  }
};

std::optional<FlutterError> BleShieldPlugin::StopScan() {
  try {
    if (bluetooth_le_watcher_) {
      // Before Stop(), so a requested stop is never reported as a failure.
      try {
        bluetooth_le_watcher_.Stopped(bluetooth_le_watcher_stopped_token_);
      } catch (...) {
        log_and_swallow_unknown("StopScan unregister watcher stopped handler");
      }
      try {
        bluetooth_le_watcher_.Received(bluetooth_le_watcher_received_token_);
      } catch (...) {
        log_and_swallow_unknown("StopScan unregister advertisement watcher");
      }
      try {
        bluetooth_le_watcher_.Stop();
      } catch (...) {
        log_and_swallow_unknown("StopScan stop advertisement watcher");
      }
    }
    bluetooth_le_watcher_ = nullptr;
    DisposeDeviceWatcher();
    scan_results_.clear();
    connectable_heard_.clear();
    return std::nullopt;
  } catch (const hresult_error &err) {
    const int error_code = err.code();
    BleShieldNativeLogger::LogError("StopScanLog: " + to_string(err.message()) +
                                 " ErrorCode: " + std::to_string(error_code));
    return create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                to_string(err.message()),
                                std::to_string(error_code));
  } catch (...) {
    return create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                "Failed to Stop");
  }
};

ErrorOr<bool> BleShieldPlugin::IsScanning() {
  if (bluetooth_le_watcher_ != nullptr) {
    try {
      return bluetooth_le_watcher_.Status() ==
             BluetoothLEAdvertisementWatcherStatus::Started;
    } catch (...) {
    }
  }
  return false;
}

ErrorOr<BleConnectionState> BleShieldPlugin::GetConnectionState(
    const std::string &device_id) {
  try {
    const auto device_agent = GetConnectedDevice(str_to_mac_address(device_id));
    if (!device_agent || !device_agent->IsActive()) {
      return BleConnectionState::kDisconnected;
    }

    if (device_agent->device.ConnectionStatus() ==
        BluetoothConnectionStatus::Connected) {
      return BleConnectionState::kConnected;
    }
    return BleConnectionState::kDisconnected;
  } catch (const hresult_error &err) {
    return create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                to_string(err.message()),
                                std::to_string(err.code()));
  } catch (const FlutterError &err) {
    return err;
  } catch (...) {
    return create_flutter_unknown_error("Failed to get connection state");
  }
}

std::optional<FlutterError> BleShieldPlugin::SetLogLevel(
    const BleLogLevel &log_level) {
  BleShieldNativeLogger::SetLogLevel(log_level);
  return std::nullopt;
}

std::optional<FlutterError> BleShieldPlugin::Connect(
    const std::string &device_id, const bool *auto_connect,
    const ConnectionPlatformConfig *platform_config) {
  // Note: autoConnect is not directly supported on Windows platform
  // Note: platformConfig carries platform-specific options
  const auto bluetooth_address = str_to_mac_address(device_id);
  std::shared_ptr<BluetoothDeviceAgent> stale_device;
  std::optional<uint64_t> connect_generation;
  {
    std::lock_guard<std::mutex> lock(connected_devices_mutex_);
    const auto existing = connected_devices_.find(bluetooth_address);
    if (existing != connected_devices_.end()) {
      bool is_connected = false;
      try {
        is_connected = existing->second->IsActive() &&
                       existing->second->device.ConnectionStatus() ==
                           BluetoothConnectionStatus::Connected;
      } catch (const hresult_error &err) {
        BleShieldNativeLogger::LogWarning(
            "Connect: failed to inspect existing connection hr=" +
            std::to_string(err.code()));
      } catch (...) {
        BleShieldNativeLogger::LogWarning(
            "Connect: failed to inspect existing connection");
      }
      if (is_connected) {
        const auto generation = connect_generations_.find(bluetooth_address);
        NotifyConnectionChanged(
            bluetooth_address, true, std::nullopt,
            generation == connect_generations_.end() ? 0 : generation->second);
        return std::nullopt;
      }

      stale_device = existing->second;
      ReserveConnectionCleanupLocked(stale_device);
      connected_devices_.erase(existing);
    }

    if (pending_connects_.find(bluetooth_address) == pending_connects_.end()) {
      connect_generation = ++next_connect_generation_;
      connect_generations_.insert_or_assign(bluetooth_address,
                                            connect_generation.value());
      pending_connects_.insert(bluetooth_address);
    }
  }

  DisposeConnection(stale_device);
  if (connect_generation.has_value()) {
    ConnectAsync(bluetooth_address, connect_generation.value());
  }
  return std::nullopt;
};

std::optional<FlutterError> BleShieldPlugin::Disconnect(
    const std::string &device_id) {
  const auto device_address = str_to_mac_address(device_id);
  InvalidateConnectAttempt(device_address);
  uint64_t disconnect_generation = 0;
  DisposeConnection(
      RemoveConnectedDevice(device_address, nullptr, &disconnect_generation));
  NotifyConnectionChanged(device_address, false, std::nullopt,
                          disconnect_generation);
  return std::nullopt;
}

void BleShieldPlugin::DiscoverServices(
    const std::string &device_id, bool with_descriptors,
    const DiscoverServicesPlatformConfig * /*platform_config*/,
    std::function<void(ErrorOr<flutter::EncodableList> reply)> result) {
  // No GATT cache control on WinRT; platform_config is ignored.
  DiscoverServicesAsync(device_id, with_descriptors, result);
}

void BleShieldPlugin::SetNotifiable(
    const std::string &device_id, const std::string &service,
    const std::string &characteristic,
    const BleInputProperty &ble_input_property,
    const int64_t * /*service_instance_id*/,
    const int64_t * /*characteristic_instance_id*/,
    std::function<void(std::optional<FlutterError> reply)> result) {
  SetNotifiableAsync(device_id, service, characteristic, ble_input_property,
                     result);
};

void BleShieldPlugin::ReadValue(
    const std::string &device_id, const std::string &service,
    const std::string &characteristic, const int64_t * /*service_instance_id*/,
    const int64_t * /*characteristic_instance_id*/,
    std::function<void(ErrorOr<std::vector<uint8_t>> reply)> result) {
  BleShieldNativeLogger::LogDebugWithTimestamp("READ -> " + device_id + " " +
                                            service + " " + characteristic);
  try {
    const auto bluetooth_agent =
        GetConnectedDevice(str_to_mac_address(device_id));
    if (!bluetooth_agent) {
      result(create_flutter_error(BleShieldNativeErrorCode::kDeviceNotFound,
                                  "Unknown devicesId:" + device_id));
      return;
    }

    const auto gatt_characteristic_lease =
        bluetooth_agent->FetchCharacteristicForOperation(service,
                                                         characteristic);
    const GattCharacteristic gatt_characteristic =
        gatt_characteristic_lease.characteristic.obj;

    const auto properties = gatt_characteristic.CharacteristicProperties();
    if ((properties & GattCharacteristicProperties::Read) ==
        GattCharacteristicProperties::None) {
      result(create_flutter_error(
          BleShieldNativeErrorCode::kCharacteristicDoesNotSupportRead,
          "Characteristic does not support read"));
      return;
    }

    gatt_characteristic.ReadValueAsync(BluetoothCacheMode::Uncached)
        .Completed([bluetooth_agent, gatt_characteristic_lease, device_id,
                    service, characteristic,
                    result](IAsyncOperation<GattReadResult> const &sender,
                            AsyncStatus const args) {
          try {
            if (!bluetooth_agent->IsActive()) {
              safe_reply("ReadValue", result,
                         create_flutter_error(
                             BleShieldNativeErrorCode::kDeviceDisconnected,
                             "Device disconnected during read"));
              return;
            }
            if (args != AsyncStatus::Completed) {
              safe_reply("ReadValue", result,
                         create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                              args == AsyncStatus::Canceled
                                                  ? "Read was cancelled"
                                                  : "Read failed"));
              return;
            }
            const auto read_value_result = sender.GetResults();
            const auto status = read_value_result.Status();
            if (status != GattCommunicationStatus::Success) {
              BleShieldNativeLogger::LogError(
                  "READ_FAILED <- " + device_id + " " + service + " " +
                  characteristic +
                  " status=" + std::to_string(static_cast<int>(status)));
              safe_reply("ReadValue", result,
                         create_flutter_error_from_gatt_result(
                             status, read_value_result.ProtocolError()));
            } else {
              if (!bluetooth_agent->IsActive()) {
                safe_reply("ReadValue", result,
                           create_flutter_error(
                               BleShieldNativeErrorCode::kDeviceDisconnected,
                               "Device disconnected during read"));
                return;
              }
              safe_reply("ReadValue", result,
                         to_bytevc(read_value_result.Value()));
            }
          } catch (const hresult_error &err) {
            safe_reply("ReadValue", result,
                       create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                            to_string(err.message()),
                                            std::to_string(err.code())));
          } catch (...) {
            BleShieldNativeLogger::LogError(
                "ReadValue completion unknown exception");
            safe_reply("ReadValue", result, create_flutter_unknown_error());
          }
        });
  } catch (const FlutterError &err) {
    return result(err);
  } catch (...) {
    BleShieldNativeLogger::LogError("ReadValueLog: Unknown error");
    return result(create_flutter_unknown_error());
  }
}

void BleShieldPlugin::WriteValue(
    const std::string &device_id, const std::string &service,
    const std::string &characteristic, const std::vector<uint8_t> &value,
    const BleOutputProperty &ble_output_property,
    const int64_t * /*service_instance_id*/,
    const int64_t * /*characteristic_instance_id*/,
    std::function<void(std::optional<FlutterError> reply)> result) {
  BleShieldNativeLogger::LogDebugWithTimestamp(
      "WRITE -> " + device_id + " " + service + " " + characteristic +
      " len=" + std::to_string(value.size()) +
      " property=" + std::to_string(static_cast<int>(ble_output_property)));
  try {
    const auto bluetooth_agent =
        GetConnectedDevice(str_to_mac_address(device_id));
    if (!bluetooth_agent) {
      result(create_flutter_error(BleShieldNativeErrorCode::kDeviceNotFound,
                                  "Unknown devicesId:" + device_id));
      return;
    }
    const auto gatt_characteristic_lease =
        bluetooth_agent->FetchCharacteristicForOperation(service,
                                                         characteristic);
    const GattCharacteristic gatt_characteristic =
        gatt_characteristic_lease.characteristic.obj;
    const auto properties = gatt_characteristic.CharacteristicProperties();

    auto write_option = GattWriteOption::WriteWithResponse;
    if (ble_output_property == BleOutputProperty::kWithoutResponse) {
      write_option = GattWriteOption::WriteWithoutResponse;
      if ((properties & GattCharacteristicProperties::WriteWithoutResponse) ==
          GattCharacteristicProperties::None) {
        result(create_flutter_error(
            BleShieldNativeErrorCode::
                kCharacteristicDoesNotSupportWriteWithoutResponse,
            "Characteristic does not support WriteWithoutResponse"));
        return;
      }
    } else {
      if ((properties & GattCharacteristicProperties::Write) ==
          GattCharacteristicProperties::None) {
        result(create_flutter_error(
            BleShieldNativeErrorCode::kCharacteristicDoesNotSupportWrite,
            "Characteristic does not support Write"));
        return;
      }
    }

    gatt_characteristic
        .WriteValueWithResultAsync(from_bytevc(value), write_option)
        .Completed([bluetooth_agent, gatt_characteristic_lease, device_id,
                    service, characteristic,
                    result](IAsyncOperation<GattWriteResult> const &sender,
                            AsyncStatus const args) {
          try {
            if (!bluetooth_agent->IsActive()) {
              safe_reply("WriteValue", result,
                         create_flutter_error(
                             BleShieldNativeErrorCode::kDeviceDisconnected,
                             "Device disconnected during write"));
              return;
            }
            if (args != AsyncStatus::Completed) {
              safe_reply("WriteValue", result,
                         create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                              args == AsyncStatus::Canceled
                                                  ? "Write was cancelled"
                                                  : "Write failed"));
              return;
            }

            const auto write_result = sender.GetResults();
            const auto status = write_result.Status();
            if (status != GattCommunicationStatus::Success) {
              BleShieldNativeLogger::LogError(
                  "WRITE_FAILED <- " + device_id + " " + service + " " +
                  characteristic +
                  " status=" + std::to_string(static_cast<int>(status)));
              safe_reply("WriteValue", result,
                         create_flutter_error_from_gatt_result(
                             status, write_result.ProtocolError()));
            } else {
              if (!bluetooth_agent->IsActive()) {
                safe_reply("WriteValue", result,
                           create_flutter_error(
                               BleShieldNativeErrorCode::kDeviceDisconnected,
                               "Device disconnected during write"));
                return;
              }
              safe_reply("WriteValue", result, std::nullopt);
            }
          } catch (const hresult_error &err) {
            safe_reply("WriteValue", result,
                       create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                            to_string(err.message()),
                                            std::to_string(err.code())));
          } catch (...) {
            BleShieldNativeLogger::LogError(
                "WriteValue completion unknown exception");
            safe_reply("WriteValue", result, create_flutter_unknown_error());
          }
        });
  } catch (const FlutterError &err) {
    result(err);
  } catch (...) {
    BleShieldNativeLogger::LogError("WriteValue: Unknown error");
    result(create_flutter_unknown_error());
  }
}

void BleShieldPlugin::ReadDescriptorValue(
    const std::string &device_id, const std::string &service,
    const std::string &characteristic, const std::string &descriptor,
    const int64_t * /*service_instance_id*/,
    const int64_t * /*characteristic_instance_id*/,
    const int64_t * /*descriptor_instance_id*/,
    std::function<void(ErrorOr<std::vector<uint8_t>> reply)> result) {
  BleShieldNativeLogger::LogDebugWithTimestamp("READ_DESCRIPTOR -> " + device_id +
                                            " " + service + " " +
                                            characteristic + " " + descriptor);
  try {
    const auto bluetooth_agent =
        GetConnectedDevice(str_to_mac_address(device_id));
    if (!bluetooth_agent) {
      result(create_flutter_error(BleShieldNativeErrorCode::kDeviceNotFound,
                                  "Unknown deviceId:" + device_id));
      return;
    }

    const auto gatt_characteristic_lease =
        bluetooth_agent->FetchCharacteristicForOperation(service,
                                                         characteristic);
    const GattCharacteristic gatt_characteristic =
        gatt_characteristic_lease.characteristic.obj;

    gatt_characteristic
        .GetDescriptorsForUuidAsync(uuid_to_guid(descriptor),
                                    BluetoothCacheMode::Uncached)
        .Completed([bluetooth_agent, gatt_characteristic_lease, device_id,
                    service, characteristic, descriptor,
                    result](IAsyncOperation<GattDescriptorsResult> const
                                &desc_sender,
                            AsyncStatus const desc_args) {
          try {
            if (!bluetooth_agent->IsActive()) {
              safe_reply("ReadDescriptorValue", result,
                         create_flutter_error(
                             BleShieldNativeErrorCode::kDeviceDisconnected,
                             "Device disconnected during descriptor read"));
              return;
            }
            if (desc_args != AsyncStatus::Completed) {
              safe_reply(
                  "ReadDescriptorValue", result,
                  create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                       desc_args == AsyncStatus::Canceled
                                           ? "Read descriptor was cancelled"
                                           : "Read descriptor failed"));
              return;
            }
            const auto desc_result = desc_sender.GetResults();
            if (desc_result.Status() != GattCommunicationStatus::Success) {
              safe_reply(
                  "ReadDescriptorValue", result,
                  create_flutter_error_from_gatt_result(
                      desc_result.Status(), desc_result.ProtocolError()));
              return;
            }
            if (desc_result.Descriptors().Size() == 0) {
              safe_reply(
                  "ReadDescriptorValue", result,
                  create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                       "Descriptor not found:" + descriptor));
              return;
            }
            const auto gatt_descriptor = desc_result.Descriptors().GetAt(0);
            gatt_descriptor.ReadValueAsync(BluetoothCacheMode::Uncached)
                .Completed([bluetooth_agent, gatt_characteristic_lease,
                            device_id, service, characteristic, descriptor,
                            result](
                               IAsyncOperation<GattReadResult> const &sender,
                               AsyncStatus const args) {
                  try {
                    if (!bluetooth_agent->IsActive()) {
                      safe_reply(
                          "ReadDescriptorValue", result,
                          create_flutter_error(
                              BleShieldNativeErrorCode::kDeviceDisconnected,
                              "Device disconnected during descriptor read"));
                      return;
                    }
                    if (args != AsyncStatus::Completed) {
                      safe_reply("ReadDescriptorValue", result,
                                 create_flutter_error(
                                     BleShieldNativeErrorCode::kFailed,
                                     args == AsyncStatus::Canceled
                                         ? "Read descriptor was cancelled"
                                         : "Read descriptor failed"));
                      return;
                    }
                    const auto read_value_result = sender.GetResults();
                    const auto status = read_value_result.Status();
                    if (status != GattCommunicationStatus::Success) {
                      safe_reply(
                          "ReadDescriptorValue", result,
                          create_flutter_error_from_gatt_result(
                              status, read_value_result.ProtocolError()));
                    } else {
                      if (!bluetooth_agent->IsActive()) {
                        safe_reply(
                            "ReadDescriptorValue", result,
                            create_flutter_error(
                                BleShieldNativeErrorCode::kDeviceDisconnected,
                                "Device disconnected during descriptor read"));
                        return;
                      }
                      safe_reply("ReadDescriptorValue", result,
                                 to_bytevc(read_value_result.Value()));
                    }
                  } catch (const hresult_error &err) {
                    safe_reply(
                        "ReadDescriptorValue", result,
                        create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                             to_string(err.message()),
                                             std::to_string(err.code())));
                  } catch (...) {
                    safe_reply("ReadDescriptorValue", result,
                               create_flutter_unknown_error());
                  }
                });
          } catch (const hresult_error &err) {
            safe_reply("ReadDescriptorValue", result,
                       create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                            to_string(err.message()),
                                            std::to_string(err.code())));
          } catch (...) {
            safe_reply("ReadDescriptorValue", result,
                       create_flutter_unknown_error());
          }
        });
  } catch (const FlutterError &err) {
    return result(err);
  } catch (...) {
    return result(create_flutter_unknown_error());
  }
}

void BleShieldPlugin::WriteDescriptorValue(
    const std::string &device_id, const std::string &service,
    const std::string &characteristic, const std::string &descriptor,
    const std::vector<uint8_t> &value,
    const int64_t * /*service_instance_id*/,
    const int64_t * /*characteristic_instance_id*/,
    const int64_t * /*descriptor_instance_id*/,
    std::function<void(std::optional<FlutterError> reply)> result) {
  BleShieldNativeLogger::LogDebugWithTimestamp(
      "WRITE_DESCRIPTOR -> " + device_id + " " + service + " " +
      characteristic + " " + descriptor +
      " len=" + std::to_string(value.size()));
  try {
    const auto bluetooth_agent =
        GetConnectedDevice(str_to_mac_address(device_id));
    if (!bluetooth_agent) {
      result(create_flutter_error(BleShieldNativeErrorCode::kDeviceNotFound,
                                  "Unknown devicesId:" + device_id));
      return;
    }
    const auto gatt_characteristic_lease =
        bluetooth_agent->FetchCharacteristicForOperation(service,
                                                         characteristic);
    const GattCharacteristic gatt_characteristic =
        gatt_characteristic_lease.characteristic.obj;

    gatt_characteristic
        .GetDescriptorsForUuidAsync(uuid_to_guid(descriptor),
                                    BluetoothCacheMode::Uncached)
        .Completed([bluetooth_agent, gatt_characteristic_lease, device_id,
                    service, characteristic, descriptor, value,
                    result](IAsyncOperation<GattDescriptorsResult> const
                                &desc_sender,
                            AsyncStatus const desc_args) {
          try {
            if (!bluetooth_agent->IsActive()) {
              safe_reply("WriteDescriptorValue", result,
                         create_flutter_error(
                             BleShieldNativeErrorCode::kDeviceDisconnected,
                             "Device disconnected during descriptor write"));
              return;
            }
            if (desc_args != AsyncStatus::Completed) {
              safe_reply(
                  "WriteDescriptorValue", result,
                  create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                       desc_args == AsyncStatus::Canceled
                                           ? "Write descriptor was cancelled"
                                           : "Write descriptor failed"));
              return;
            }
            const auto desc_result = desc_sender.GetResults();
            if (desc_result.Status() != GattCommunicationStatus::Success) {
              safe_reply(
                  "WriteDescriptorValue", result,
                  create_flutter_error_from_gatt_result(
                      desc_result.Status(), desc_result.ProtocolError()));
              return;
            }
            if (desc_result.Descriptors().Size() == 0) {
              safe_reply(
                  "WriteDescriptorValue", result,
                  create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                       "Descriptor not found:" + descriptor));
              return;
            }
            const auto gatt_descriptor = desc_result.Descriptors().GetAt(0);
            gatt_descriptor.WriteValueWithResultAsync(from_bytevc(value))
                .Completed([bluetooth_agent, gatt_characteristic_lease,
                            device_id, service, characteristic, descriptor,
                            result](
                               IAsyncOperation<GattWriteResult> const &sender,
                               AsyncStatus const args) {
                  try {
                    if (!bluetooth_agent->IsActive()) {
                      safe_reply(
                          "WriteDescriptorValue", result,
                          create_flutter_error(
                              BleShieldNativeErrorCode::kDeviceDisconnected,
                              "Device disconnected during descriptor write"));
                      return;
                    }
                    if (args != AsyncStatus::Completed) {
                      safe_reply("WriteDescriptorValue", result,
                                 create_flutter_error(
                                     BleShieldNativeErrorCode::kFailed,
                                     args == AsyncStatus::Canceled
                                         ? "Write descriptor was cancelled"
                                         : "Write descriptor failed"));
                      return;
                    }

                    const auto write_result = sender.GetResults();
                    const auto status = write_result.Status();
                    if (status != GattCommunicationStatus::Success) {
                      safe_reply("WriteDescriptorValue", result,
                                 create_flutter_error_from_gatt_result(
                                     status, write_result.ProtocolError()));
                    } else {
                      if (!bluetooth_agent->IsActive()) {
                        safe_reply(
                            "WriteDescriptorValue", result,
                            create_flutter_error(
                                BleShieldNativeErrorCode::kDeviceDisconnected,
                                "Device disconnected during descriptor write"));
                        return;
                      }
                      safe_reply("WriteDescriptorValue", result, std::nullopt);
                    }
                  } catch (const hresult_error &err) {
                    safe_reply(
                        "WriteDescriptorValue", result,
                        create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                             to_string(err.message()),
                                             std::to_string(err.code())));
                  } catch (...) {
                    safe_reply("WriteDescriptorValue", result,
                               create_flutter_unknown_error());
                  }
                });
          } catch (const hresult_error &err) {
            safe_reply("WriteDescriptorValue", result,
                       create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                            to_string(err.message()),
                                            std::to_string(err.code())));
          } catch (...) {
            safe_reply("WriteDescriptorValue", result,
                       create_flutter_unknown_error());
          }
        });
  } catch (const FlutterError &err) {
    return result(err);
  } catch (...) {
    return result(create_flutter_unknown_error());
  }
}

void BleShieldPlugin::RequestMtu(
    const std::string &device_id, int64_t expected_mtu,
    std::function<void(ErrorOr<int64_t> reply)> result) {
  BleShieldNativeLogger::LogDebugWithTimestamp(
      "REQUEST_MTU -> " + device_id +
      " expected=" + std::to_string(expected_mtu));
  try {
    const auto bluetooth_agent =
        GetConnectedDevice(str_to_mac_address(device_id));
    if (!bluetooth_agent) {
      result(create_flutter_error(BleShieldNativeErrorCode::kDeviceNotFound,
                                  "Unknown devicesId:" + device_id));
      return;
    }
    GattSession::FromDeviceIdAsync(bluetooth_agent->device.BluetoothDeviceId())
        .Completed([bluetooth_agent, result](
                       IAsyncOperation<GattSession> const &sender,
                       AsyncStatus const args) {
          try {
            if (!bluetooth_agent->IsActive()) {
              safe_reply("RequestMtu", result,
                         create_flutter_error(
                             BleShieldNativeErrorCode::kDeviceDisconnected,
                             "Device disconnected during MTU query"));
              return;
            }
            if (args != AsyncStatus::Completed) {
              safe_reply("RequestMtu", result,
                         create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                              args == AsyncStatus::Canceled
                                                  ? "MTU request was cancelled"
                                                  : "MTU request failed"));
              return;
            }

            const auto mtu =
                static_cast<int64_t>(sender.GetResults().MaxPduSize());
            if (!bluetooth_agent->IsActive()) {
              safe_reply("RequestMtu", result,
                         create_flutter_error(
                             BleShieldNativeErrorCode::kDeviceDisconnected,
                             "Device disconnected during MTU query"));
              return;
            }
            safe_reply("RequestMtu", result, mtu);
          } catch (const hresult_error &err) {
            safe_reply("RequestMtu", result,
                       create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                            to_string(err.message()),
                                            std::to_string(err.code())));
          } catch (...) {
            BleShieldNativeLogger::LogError(
                "RequestMtu completion unknown exception");
            safe_reply("RequestMtu", result, create_flutter_unknown_error());
          }
        });
  } catch (const FlutterError &err) {
    result(err);
  }
}

void BleShieldPlugin::RequestConnectionPriority(
    const std::string &device_id, const BleConnectionPriority &priority,
    std::function<void(std::optional<FlutterError> reply)> result) {
  result(create_flutter_error(
      BleShieldNativeErrorCode::kNotSupported,
      "requestConnectionPriority is not supported on Windows platform"));
}

void BleShieldPlugin::ReadRssi(
    const std::string &device_id,
    std::function<void(ErrorOr<int64_t> reply)> result) {
  result(
      create_flutter_error(BleShieldNativeErrorCode::kNotImplemented,
                           "readRssi is not implemented on Windows platform"));
}

void BleShieldPlugin::IsPaired(
    const std::string &device_id,
    std::function<void(ErrorOr<bool> reply)> result) {
  IsPairedAsync(device_id, result);
}

void BleShieldPlugin::Pair(const std::string &device_id,
                              std::function<void(ErrorOr<bool> reply)> result) {
  try {
    if (is_windows11_or_greater()) {
      PairAsync(device_id, result);
    } else {
      CustomPairAsync(device_id, result);
    }
  } catch (const FlutterError &err) {
    result(err);
  }
}

void BleShieldPlugin::UnPair(
    const std::string &device_id,
    std::function<void(std::optional<FlutterError> reply)> result) {
  try {
    const auto device = async_get(BluetoothLEDevice::FromBluetoothAddressAsync(
        str_to_mac_address(device_id)));
    if (device == nullptr) {
      result(create_flutter_error(BleShieldNativeErrorCode::kDeviceNotFound,
                                  "Unknown devicesId:" + device_id));
      return;
    }
    const auto device_information = device.DeviceInformation();

    if (!device_information.Pairing().IsPaired()) {
      result(create_flutter_error(BleShieldNativeErrorCode::kNotPaired,
                                  "Device is not paired"));
      return;
    }

    const auto device_unpairing_result =
        async_get(device_information.Pairing().UnpairAsync());

    const auto status = device_unpairing_result.Status();
    if (status != DeviceUnpairingResultStatus::Unpaired) {
      result(create_flutter_error_from_unpairing_status(status));
      return;
    }
    result(std::nullopt);
  } catch (const FlutterError &err) {
    result(err);
  }
}

void BleShieldPlugin::GetSystemDevices(
    const flutter::EncodableList &with_services,
    std::function<void(ErrorOr<flutter::EncodableList> reply)> result) {
  auto with_services_str = std::vector<std::string>();
  for (const auto &item : with_services) {
    auto service_id = std::get<std::string>(item);
    with_services_str.push_back(service_id);
  }
  GetSystemDevicesAsync(with_services_str, result);
}

/// Helper Methods

void BleShieldPlugin::InitializeAsync() {
  const auto initialization_operations = initialization_operations_;
  const auto publish_result = [this, initialization_operations](
                                  const Radio &radio) noexcept {
    try {
      ui_thread_handler_.Post([this, initialization_operations, radio] {
        const auto callback = initialization_operations.TryAcquire();
        if (!callback.has_value())
          return;
        try {
          if (radio) {
            bluetooth_radio_ = radio;
            const auto callback_operations = callback_operations_;
            radio_state_changed_revoker_ = bluetooth_radio_.StateChanged(
                auto_revoke, [this, callback_operations](const auto &sender,
                                                         const auto &args) {
                  const auto callback = callback_operations.TryAcquire();
                  if (!callback.has_value())
                    return;
                  RadioStateChanged(sender, args);
                });
            RadioStateChanged(bluetooth_radio_, nullptr);
          } else {
            BleShieldNativeLogger::LogError("Bluetooth is not available");
            callback_channel_->OnAvailabilityChanged(
                AvailabilityState::kUnsupported, SuccessCallback,
                ErrorCallback);
          }
        } catch (...) {
          log_and_swallow_unknown("Bluetooth initialization publication");
        }
        initialized_ = true;
      });
    } catch (...) {
      // Queue construction can fail too. Never let an exception escape the
      // WinRT completion delegate, including when diagnostic logging fails.
      try {
        log_and_swallow_unknown("Bluetooth initialization queue publication");
      } catch (...) {
      }
    }
  };

  try {
    // Do not keep a lease or capture the UI apartment while enumeration is
    // pending. An early close must not pump engine messages to finish startup.
    Radio::GetRadiosAsync().Completed([initialization_operations,
                                       publish_result](const auto &operation,
                                                       const auto &) {
      const auto callback = initialization_operations.TryAcquire();
      if (!callback.has_value())
        return;
      Radio selected_radio{nullptr};
      try {
        for (auto &&radio : operation.GetResults()) {
          if (radio.Kind() == RadioKind::Bluetooth) {
            selected_radio = radio;
            break;
          }
        }
      } catch (const hresult_error &err) {
        BleShieldNativeLogger::LogError(
            "Bluetooth initialization hresult_error hr=" +
            std::to_string(err.code()) + " msg=" + to_string(err.message()));
      } catch (const std::exception &ex) {
        log_and_swallow("Bluetooth initialization std::exception", ex);
      } catch (...) {
        log_and_swallow_unknown("Bluetooth initialization");
      }
      publish_result(selected_radio);
    });
  } catch (const hresult_error &err) {
    BleShieldNativeLogger::LogError("Bluetooth initialization hresult_error hr=" +
                                 std::to_string(err.code()) +
                                 " msg=" + to_string(err.message()));
    publish_result(nullptr);
  } catch (const std::exception &ex) {
    log_and_swallow("Bluetooth initialization std::exception", ex);
    publish_result(nullptr);
  } catch (...) {
    log_and_swallow_unknown("Bluetooth initialization");
    publish_result(nullptr);
  }
}

fire_and_forget BleShieldPlugin::PairAsync(
    const std::string &device_id,
    const std::function<void(ErrorOr<bool> reply)> result) {
  const auto callback = callback_operations_.TryAcquire();
  if (!callback.has_value())
    co_return;
  try {
    BleShieldNativeLogger::LogInfo("Trying to pair");

    const auto device = co_await BluetoothLEDevice::FromBluetoothAddressAsync(
        str_to_mac_address(device_id));
    if (device == nullptr) {
      result(create_flutter_error(BleShieldNativeErrorCode::kDeviceNotFound,
                                  "Unknown devicesId:" + device_id));
      co_return;
    }

    BleShieldNativeLogger::LogInfo("Got device");

    const auto device_information = device.DeviceInformation();
    if (device_information.Pairing().IsPaired())
      result(true);
    else if (!device_information.Pairing().CanPair())
      result(create_flutter_error(BleShieldNativeErrorCode::kNotPairable,
                                  "Device is not pairable"));
    else {
      const auto pair_result =
          co_await device_information.Pairing().PairAsync();
      BleShieldNativeLogger::LogInfo("PairLog: Received pairing status");
      bool is_paired =
          pair_result.Status() == DevicePairingResultStatus::Paired;
      result(is_paired);

      const auto error_str =
          device_pairing_result_to_string(pair_result.Status());
      std::optional<std::string> captured_error;
      if (error_str.has_value()) {
        captured_error = error_str.value();
      }
      PostCentralReport([device_id, is_paired,
                         captured_error](BleShieldNativeCallbackChannel *channel) {
        const std::string *error_msg = nullptr;
        std::string error_string;
        if (captured_error.has_value()) {
          error_string = captured_error.value();
          error_msg = &error_string;
        }
        channel->OnPairStateChange(device_id, is_paired, error_msg,
                                   SuccessCallback, ErrorCallback);
      });
    }
  } catch (...) {
    result(false);
    BleShieldNativeLogger::LogError("PairLog: Unknown error");
  }
}

fire_and_forget BleShieldPlugin::CustomPairAsync(
    const std::string &device_id,
    const std::function<void(ErrorOr<bool> reply)> result) {
  const auto callback = callback_operations_.TryAcquire();
  if (!callback.has_value())
    co_return;
  try {
    const auto device = co_await BluetoothLEDevice::FromBluetoothAddressAsync(
        str_to_mac_address(device_id));
    if (device == nullptr) {
      result(create_flutter_error(BleShieldNativeErrorCode::kDeviceNotFound,
                                  "Unknown devicesId:" + device_id));
      co_return;
    }
    const auto device_information = device.DeviceInformation();
    if (device_information.Pairing().IsPaired())
      result(true);
    else if (!device_information.Pairing().CanPair())
      result(create_flutter_error(BleShieldNativeErrorCode::kNotPairable,
                                  "Device is not pairable"));
    else {
      const auto custom_pairing = device_information.Pairing().Custom();
      const auto pairing_requested_revoker = custom_pairing.PairingRequested(
          auto_revoke, {this, &BleShieldPlugin::PairingRequestedHandler});
      BleShieldNativeLogger::LogInfo("PairLog: Trying to pair");
      const DevicePairingProtectionLevel protection_level =
          device_information.Pairing().ProtectionLevel();
      // DevicePairingKinds => None, ConfirmOnly, DisplayPin, ProvidePin,
      // ConfirmPinMatch, ProvidePasswordCredential
      const auto pair_result = co_await custom_pairing.PairAsync(
          DevicePairingKinds::ConfirmOnly | DevicePairingKinds::ProvidePin,
          protection_level);
      BleShieldNativeLogger::LogInfo("PairLog: Got Pair Result");
      const DevicePairingResultStatus status = pair_result.Status();
      bool is_paired = status == DevicePairingResultStatus::Paired;
      result(is_paired);

      const auto error_str = device_pairing_result_to_string(status);
      std::optional<std::string> captured_error;
      if (error_str.has_value()) {
        captured_error = error_str.value();
      }
      PostCentralReport([device_id, is_paired,
                         captured_error](BleShieldNativeCallbackChannel *channel) {
        const std::string *error_msg = nullptr;
        std::string error_string;
        if (captured_error.has_value()) {
          error_string = captured_error.value();
          error_msg = &error_string;
        }
        channel->OnPairStateChange(device_id, is_paired, error_msg,
                                   SuccessCallback, ErrorCallback);
      });
    }
  } catch (...) {
    result(false);
    BleShieldNativeLogger::LogError("PairLog Error: Pairing Failed");
  }
}

// ReSharper disable once CppMemberFunctionMayBeStatic
void BleShieldPlugin::PairingRequestedHandler(
    DeviceInformationCustomPairing sender,
    const DevicePairingRequestedEventArgs &event_args) {
  BleShieldNativeLogger::LogInfo("PairLog: Got PairingRequest");
  const DevicePairingKinds kind = event_args.PairingKind();
  if (kind != DevicePairingKinds::ProvidePin) {
    event_args.Accept();
    return;
  }

  BleShieldNativeLogger::LogInfo("PairLog: Trying to get pin from user");
  const hstring pin = askForPairingPin();
  BleShieldNativeLogger::LogInfo("PairLog: Got PIN from user");
  event_args.Accept(pin);
}

// Send device to callback channel
// if device is already discovered in deviceWatcher then merge the scan result
//
// A scan response is not a stray broadcast: it is the answer to the scan
// request the host itself sent, and it belongs to a device that has just
// advertised. A peripheral may publish part of its data there - a 128-bit
// service UUID that no longer fits in the advertisement next to its name, for
// instance - and Windows reports that packet with `IsConnectable == false`, so
// this gate used to drop it. The caller then never saw the service, while
// Android, BlueZ, CoreBluetooth and bleak all merge the two packets of a
// device into one result.
void BleShieldPlugin::PushUniversalScanResult(
    BleShieldNativeScanResult scan_result, const bool is_connectable,
    const bool is_scan_response) {
  if (is_connectable) {
    connectable_heard_.insert_or_assign(scan_result.device_id(), true);
  }

  // Presence is derived from emptiness, not nullness: the advertisement
  // watcher sets `services` unconditionally, so an empty non-null list means
  // "carries nothing" just like a null one.
  auto has_items = [](const auto *value) {
    return value != nullptr && !value->empty();
  };
  ScanFieldPresence incoming;
  incoming.name = scan_result.name() != nullptr && !scan_result.name()->empty();
  incoming.is_paired = scan_result.is_paired() != nullptr;
  incoming.manufacturer_data = has_items(scan_result.manufacturer_data_list());
  incoming.services = has_items(scan_result.services());
  incoming.service_data = has_items(scan_result.service_data());

  const std::optional<BleShieldNativeScanResult> it =
      scan_results_.get(scan_result.device_id());
  const bool address_heard_connectable =
      connectable_heard_.get(scan_result.device_id()).value_or(false) ||
      (it.has_value() && it.value().connectable() != nullptr &&
       *it.value().connectable());
  const bool device_is_connectable = DeriveConnectableState(
      is_connectable, is_scan_response, address_heard_connectable);
  scan_result.set_connectable(device_is_connectable);

  if (it.has_value()) {
    const BleShieldNativeScanResult &current_scan_result = it.value();

    // Check if current scanResult name is longer than the received scanResult
    // name
    if (incoming.name && current_scan_result.name() != nullptr &&
        !current_scan_result.name()->empty() &&
        current_scan_result.name()->size() > scan_result.name()->size()) {
      scan_result.set_name(*current_scan_result.name());
    }

    ScanFieldPresence cached;
    cached.name = current_scan_result.name() != nullptr &&
                  !current_scan_result.name()->empty();
    cached.is_paired = current_scan_result.is_paired() != nullptr;
    // A cached list that is null *or* empty counts as absent, the same rule the
    // incoming packet uses above: copying an empty list over a packet that
    // carries nothing is not a reason to deliver.
    cached.manufacturer_data =
        has_items(current_scan_result.manufacturer_data_list());
    cached.services = has_items(current_scan_result.services());
    cached.service_data = has_items(current_scan_result.service_data());

    // Backfill cached fields the incoming packet does not carry, so a sparse
    // scan response cannot evict data the advertisement already supplied.
    const ScanBackfillPlan plan = PlanScanBackfill(incoming, cached);
    if (plan.name) {
      scan_result.set_name(*current_scan_result.name());
    }
    if (plan.is_paired) {
      scan_result.set_is_paired(current_scan_result.is_paired());
    }
    if (plan.manufacturer_data) {
      scan_result.set_manufacturer_data_list(
          current_scan_result.manufacturer_data_list());
    }
    if (plan.services) {
      scan_result.set_services(current_scan_result.services());
    }
    if (plan.service_data) {
      scan_result.set_service_data(current_scan_result.service_data());
    }

    // A changed connectable state is an update in itself: a device whose
    // connectability state changes must reach the caller, even when the packet
    // carries nothing else new.
    const bool connectable_changed =
        current_scan_result.connectable() == nullptr ||
        *scan_result.connectable() != *current_scan_result.connectable();

    // if nothing to update then return
    if (!ShouldUpdateScanResult(plan, is_scan_response, connectable_changed)) {
      return;
    }
  }

  // Update cache
  scan_results_.insert_or_assign(scan_result.device_id(), scan_result);

  // Filter final result before sending to Flutter
  if (filterDevice(scan_result)) {
    const auto timestamp_microseconds = GetCurrentTimestampMicros();
    scan_result.set_timestamp(timestamp_microseconds / 1000);
    scan_result.set_timestamp_microseconds(timestamp_microseconds);
    PostCentralReport([scan_result](BleShieldNativeCallbackChannel *channel) {
      channel->OnScanResult(scan_result, SuccessCallback, ErrorCallback);
    });
  }
}

void BleShieldPlugin::SetupDeviceWatcher() {
  if (device_watcher_ != nullptr)
    return;

  device_watcher_ = DeviceInformation::CreateWatcher(
      L"(System.Devices.Aep.ProtocolId:=\"{bb7bb05e-5972-42b5-94fc-"
      L"76eaa7084d49}\")",
      {
          device_address_key,
          is_connected_key,
          is_paired_key,
          is_present_key,
          is_connectable_key,
          signal_strength_key,
      },
      DeviceInformationKind::AssociationEndpoint);

  /// Device Added from DeviceWatcher
  const auto callback_operations = callback_operations_;
  device_watcher_added_token_ = device_watcher_.Added(
      [this, callback_operations](DeviceWatcher sender,
                                  const DeviceInformation &device_info) {
        const auto callback = callback_operations.TryAcquire();
        if (!callback.has_value())
          return;
        try {
          const auto properties = device_info.Properties();
          if (!properties.HasKey(device_address_key)) {
            return;
          }
          const auto device_address_property_value =
              lookup_i_property_value(properties, device_address_key,
                                      "DeviceAddress", "DeviceWatcher.Added");
          if (!device_address_property_value) {
            return;
          }
          const auto device_address =
              to_string(device_address_property_value.GetString());
          const std::string device_info_id = to_string(device_info.Id());
          // Map Id -> MAC and MAC -> DeviceInformation
          device_watcher_id_to_mac_.insert_or_assign(device_info_id,
                                                     device_address);
          device_watcher_devices_.insert_or_assign(device_address, device_info);
          OnDeviceInfoReceived(device_info);
        } catch (const std::exception &ex) {
          log_and_swallow("DeviceWatcher.Added std::exception", ex);
        } catch (...) {
          log_and_swallow_unknown("DeviceWatcher.Added");
        }
      });

  // Update only if device is already discovered in deviceWatcher.Added
  device_watcher_updated_token_ = device_watcher_.Updated(
      [this, callback_operations](
          DeviceWatcher sender,
          const DeviceInformationUpdate &device_info_update) {
        const auto callback = callback_operations.TryAcquire();
        if (!callback.has_value())
          return;
        try {
          const std::string device_info_id = to_string(device_info_update.Id());
          // Resolve MAC from Id
          const auto mac_lookup = device_watcher_id_to_mac_.get(device_info_id);
          if (!mac_lookup.has_value()) {
            return;
          }
          const std::string mac_key = mac_lookup.value();
          const auto it = device_watcher_devices_.get(mac_key);
          if (it.has_value()) {
            const auto value = it.value();
            value.Update(device_info_update);
            device_watcher_devices_.insert_or_assign(mac_key, value);
            OnDeviceInfoReceived(value);
          }
        } catch (const std::exception &ex) {
          log_and_swallow("DeviceWatcher.Updated std::exception", ex);
        } catch (...) {
          log_and_swallow_unknown("DeviceWatcher.Updated");
        }
      });

  device_watcher_removed_token_ = device_watcher_.Removed(
      [this, callback_operations](DeviceWatcher sender,
                                  const DeviceInformationUpdate &args) {
        const auto callback = callback_operations.TryAcquire();
        if (!callback.has_value())
          return;
        try {
          const std::string device_id = to_string(args.Id());
          const auto mac_lookup = device_watcher_id_to_mac_.get(device_id);
          if (mac_lookup.has_value()) {
            const std::string mac_key = mac_lookup.value();
            device_watcher_devices_.remove(mac_key);
            device_watcher_id_to_mac_.remove(device_id);
          }
        } catch (const std::exception &ex) {
          log_and_swallow("DeviceWatcher.Removed std::exception", ex);
        } catch (...) {
          log_and_swallow_unknown("DeviceWatcher.Removed");
        }
      });

  device_watcher_enumeration_completed_token_ =
      device_watcher_.EnumerationCompleted(
          [this, callback_operations](DeviceWatcher sender, IInspectable args) {
            const auto callback = callback_operations.TryAcquire();
            if (!callback.has_value())
              return;
            BleShieldNativeLogger::LogInfo(
                "DeviceWatcherEvent: EnumerationCompleted");
            DisposeDeviceWatcher();
            // EnumerationCompleted
          });

  device_watcher_stopped_token_ = device_watcher_.Stopped(
      [this, callback_operations](DeviceWatcher sender, IInspectable args) {
        const auto callback = callback_operations.TryAcquire();
        if (!callback.has_value())
          return;
        // std::cout << "DeviceWatcherEvent: Stopped" << std::endl;
        //  disposeDeviceWatcher();
        // DeviceWatcher Stopped
      });
}

void BleShieldPlugin::DisposeDeviceWatcher() {
  const auto watcher = device_watcher_;
  device_watcher_ = nullptr;
  if (watcher != nullptr) {
    try {
      watcher.Added(device_watcher_added_token_);
    } catch (...) {
      log_and_swallow_unknown("DisposeDeviceWatcher Added");
    }
    try {
      watcher.Updated(device_watcher_updated_token_);
    } catch (...) {
      log_and_swallow_unknown("DisposeDeviceWatcher Updated");
    }
    try {
      watcher.Removed(device_watcher_removed_token_);
    } catch (...) {
      log_and_swallow_unknown("DisposeDeviceWatcher Removed");
    }
    try {
      watcher.EnumerationCompleted(device_watcher_enumeration_completed_token_);
    } catch (...) {
      log_and_swallow_unknown("DisposeDeviceWatcher EnumerationCompleted");
    }
    try {
      watcher.Stopped(device_watcher_stopped_token_);
    } catch (...) {
      log_and_swallow_unknown("DisposeDeviceWatcher Stopped");
    }
    try {
      if (watcher.Status() == DeviceWatcherStatus::Started) {
        watcher.Stop();
      }
    } catch (...) {
      log_and_swallow_unknown("DisposeDeviceWatcher Stop");
    }
  }
  device_watcher_devices_.clear();
  device_watcher_id_to_mac_.clear();
}

void BleShieldPlugin::OnDeviceInfoReceived(
    const DeviceInformation &device_info) {
  const auto properties = device_info.Properties();

  // Avoid devices if deviceAddressKey is not present
  if (!properties.HasKey(device_address_key)) {
    return;
  }

  const auto bluetooth_address_property_value = lookup_i_property_value(
      properties, device_address_key, "DeviceAddress", "OnDeviceInfoReceived");
  if (!bluetooth_address_property_value) {
    return;
  }

  const std::string device_address =
      to_string(bluetooth_address_property_value.GetString());

  // Update device info if already discovered in advertisementWatcher
  const auto it = scan_results_.get(device_address);
  if (it.has_value()) {
    bool is_connectable = it.value().connectable() != nullptr
                              ? *it.value().connectable()
                              : true;
    if (properties.HasKey(is_connectable_key)) {
      const auto is_connectable_property_value = lookup_i_property_value(
          properties, is_connectable_key, "IsConnectable", "OnDeviceInfoReceived");
      if (is_connectable_property_value) {
        is_connectable = is_connectable_property_value.GetBoolean();
      }
    }
    bool is_paired = device_info.Pairing().IsPaired();
    if (properties.HasKey(is_paired_key)) {
      const auto is_paired_property_value = lookup_i_property_value(
          properties, is_paired_key, "IsPaired", "OnDeviceInfoReceived");
      if (is_paired_property_value) {
        is_paired = is_paired_property_value.GetBoolean();
      }
    }

    BleShieldNativeScanResult universal_scan_result(device_address);
    universal_scan_result.set_is_paired(is_paired);
    universal_scan_result.set_connectable(is_connectable);

    if (!device_info.Name().empty())
      universal_scan_result.set_name(to_string(device_info.Name()));

    if (properties.HasKey(signal_strength_key)) {
      const auto rssi_property_value =
          lookup_i_property_value(properties, signal_strength_key,
                                  "SignalStrength", "OnDeviceInfoReceived");
      if (rssi_property_value) {
        const int16_t rssi = rssi_property_value.GetInt16();
        universal_scan_result.set_rssi(rssi);
      }
    }

    PushUniversalScanResult(universal_scan_result, is_connectable, false);
  }
}

/// Advertisement received from advertisementWatcher
void BleShieldPlugin::BluetoothLeWatcherReceived(
    const BluetoothLEAdvertisementWatcher &,
    const BluetoothLEAdvertisementReceivedEventArgs &args) {
  try {
    auto device_id = mac_address_to_str(args.BluetoothAddress());
    auto universal_scan_result = BleShieldNativeScanResult(device_id);
    std::string name = to_string(args.Advertisement().LocalName());

    auto manufacturer_data_encodable_list = flutter::EncodableList();
    if (args.Advertisement() != nullptr) {
      for (BluetoothLEManufacturerData msd :
           args.Advertisement().ManufacturerData()) {
        auto universal_manufacturer_data = UniversalManufacturerData(
            static_cast<int64_t>(msd.CompanyId()), to_bytevc(msd.Data()));
        manufacturer_data_encodable_list.push_back(
            flutter::CustomEncodableValue(universal_manufacturer_data));
      }
    }

    auto service_data_map = flutter::EncodableMap();
    auto data_section = args.Advertisement().DataSections();
    for (auto &&data : data_section) {
      auto data_bytes = to_bytevc(data.Data());
      auto data_type = data.DataType();

      // Use CompleteName from dataType if localName is empty
      if (name.empty() &&
          data_type == static_cast<uint8_t>(
                           AdvertisementSectionType::CompleteLocalName)) {
        name = std::string(data_bytes.begin(), data_bytes.end());
      }
      // Use ShortenedLocalName from dataType if localName is empty
      else if (name.empty() &&
               data_type == static_cast<uint8_t>(
                                AdvertisementSectionType::ShortenedLocalName)) {
        name = std::string(data_bytes.begin(), data_bytes.end());
      }
      // Extract service data
      else if (data_type ==
                   static_cast<uint8_t>(
                       AdvertisementSectionType::ServiceData16BitUuids) ||
               data_type ==
                   static_cast<uint8_t>(
                       AdvertisementSectionType::ServiceData32BitUuids) ||
               data_type ==
                   static_cast<uint8_t>(
                       AdvertisementSectionType::ServiceData128BitUuids)) {
        // Helper lambda to parse UUID and extract service data
        auto parse_service_data =
            [&](const std::vector<uint8_t> &bytes,
                uint8_t type) -> std::pair<std::string, std::vector<uint8_t>> {
          std::string uuid;
          std::vector<uint8_t> data_payload;
          size_t uuid_size = 0;

          if (type == static_cast<uint8_t>(
                          AdvertisementSectionType::ServiceData16BitUuids)) {
            uuid_size = 2;
          } else if (type ==
                     static_cast<uint8_t>(
                         AdvertisementSectionType::ServiceData32BitUuids)) {
            uuid_size = 4;
          } else if (type ==
                     static_cast<uint8_t>(
                         AdvertisementSectionType::ServiceData128BitUuids)) {
            uuid_size = 16;
          }

          if (bytes.size() >= uuid_size) {
            std::vector<uint8_t> uuid_bytes(bytes.begin(),
                                            bytes.begin() + uuid_size);
            uuid = ExpandServiceUuid(uuid_bytes, type);
            if (bytes.size() > uuid_size) {
              data_payload =
                  std::vector<uint8_t>(bytes.begin() + uuid_size, bytes.end());
            }
          }

          return {uuid, data_payload};
        };

        auto [service_uuid, service_data_bytes] =
            parse_service_data(data_bytes, data_type);
        if (!service_uuid.empty()) {
          service_data_map[service_uuid] =
              flutter::EncodableValue(service_data_bytes);
        }
      }
    }

    if (!name.empty()) {
      universal_scan_result.set_name(name);
    }

    if (!manufacturer_data_encodable_list.empty()) {
      universal_scan_result.set_manufacturer_data_list(
          manufacturer_data_encodable_list);
    }

    universal_scan_result.set_rssi(args.RawSignalStrengthInDBm());

    // Add services
    auto services = flutter::EncodableList();
    for (auto &&uuid : args.Advertisement().ServiceUuids())
      services.push_back(guid_to_uuid(uuid));
    universal_scan_result.set_services(services);

    // Add service data
    if (!service_data_map.empty()) {
      universal_scan_result.set_service_data(&service_data_map);
    }

    // check if this device already discovered in deviceWatcher
    auto it = device_watcher_devices_.get(device_id);
    if (it.has_value()) {
      auto &device_info = it.value();
      auto properties = device_info.Properties();

      // Update Paired Status
      bool is_paired = device_info.Pairing().IsPaired();
      if (properties.HasKey(is_paired_key)) {
        const auto is_paired_property_value =
            lookup_i_property_value(properties, is_paired_key, "IsPaired",
                                    "BluetoothLeWatcherReceived");
        if (is_paired_property_value) {
          is_paired = is_paired_property_value.GetBoolean();
        }
      }
      universal_scan_result.set_is_paired(is_paired);

      // Update Name
      if (name.empty() && !device_info.Name().empty())
        universal_scan_result.set_name(to_string(device_info.Name()));
    }

    // The scan-response flag comes from the advertisement type and not from
    // BluetoothLEAdvertisementReceivedEventArgs::IsScanResponse: the property
    // exists only since Windows 10 2004 (UniversalApiContract v10), so on
    // older releases - including supported LTSC builds - projecting it inside
    // this callback can throw, and the catch around this block would then drop
    // every advertisement. BluetoothLEAdvertisementType::ScanResponse has
    // shipped with every Windows 10.
    const bool is_scan_response =
        args.AdvertisementType() == BluetoothLEAdvertisementType::ScanResponse;
    // A scan response reports IsConnectable == false by definition, so trust
    // that flag only for regular advertisements; PushUniversalScanResult
    // derives the connectable state of a scan response from the cache.
    if (!is_scan_response) {
      universal_scan_result.set_connectable(args.IsConnectable());
    }
    // Filter Device
    PushUniversalScanResult(universal_scan_result, args.IsConnectable(),
                            is_scan_response);
  } catch (...) {
    BleShieldNativeLogger::LogError("ScanResultErrorInParsing");
  }
}

void BleShieldPlugin::RadioStateChanged(const Radio &sender,
                                           const IInspectable &) {
  try {
    const auto radio_state = !sender ? RadioState::Disabled : sender.State();
    if (old_radio_state_ == radio_state) {
      return;
    }
    old_radio_state_ = radio_state;
    auto state = get_availability_state_from_radio(radio_state);

    PostCentralReport([state](BleShieldNativeCallbackChannel *channel) {
      channel->OnAvailabilityChanged(state, SuccessCallback, ErrorCallback);
    });
  } catch (const hresult_error &err) {
    BleShieldNativeLogger::LogError(
        "RadioStateChanged hresult_error hr=" + std::to_string(err.code()) +
        " msg=" + to_string(err.message()));
  } catch (const std::exception &ex) {
    log_and_swallow("RadioStateChanged std::exception", ex);
  } catch (...) {
    log_and_swallow_unknown("RadioStateChanged");
  }
}

void BleShieldPlugin::NotifyConnectionChanged(
    const uint64_t bluetooth_address, const bool connected,
    std::optional<std::string> error,
    std::optional<uint64_t> expected_generation) {
  uint64_t event_generation = 0;
  if (expected_generation.has_value()) {
    event_generation = expected_generation.value();
  } else {
    std::lock_guard<std::mutex> lock(connected_devices_mutex_);
    const auto generation = connect_generations_.find(bluetooth_address);
    if (generation != connect_generations_.end()) {
      event_generation = generation->second;
    }
  }

  ui_thread_handler_.Post([this, bluetooth_address, connected,
                           error = std::move(error), event_generation] {
    {
      std::lock_guard<std::mutex> lock(connected_devices_mutex_);
      const auto generation = connect_generations_.find(bluetooth_address);
      const auto current_generation =
          generation == connect_generations_.end() ? 0 : generation->second;
      if (current_generation != event_generation) {
        BleShieldNativeLogger::LogDebug(
            "Ignoring a queued connection event from an older generation");
        return;
      }
      if (!connected && pending_connects_.find(bluetooth_address) !=
                            pending_connects_.end()) {
        BleShieldNativeLogger::LogDebug(
            "Ignoring a queued disconnect event during a newer connection "
            "attempt");
        return;
      }
    }
    const std::string *error_ptr = error.has_value() ? &error.value() : nullptr;
    // WinRT reports no numeric code for connection failures.
    callback_channel_->OnConnectionChanged(
        mac_address_to_str(bluetooth_address), connected, error_ptr, nullptr,
        nullptr, SuccessCallback, ErrorCallback);
  });
}

void BleShieldPlugin::NotifyConnectionException(
    const uint64_t bluetooth_address, const std::string &error_message,
    const BluetoothLEDevice *expected_device) {
  BleShieldNativeLogger::LogError(error_message);
  if (bluetooth_address != 0) {
    uint64_t disconnect_generation = 0;
    if (expected_device == nullptr) {
      CleanConnection(bluetooth_address, nullptr, &disconnect_generation);
      NotifyConnectionChanged(bluetooth_address, false, error_message,
                              disconnect_generation);
    } else if (CleanConnection(bluetooth_address, expected_device,
                               &disconnect_generation)) {
      NotifyConnectionChanged(bluetooth_address, false, error_message,
                              disconnect_generation);
    } else {
      BleShieldNativeLogger::LogDebug(
          "Ignoring exception from stale Bluetooth device instance");
    }
  }
}

fire_and_forget BleShieldPlugin::ConnectAsync(uint64_t bluetooth_address,
                                                 uint64_t connect_generation) {
  const auto callback = callback_operations_.TryAcquire();
  if (!callback.has_value())
    co_return;
  BluetoothLEDevice device{nullptr};
  std::unordered_map<std::string, GattServiceObject> gatt_map;
  std::optional<event_token> connection_status_changed_token;
  std::optional<event_token> gatt_services_changed_token;
  std::shared_ptr<BluetoothDeviceAgent> device_agent;
  const auto dispose_partial_connection = [&]() noexcept {
    try {
      if (device_agent) {
        CleanConnection(bluetooth_address, &device);
        DisposeConnection(device_agent);
        return;
      }
      DisposePartialConnection(bluetooth_address, std::move(device),
                               std::move(gatt_map),
                               connection_status_changed_token,
                               gatt_services_changed_token);
    } catch (...) {
      log_and_swallow_unknown("ConnectAsync partial cleanup");
    }
  };
  try {
    // Old services can deny replacement discovery until Close finishes. Yield
    // rather than block Flutter's UI thread, and abandon superseded attempts.
    // A Close that never returns must not hold the attempt until the Dart-side
    // timeout, so give up after a bounded wait and report the failure.
    constexpr auto kConnectionCleanupWait = std::chrono::seconds(10);
    const auto cleanup_deadline =
        std::chrono::steady_clock::now() + kConnectionCleanupWait;
    for (;;) {
      {
        std::lock_guard<std::mutex> lock(connected_devices_mutex_);
        const auto generation = connect_generations_.find(bluetooth_address);
        if (generation == connect_generations_.end() ||
            generation->second != connect_generation) {
          co_return;
        }
        const auto cleanup = connection_cleanup_.find(bluetooth_address);
        if (cleanup == connection_cleanup_.end())
          break;
        if (cleanup->second.IsIdle()) {
          connection_cleanup_.erase(cleanup);
          break;
        }
      }
      if (std::chrono::steady_clock::now() >= cleanup_deadline) {
        NotifyConnectFailureIfCurrent(
            bluetooth_address, connect_generation,
            "Previous connection to the device is still closing");
        co_return;
      }
      co_await winrt::resume_after(std::chrono::milliseconds(10));
    }
    device = co_await BluetoothLEDevice::FromBluetoothAddressAsync(
        bluetooth_address);
    if (!device) {
      NotifyConnectFailureIfCurrent(bluetooth_address, connect_generation,
                                    "Failed to get device");
      co_return;
    }
    BleShieldNativeLogger::LogInfo("ConnectionLog: Device found");
    auto services_result =
        co_await device.GetGattServicesAsync(BluetoothCacheMode::Uncached);
    // Creating a BluetoothLEDevice does not itself establish a connection.
    // The first uncached service query initiates it, but an immediate
    // post-scan query can transiently return Unreachable. Retry only that
    // status before reporting the connection attempt as failed.
    constexpr int kGattReadinessRetries = 2;
    for (int retry = 0;
         services_result.Status() == GattCommunicationStatus::Unreachable &&
         retry < kGattReadinessRetries;
         ++retry) {
      BleShieldNativeLogger::LogInfo(
          "ConnectionLog: GATT services temporarily unreachable; retrying " +
          std::to_string(retry + 1) + "/" +
          std::to_string(kGattReadinessRetries));
      co_await winrt::resume_after(
          std::chrono::milliseconds(250 * (retry + 1)));
      services_result =
          co_await device.GetGattServicesAsync(BluetoothCacheMode::Uncached);
    }
    // Discovery failures report the generic status message rather than the ATT
    // code in `services_result.ProtocolError()` (unlike the read/write paths,
    // which use create_flutter_error_from_gatt_result): this runs during connect
    // and is surfaced as a connection failure. The same applies to the
    // characteristics query below.
    auto services_result_error =
        gatt_communication_status_to_error(services_result.Status());
    if (services_result_error.has_value()) {
      try {
        DisposePartialConnection(bluetooth_address, std::move(device), {},
                                 std::nullopt, std::nullopt);
      } catch (...) {
        log_and_swallow_unknown("ConnectAsync failed-service-query close");
      }
      NotifyConnectFailureIfCurrent(
          bluetooth_address, connect_generation,
          "Failed to get services: " + services_result_error.value());
      co_return;
    }

    BleShieldNativeLogger::LogInfo("ConnectionLog: Services discovered");
    std::optional<std::string> gatt_discovery_error;
    auto gatt_services = services_result.Services();
    for (GattDeviceService &&service : gatt_services) {
      try {
        GattServiceObject gatt_service;
        gatt_service.obj = service;
        std::string service_uuid = guid_to_uuid(service.Uuid());
        auto characteristics_result = co_await service.GetCharacteristicsAsync(
            BluetoothCacheMode::Uncached);
        auto characteristics_result_error =
            gatt_communication_status_to_error(characteristics_result.Status());

        if (characteristics_result_error.has_value()) {
          gatt_discovery_error = "Failed to get characteristics for service " +
                                 service_uuid + ": " +
                                 characteristics_result_error.value();
          break;
        }
        auto gatt_characteristics = characteristics_result.Characteristics();
        for (GattCharacteristic &&characteristic : gatt_characteristics) {
          GattCharacteristicObject gatt_characteristic;
          gatt_characteristic.obj = characteristic;
          gatt_characteristic.subscription_token = std::nullopt;
          std::string characteristic_uuid = guid_to_uuid(characteristic.Uuid());
          gatt_service.characteristics.insert_or_assign(
              characteristic_uuid, std::move(gatt_characteristic));
        }
        gatt_map.insert_or_assign(service_uuid, std::move(gatt_service));
      } catch (const hresult_error &err) {
        gatt_discovery_error =
            "Service discovery hresult_error hr=" + std::to_string(err.code()) +
            " msg=" + to_string(err.message());
        break;
      } catch (const std::exception &ex) {
        gatt_discovery_error =
            std::string("Service discovery exception: ") + ex.what();
        break;
      } catch (...) {
        gatt_discovery_error = "Service discovery unknown error";
        break;
      }
    }

    if (gatt_discovery_error.has_value()) {
      try {
        DisposePartialConnection(bluetooth_address, std::move(device),
                                 std::move(gatt_map), std::nullopt,
                                 std::nullopt);
      } catch (...) {
        log_and_swallow_unknown("ConnectAsync failed-discovery close");
      }
      NotifyConnectFailureIfCurrent(bluetooth_address, connect_generation,
                                    gatt_discovery_error.value());
      co_return;
    }

    const auto connection_callback_operations = callback_operations_;
    connection_status_changed_token = device.ConnectionStatusChanged(
        [this, connection_callback_operations](const BluetoothLEDevice &sender,
                                               const IInspectable &args) {
          const auto callback = connection_callback_operations.TryAcquire();
          if (!callback.has_value())
            return;
          BluetoothLeDeviceConnectionStatusChanged(sender, args);
        });
    const auto services_callback_operations = callback_operations_;
    gatt_services_changed_token = device.GattServicesChanged(
        [this, services_callback_operations](const BluetoothLEDevice &sender,
                                             const IInspectable &args) {
          const auto callback = services_callback_operations.TryAcquire();
          if (!callback.has_value()) {
            return;
          }
          BluetoothLeDeviceGattServicesChanged(sender, args);
        });
    device_agent = std::make_shared<BluetoothDeviceAgent>(
        bluetooth_address, device, connection_status_changed_token.value(),
        gatt_services_changed_token.value(), std::move(gatt_map));
    std::shared_ptr<BluetoothDeviceAgent> previous_device_agent;
    if (!InstallConnectedDevice(bluetooth_address, connect_generation,
                                device_agent, previous_device_agent)) {
      DisposeConnection(device_agent);
      co_return;
    }
    DisposeConnection(previous_device_agent);
    if (NotifyConnectedIfCurrent(bluetooth_address, connect_generation,
                                 device)) {
      BleShieldNativeLogger::LogInfo("ConnectionLog: Connected");
      TrackMtuAsync(device_agent);
    } else if (CleanConnection(bluetooth_address, &device)) {
      NotifyConnectionChanged(
          bluetooth_address, false,
          std::string("Device disconnected while connecting"),
          connect_generation);
    }
  } catch (const hresult_error &err) {
    dispose_partial_connection();
    NotifyConnectFailureIfCurrent(
        bluetooth_address, connect_generation,
        "ConnectAsync hresult_error hr=" + std::to_string(err.code()) +
            " msg=" + to_string(err.message()));
  } catch (const std::exception &ex) {
    dispose_partial_connection();
    NotifyConnectFailureIfCurrent(
        bluetooth_address, connect_generation,
        std::string("ConnectAsync std::exception: ") + ex.what());
  } catch (...) {
    dispose_partial_connection();
    NotifyConnectFailureIfCurrent(bluetooth_address, connect_generation,
                                  "ConnectAsync unknown exception");
  }
}

fire_and_forget BleShieldPlugin::RefreshGattServicesAsync(
    const uint64_t bluetooth_address,
    std::shared_ptr<BluetoothDeviceAgent> device_agent) {
  const auto callback = callback_operations_.TryAcquire();
  if (!callback.has_value()) {
    device_agent->FinishGattRefresh();
    co_return;
  }
  while (true) {
    bool refreshed = false;
    try {
      const auto current = GetConnectedDevice(bluetooth_address);
      if (!current || current != device_agent) {
        device_agent->FinishGattRefresh();
        co_return;
      }

      auto subscriptions = device_agent->SnapshotSubscriptions();
      while (!subscriptions.has_value()) {
        if (!device_agent->IsActive()) {
          device_agent->FinishGattRefresh();
          co_return;
        }
        // A CCC operation is changing the subscription map. Yield instead of
        // blocking its WinRT continuation, then take one coherent snapshot.
        co_await winrt::resume_after(std::chrono::milliseconds(10));
        subscriptions = device_agent->SnapshotSubscriptions();
      }

      // Characteristics returned to an in-flight read, write, or discovery
      // belong to the current service map. Do not Close that map underneath
      // the WinRT operation; refreshes are rare, so waiting here preserves
      // ordinary-operation concurrency without globally serializing GATT.
      while (!device_agent->gatt_operations.IsIdle()) {
        if (!device_agent->IsActive()) {
          device_agent->FinishGattRefresh();
          co_return;
        }
        co_await winrt::resume_after(std::chrono::milliseconds(10));
      }

      // Microsoft specifies Cached here after GattServicesChanged. Windows
      // refreshes its cache as part of processing the Service Changed
      // indication; using Uncached can race that processing and return a
      // transient or incomplete database.
      const auto services_result =
          co_await device_agent->device.GetGattServicesAsync(
              BluetoothCacheMode::Cached);
      const auto services_error =
          gatt_communication_status_to_error(services_result.Status());
      if (services_error.has_value()) {
        BleShieldNativeLogger::LogError("GATT service refresh failed: " +
                                     services_error.value());
      } else {
        std::unordered_map<std::string, GattServiceObject> replacement;
        std::optional<std::string> discovery_error;
        for (GattDeviceService &&service : services_result.Services()) {
          GattServiceObject gatt_service;
          gatt_service.obj = service;
          const auto service_uuid = guid_to_uuid(service.Uuid());
          const auto characteristics_result =
              co_await service.GetCharacteristicsAsync(
                  BluetoothCacheMode::Cached);
          const auto characteristics_error = gatt_communication_status_to_error(
              characteristics_result.Status());
          if (characteristics_error.has_value()) {
            discovery_error = "Failed to refresh characteristics for service " +
                              service_uuid + ": " +
                              characteristics_error.value();
            break;
          }
          for (GattCharacteristic &&characteristic :
               characteristics_result.Characteristics()) {
            GattCharacteristicObject gatt_characteristic;
            gatt_characteristic.obj = characteristic;
            gatt_service.characteristics.insert_or_assign(
                guid_to_uuid(characteristic.Uuid()),
                std::move(gatt_characteristic));
          }
          replacement.insert_or_assign(service_uuid, std::move(gatt_service));
        }

        if (discovery_error.has_value()) {
          BleShieldNativeLogger::LogError(discovery_error.value());
          const auto retained_services = device_agent->SnapshotGattServices();
          DisposeGattMap(std::move(replacement), &retained_services);
        } else {
          try {
            const auto device_id = mac_address_to_str(bluetooth_address);
            for (const auto &[service_id, characteristic_id] :
                 subscriptions->characteristics) {
              const auto service = replacement.find(service_id);
              if (service == replacement.end()) {
                continue;
              }
              const auto characteristic =
                  service->second.characteristics.find(characteristic_id);
              if (characteristic == service->second.characteristics.end()) {
                continue;
              }
              characteristic->second.subscription_token =
                  RegisterGattValueChangedHandler(device_agent, device_id,
                                                  characteristic_id,
                                                  characteristic->second.obj);
            }
          } catch (...) {
            const auto retained_services = device_agent->SnapshotGattServices();
            DisposeGattMap(std::move(replacement), &retained_services);
            throw;
          }

          const auto still_current = GetConnectedDevice(bluetooth_address);
          if (!still_current || still_current != device_agent) {
            const auto retained_services = device_agent->SnapshotGattServices();
            DisposeGattMap(std::move(replacement), &retained_services);
            device_agent->FinishGattRefresh();
            co_return;
          }
          std::vector<GattDeviceService> retained_services;
          retained_services.reserve(replacement.size());
          for (const auto &[service_id, service] : replacement) {
            (void)service_id;
            retained_services.push_back(service.obj);
          }
          std::unordered_map<std::string, GattServiceObject> previous;
          if (device_agent->ReplaceGattMapIfUnchanged(
                  replacement, subscriptions->revision, previous)) {
            DisposeGattMap(std::move(previous), &retained_services);
            refreshed = true;
          } else {
            // A subscribe/unsubscribe or disconnect overlapped discovery.
            // Never install a map built from stale subscription state.
            const auto current_services = device_agent->SnapshotGattServices();
            DisposeGattMap(std::move(replacement), &current_services);
            device_agent->RequestGattRefresh();
          }
        }
      }
    } catch (const hresult_error &err) {
      BleShieldNativeLogger::LogError(
          "RefreshGattServicesAsync hresult_error hr=" +
          std::to_string(err.code()) + " msg=" + to_string(err.message()));
    } catch (const std::exception &ex) {
      log_and_swallow("RefreshGattServicesAsync std::exception", ex);
    } catch (...) {
      log_and_swallow_unknown("RefreshGattServicesAsync");
    }

    const bool repeat = device_agent->FinishGattRefresh();
    if (!repeat) {
      if (refreshed) {
        BleShieldNativeLogger::LogInfo("GATT services refreshed after change");
      }
      co_return;
    }
  }
}

void BleShieldPlugin::BluetoothLeDeviceConnectionStatusChanged(
    const BluetoothLEDevice &sender, const IInspectable &) {
  try {
    const auto bluetooth_address = sender.BluetoothAddress();
    if (sender.ConnectionStatus() == BluetoothConnectionStatus::Disconnected) {
      uint64_t disconnect_generation = 0;
      if (CleanConnection(bluetooth_address, &sender, &disconnect_generation)) {
        NotifyConnectionChanged(bluetooth_address, false, std::nullopt,
                                disconnect_generation);
      } else {
        BleShieldNativeLogger::LogDebug(
            "Ignoring stale connection status callback");
      }
    }
  } catch (const hresult_error &err) {
    BleShieldNativeLogger::LogError("ConnectionStatusChanged hresult_error hr=" +
                                 std::to_string(err.code()) +
                                 " msg=" + to_string(err.message()));
  } catch (const std::exception &ex) {
    log_and_swallow("ConnectionStatusChanged std::exception", ex);
  } catch (...) {
    log_and_swallow_unknown("ConnectionStatusChanged");
  }
}

void BleShieldPlugin::BluetoothLeDeviceGattServicesChanged(
    const BluetoothLEDevice &sender, const IInspectable &) {
  try {
    const auto bluetooth_address = sender.BluetoothAddress();
    const auto device_agent = GetConnectedDevice(bluetooth_address);
    if (!device_agent || device_agent->device != sender) {
      BleShieldNativeLogger::LogDebug(
          "Ignoring GATT services change from stale Bluetooth device instance");
      return;
    }
    if (device_agent->BeginGattRefresh()) {
      RefreshGattServicesAsync(bluetooth_address, device_agent);
    }
  } catch (const hresult_error &err) {
    BleShieldNativeLogger::LogError(
        "GattServicesChanged hresult_error hr=" + std::to_string(err.code()) +
        " msg=" + to_string(err.message()));
  } catch (const std::exception &ex) {
    log_and_swallow("GattServicesChanged std::exception", ex);
  } catch (...) {
    log_and_swallow_unknown("GattServicesChanged");
  }
}

std::shared_ptr<BluetoothDeviceAgent> BleShieldPlugin::GetConnectedDevice(
    const uint64_t bluetooth_address) {
  std::lock_guard<std::mutex> lock(connected_devices_mutex_);
  const auto it = connected_devices_.find(bluetooth_address);
  return it == connected_devices_.end() ? nullptr : it->second;
}

void BleShieldPlugin::InvalidateConnectAttempt(
    const uint64_t bluetooth_address) {
  std::lock_guard<std::mutex> lock(connected_devices_mutex_);
  pending_connects_.erase(bluetooth_address);
  connect_generations_.insert_or_assign(bluetooth_address,
                                        ++next_connect_generation_);
}

std::shared_ptr<BluetoothDeviceAgent> BleShieldPlugin::RemoveConnectedDevice(
    const uint64_t bluetooth_address, const BluetoothLEDevice *expected_device,
    uint64_t *removed_generation) {
  std::lock_guard<std::mutex> lock(connected_devices_mutex_);
  const auto it = connected_devices_.find(bluetooth_address);
  if (it == connected_devices_.end() ||
      (expected_device != nullptr && it->second->device != *expected_device)) {
    return nullptr;
  }
  const auto device_agent = it->second;
  ReserveConnectionCleanupLocked(device_agent);
  if (removed_generation != nullptr) {
    const auto generation = connect_generations_.find(bluetooth_address);
    *removed_generation =
        generation == connect_generations_.end() ? 0 : generation->second;
  }
  connected_devices_.erase(it);
  return device_agent;
}

bool BleShieldPlugin::InstallConnectedDevice(
    const uint64_t bluetooth_address, const uint64_t connect_generation,
    std::shared_ptr<BluetoothDeviceAgent> device_agent,
    std::shared_ptr<BluetoothDeviceAgent> &previous_device_agent) {
  std::lock_guard<std::mutex> lock(connected_devices_mutex_);
  const auto generation = connect_generations_.find(bluetooth_address);
  if (generation == connect_generations_.end() ||
      generation->second != connect_generation) {
    return false;
  }
  pending_connects_.erase(bluetooth_address);
  const auto it = connected_devices_.find(bluetooth_address);
  if (it != connected_devices_.end()) {
    previous_device_agent = it->second;
    ReserveConnectionCleanupLocked(previous_device_agent);
  }
  connected_devices_.insert_or_assign(bluetooth_address,
                                      std::move(device_agent));
  return true;
}

// Reports the ATT MTU of a new connection (onMtuChanged): once the GATT session
// opens, then on every MaxPduSizeChanged. Windows negotiates the MTU by itself
// shortly after connecting, so the first value can still be the default 23.
fire_and_forget BleShieldPlugin::TrackMtuAsync(
    std::shared_ptr<BluetoothDeviceAgent> device_agent) {
  const auto callback = callback_operations_.TryAcquire();
  if (!callback.has_value())
    co_return;
  try {
    // Off Flutter's STA: the session may have to be closed below, and WinRT
    // GATT Close can wait synchronously for COM teardown (see DisposeConnection).
    co_await winrt::resume_background();
    const std::string device_id =
        mac_address_to_str(device_agent->bluetooth_address);
    const auto session = co_await GattSession::FromDeviceIdAsync(
        device_agent->device.BluetoothDeviceId());
    if (session == nullptr)
      co_return;
    // Weak: the agent owns the session, and so this handler.
    const std::weak_ptr<BluetoothDeviceAgent> weak_agent = device_agent;
    const auto mtu_callback_operations = callback_operations_;
    bool installed = false;
    {
      std::lock_guard<std::mutex> lock(device_agent->gatt_mutex);
      if (device_agent->IsActive()) {
        device_agent->session = session;
        device_agent->max_pdu_size_changed_token = session.MaxPduSizeChanged(
            [this, mtu_callback_operations, weak_agent, device_id](
                const GattSession &, const IInspectable &) {
              const auto callback = mtu_callback_operations.TryAcquire();
              if (!callback.has_value())
                return;
              ReportMtu(weak_agent, device_id);
            });
        installed = true;
      }
    }
    if (!installed) {
      // Disconnected while the session was opening: nothing else owns it.
      session.Close();
      co_return;
    }
    ReportMtu(weak_agent, device_id);
  } catch (const hresult_error &err) {
    BleShieldNativeLogger::LogWarning(
        "TrackMtu hresult_error hr=" + std::to_string(err.code()) +
        " msg=" + to_string(err.message()));
  } catch (...) {
    log_and_swallow_unknown("TrackMtuAsync");
  }
}

// Delivered only while the connection that measured it is still active. A
// disconnect deactivates the agent before it posts onConnectionChanged, so an
// MTU that would reach Dart after the disconnect is dropped here instead of
// re-filling ShieldDevice.mtu for a device that is gone. The value is read on
// delivery, not when posted, so a report queued before a renegotiation can
// never land after the newer one and leave a stale MTU behind.
void BleShieldPlugin::ReportMtu(
    const std::weak_ptr<BluetoothDeviceAgent> &device_agent,
    const std::string &device_id) {
  PostCentralReport(
      [device_agent, device_id](BleShieldNativeCallbackChannel *channel) {
        const auto agent = device_agent.lock();
        if (!agent)
          return;
        GattSession session{nullptr};
        {
          std::lock_guard<std::mutex> lock(agent->gatt_mutex);
          if (!agent->IsActive())
            return;
          session = agent->session;
        }
        if (session == nullptr)
          return;
        int64_t mtu = 0;
        try {
          mtu = static_cast<int64_t>(session.MaxPduSize());
        } catch (const hresult_error &err) {
          // Expected when the connection is being disposed concurrently.
          BleShieldNativeLogger::LogWarning(
              "ReportMtu MaxPduSize hresult_error hr=" +
              std::to_string(err.code()));
          return;
        } catch (...) {
          log_and_swallow_unknown("ReportMtu MaxPduSize");
          return;
        }
        channel->OnMtuChanged(device_id, mtu, SuccessCallback, ErrorCallback);
      });
}

bool BleShieldPlugin::NotifyConnectedIfCurrent(
    const uint64_t bluetooth_address, const uint64_t connect_generation,
    const BluetoothLEDevice &expected_device) {
  std::lock_guard<std::mutex> lock(connected_devices_mutex_);
  const auto generation = connect_generations_.find(bluetooth_address);
  const auto device_agent = connected_devices_.find(bluetooth_address);
  if (generation == connect_generations_.end() ||
      generation->second != connect_generation ||
      device_agent == connected_devices_.end() ||
      device_agent->second->device != expected_device ||
      expected_device.ConnectionStatus() !=
          BluetoothConnectionStatus::Connected) {
    return false;
  }
  NotifyConnectionChanged(bluetooth_address, true, std::nullopt,
                          connect_generation);
  return true;
}

void BleShieldPlugin::NotifyConnectFailureIfCurrent(
    const uint64_t bluetooth_address, const uint64_t connect_generation,
    const std::string &error_message) noexcept {
  try {
    BleShieldNativeLogger::LogError(error_message);
    std::lock_guard<std::mutex> lock(connected_devices_mutex_);
    const auto generation = connect_generations_.find(bluetooth_address);
    if (generation != connect_generations_.end() &&
        generation->second == connect_generation) {
      pending_connects_.erase(bluetooth_address);
      NotifyConnectionChanged(bluetooth_address, false, error_message,
                              connect_generation);
    } else {
      BleShieldNativeLogger::LogDebug(
          "Ignoring failure from stale connection attempt");
    }
  } catch (...) {
    try {
      BleShieldNativeLogger::LogError(
          "Failed to publish connection-attempt failure");
    } catch (...) {
    }
  }
}

bool BleShieldPlugin::CleanConnection(
    const uint64_t bluetooth_address, const BluetoothLEDevice *expected_device,
    uint64_t *removed_generation) {
  try {
    const auto device_agent = RemoveConnectedDevice(
        bluetooth_address, expected_device, removed_generation);
    if (!device_agent) {
      return false;
    }
    DisposeConnection(device_agent);
    return true;
  } catch (const hresult_error &err) {
    BleShieldNativeLogger::LogError("CleanConnection outer hresult_error: " +
                                 to_string(err.message()));
  } catch (const std::exception &ex) {
    log_and_swallow("CleanConnection std::exception", ex);
  } catch (...) {
    log_and_swallow_unknown("CleanConnection");
  }
  return false;
}

void BleShieldPlugin::ReserveConnectionCleanupLocked(
    const std::shared_ptr<BluetoothDeviceAgent> &device_agent) {
  if (device_agent->IsActive() && !device_agent->cleanup_reservation) {
    device_agent->cleanup_reservation =
        ReserveAddressCleanupLocked(device_agent->bluetooth_address);
  }
}

AsyncOperationTracker::Lease BleShieldPlugin::ReserveAddressCleanupLocked(
    const uint64_t bluetooth_address) {
  // Entries are otherwise only erased when the same address is connected
  // again. Drop finished ones here so addresses that are never revisited do
  // not accumulate. Idle entries gate nothing, and every acquisition happens
  // under connected_devices_mutex_, so none can become busy while erased.
  for (auto it = connection_cleanup_.begin();
       it != connection_cleanup_.end();) {
    if (it->first != bluetooth_address && it->second.IsIdle()) {
      it = connection_cleanup_.erase(it);
    } else {
      ++it;
    }
  }
  return connection_cleanup_[bluetooth_address].TryAcquire().value();
}

void BleShieldPlugin::DisposeConnection(
    const std::shared_ptr<BluetoothDeviceAgent> &device_agent) {
  if (!device_agent || !device_agent->Deactivate()) {
    return;
  }
  const auto cleanup = cleanup_operations_.TryAcquire();
  if (!cleanup.has_value()) {
    // Shutdown must schedule every disposal before closing this tracker.
    // Keep the agent inactive even if that ordering is accidentally violated.
    try {
      BleShieldNativeLogger::LogError(
          "DisposeConnection: cleanup tracker closed before disposal was "
          "scheduled");
    } catch (...) {
    }
    return;
  }
  AsyncOperationTracker::Lease reservation;
  {
    std::lock_guard<std::mutex> lock(connected_devices_mutex_);
    // Partial connections that were never installed also need serialization.
    if (!device_agent->cleanup_reservation) {
      device_agent->cleanup_reservation =
          ReserveAddressCleanupLocked(device_agent->bluetooth_address);
    }
    reservation = std::move(device_agent->cleanup_reservation);
  }
  // WinRT GATT Close can synchronously wait for COM teardown. Calling it on
  // Flutter's STA can deadlock when a peripheral disconnect arrives during
  // that wait. Invalidate the agent now, but dispose its owned objects on MTA.
  DisposeConnectionAsync(device_agent, cleanup.value(), std::move(reservation));
}

fire_and_forget BleShieldPlugin::DisposeConnectionAsync(
    std::shared_ptr<BluetoothDeviceAgent> device_agent,
    AsyncOperationTracker::Lease cleanup_lease,
    AsyncOperationTracker::Lease connection_cleanup_lease) {
  // The coroutine frame owns the agent and leases. No plugin pointer is
  // captured, and shutdown drains this lease before releasing plugin state.
  try {
    co_await winrt::resume_background();
    try {
      device_agent->device.ConnectionStatusChanged(
          device_agent->connection_status_changed_token);
    } catch (const hresult_error &err) {
      BleShieldNativeLogger::LogError("DisposeConnection hresult_error: " +
                                   to_string(err.message()));
    } catch (...) {
      BleShieldNativeLogger::LogWarning(
          "DisposeConnection: failed to remove connection status handler");
    }
    try {
      device_agent->device.GattServicesChanged(
          device_agent->gatt_services_changed_token);
    } catch (const hresult_error &err) {
      BleShieldNativeLogger::LogError(
          "DisposeConnection GattServicesChanged hresult_error: " +
          to_string(err.message()));
    } catch (...) {
      BleShieldNativeLogger::LogWarning(
          "DisposeConnection: failed to remove GATT services handler");
    }
    GattSession session{nullptr};
    event_token max_pdu_size_changed_token{};
    {
      std::lock_guard<std::mutex> lock(device_agent->gatt_mutex);
      session = std::exchange(device_agent->session, nullptr);
      max_pdu_size_changed_token = device_agent->max_pdu_size_changed_token;
    }
    if (session != nullptr) {
      try {
        session.MaxPduSizeChanged(max_pdu_size_changed_token);
        session.Close();
      } catch (...) {
        BleShieldNativeLogger::LogWarning(
            "DisposeConnection: failed to release the GATT session");
      }
    }
    DisposeServices(device_agent);
    try {
      device_agent->device.Close();
    } catch (const hresult_error &err) {
      BleShieldNativeLogger::LogError("DisposeConnection close hresult_error: " +
                                   to_string(err.message()));
    } catch (...) {
      BleShieldNativeLogger::LogWarning(
          "DisposeConnection: failed to close Bluetooth device");
    }
  } catch (...) {
    // Includes failed thread-pool submission and exceptions from diagnostics.
    // Do not continue cleanup on the caller's UI apartment if scheduling fails.
    try {
      log_and_swallow_unknown("DisposeConnectionAsync");
    } catch (...) {
    }
  }
  // Release every old object before allowing another discovery for the address.
  device_agent.reset();
  connection_cleanup_lease.reset();
}

void BleShieldPlugin::DisposePartialConnection(
    const uint64_t bluetooth_address, BluetoothLEDevice device,
    std::unordered_map<std::string, GattServiceObject> gatt_map,
    std::optional<event_token> connection_status_changed_token,
    std::optional<event_token> gatt_services_changed_token) {
  if (!device && gatt_map.empty()) {
    return;
  }
  const auto cleanup = cleanup_operations_.TryAcquire();
  if (!cleanup.has_value()) {
    // Shutdown has closed the tracker; dropping the references is all that
    // is left, as for an agent in DisposeConnection.
    try {
      BleShieldNativeLogger::LogError(
          "DisposePartialConnection: cleanup tracker closed before disposal "
          "was scheduled");
    } catch (...) {
    }
    return;
  }
  AsyncOperationTracker::Lease reservation;
  {
    std::lock_guard<std::mutex> lock(connected_devices_mutex_);
    reservation = ReserveAddressCleanupLocked(bluetooth_address);
  }
  // A failed connect attempt can run on Flutter's STA. Closing there can
  // deadlock the same way as disconnect teardown (see DisposeConnection),
  // e.g. when a peripheral that is rebooting drops the link mid-discovery.
  DisposePartialConnectionAsync(
      std::move(device), std::move(gatt_map), connection_status_changed_token,
      gatt_services_changed_token, cleanup.value(), std::move(reservation));
}

fire_and_forget BleShieldPlugin::DisposePartialConnectionAsync(
    BluetoothLEDevice device,
    std::unordered_map<std::string, GattServiceObject> gatt_map,
    std::optional<event_token> connection_status_changed_token,
    std::optional<event_token> gatt_services_changed_token,
    AsyncOperationTracker::Lease cleanup_lease,
    AsyncOperationTracker::Lease connection_cleanup_lease) {
  try {
    co_await winrt::resume_background();
    if (device && connection_status_changed_token.has_value()) {
      try {
        device.ConnectionStatusChanged(connection_status_changed_token.value());
      } catch (const hresult_error &err) {
        BleShieldNativeLogger::LogError(
            "DisposePartialConnection ConnectionStatusChanged "
            "hresult_error hr=" +
            std::to_string(err.code()) + " msg=" + to_string(err.message()));
      } catch (...) {
        BleShieldNativeLogger::LogWarning("DisposePartialConnection: failed to "
                                       "remove connection status handler");
      }
    }
    if (device && gatt_services_changed_token.has_value()) {
      try {
        device.GattServicesChanged(gatt_services_changed_token.value());
      } catch (const hresult_error &err) {
        BleShieldNativeLogger::LogError(
            "DisposePartialConnection GattServicesChanged hresult_error hr=" +
            std::to_string(err.code()) + " msg=" + to_string(err.message()));
      } catch (...) {
        BleShieldNativeLogger::LogWarning(
            "DisposePartialConnection: failed to remove GATT services handler");
      }
    }
    DisposeGattMap(std::move(gatt_map));
    if (device) {
      try {
        device.Close();
      } catch (const hresult_error &err) {
        BleShieldNativeLogger::LogError(
            "DisposePartialConnection close hresult_error: " +
            to_string(err.message()));
      } catch (...) {
        log_and_swallow_unknown("DisposePartialConnection close");
      }
    }
  } catch (...) {
    // Do not continue cleanup on the caller's UI apartment if scheduling fails.
    try {
      log_and_swallow_unknown("DisposePartialConnectionAsync");
    } catch (...) {
    }
  }
  device = nullptr;
  connection_cleanup_lease.reset();
}

void BleShieldPlugin::DisposeServices(
    const std::shared_ptr<BluetoothDeviceAgent> &device_agent) {
  DisposeGattMap(device_agent->TakeGattMap());
}

void BleShieldPlugin::DisposeGattMap(
    std::unordered_map<std::string, GattServiceObject> gatt_map,
    const std::vector<GattDeviceService> *retained_services) {
  for (auto &[service_id, service] : gatt_map) {
    for (auto &[char_id, characteristic] : service.characteristics) {
      if (characteristic.subscription_token.has_value() &&
          !characteristic.notification_operation_in_progress) {
        try {
          characteristic.obj.ValueChanged(
              characteristic.subscription_token.value());
        } catch (const hresult_error &err) {
          BleShieldNativeLogger::LogError("DisposeServices hresult_error unsub " +
                                       to_string(err.message()));
        } catch (const std::exception &ex) {
          log_and_swallow("DisposeServices unsub std::exception", ex);
        } catch (...) {
          log_and_swallow_unknown("DisposeServices unsub");
        }
        characteristic.subscription_token = std::nullopt;
      }
    }
    const bool is_retained =
        retained_services != nullptr &&
        std::find(retained_services->begin(), retained_services->end(),
                  service.obj) != retained_services->end();
    if (!is_retained) {
      try {
        service.obj.Close();
      } catch (const hresult_error &err) {
        BleShieldNativeLogger::LogError("DisposeServices hresult_error close " +
                                     service_id + ": " +
                                     to_string(err.message()));
      } catch (const std::exception &ex) {
        log_and_swallow("DisposeServices close std::exception", ex);
      } catch (...) {
        log_and_swallow_unknown("DisposeServices close");
      }
    }
  }
}

/**
 * @brief In some cases, it helps to reset the whole Bluetooth state to get
 * rid of any dangling connections, before scanning or connecting.
 */
void BleShieldPlugin::ResetState() {
  try {
    // Stop and detach advertisement watcher
    if (bluetooth_le_watcher_ != nullptr) {
      // Before Stop(), so a requested stop is never reported as a failure.
      try {
        bluetooth_le_watcher_.Stopped(bluetooth_le_watcher_stopped_token_);
      } catch (...) {
        log_and_swallow_unknown(
            "ResetState: failed to unregister LE watcher stopped handler");
      }
      try {
        bluetooth_le_watcher_.Stop();
      } catch (...) {
        BleShieldNativeLogger::LogWarning("ResetState: failed to stop LE watcher");
      }
      try {
        bluetooth_le_watcher_.Received(bluetooth_le_watcher_received_token_);
      } catch (...) {
        log_and_swallow_unknown(
            "ResetState: failed to unregister LE watcher received handler");
      }
      bluetooth_le_watcher_ = nullptr;
    }

    // Dispose device watcher and caches
    DisposeDeviceWatcher();
    scan_results_.clear();
    connectable_heard_.clear();
    device_watcher_devices_.clear();
    device_watcher_id_to_mac_.clear();

    // Close all connected devices and clear map
    std::vector<std::shared_ptr<BluetoothDeviceAgent>> device_agents;
    {
      std::lock_guard<std::mutex> lock(connected_devices_mutex_);
      device_agents.reserve(connected_devices_.size());
      for (const auto &entry : connected_devices_) {
        ReserveConnectionCleanupLocked(entry.second);
        device_agents.push_back(entry.second);
      }
      connected_devices_.clear();
      connect_generations_.clear();
      pending_connects_.clear();
    }
    for (const auto &device_agent : device_agents) {
      DisposeConnection(device_agent);
    }

    BleShieldNativeLogger::LogInfo("ResetState: completed clean slate");
  } catch (const hresult_error &err) {
    BleShieldNativeLogger::LogError("ResetState hresult_error: " +
                                 to_string(err.message()));
  } catch (const std::exception &ex) {
    log_and_swallow("ResetState std::exception", ex);
  } catch (...) {
    log_and_swallow_unknown("ResetState");
  }
}

fire_and_forget BleShieldPlugin::GetSystemDevicesAsync(
    std::vector<std::string> with_services,
    std::function<void(ErrorOr<flutter::EncodableList> reply)> result) {
  try {
    auto selector = BluetoothLEDevice::GetDeviceSelectorFromConnectionStatus(
        BluetoothConnectionStatus::Connected);
    DeviceInformationCollection devices =
        co_await DeviceInformation::FindAllAsync(selector);
    auto results = flutter::EncodableList();
    for (auto &&device_info : devices) {
      try {
        BluetoothLEDevice device =
            co_await BluetoothLEDevice::FromIdAsync(device_info.Id());
        auto device_id = mac_address_to_str(device.BluetoothAddress());
        // Filter by services
        bool include_device = true;
        if (!with_services.empty()) {
          auto service_result =
              co_await device.GetGattServicesAsync(BluetoothCacheMode::Cached);
          if (service_result.Status() == GattCommunicationStatus::Success) {
            bool has_service = false;
            for (auto service : service_result.Services()) {
              std::string service_uuid = to_uuidstr(service.Uuid());
              if (std::find(with_services.begin(), with_services.end(),
                            service_uuid) != with_services.end()) {
                has_service = true;
              }
            }
            include_device = has_service;
          } else {
            include_device = false;
          }
        }
        if (include_device) {
          // Add to results, if pass all filters
          auto universal_scan_result = BleShieldNativeScanResult(device_id);
          universal_scan_result.set_name(to_string(device_info.Name()));
          universal_scan_result.set_is_paired(device_info.Pairing().IsPaired());
          universal_scan_result.set_connectable(true);
          results.push_back(
              flutter::CustomEncodableValue(universal_scan_result));
        }
      } catch (...) {
      }
    }
    result(results);
  } catch (const hresult_error &err) {
    int error_code = err.code();
    BleShieldNativeLogger::LogError(
        "GetConnectedDeviceLog: " + to_string(err.message()) +
        " ErrorCode: " + std::to_string(error_code));
    result(create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                to_string(err.message()),
                                std::to_string(error_code)));
  } catch (...) {
    BleShieldNativeLogger::LogError("Unknown error GetSystemDevicesAsyncAsync");
    result(create_flutter_error(BleShieldNativeErrorCode::kUnknownError,
                                "Unknown error"));
  }
}

fire_and_forget BleShieldPlugin::DiscoverServicesAsync(
    const std::string &device_id, bool with_descriptors,
    std::function<void(ErrorOr<flutter::EncodableList> reply)> result) {
  const auto callback = callback_operations_.TryAcquire();
  if (!callback.has_value())
    co_return;
  try {
    const auto device_agent = GetConnectedDevice(str_to_mac_address(device_id));
    if (!device_agent) {
      result(create_flutter_error(BleShieldNativeErrorCode::kDeviceNotFound,
                                  "Unknown devicesId:" + device_id));
      co_return;
    }

    const auto gatt_map_lease = device_agent->SnapshotGattMapForOperation();
    const auto &gatt_map = gatt_map_lease.map;
    auto universal_services = flutter::EncodableList();
    for (const auto &[service_id, service] : gatt_map) {
      flutter::EncodableList universal_characteristics;
      for (const auto &[char_id, characteristic] : service.characteristics) {
        const auto c = characteristic.obj;
        const auto properties_value = c.CharacteristicProperties();
        auto properties = properties_to_flutter_encodable(properties_value);
        auto descriptors = flutter::EncodableList();
        if (with_descriptors) {
          try {
            // move continuation to background and execute in safe thread
            // context
            co_await winrt::resume_background();
            auto descriptor_result =
                co_await c.GetDescriptorsAsync(BluetoothCacheMode::Cached);
            if (descriptor_result.Status() ==
                GattCommunicationStatus::Success) {
              auto descriptors_list = descriptor_result.Descriptors();
              for (auto &&descriptor : descriptors_list) {
                descriptors.push_back(flutter::CustomEncodableValue(
                    BleShieldNativeDescriptor(to_uuidstr(descriptor.Uuid()))));
              }
            }
          } catch (...) {
            BleShieldNativeLogger::LogError(
                "DiscoverServicesAsync: failed to get "
                "descriptors for characteristic");
          }
        }
        universal_characteristics.push_back(
            flutter::CustomEncodableValue(BleShieldNativeCharacteristic(
                to_uuidstr(c.Uuid()), properties, descriptors)));
      }

      auto ble_shield_service =
          BleShieldNativeService(to_uuidstr(service.obj.Uuid()));
      ble_shield_service.set_characteristics(universal_characteristics);
      universal_services.push_back(
          flutter::CustomEncodableValue(ble_shield_service));
    }
    if (!device_agent->IsActive()) {
      result(create_flutter_error(BleShieldNativeErrorCode::kDeviceDisconnected,
                                  "Device disconnected during discovery"));
      co_return;
    }
    result(universal_services);
  } catch (const hresult_error &err) {
    const int error_code = err.code();
    result(create_flutter_error(BleShieldNativeErrorCode::kFailed,
                                "DiscoverServicesAsync failed",
                                std::to_string(error_code)));
  } catch (const FlutterError &err) {
    result(err);
  } catch (...) {
    result(create_flutter_error(BleShieldNativeErrorCode::kUnknownError,
                                "Unknown error"));
  }
}

fire_and_forget BleShieldPlugin::IsPairedAsync(
    const std::string &device_id,
    const std::function<void(ErrorOr<bool> reply)> result) {
  try {
    const auto device = co_await BluetoothLEDevice::FromBluetoothAddressAsync(
        str_to_mac_address(device_id));
    if (device == nullptr) {
      result(create_flutter_error(BleShieldNativeErrorCode::kDeviceNotFound,
                                  "Unknown devicesId:" + device_id));
      co_return;
    }
    const bool is_paired = device.DeviceInformation().Pairing().IsPaired();
    result(is_paired);
  } catch (...) {
    BleShieldNativeLogger::LogError("IsPairedAsync: Error");
    result(create_flutter_error(BleShieldNativeErrorCode::kUnknownError,
                                "Unknown error"));
  }
}

fire_and_forget BleShieldPlugin::SetNotifiableAsync(
    std::string device_id, std::string service, std::string characteristic,
    BleInputProperty ble_input_property,
    const std::function<void(std::optional<FlutterError> reply)> result) {
  const auto callback = callback_operations_.TryAcquire();
  if (!callback.has_value())
    co_return;
  const char *stage = "entry";
  const auto reply = [&result,
                      &stage](std::optional<FlutterError> response) noexcept {
    try {
      result(std::move(response));
    } catch (const hresult_error &err) {
      try {
        BleShieldNativeLogger::LogError(
            "SET_NOTIFY reply failed at stage=" + std::string(stage) + " hr=" +
            std::to_string(err.code()) + " msg=" + to_string(err.message()));
      } catch (...) {
      }
    } catch (const std::exception &err) {
      try {
        BleShieldNativeLogger::LogError(
            "SET_NOTIFY reply failed at stage=" + std::string(stage) +
            " exception=" + err.what());
      } catch (...) {
      }
    } catch (...) {
      try {
        BleShieldNativeLogger::LogError(
            "SET_NOTIFY reply failed at stage=" + std::string(stage) +
            " with unknown exception");
      } catch (...) {
      }
    }
  };
  bool notification_operation_started = false;
  std::optional<event_token> provisional_subscription_token;
  std::optional<event_token> previous_subscription_token;
  GattCharacteristic subscription_characteristic{nullptr};
  std::shared_ptr<BluetoothDeviceAgent> device_agent;
  try {
    BleShieldNativeLogger::LogDebugWithTimestamp(
        "SET_NOTIFY -> " + device_id + " " + service + " " + characteristic +
        " input=" + std::to_string(static_cast<int>(ble_input_property)));
    stage = "lookup-device";
    const auto device_address = str_to_mac_address(device_id);
    device_agent = GetConnectedDevice(device_address);
    if (!device_agent) {
      reply(create_flutter_error(BleShieldNativeErrorCode::kDeviceNotFound,
                                 "Unknown devicesId:" + device_id));
      co_return;
    }

    stage = "lookup-characteristic";
    auto gatt_char = device_agent->FetchCharacteristic(service, characteristic);

    const auto properties = gatt_char.obj.CharacteristicProperties();
    auto descriptor_value =
        GattClientCharacteristicConfigurationDescriptorValue::None;
    if (ble_input_property == BleInputProperty::kNotification) {
      descriptor_value =
          GattClientCharacteristicConfigurationDescriptorValue::Notify;
      if ((properties & GattCharacteristicProperties::Notify) ==
          GattCharacteristicProperties::None) {
        reply(create_flutter_error(
            BleShieldNativeErrorCode::kCharacteristicDoesNotSupportNotify,
            "Characteristic does not support notify"));
        co_return;
      }
    } else if (ble_input_property == BleInputProperty::kIndication) {
      descriptor_value =
          GattClientCharacteristicConfigurationDescriptorValue::Indicate;
      if ((properties & GattCharacteristicProperties::Indicate) ==
          GattCharacteristicProperties::None) {
        reply(create_flutter_error(
            BleShieldNativeErrorCode::kCharacteristicDoesNotSupportIndicate,
            "Characteristic does not support indicate"));
        co_return;
      }
    }

    if (!device_agent->BeginNotificationOperation(service, characteristic,
                                                  gatt_char)) {
      reply(create_flutter_error(
          BleShieldNativeErrorCode::kFailed,
          "Another notification operation is already running or the device "
          "was disconnected"));
      co_return;
    }
    notification_operation_started = true;

    const auto gatt_characteristic = gatt_char.obj;
    subscription_characteristic = gatt_characteristic;
    previous_subscription_token = gatt_char.subscription_token;

    // Install the native handler before enabling the CCC descriptor. A
    // peripheral is allowed to notify as soon as it processes the CCC write,
    // before the WinRT async operation completes. Registering afterwards loses
    // that first value.
    if (descriptor_value !=
            GattClientCharacteristicConfigurationDescriptorValue::None &&
        !previous_subscription_token.has_value()) {
      stage = "register-handler";
      provisional_subscription_token =
          std::make_optional(RegisterGattValueChangedHandler(
              device_agent, device_id, characteristic, gatt_characteristic));
      if (!device_agent->UpdateNotificationOperationToken(
              service, characteristic, provisional_subscription_token)) {
        gatt_characteristic.ValueChanged(
            provisional_subscription_token.value());
        provisional_subscription_token = std::nullopt;
        notification_operation_started = false;
        reply(create_flutter_error(BleShieldNativeErrorCode::kDeviceDisconnected,
                                   "Device disconnected while subscribing"));
        co_return;
      }
    }

    // Write to the descriptor.
    GattWriteResult write_result{nullptr};
    try {
      stage = "write-descriptor";
      write_result =
          co_await gatt_characteristic
              .WriteClientCharacteristicConfigurationDescriptorWithResultAsync(
                  descriptor_value);
    } catch (const hresult_error &err) {
      BleShieldNativeLogger::LogError(
          "SET_NOTIFY exception hr=" + std::to_string(err.code()) +
          " msg=" + to_string(err.message()) + " device=" + device_id +
          " service=" + service + " char=" + characteristic);
      if (provisional_subscription_token.has_value()) {
        try {
          gatt_characteristic.ValueChanged(
              provisional_subscription_token.value());
        } catch (...) {
        }
      }
      device_agent->FinishNotificationOperation(service, characteristic,
                                                previous_subscription_token);
      notification_operation_started = false;
      reply(create_flutter_error(
          BleShieldNativeErrorCode::kFailed,
          "SetNotifiable exception: " + to_string(err.message()),
          "hr=" + std::to_string(err.code())));
      co_return;
    }
    stage = "descriptor-completed";
    const auto status = write_result.Status();
    if (status != GattCommunicationStatus::Success) {
      BleShieldNativeLogger::LogError("SET_NOTIFY_FAILED <- " + device_id + " " +
                                   service + " " + characteristic + " status=" +
                                   std::to_string(static_cast<int>(status)));
      if (provisional_subscription_token.has_value()) {
        try {
          gatt_characteristic.ValueChanged(
              provisional_subscription_token.value());
        } catch (...) {
        }
      }
      device_agent->FinishNotificationOperation(service, characteristic,
                                                previous_subscription_token);
      notification_operation_started = false;
      reply(create_flutter_error_from_gatt_result(
          status, write_result.ProtocolError()));
      co_return;
    }

    // Register/unregister the ValueChanged handler without retaining a
    // reference into the agent's GATT map across the co_await above.
    if (descriptor_value ==
        GattClientCharacteristicConfigurationDescriptorValue::None) {
      if (previous_subscription_token.has_value()) {
        stage = "remove-handler";
        gatt_characteristic.ValueChanged(previous_subscription_token.value());
        BleShieldNativeLogger::LogInfo("Unsubscribed " +
                                    to_uuidstr(gatt_characteristic.Uuid()));
      }
      stage = "store-unsubscribe-token";
      if (!device_agent->FinishNotificationOperation(service, characteristic,
                                                     std::nullopt)) {
        reply(create_flutter_error(BleShieldNativeErrorCode::kDeviceDisconnected,
                                   "Device disconnected while unsubscribing"));
        notification_operation_started = false;
        co_return;
      }
      notification_operation_started = false;
    } else {
      const auto active_token = provisional_subscription_token.has_value()
                                    ? provisional_subscription_token
                                    : previous_subscription_token;
      if (!device_agent->FinishNotificationOperation(service, characteristic,
                                                     active_token)) {
        stage = "rollback-handler";
        if (provisional_subscription_token.has_value()) {
          try {
            gatt_characteristic.ValueChanged(
                provisional_subscription_token.value());
          } catch (const hresult_error &err) {
            BleShieldNativeLogger::LogError(
                "SET_NOTIFY rollback failed hr=" + std::to_string(err.code()) +
                " msg=" + to_string(err.message()));
          } catch (...) {
            BleShieldNativeLogger::LogError(
                "SET_NOTIFY rollback failed with unknown exception");
          }
        }
        reply(create_flutter_error(BleShieldNativeErrorCode::kDeviceDisconnected,
                                   "Device disconnected while subscribing"));
        notification_operation_started = false;
        co_return;
      }
      notification_operation_started = false;
    }

    stage = "reply-success";
    reply(std::nullopt);
  } catch (const FlutterError &err) {
    if (notification_operation_started && device_agent) {
      if (provisional_subscription_token.has_value() &&
          subscription_characteristic) {
        try {
          subscription_characteristic.ValueChanged(
              provisional_subscription_token.value());
        } catch (...) {
        }
      }
      device_agent->FinishNotificationOperation(service, characteristic,
                                                previous_subscription_token);
    }
    reply(err);
  } catch (const hresult_error &err) {
    if (notification_operation_started && device_agent) {
      if (provisional_subscription_token.has_value() &&
          subscription_characteristic) {
        try {
          subscription_characteristic.ValueChanged(
              provisional_subscription_token.value());
        } catch (...) {
        }
      }
      device_agent->FinishNotificationOperation(service, characteristic,
                                                previous_subscription_token);
    }
    BleShieldNativeLogger::LogError(
        "SetNotifiableLog hresult_error stage=" + std::string(stage) +
        " hr=" + std::to_string(err.code()) +
        " msg=" + to_string(err.message()) + " device=" + device_id +
        " service=" + service + " char=" + characteristic);
    reply(create_flutter_error(BleShieldNativeErrorCode::kFailed,
                               to_string(err.message()),
                               std::to_string(err.code())));
  } catch (const std::exception &err) {
    if (notification_operation_started && device_agent) {
      if (provisional_subscription_token.has_value() &&
          subscription_characteristic) {
        try {
          subscription_characteristic.ValueChanged(
              provisional_subscription_token.value());
        } catch (...) {
        }
      }
      device_agent->FinishNotificationOperation(service, characteristic,
                                                previous_subscription_token);
    }
    BleShieldNativeLogger::LogError(
        "SetNotifiableLog std::exception stage=" + std::string(stage) +
        " msg=" + err.what() + " device=" + device_id + " service=" + service +
        " char=" + characteristic);
    reply(
        create_flutter_error(BleShieldNativeErrorCode::kUnknownError, err.what()));
  } catch (...) {
    if (notification_operation_started && device_agent) {
      if (provisional_subscription_token.has_value() &&
          subscription_characteristic) {
        try {
          subscription_characteristic.ValueChanged(
              provisional_subscription_token.value());
        } catch (...) {
        }
      }
      device_agent->FinishNotificationOperation(service, characteristic,
                                                previous_subscription_token);
    }
    BleShieldNativeLogger::LogError(
        "SetNotifiableLog unknown exception stage=" + std::string(stage) +
        " device=" + device_id + " service=" + service +
        " char=" + characteristic);
    reply(create_flutter_unknown_error());
  }
}

event_token BleShieldPlugin::RegisterGattValueChangedHandler(
    const std::shared_ptr<BluetoothDeviceAgent> &device_agent,
    const std::string &device_id, const std::string &characteristic_id,
    const GattCharacteristic &characteristic) {
  const auto notification_callback_operations = callback_operations_;
  return characteristic.ValueChanged(
      [this, notification_callback_operations,
       weak_device_agent = std::weak_ptr(device_agent), device_id,
       characteristic_id](const GattCharacteristic &,
                          const GattValueChangedEventArgs &args) {
        const auto callback = notification_callback_operations.TryAcquire();
        if (!callback.has_value()) {
          return;
        }
        GattCharacteristicValueChanged(weak_device_agent, device_id,
                                       characteristic_id, args);
      });
}

void BleShieldPlugin::GattCharacteristicValueChanged(
    const std::weak_ptr<BluetoothDeviceAgent> &weak_device_agent,
    const std::string &device_id, const std::string &characteristic_id,
    const GattValueChangedEventArgs &args) {
  try {
    const auto device_agent = weak_device_agent.lock();
    if (!device_agent || !device_agent->IsActive()) {
      BleShieldNativeLogger::LogDebug(
          "Ignoring notification from stale Bluetooth device instance");
      return;
    }
    const auto bytes = to_bytevc(args.CharacteristicValue());

    BleShieldNativeLogger::LogVerboseWithTimestamp(
        "NOTIFY <- " + device_id + " " + characteristic_id +
        " len=" + std::to_string(bytes.size()));

    const auto timestamp = GetCurrentTimestampMillis();
    PostCentralReport([weak_device_agent, device_id, characteristic_id, bytes,
                       timestamp](BleShieldNativeCallbackChannel *channel) {
      const auto current_device_agent = weak_device_agent.lock();
      if (!current_device_agent || !current_device_agent->IsActive()) {
        return;
      }
      channel->OnValueChanged(device_id, characteristic_id, bytes, &timestamp,
                              nullptr, nullptr, nullptr, SuccessCallback,
                              ErrorCallback);
    });
  } catch (const hresult_error &err) {
    BleShieldNativeLogger::LogError(
        "GattCharacteristicValueChanged hresult_error hr=" +
        std::to_string(err.code()) + " msg=" + to_string(err.message()));
  } catch (const std::exception &ex) {
    log_and_swallow("GattCharacteristicValueChanged std::exception", ex);
  } catch (...) {
    log_and_swallow_unknown("GattCharacteristicValueChanged");
  }
}

}  // namespace ble_shield
