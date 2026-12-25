#pragma once
// Native macOS local Companion Sync HTTP/1.1 + Bonjour bridge and Watch state
// coordinator. Header stays pure C++17 (no Objective-C / AppKit imports).

#include "watch_battery_model.h"

#include <cstdint>
#include <functional>
#include <string>
#include <vector>

namespace watch_sync {

struct BridgeSnapshot {
    bool running = false;
    uint16_t port = 0;
    bool allowLan = true;
    std::string hostName;
    std::string localIp;
    std::string token;
    std::vector<watch_battery::WatchRecord> watches;
};

void Initialize(bool demo, std::function<void()> onUpdate);
void Shutdown();

bool Configure(const watch_battery::WatchConfig& cfg, std::string* outErr = nullptr);
watch_battery::WatchConfig CurrentConfig();
uint16_t ActivePort();

std::string EnsureToken();
std::string RotateToken();

BridgeSnapshot Snapshot();

void NoteMobileDeviceWatchHint(const std::string& watchId,
                               const std::wstring& watchName,
                               const std::wstring& model,
                               const std::wstring& companionName);

void UpdateMobileDeviceWatchReading(const std::string& watchId,
                                  const std::wstring& watchName,
                                  const std::wstring& model,
                                  const std::wstring& companionName,
                                  int percent,
                                  bool charging,
                                  bool full);

bool ForgetWatchDevice(const std::wstring& deviceKey);

bool SendLocalHealthCheck(uint16_t port, std::string* outBody = nullptr);

}  // namespace watch_sync
