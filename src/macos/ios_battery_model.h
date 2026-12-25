#pragma once
// Pure C++17 model and polling policy for native macOS iPhone / iPad / iPod battery monitoring.
// Kept independent of Objective-C/CoreFoundation so tests/macos_ios_battery_test.cpp runs standalone.

#include "../devices.h"

#include <algorithm>
#include <cstdint>
#include <cwctype>
#include <map>
#include <string>
#include <vector>

namespace ios_battery {

enum class Transport : int {
    Unknown = 0,
    Usb = 1,
    Wifi = 2,
};

struct RawDevice {
    std::string udid;
    Transport transport = Transport::Unknown;
};

struct Reading {
    std::wstring udid;
    std::wstring name;
    std::wstring deviceClass;
    Transport transport = Transport::Unknown;
    int percent = -1;
    bool charging = false;
    bool externalConnected = false;
    bool fullyCharged = false;
    uint64_t tick = 0;
};

constexpr uint64_t kUsbPollIntervalMs = 30ULL * 1000;
constexpr uint64_t kWifiPollOkIntervalMs = 90ULL * 1000;
constexpr uint64_t kWifiPollFailBackoffMs = 120ULL * 1000;
constexpr uint64_t kUsbFreshMs = 180ULL * 1000;      // 3 min
constexpr uint64_t kWifiFreshMs = 1800ULL * 1000;    // 30 min

// Deduplicates by UDID, preferring USB over Wi-Fi when both transports are present.
// Ignores empty UDIDs and unknown transports.
inline std::vector<RawDevice> SelectBestTransport(const std::vector<RawDevice>& raw) {
    std::map<std::string, Transport> best;
    for (const auto& d : raw) {
        if (d.udid.empty() || d.transport == Transport::Unknown) continue;
        auto it = best.find(d.udid);
        if (it == best.end()) {
            best[d.udid] = d.transport;
        } else if (d.transport == Transport::Usb && it->second != Transport::Usb) {
            it->second = Transport::Usb;
        }
    }
    std::vector<RawDevice> out;
    out.reserve(best.size());
    for (const auto& [udid, tr] : best) {
        out.push_back({ udid, tr });
    }
    return out;
}

inline bool ShouldPoll(uint64_t nowMs, uint64_t lastAttemptMs, uint64_t lastOkMs, Transport t) {
    if (t == Transport::Unknown) return false;
    if (lastAttemptMs == 0) return true;
    if (nowMs < lastAttemptMs) return true;
    uint64_t interval = kUsbPollIntervalMs;
    if (t == Transport::Wifi) {
        const bool lastSucceeded = (lastOkMs != 0 && lastOkMs >= lastAttemptMs);
        interval = lastSucceeded ? kWifiPollOkIntervalMs : kWifiPollFailBackoffMs;
    }
    return (nowMs - lastAttemptMs) >= interval;
}

inline bool IsFresh(uint64_t nowMs, uint64_t lastOkMs, Transport t) {
    if (lastOkMs == 0 || t == Transport::Unknown) return false;
    if (nowMs < lastOkMs) return false;
    const uint64_t maxAge = (t == Transport::Wifi) ? kWifiFreshMs : kUsbFreshMs;
    return (nowMs - lastOkMs) < maxAge;
}

inline std::wstring LowerWideAscii(std::wstring s) {
    for (auto& ch : s) ch = static_cast<wchar_t>(std::towlower(ch));
    return s;
}

inline bool IsSupportedDeviceClass(const std::wstring& deviceClass) {
    if (deviceClass.empty()) return true;
    const std::wstring low = LowerWideAscii(deviceClass);
    return low == L"iphone" || low == L"ipad" || low == L"ipod";
}

inline DeviceStatus ToDeviceStatus(const Reading& r) {
    DeviceStatus s;
    s.key = L"ios:" + r.udid;
    if (!r.name.empty()) s.name = r.name;
    else if (!r.deviceClass.empty()) s.name = r.deviceClass;
    else s.name = L"iPhone";

    s.kind = DeviceKind::Phone;
    s.vid = 0x05AC;
    s.via = (r.transport == Transport::Usb) ? L"USB cable" : L"Wi-Fi";
    s.connected = true;
    s.graceSec = (r.transport == Transport::Wifi) ? 1800 : 120;

    if (r.percent >= 0) {
        s.percent = std::clamp(r.percent, 0, 100);
    }
    s.charging = r.charging || r.fullyCharged;
    s.full = r.fullyCharged || (r.charging && s.percent >= 100);
    return s;
}

}  // namespace ios_battery
