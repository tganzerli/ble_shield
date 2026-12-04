#pragma once

#include <cstdint>
#include <exception>
#include <string>

#include "winrt/Windows.Foundation.h"
#include "winrt/Windows.Storage.Streams.h"
#include "winrt/Windows.Devices.Bluetooth.GenericAttributeProfile.h"
#include "winrt/base.h"
#include "ble_shield_base.h"
#include "../generated/ble_shield.g.h"
#include "ble_shield_logger.h"

constexpr uint32_t TEN_SECONDS_IN_MSECS = 10000;

namespace ble_shield {

std::string mac_address_to_str(uint64_t mac_address);
uint64_t str_to_mac_address(const std::string &mac_str);

guid uuid_to_guid(const std::string &uuid);
std::string guid_to_uuid(const guid &guid);

std::vector<uint8_t> to_bytevc(const IBuffer &buffer);
IBuffer from_bytevc(std::vector<uint8_t> bytes);
std::string to_hexstring(const std::vector<uint8_t> &bytes);

std::string to_uuidstr(guid guid);
bool is_little_endian();
bool is_windows11_or_greater();

/// Creates a FlutterError with the error code enum in details
FlutterError create_flutter_error(BleShieldNativeErrorCode code,
                                  const std::string &message = "",
                                  const std::string &details = "");

// Error creation functions
/// Creates a FlutterError from GATT communication status
FlutterError create_flutter_error_from_gatt_communication_status(
    GattCommunicationStatus status, const std::string &message = "");

/// Creates a FlutterError from a GATT read/write result. When the peripheral
/// refused the operation (`ProtocolError`) and Windows supplies the ATT error,
/// the matching BleShieldNativeErrorCode is reported instead of the generic failed
/// code. `status` and `protocol_error` come from the result object's
/// `Status()` and `ProtocolError()`.
FlutterError create_flutter_error_from_gatt_result(
    GattCommunicationStatus status, const IReference<uint8_t> &protocol_error,
    const std::string &message = "");

/// Creates a FlutterError from device pairing result status
FlutterError create_flutter_error_from_pairing_status(
    DevicePairingResultStatus status, const std::string &message = "");

/// Creates a FlutterError from device unpairing result status
FlutterError create_flutter_error_from_unpairing_status(
    DeviceUnpairingResultStatus status, const std::string &message = "");

// Create Flutter unknown error
inline FlutterError create_flutter_unknown_error(
    const std::string &message = "Unknown error") {
  return create_flutter_error(BleShieldNativeErrorCode::kUnknownError, message);
}

inline void log_and_swallow(const char *where, const std::exception &ex) {
  BleShieldNativeLogger::LogError(std::string(where) + ": " + ex.what());
}

inline void log_and_swallow_unknown(const char *where) {
  BleShieldNativeLogger::LogError(std::string(where) +
                               ": unknown native exception");
}

/// To call async functions synchronously
template <typename AsyncT>
static auto async_get(AsyncT const &async) {
  if (async.Status() == AsyncStatus::Started) {
    wait_for_completed(async, TEN_SECONDS_IN_MSECS);
  }
  try {
    return async.GetResults();
  } catch (const hresult_error &err) {
    throw create_flutter_error(BleShieldNativeErrorCode::kFailed,
                               to_string(err.message()));
  } catch (...) {
    throw create_flutter_unknown_error();
  }
}

}  // namespace ble_shield