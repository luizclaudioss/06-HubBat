#pragma once
// Pure C++17 model and polling policy for native macOS iPhone / iPad / iPod battery monitoring.
// Kept independent of Objective-C/CoreFoundation so tests/macos_ios_battery_test.cpp runs standalone.

#include "../devices.h"

#include <algorithm>
#include <cctype>
#include <cstdint>
#include <cstdio>
#include <cwctype>
#include <map>
#include <set>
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

// ---- Cross-subnet (double-NAT) iOS discovery helpers -------------------------------------------

constexpr uint64_t kCrossSubnetScanCooldownMs = 120ULL * 1000;

inline bool IsPrivateIpv4HostOrder(uint32_t ip) {
    const uint8_t b0 = static_cast<uint8_t>((ip >> 24) & 0xFFU);
    const uint8_t b1 = static_cast<uint8_t>((ip >> 16) & 0xFFU);
    if (b0 == 10) return true;
    if (b0 == 172 && b1 >= 16 && b1 <= 31) return true;
    if (b0 == 192 && b1 == 168) return true;
    return false;
}

inline std::string Subnet24Prefix(uint32_t ipHostOrder) {
    char buf[24];
    std::snprintf(buf, sizeof(buf), "%u.%u.%u.",
                  (unsigned)((ipHostOrder >> 24) & 0xFFU),
                  (unsigned)((ipHostOrder >> 16) & 0xFFU),
                  (unsigned)((ipHostOrder >> 8) & 0xFFU));
    return buf;
}

inline bool ShouldRunCrossSubnetScan(uint64_t nowMs, uint64_t lastScanMs) {
    if (lastScanMs == 0 || nowMs < lastScanMs) return true;
    return (nowMs - lastScanMs) >= kCrossSubnetScanCooldownMs;
}

inline std::vector<std::string> ExtractKnownIosUdids(const std::vector<std::wstring>& prefKeys) {
    std::set<std::string> uniq;
    for (const auto& k : prefKeys) {
        if (k.size() <= 4 || k.compare(0, 4, L"ios:") != 0) continue;
        std::string udid;
        bool valid = true;
        for (size_t i = 4; i < k.size(); ++i) {
            wchar_t wc = k[i];
            if (wc >= 128 || (!std::isalnum(static_cast<unsigned char>(wc)) && wc != L'-')) {
                valid = false;
                break;
            }
            udid.push_back(static_cast<char>(wc));
        }
        if (valid && !udid.empty()) uniq.insert(std::move(udid));
    }
    return std::vector<std::string>(uniq.begin(), uniq.end());
}

// Extracts the inner PKCS#1 RSAPrivateKey DER from a PKCS#8 PrivateKeyInfo DER wrapper.
// Returns the input unchanged if it is already PKCS#1 or not a recognized PKCS#8 envelope.
inline std::vector<uint8_t> UnwrapPkcs8ToPkcs1(const std::vector<uint8_t>& der) {
    auto readLen = [&](size_t& pos, size_t& outLen) -> bool {
        if (pos >= der.size()) return false;
        uint8_t b = der[pos++];
        if ((b & 0x80) == 0) {
            outLen = b;
            return true;
        }
        int cnt = b & 0x7F;
        if (cnt <= 0 || cnt > 4 || pos + static_cast<size_t>(cnt) > der.size()) return false;
        outLen = 0;
        for (int i = 0; i < cnt; ++i) {
            outLen = (outLen << 8) | der[pos++];
        }
        return true;
    };

    size_t pos = 0, len = 0;
    if (pos >= der.size() || der[pos++] != 0x30 || !readLen(pos, len)) return der;
    // version INTEGER (0)
    if (pos >= der.size() || der[pos++] != 0x02 || !readLen(pos, len) || pos + len > der.size()) return der;
    pos += len;
    // AlgorithmIdentifier SEQUENCE (0x30) indicates PKCS#8; INTEGER (0x02) means already PKCS#1.
    if (pos >= der.size() || der[pos] != 0x30) return der;
    ++pos;
    if (!readLen(pos, len) || pos + len > der.size()) return der;
    pos += len;
    // PrivateKey OCTET STRING (0x04)
    if (pos >= der.size() || der[pos++] != 0x04 || !readLen(pos, len) || pos + len > der.size()) return der;
    return std::vector<uint8_t>(der.begin() + static_cast<std::ptrdiff_t>(pos),
                                der.begin() + static_cast<std::ptrdiff_t>(pos + len));
}

}  // namespace ios_battery
