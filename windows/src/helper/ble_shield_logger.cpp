#include "ble_shield_logger.h"
#include <chrono>
#include <iomanip>
#include <sstream>

namespace ble_shield {

std::atomic<BleLogLevel> BleShieldNativeLogger::current_level_{BleLogLevel::kNone};

static std::string GetCurrentTimestampString() {
  auto now = std::chrono::system_clock::now();
  auto time_t = std::chrono::system_clock::to_time_t(now);
  auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                now.time_since_epoch()) %
            1000;

  std::tm timeinfo;
  localtime_s(&timeinfo, &time_t);

  std::ostringstream oss;
  oss << std::put_time(&timeinfo, "%H:%M:%S");
  oss << "." << std::setfill('0') << std::setw(3) << ms.count();
  return "[" + oss.str() + "]";
}

void BleShieldNativeLogger::SetLogLevel(BleLogLevel level) {
  current_level_.store(level, std::memory_order_relaxed);
}

BleLogLevel BleShieldNativeLogger::current_log_level() {
  return current_level_.load(std::memory_order_relaxed);
}

void BleShieldNativeLogger::LogError(const std::string &message) {
  if (!Allows(BleLogLevel::kError))
    return;
  std::cout << "BleShieldNative:ERROR " << message << std::endl;
}

void BleShieldNativeLogger::LogWarning(const std::string &message) {
  if (!Allows(BleLogLevel::kWarning))
    return;
  std::cout << "BleShieldNative:WARN " << message << std::endl;
}

void BleShieldNativeLogger::LogInfo(const std::string &message) {
  if (!Allows(BleLogLevel::kInfo))
    return;
  std::cout << "BleShieldNative:INFO " << message << std::endl;
}

void BleShieldNativeLogger::LogDebug(const std::string &message) {
  if (!Allows(BleLogLevel::kDebug))
    return;
  std::cout << "BleShieldNative:DEBUG " << message << std::endl;
}

void BleShieldNativeLogger::LogVerbose(const std::string &message) {
  if (!Allows(BleLogLevel::kVerbose))
    return;
  std::cout << "BleShieldNative:VERBOSE " << message << std::endl;
}

void BleShieldNativeLogger::LogDebugWithTimestamp(const std::string &message) {
  if (!Allows(BleLogLevel::kDebug))
    return;
  std::cout << "BleShieldNative:DEBUG " << GetCurrentTimestampString() << " "
            << message << std::endl;
}

void BleShieldNativeLogger::LogVerboseWithTimestamp(const std::string &message) {
  if (!Allows(BleLogLevel::kVerbose))
    return;
  std::cout << "BleShieldNative:VERBOSE " << GetCurrentTimestampString() << " "
            << message << std::endl;
}

bool BleShieldNativeLogger::Allows(BleLogLevel level) {
  const auto current_level = current_level_.load(std::memory_order_relaxed);
  return current_level != BleLogLevel::kNone &&
         static_cast<int>(level) <= static_cast<int>(current_level);
}

}  // namespace ble_shield
