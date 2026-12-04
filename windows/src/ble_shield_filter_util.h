#pragma once

#include <cstdint>
#include <exception>
#include <string>

#include "helper/ble_shield_base.h"
#include "generated/ble_shield.g.h"

namespace ble_shield {
void setScanFilter(const UniversalScanFilter filter);
void resetScanFilter();
bool filterDevice(BleShieldNativeScanResult scanResult);
}  // namespace ble_shield