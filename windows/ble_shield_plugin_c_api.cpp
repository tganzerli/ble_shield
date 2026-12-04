#include "include/ble_shield/ble_shield_plugin_c_api.h"

#include <flutter/plugin_registrar_windows.h>

#include "src/ble_shield_plugin.h"

void BleShieldPluginCApiRegisterWithRegistrar(
    FlutterDesktopPluginRegistrarRef registrar) {
  ble_shield::BleShieldPlugin::RegisterWithRegistrar(
      flutter::PluginRegistrarManager::GetInstance()
          ->GetRegistrar<flutter::PluginRegistrarWindows>(registrar));
}
