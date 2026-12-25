#import "ios_battery_model.h"
#import "watch_sync_macos.h"
#include "../drivers/drivers.h"
#include "../platform_compat.h"

#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>

#include <atomic>
#include <cstring>
#include <map>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <utility>
#include <vector>

namespace {

// ---- Dynamic MobileDevice.framework loader (CoreFoundation CFBundle, zero link dependency) ----

using AMDeviceRef = const void*;

struct MobileDeviceApi {
    bool tried = false;
    bool loaded = false;
    CFBundleRef bundle = nullptr;

    CFArrayRef (*AMDCreateDeviceList)() = nullptr;
    CFStringRef (*AMDeviceCopyDeviceIdentifier)(AMDeviceRef) = nullptr;
    int (*AMDeviceGetInterfaceType)(AMDeviceRef) = nullptr;
    int (*AMDeviceConnect)(AMDeviceRef) = nullptr;
    int (*AMDeviceDisconnect)(AMDeviceRef) = nullptr;
    int (*AMDeviceIsPaired)(AMDeviceRef) = nullptr;
    int (*AMDeviceValidatePairing)(AMDeviceRef) = nullptr;
    int (*AMDeviceStartSession)(AMDeviceRef) = nullptr;
    int (*AMDeviceStopSession)(AMDeviceRef) = nullptr;
    CFTypeRef (*AMDeviceCopyValue)(AMDeviceRef, CFStringRef, CFStringRef) = nullptr;
    CFTypeRef (*AMDeviceCopyPairedWatch)(AMDeviceRef) = nullptr;  // optional
    const char* (*AMDErrorString)(int) = nullptr;
};

template <typename Fn>
bool ResolveSymbol(CFBundleRef bundle, CFStringRef name, Fn& out) {
    void* ptr = CFBundleGetFunctionPointerForName(bundle, name);
    if (!ptr) return false;
    out = reinterpret_cast<Fn>(ptr);
    return true;
}

const MobileDeviceApi* GetMobileDeviceApi() {
    static std::mutex s_apiMu;
    static MobileDeviceApi s_api;
    std::lock_guard<std::mutex> lk(s_apiMu);
    if (s_api.tried) return s_api.loaded ? &s_api : nullptr;
    s_api.tried = true;

    const char* paths[] = {
        "/System/Library/PrivateFrameworks/MobileDevice.framework",
        "/Library/Apple/System/Library/PrivateFrameworks/MobileDevice.framework",
    };

    CFBundleRef bundle = nullptr;
    for (const char* p : paths) {
        CFStringRef cfPath = CFStringCreateWithCString(kCFAllocatorDefault, p, kCFStringEncodingUTF8);
        if (!cfPath) continue;
        CFURLRef url = CFURLCreateWithFileSystemPath(kCFAllocatorDefault, cfPath, kCFURLPOSIXPathStyle, true);
        CFRelease(cfPath);
        if (!url) continue;
        CFBundleRef cand = CFBundleCreate(kCFAllocatorDefault, url);
        CFRelease(url);
        if (!cand) continue;
        if (CFBundleLoadExecutable(cand)) {
            bundle = cand;
            break;
        }
        CFRelease(cand);
    }
    if (!bundle) return nullptr;

    bool ok = true;
    ok &= ResolveSymbol(bundle, CFSTR("AMDCreateDeviceList"), s_api.AMDCreateDeviceList);
    ok &= ResolveSymbol(bundle, CFSTR("AMDeviceCopyDeviceIdentifier"), s_api.AMDeviceCopyDeviceIdentifier);
    ok &= ResolveSymbol(bundle, CFSTR("AMDeviceGetInterfaceType"), s_api.AMDeviceGetInterfaceType);
    ok &= ResolveSymbol(bundle, CFSTR("AMDeviceConnect"), s_api.AMDeviceConnect);
    ok &= ResolveSymbol(bundle, CFSTR("AMDeviceDisconnect"), s_api.AMDeviceDisconnect);
    ok &= ResolveSymbol(bundle, CFSTR("AMDeviceIsPaired"), s_api.AMDeviceIsPaired);
    ok &= ResolveSymbol(bundle, CFSTR("AMDeviceValidatePairing"), s_api.AMDeviceValidatePairing);
    ok &= ResolveSymbol(bundle, CFSTR("AMDeviceStartSession"), s_api.AMDeviceStartSession);
    ok &= ResolveSymbol(bundle, CFSTR("AMDeviceStopSession"), s_api.AMDeviceStopSession);
    ok &= ResolveSymbol(bundle, CFSTR("AMDeviceCopyValue"), s_api.AMDeviceCopyValue);
    ResolveSymbol(bundle, CFSTR("AMDeviceCopyPairedWatch"), s_api.AMDeviceCopyPairedWatch);  // optional
    ResolveSymbol(bundle, CFSTR("AMDErrorString"), s_api.AMDErrorString);  // optional

    if (!ok) {
        CFRelease(bundle);
        return nullptr;
    }

    s_api.bundle = bundle;
    s_api.loaded = true;
    return &s_api;
}

// ---- CoreFoundation value helpers -------------------------------------------------------------

std::string CfStringToUtf8(CFTypeRef ref) {
    if (!ref || CFGetTypeID(ref) != CFStringGetTypeID()) return {};
    CFStringRef s = static_cast<CFStringRef>(ref);
    CFIndex len = CFStringGetLength(s);
    CFIndex maxBytes = CFStringGetMaximumSizeForEncoding(len, kCFStringEncodingUTF8) + 1;
    std::string out(static_cast<size_t>(maxBytes), '\0');
    if (CFStringGetCString(s, out.data(), maxBytes, kCFStringEncodingUTF8)) {
        out.resize(std::strlen(out.c_str()));
        return out;
    }
    return {};
}

bool CfNumberToInt(CFTypeRef ref, int& out) {
    if (!ref || CFGetTypeID(ref) != CFNumberGetTypeID()) return false;
    int64_t val = 0;
    if (!CFNumberGetValue(static_cast<CFNumberRef>(ref), kCFNumberSInt64Type, &val)) return false;
    out = static_cast<int>(val);
    return true;
}

bool CfBoolValue(CFTypeRef ref) {
    if (!ref) return false;
    if (CFGetTypeID(ref) == CFBooleanGetTypeID()) {
        return CFBooleanGetValue(static_cast<CFBooleanRef>(ref)) != FALSE;
    }
    int n = 0;
    if (CfNumberToInt(ref, n)) return n != 0;
    return false;
}

std::string FormatError(const MobileDeviceApi* api, const char* step, int rc) {
    std::string msg = step;
    msg += " (";
    msg += std::to_string(rc);
    if (api && api->AMDErrorString) {
        const char* desc = api->AMDErrorString(rc);
        if (desc && *desc) {
            msg += ": ";
            msg += desc;
        }
    }
    msg += ")";
    return msg;
}

ios_battery::Transport MapInterfaceType(int ifaceType) {
    if (ifaceType == 1) return ios_battery::Transport::Usb;
    if (ifaceType == 2) return ios_battery::Transport::Wifi;
    return ios_battery::Transport::Unknown;
}

std::wstring CopyDeviceUdid(const MobileDeviceApi* api, AMDeviceRef dev, std::string& outUtf8) {
    CFStringRef idRef = api->AMDeviceCopyDeviceIdentifier(dev);
    if (!idRef) {
        outUtf8.clear();
        return {};
    }
    outUtf8 = CfStringToUtf8(idRef);
    CFRelease(idRef);
    return Utf8ToWide(outUtf8);
}

std::atomic<bool> g_iosStopping{ false };

void ProbePairedWatchOnUsb(const MobileDeviceApi* api,
                           AMDeviceRef phoneDev,
                           const std::wstring& companionName) {
    if (!api || !phoneDev || !api->AMDeviceCopyPairedWatch) return;

    CFTypeRef pairedRef = api->AMDeviceCopyPairedWatch(phoneDev);
    if (!pairedRef) return;

    AMDeviceRef watchDev = nullptr;
    if (CFGetTypeID(pairedRef) == CFArrayGetTypeID()) {
        CFArrayRef arr = static_cast<CFArrayRef>(pairedRef);
        if (CFArrayGetCount(arr) > 0) {
            watchDev = CFArrayGetValueAtIndex(arr, 0);
        }
    } else {
        watchDev = pairedRef;
    }

    if (!watchDev) {
        CFRelease(pairedRef);
        return;
    }

    std::wstring watchName;
    std::wstring watchModel;
    int percent = -1;
    bool charging = false;
    bool full = false;

    if (api->AMDeviceConnect(watchDev) == 0) {
        bool watchSession = false;
        if (api->AMDeviceIsPaired(watchDev) &&
            api->AMDeviceValidatePairing(watchDev) == 0 &&
            api->AMDeviceStartSession(watchDev) == 0) {
            watchSession = true;

            if (CFTypeRef nameRef = api->AMDeviceCopyValue(watchDev, nullptr, CFSTR("DeviceName"))) {
                watchName = Utf8ToWide(CfStringToUtf8(nameRef));
                CFRelease(nameRef);
            }
            if (CFTypeRef modelRef = api->AMDeviceCopyValue(watchDev, nullptr, CFSTR("ProductType"))) {
                watchModel = Utf8ToWide(CfStringToUtf8(modelRef));
                CFRelease(modelRef);
            }
            if (watchModel.empty()) {
                if (CFTypeRef clsRef = api->AMDeviceCopyValue(watchDev, nullptr, CFSTR("DeviceClass"))) {
                    watchModel = Utf8ToWide(CfStringToUtf8(clsRef));
                    CFRelease(clsRef);
                }
            }

            CFStringRef batDom = CFSTR("com.apple.mobile.battery");
            if (CFTypeRef capRef = api->AMDeviceCopyValue(watchDev, batDom, CFSTR("BatteryCurrentCapacity"))) {
                int cap = -1;
                if (CfNumberToInt(capRef, cap) && cap >= 0 && cap <= 100) {
                    percent = cap;
                }
                CFRelease(capRef);
            }
            if (CFTypeRef chgRef = api->AMDeviceCopyValue(watchDev, batDom, CFSTR("BatteryIsCharging"))) {
                charging = CfBoolValue(chgRef);
                CFRelease(chgRef);
            }
            if (CFTypeRef fullRef = api->AMDeviceCopyValue(watchDev, batDom, CFSTR("FullyCharged"))) {
                full = CfBoolValue(fullRef);
                CFRelease(fullRef);
            }
        }
        if (watchSession) api->AMDeviceStopSession(watchDev);
        api->AMDeviceDisconnect(watchDev);
    }

    if (percent >= 0) {
        watch_sync::UpdateMobileDeviceWatchReading("primary", watchName, watchModel, companionName,
                                                   percent, charging, full);
    } else {
        watch_sync::NoteMobileDeviceWatchHint("primary", watchName, watchModel, companionName);
    }

    CFRelease(pairedRef);
}

// Read-only lockdown query. Checks AMDeviceIsPaired() first so no Trust dialog is triggered.
bool ReadOneIosDevice(const MobileDeviceApi* api,
                      AMDeviceRef dev,
                      ios_battery::Transport transport,
                      ios_battery::Reading& out,
                      std::string* outErr,
                      bool probePairedWatch) {
    if (!api || !dev) return false;

    std::string udidUtf8;
    std::wstring udidWide = CopyDeviceUdid(api, dev, udidUtf8);
    if (udidWide.empty()) {
        if (outErr) *outErr = "missing device identifier";
        return false;
    }

    int rc = api->AMDeviceConnect(dev);
    if (rc != 0) {
        if (outErr) *outErr = FormatError(api, "AMDeviceConnect", rc);
        return false;
    }

    bool ok = false;
    bool sessionStarted = false;
    if (!api->AMDeviceIsPaired(dev)) {
        if (outErr) *outErr = "device is not paired with this Mac";
    } else if ((rc = api->AMDeviceValidatePairing(dev)) != 0) {
        if (outErr) *outErr = FormatError(api, "AMDeviceValidatePairing", rc);
    } else if ((rc = api->AMDeviceStartSession(dev)) != 0) {
        if (outErr) *outErr = FormatError(api, "AMDeviceStartSession", rc);
    } else {
        sessionStarted = true;

        out = ios_battery::Reading{};
        out.udid = udidWide;
        out.transport = transport;
        out.tick = GetTickCount64();

        if (CFTypeRef nameRef = api->AMDeviceCopyValue(dev, nullptr, CFSTR("DeviceName"))) {
            out.name = Utf8ToWide(CfStringToUtf8(nameRef));
            CFRelease(nameRef);
        }
        if (CFTypeRef clsRef = api->AMDeviceCopyValue(dev, nullptr, CFSTR("DeviceClass"))) {
            out.deviceClass = Utf8ToWide(CfStringToUtf8(clsRef));
            CFRelease(clsRef);
        }

        CFStringRef batDom = CFSTR("com.apple.mobile.battery");
        if (CFTypeRef capRef = api->AMDeviceCopyValue(dev, batDom, CFSTR("BatteryCurrentCapacity"))) {
            int cap = -1;
            if (CfNumberToInt(capRef, cap) && cap >= 0 && cap <= 100) {
                out.percent = cap;
            }
            CFRelease(capRef);
        }
        if (CFTypeRef chgRef = api->AMDeviceCopyValue(dev, batDom, CFSTR("BatteryIsCharging"))) {
            out.charging = CfBoolValue(chgRef);
            CFRelease(chgRef);
        }
        if (CFTypeRef extRef = api->AMDeviceCopyValue(dev, batDom, CFSTR("ExternalConnected"))) {
            out.externalConnected = CfBoolValue(extRef);
            CFRelease(extRef);
        }
        if (CFTypeRef fullRef = api->AMDeviceCopyValue(dev, batDom, CFSTR("FullyCharged"))) {
            out.fullyCharged = CfBoolValue(fullRef);
            CFRelease(fullRef);
        }

        ok = (out.percent >= 0);
        if (!ok && outErr) *outErr = "battery capacity not reported";

        // Opportunistic paired Watch probe over USB only inside a paired, validated iPhone session.
        if (probePairedWatch &&
            transport == ios_battery::Transport::Usb &&
            !g_iosStopping.load(std::memory_order_acquire)) {
            const std::wstring companion = !out.name.empty() ? out.name : out.deviceClass;
            ProbePairedWatchOnUsb(api, dev, companion);
        }
    }

    if (sessionStarted) api->AMDeviceStopSession(dev);
    api->AMDeviceDisconnect(dev);
    return ok;
}

// ---- Cache & async Wi-Fi worker state ---------------------------------------------------------

struct CacheEntry {
    ios_battery::Reading reading;
    uint64_t lastAttemptMs = 0;
    uint64_t lastOkMs = 0;
    std::string lastError;
};

std::mutex g_iosMu;
std::map<std::string, CacheEntry> g_iosCache;
bool g_wifiWorkerRunning = false;

}  // namespace

void PollIosDevices(PollContext& ctx) {
    if (g_iosStopping.load(std::memory_order_acquire)) return;
    const MobileDeviceApi* api = GetMobileDeviceApi();
    if (!api) return;

    CFArrayRef list = api->AMDCreateDeviceList();
    if (!list) return;

    struct Discovered {
        std::string udid;
        ios_battery::Transport transport = ios_battery::Transport::Unknown;
        AMDeviceRef dev = nullptr;
    };

    std::map<std::string, Discovered> bestByUdid;
    CFIndex count = CFArrayGetCount(list);
    for (CFIndex i = 0; i < count; ++i) {
        AMDeviceRef dev = CFArrayGetValueAtIndex(list, i);
        if (!dev) continue;
        ios_battery::Transport tr = MapInterfaceType(api->AMDeviceGetInterfaceType(dev));
        if (tr == ios_battery::Transport::Unknown) continue;

        std::string udid;
        CopyDeviceUdid(api, dev, udid);
        if (udid.empty()) continue;

        auto it = bestByUdid.find(udid);
        if (it == bestByUdid.end()) {
            bestByUdid[udid] = { udid, tr, dev };
        } else if (tr == ios_battery::Transport::Usb && it->second.transport != ios_battery::Transport::Usb) {
            it->second = { udid, tr, dev };
        }
    }

    const uint64_t now = GetTickCount64();

    // Collect USB devices to poll inline (fast local read) and Wi-Fi devices for background worker.
    struct WifiJob {
        std::string udid;
        AMDeviceRef dev = nullptr;
    };
    std::vector<WifiJob> wifiJobs;

    std::set<std::string> seenUdids;
    for (const auto& [udid, d] : bestByUdid) {
        seenUdids.insert(udid);
        bool due = false;
        {
            std::lock_guard<std::mutex> lk(g_iosMu);
            CacheEntry& ce = g_iosCache[udid];
            due = ios_battery::ShouldPoll(now, ce.lastAttemptMs, ce.lastOkMs, d.transport);
            if (due && d.transport == ios_battery::Transport::Usb) {
                ce.lastAttemptMs = now;
            }
        }
        if (!due) continue;

        if (d.transport == ios_battery::Transport::Usb) {
            ios_battery::Reading r;
            std::string err;
            bool ok = ReadOneIosDevice(api, d.dev, d.transport, r, &err, true);
            std::lock_guard<std::mutex> lk(g_iosMu);
            CacheEntry& ce = g_iosCache[udid];
            if (ok) {
                ce.reading = std::move(r);
                ce.lastOkMs = GetTickCount64();
                ce.lastError.clear();
            } else {
                ce.lastError = std::move(err);
            }
        } else if (d.transport == ios_battery::Transport::Wifi) {
            std::lock_guard<std::mutex> lk(g_iosMu);
            if (!g_wifiWorkerRunning && !g_iosStopping.load(std::memory_order_acquire)) {
                g_iosCache[udid].lastAttemptMs = now;
                CFRetain(d.dev);
                wifiJobs.push_back({ udid, d.dev });
            }
        }
    }

    if (!wifiJobs.empty()) {
        bool spawn = false;
        {
            std::lock_guard<std::mutex> lk(g_iosMu);
            if (!g_wifiWorkerRunning && !g_iosStopping.load(std::memory_order_acquire)) {
                g_wifiWorkerRunning = true;
                spawn = true;
            }
        }
        if (spawn) {
            std::thread([api, jobs = std::move(wifiJobs)]() {
                for (const auto& job : jobs) {
                    if (!g_iosStopping.load(std::memory_order_acquire)) {
                        ios_battery::Reading r;
                        std::string err;
                        bool ok = ReadOneIosDevice(api, job.dev, ios_battery::Transport::Wifi, r, &err, false);
                        std::lock_guard<std::mutex> lk(g_iosMu);
                        CacheEntry& ce = g_iosCache[job.udid];
                        if (ok) {
                            ce.reading = std::move(r);
                            ce.lastOkMs = GetTickCount64();
                            ce.lastError.clear();
                        } else {
                            ce.lastError = std::move(err);
                        }
                    }
                    CFRelease(job.dev);
                }
                std::lock_guard<std::mutex> lk(g_iosMu);
                g_wifiWorkerRunning = false;
            }).detach();
        } else {
            for (const auto& job : wifiJobs) CFRelease(job.dev);
        }
    }

    // Prune cache entries for disappeared devices whose readings are no longer fresh,
    // and emit fresh readings for currently visible devices.
    const uint64_t emitNow = GetTickCount64();
    std::lock_guard<std::mutex> lk(g_iosMu);
    for (auto it = g_iosCache.begin(); it != g_iosCache.end();) {
        if (seenUdids.count(it->first) == 0 &&
            !ios_battery::IsFresh(emitNow, it->second.lastOkMs, it->second.reading.transport)) {
            it = g_iosCache.erase(it);
        } else {
            ++it;
        }
    }

    for (const auto& [udid, d] : bestByUdid) {
        auto it = g_iosCache.find(udid);
        if (it == g_iosCache.end()) continue;
        const auto& ce = it->second;
        if (!ios_battery::IsFresh(emitNow, ce.lastOkMs, ce.reading.transport)) continue;
        if (!ios_battery::IsSupportedDeviceClass(ce.reading.deviceClass)) continue;
        ctx.out.push_back(ios_battery::ToDeviceStatus(ce.reading));
    }

    CFRelease(list);
}

std::wstring DumpIosDevices() {
    std::wstring out = L"\niOS devices (iPhone / iPad):\n";
    const MobileDeviceApi* api = GetMobileDeviceApi();
    if (!api) {
        out += L"  MobileDevice.framework unavailable\n";
        return out;
    }

    CFArrayRef list = api->AMDCreateDeviceList();
    if (!list || CFArrayGetCount(list) == 0) {
        out += L"  detected devices: none\n";
        if (list) CFRelease(list);
        return out;
    }

    CFIndex count = CFArrayGetCount(list);
    for (CFIndex i = 0; i < count; ++i) {
        AMDeviceRef dev = CFArrayGetValueAtIndex(list, i);
        if (!dev) continue;
        std::string udid;
        std::wstring udidWide = CopyDeviceUdid(api, dev, udid);
        ios_battery::Transport tr = MapInterfaceType(api->AMDeviceGetInterfaceType(dev));
        const wchar_t* trStr = (tr == ios_battery::Transport::Usb)  ? L"USB"
                             : (tr == ios_battery::Transport::Wifi) ? L"Wi-Fi"
                                                                    : L"unknown";

        ios_battery::Reading r;
        std::string err;
        bool ok = (tr != ios_battery::Transport::Unknown) && ReadOneIosDevice(api, dev, tr, r, &err, false);
        out += L"  " + (udidWide.empty() ? std::wstring(L"(unknown)") : udidWide) + L"  [" + trStr + L"]  ";
        if (ok) {
            out += (r.name.empty() ? r.deviceClass : r.name) + L"  " + std::to_wstring(r.percent) + L"%";
            if (r.charging) out += L" (charging)";
            out += L"\n";
        } else {
            out += L"unavailable: " + Utf8ToWide(err.empty() ? "unknown error" : err) + L"\n";
        }
    }
    CFRelease(list);
    return out;
}

void ShutdownIosDevices() {
    g_iosStopping.store(true, std::memory_order_release);
}
