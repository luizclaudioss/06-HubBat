#import "ios_battery_model.h"
#import "storage_macos.h"
#include "../device_prefs.h"
#include "../drivers/drivers.h"
#include "../platform_compat.h"

#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <Security/SecureTransport.h>
#import <Security/Security.h>

#include <arpa/inet.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cstring>
#include <map>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <utility>
#include <vector>

extern "C" SecIdentityRef SecIdentityCreate(CFAllocatorRef allocator,
                                            SecCertificateRef certificate,
                                            SecKeyRef privateKey);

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

// Read-only lockdown query via MobileDevice.framework. Checks AMDeviceIsPaired() first.
bool ReadOneIosDevice(const MobileDeviceApi* api,
                      AMDeviceRef dev,
                      ios_battery::Transport transport,
                      ios_battery::Reading& out,
                      std::string* outErr) {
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
    }

    if (sessionStarted) api->AMDeviceStopSession(dev);
    api->AMDeviceDisconnect(dev);
    return ok;
}

// ---- Cross-subnet (double-NAT) usbmuxd PairRecord + native TLS lockdownd reader ---------------

constexpr uint16_t kLockdownPort = 62078;

struct PairRecordData {
    std::string hostId;
    std::string systemBuid;
    std::vector<uint8_t> hostCertDer;
    std::vector<uint8_t> hostKeyPkcs1Der;
    bool valid = false;
};

std::vector<uint8_t> PemToDer(NSData* pem) {
    if (!pem || pem.length == 0) return {};
    @autoreleasepool {
        NSString* s = [[NSString alloc] initWithData:pem encoding:NSUTF8StringEncoding];
        if (!s) return {};
        NSMutableString* b64 = [NSMutableString string];
        for (NSString* line in [s componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
            if ([line hasPrefix:@"-----"]) continue;
            [b64 appendString:[line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]];
        }
        NSData* der = [[NSData alloc] initWithBase64EncodedString:b64 options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (!der || der.length == 0) return {};
        const uint8_t* p = static_cast<const uint8_t*>(der.bytes);
        return std::vector<uint8_t>(p, p + der.length);
    }
}

bool RecvExact(int fd, void* buf, size_t len, int timeoutMs) {
    size_t got = 0;
    while (got < len) {
        if (g_iosStopping.load(std::memory_order_acquire)) return false;
        struct pollfd pfd{ fd, POLLIN, 0 };
        int pr = ::poll(&pfd, 1, timeoutMs);
        if (pr <= 0) return false;
        ssize_t n = ::recv(fd, static_cast<char*>(buf) + got, len - got, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        got += static_cast<size_t>(n);
    }
    return true;
}

bool SendExact(int fd, const void* buf, size_t len, int timeoutMs) {
    size_t sent = 0;
    while (sent < len) {
        if (g_iosStopping.load(std::memory_order_acquire)) return false;
        struct pollfd pfd{ fd, POLLOUT, 0 };
        int pr = ::poll(&pfd, 1, timeoutMs);
        if (pr <= 0) return false;
        ssize_t n = ::send(fd, static_cast<const char*>(buf) + sent, len - sent, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        sent += static_cast<size_t>(n);
    }
    return true;
}

std::mutex g_pairRecordMu;
std::map<std::string, PairRecordData> g_pairRecords;

bool ReadUsbmuxPairRecord(const std::string& udid, PairRecordData& out) {
    {
        std::lock_guard<std::mutex> lk(g_pairRecordMu);
        auto it = g_pairRecords.find(udid);
        if (it != g_pairRecords.end()) {
            out = it->second;
            return out.valid;
        }
    }

    PairRecordData rec;
    @autoreleasepool {
        int us = ::socket(AF_UNIX, SOCK_STREAM, 0);
        if (us >= 0) {
            int one = 1;
            ::setsockopt(us, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
            struct sockaddr_un un{};
            un.sun_family = AF_UNIX;
            const char* sockPath = "/var/run/usbmuxd";
            std::strncpy(un.sun_path, sockPath, sizeof(un.sun_path) - 1);
            if (::connect(us, reinterpret_cast<struct sockaddr*>(&un), sizeof(un)) == 0) {
                NSDictionary* req = @{
                    @"MessageType": @"ReadPairRecord",
                    @"PairRecordID": [NSString stringWithUTF8String:udid.c_str()],
                    @"ClientVersionString": @"hubbat",
                    @"ProgName": @"hubbat",
                };
                NSData* xml = [NSPropertyListSerialization dataWithPropertyList:req
                                                                         format:NSPropertyListXMLFormat_v1_0
                                                                        options:0
                                                                          error:nil];
                if (xml && xml.length > 0 && xml.length <= 1024 * 1024) {
                    uint32_t hdr[4] = {
                        static_cast<uint32_t>(16 + xml.length),
                        1,  // protocol version = plist
                        8,  // message type = plist
                        1,  // tag
                    };
                    if (SendExact(us, hdr, sizeof(hdr), 1500) &&
                        SendExact(us, xml.bytes, xml.length, 1500)) {
                        uint32_t rhdr[4] = {};
                        if (RecvExact(us, rhdr, sizeof(rhdr), 1500) &&
                            rhdr[0] > 16 && rhdr[0] <= 2 * 1024 * 1024) {
                            NSMutableData* rbody = [NSMutableData dataWithLength:(rhdr[0] - 16)];
                            if (RecvExact(us, rbody.mutableBytes, rbody.length, 1500)) {
                                id respObj = [NSPropertyListSerialization propertyListWithData:rbody
                                                                                       options:0
                                                                                        format:nil
                                                                                         error:nil];
                                if ([respObj isKindOfClass:[NSDictionary class]]) {
                                    NSData* prData = ((NSDictionary*)respObj)[@"PairRecordData"];
                                    if ([prData isKindOfClass:[NSData class]] && prData.length > 0) {
                                        id prObj = [NSPropertyListSerialization propertyListWithData:prData
                                                                                             options:0
                                                                                              format:nil
                                                                                               error:nil];
                                        if ([prObj isKindOfClass:[NSDictionary class]]) {
                                            NSDictionary* pr = (NSDictionary*)prObj;
                                            NSString* hostId = pr[@"HostID"];
                                            NSString* buid = pr[@"SystemBUID"];
                                            NSData* certPem = pr[@"HostCertificate"];
                                            NSData* keyPem = pr[@"HostPrivateKey"];
                                            if ([hostId isKindOfClass:[NSString class]] &&
                                                [buid isKindOfClass:[NSString class]] &&
                                                [certPem isKindOfClass:[NSData class]] &&
                                                [keyPem isKindOfClass:[NSData class]]) {
                                                rec.hostId = hostId.UTF8String ? hostId.UTF8String : "";
                                                rec.systemBuid = buid.UTF8String ? buid.UTF8String : "";
                                                rec.hostCertDer = PemToDer(certPem);
                                                rec.hostKeyPkcs1Der = ios_battery::UnwrapPkcs8ToPkcs1(PemToDer(keyPem));
                                                rec.valid = !rec.hostId.empty() && !rec.systemBuid.empty() &&
                                                            !rec.hostCertDer.empty() && !rec.hostKeyPkcs1Der.empty();
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            ::close(us);
        }
    }

    if (rec.valid) {
        std::lock_guard<std::mutex> lk(g_pairRecordMu);
        g_pairRecords[udid] = rec;
    }
    out = rec;
    return rec.valid;
}

std::vector<std::string> DiscoverUpstreamSubnets() {
    std::set<std::string> localPrefixes;
    struct ifaddrs* ifap = nullptr;
    if (::getifaddrs(&ifap) == 0 && ifap) {
        for (struct ifaddrs* ifa = ifap; ifa; ifa = ifa->ifa_next) {
            if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
            if ((ifa->ifa_flags & IFF_UP) == 0 || (ifa->ifa_flags & IFF_LOOPBACK) != 0) continue;
            const auto* sin = reinterpret_cast<const struct sockaddr_in*>(ifa->ifa_addr);
            const uint32_t ipHost = ntohl(sin->sin_addr.s_addr);
            if (ios_battery::IsPrivateIpv4HostOrder(ipHost)) {
                localPrefixes.insert(ios_battery::Subnet24Prefix(ipHost));
            }
        }
        ::freeifaddrs(ifap);
    }

    std::vector<std::string> upstream;
    std::set<std::string> seen;

    for (int ttl = 2; ttl <= 3; ++ttl) {
        if (g_iosStopping.load(std::memory_order_acquire)) break;
        int fd = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP);
        if (fd < 0) break;
        (void)::setsockopt(fd, IPPROTO_IP, IP_TTL, &ttl, sizeof(ttl));

        struct sockaddr_in dst{};
        dst.sin_family = AF_INET;
        ::inet_pton(AF_INET, "8.8.8.8", &dst.sin_addr);

        uint8_t pkt[8] = { 8, 0, 0, 0, 0x48, 0x42, 0x00, static_cast<uint8_t>(ttl) };
        uint32_t sum = 0;
        for (int i = 0; i < 8; i += 2) sum += (static_cast<uint32_t>(pkt[i]) << 8) | pkt[i + 1];
        while (sum >> 16) sum = (sum & 0xFFFFU) + (sum >> 16);
        const uint16_t csum = static_cast<uint16_t>(~sum);
        pkt[2] = static_cast<uint8_t>((csum >> 8) & 0xFFU);
        pkt[3] = static_cast<uint8_t>(csum & 0xFFU);

        (void)::sendto(fd, pkt, sizeof(pkt), 0, reinterpret_cast<struct sockaddr*>(&dst), sizeof(dst));
        struct pollfd pfd{ fd, POLLIN, 0 };
        if (::poll(&pfd, 1, 600) > 0) {
            uint8_t buf[512];
            struct sockaddr_in from{};
            socklen_t fromLen = sizeof(from);
            ssize_t n = ::recvfrom(fd, buf, sizeof(buf), 0, reinterpret_cast<struct sockaddr*>(&from), &fromLen);
            if (n > 0) {
                const uint32_t ipHost = ntohl(from.sin_addr.s_addr);
                if (ios_battery::IsPrivateIpv4HostOrder(ipHost)) {
                    std::string prefix = ios_battery::Subnet24Prefix(ipHost);
                    if (!localPrefixes.count(prefix) && seen.insert(prefix).second) {
                        upstream.push_back(std::move(prefix));
                    }
                }
            }
        }
        ::close(fd);
    }
    return upstream;
}

std::vector<std::string> ScanSubnetForLockdownd(const std::string& prefix) {
    std::vector<std::string> hits;
    constexpr int kBatch = 64;

    for (int base = 1; base <= 254; base += kBatch) {
        if (g_iosStopping.load(std::memory_order_acquire)) break;
        const int end = std::min(254, base + kBatch - 1);

        struct Pending {
            int fd;
            std::string ip;
        };
        std::vector<Pending> pending;
        std::vector<struct pollfd> pfds;
        pending.reserve(static_cast<size_t>(end - base + 1));
        pfds.reserve(static_cast<size_t>(end - base + 1));

        for (int host = base; host <= end; ++host) {
            std::string ip = prefix + std::to_string(host);
            int fd = ::socket(AF_INET, SOCK_STREAM, 0);
            if (fd < 0) continue;
            int one = 1;
            (void)::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
            int flags = ::fcntl(fd, F_GETFL, 0);
            if (flags >= 0) (void)::fcntl(fd, F_SETFL, flags | O_NONBLOCK);
            (void)::fcntl(fd, F_SETFD, FD_CLOEXEC);

            struct sockaddr_in sin{};
            sin.sin_family = AF_INET;
            sin.sin_port = htons(kLockdownPort);
            ::inet_pton(AF_INET, ip.c_str(), &sin.sin_addr);

            int rc = ::connect(fd, reinterpret_cast<struct sockaddr*>(&sin), sizeof(sin));
            if (rc == 0) {
                hits.push_back(std::move(ip));
                ::close(fd);
            } else if (errno == EINPROGRESS) {
                pending.push_back({ fd, std::move(ip) });
                pfds.push_back({ fd, POLLOUT, 0 });
            } else {
                ::close(fd);
            }
        }

        if (!pfds.empty()) {
            const uint64_t deadline = GetTickCount64() + 1200;
            size_t remaining = pfds.size();
            while (remaining > 0 && !g_iosStopping.load(std::memory_order_acquire)) {
                const uint64_t nowMs = GetTickCount64();
                if (nowMs >= deadline) break;
                int waitMs = static_cast<int>(deadline - nowMs);
                int pr = ::poll(pfds.data(), static_cast<nfds_t>(pfds.size()), waitMs);
                if (pr <= 0) break;
                for (size_t i = 0; i < pfds.size(); ++i) {
                    if (pfds[i].fd < 0) continue;
                    if (pfds[i].revents & (POLLOUT | POLLERR | POLLHUP)) {
                        int err = 0;
                        socklen_t errLen = sizeof(err);
                        if (::getsockopt(pending[i].fd, SOL_SOCKET, SO_ERROR, &err, &errLen) == 0 && err == 0) {
                            hits.push_back(pending[i].ip);
                        }
                        pfds[i].fd = -1;
                        --remaining;
                    }
                }
            }
            for (const auto& p : pending) ::close(p.fd);
        }
    }
    return hits;
}

int ConnectTcpNonBlocking(const std::string& ip, uint16_t port, int timeoutMs) {
    int fd = ::socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    (void)::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    int flags = ::fcntl(fd, F_GETFL, 0);
    if (flags >= 0) (void)::fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    (void)::fcntl(fd, F_SETFD, FD_CLOEXEC);

    struct sockaddr_in sin{};
    sin.sin_family = AF_INET;
    sin.sin_port = htons(port);
    if (::inet_pton(AF_INET, ip.c_str(), &sin.sin_addr) != 1) {
        ::close(fd);
        return -1;
    }

    int rc = ::connect(fd, reinterpret_cast<struct sockaddr*>(&sin), sizeof(sin));
    if (rc != 0) {
        if (errno != EINPROGRESS) {
            ::close(fd);
            return -1;
        }
        struct pollfd pfd{ fd, POLLOUT, 0 };
        if (::poll(&pfd, 1, timeoutMs) <= 0) {
            ::close(fd);
            return -1;
        }
        int err = 0;
        socklen_t errLen = sizeof(err);
        if (::getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &errLen) != 0 || err != 0) {
            ::close(fd);
            return -1;
        }
    }

    // Switch back to blocking with socket timeouts for clean SecureTransport I/O.
    if (flags >= 0) (void)::fcntl(fd, F_SETFL, flags & ~O_NONBLOCK);
    struct timeval tv{};
    tv.tv_sec = 3;
    tv.tv_usec = 0;
    (void)::setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    (void)::setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    return fd;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

OSStatus LockdownTlsRead(SSLConnectionRef conn, void* data, size_t* dataLength) {
    int fd = *static_cast<const int*>(conn);
    size_t want = *dataLength, got = 0;
    while (got < want) {
        if (g_iosStopping.load(std::memory_order_acquire)) {
            *dataLength = got;
            return errSSLClosedGraceful;
        }
        struct pollfd pfd{ fd, POLLIN, 0 };
        int pr = ::poll(&pfd, 1, 3000);
        if (pr <= 0) {
            *dataLength = got;
            return errSSLClosedGraceful;
        }
        ssize_t n = ::recv(fd, static_cast<char*>(data) + got, want - got, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) {
            *dataLength = got;
            return (n == 0) ? errSSLClosedGraceful : errSSLClosedAbort;
        }
        got += static_cast<size_t>(n);
    }
    *dataLength = got;
    return noErr;
}

OSStatus LockdownTlsWrite(SSLConnectionRef conn, const void* data, size_t* dataLength) {
    int fd = *static_cast<const int*>(conn);
    size_t want = *dataLength, sent = 0;
    while (sent < want) {
        if (g_iosStopping.load(std::memory_order_acquire)) {
            *dataLength = sent;
            return errSSLClosedAbort;
        }
        ssize_t n = ::send(fd, static_cast<const char*>(data) + sent, want - sent, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) {
            *dataLength = sent;
            return errSSLClosedAbort;
        }
        sent += static_cast<size_t>(n);
    }
    *dataLength = sent;
    return noErr;
}

NSDictionary* LockdownExchange(int fd, SSLContextRef ssl, NSDictionary* req) {
    NSData* xml = [NSPropertyListSerialization dataWithPropertyList:req
                                                             format:NSPropertyListXMLFormat_v1_0
                                                            options:0
                                                              error:nil];
    if (!xml || xml.length == 0) return nil;
    uint32_t netLen = htonl(static_cast<uint32_t>(xml.length));

    auto writeAll = [&](const void* buf, size_t len) -> bool {
        if (ssl) {
            size_t processed = 0;
            return SSLWrite(ssl, buf, len, &processed) == noErr && processed == len;
        }
        return SendExact(fd, buf, len, 3000);
    };
    auto readAll = [&](void* buf, size_t len) -> bool {
        if (ssl) {
            size_t got = 0;
            while (got < len) {
                if (g_iosStopping.load(std::memory_order_acquire)) return false;
                size_t processed = 0;
                OSStatus st = SSLRead(ssl, static_cast<char*>(buf) + got, len - got, &processed);
                got += processed;
                if (st != noErr && st != errSSLWouldBlock) return false;
                if (processed == 0 && st == errSSLWouldBlock) continue;
            }
            return true;
        }
        return RecvExact(fd, buf, len, 3000);
    };

    if (!writeAll(&netLen, 4) || !writeAll(xml.bytes, xml.length)) return nil;
    uint32_t rNetLen = 0;
    if (!readAll(&rNetLen, 4)) return nil;
    uint32_t rLen = ntohl(rNetLen);
    if (rLen == 0 || rLen > 1024 * 1024) return nil;
    NSMutableData* body = [NSMutableData dataWithLength:rLen];
    if (!readAll(body.mutableBytes, rLen)) return nil;
    id obj = [NSPropertyListSerialization propertyListWithData:body options:0 format:nil error:nil];
    return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary*)obj : nil;
}

bool ReadIosDeviceAtIp(const std::string& ip,
                       const std::string& udid,
                       const PairRecordData& pr,
                       ios_battery::Reading& out,
                       std::string* outErr) {
    if (!pr.valid || ip.empty() || udid.empty()) return false;

    int fd = ConnectTcpNonBlocking(ip, kLockdownPort, 2000);
    if (fd < 0) {
        if (outErr) *outErr = "tcp connect failed";
        return false;
    }

    bool ok = false;
    @autoreleasepool {
        NSDictionary* ss = LockdownExchange(fd, nullptr, @{
            @"Request": @"StartSession",
            @"HostID": [NSString stringWithUTF8String:pr.hostId.c_str()],
            @"SystemBUID": [NSString stringWithUTF8String:pr.systemBuid.c_str()],
        });
        NSString* sessId = [ss[@"SessionID"] isKindOfClass:[NSString class]] ? ss[@"SessionID"] : nil;
        BOOL useSsl = [ss[@"EnableSessionSSL"] isKindOfClass:[NSNumber class]] &&
                      [ss[@"EnableSessionSSL"] boolValue];
        if (!sessId) {
            if (outErr) *outErr = "StartSession rejected";
            ::close(fd);
            return false;
        }

        SecCertificateRef cert = nullptr;
        SecKeyRef privKey = nullptr;
        SecIdentityRef ident = nullptr;
        SSLContextRef ssl = nullptr;
        bool sslReady = !useSsl;

        if (useSsl) {
            CFDataRef cfCert = CFDataCreate(kCFAllocatorDefault, pr.hostCertDer.data(),
                                            static_cast<CFIndex>(pr.hostCertDer.size()));
            if (cfCert) {
                cert = SecCertificateCreateWithData(kCFAllocatorDefault, cfCert);
                CFRelease(cfCert);
            }
            CFDataRef cfKey = CFDataCreate(kCFAllocatorDefault, pr.hostKeyPkcs1Der.data(),
                                           static_cast<CFIndex>(pr.hostKeyPkcs1Der.size()));
            if (cfKey) {
                NSDictionary* keyAttrs = @{
                    (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeRSA,
                    (__bridge id)kSecAttrKeyClass: (__bridge id)kSecAttrKeyClassPrivate,
                };
                privKey = SecKeyCreateWithData(cfKey, (__bridge CFDictionaryRef)keyAttrs, nullptr);
                CFRelease(cfKey);
            }
            if (cert && privKey) {
                ident = SecIdentityCreate(kCFAllocatorDefault, cert, privKey);
            }
            if (ident) {
                ssl = SSLCreateContext(kCFAllocatorDefault, kSSLClientSide, kSSLStreamType);
                if (ssl) {
                    SSLSetIOFuncs(ssl, LockdownTlsRead, LockdownTlsWrite);
                    SSLSetConnection(ssl, &fd);
                    SSLSetSessionOption(ssl, kSSLSessionOptionBreakOnServerAuth, true);
                    const void* identPtr = ident;
                    CFArrayRef certs = CFArrayCreate(kCFAllocatorDefault,
                                                     &identPtr,
                                                     1, &kCFTypeArrayCallBacks);
                    SSLSetCertificate(ssl, certs);
                    CFRelease(certs);

                    OSStatus hs = SSLHandshake(ssl);
                    if (hs == errSSLServerAuthCompleted) hs = SSLHandshake(ssl);
                    sslReady = (hs == noErr);
                }
            }
        }

        if (sslReady) {
            NSDictionary* nameResp = LockdownExchange(fd, ssl, @{ @"Request": @"GetValue", @"Key": @"DeviceName" });
            NSDictionary* clsResp = LockdownExchange(fd, ssl, @{ @"Request": @"GetValue", @"Key": @"DeviceClass" });
            NSDictionary* batResp = LockdownExchange(fd, ssl, @{
                @"Request": @"GetValue",
                @"Domain": @"com.apple.mobile.battery",
            });
            NSDictionary* bat = [batResp[@"Value"] isKindOfClass:[NSDictionary class]] ? batResp[@"Value"] : nil;
            if (bat) {
                NSNumber* capNum = [bat[@"BatteryCurrentCapacity"] isKindOfClass:[NSNumber class]]
                    ? bat[@"BatteryCurrentCapacity"] : nil;
                if (capNum) {
                    int cap = capNum.intValue;
                    if (cap >= 0 && cap <= 100) {
                        out = ios_battery::Reading{};
                        out.udid = Utf8ToWide(udid);
                        out.transport = ios_battery::Transport::Wifi;
                        out.tick = GetTickCount64();
                        out.percent = cap;
                        if ([nameResp[@"Value"] isKindOfClass:[NSString class]]) {
                            out.name = Utf8ToWide([nameResp[@"Value"] UTF8String]);
                        }
                        if ([clsResp[@"Value"] isKindOfClass:[NSString class]]) {
                            out.deviceClass = Utf8ToWide([clsResp[@"Value"] UTF8String]);
                        }
                        if ([bat[@"BatteryIsCharging"] isKindOfClass:[NSNumber class]]) {
                            out.charging = [bat[@"BatteryIsCharging"] boolValue];
                        }
                        if ([bat[@"ExternalConnected"] isKindOfClass:[NSNumber class]]) {
                            out.externalConnected = [bat[@"ExternalConnected"] boolValue];
                        }
                        if ([bat[@"FullyCharged"] isKindOfClass:[NSNumber class]]) {
                            out.fullyCharged = [bat[@"FullyCharged"] boolValue];
                        }
                        ok = true;
                    }
                }
            }
            (void)LockdownExchange(fd, ssl, @{ @"Request": @"StopSession", @"SessionID": sessId });
        } else if (outErr) {
            *outErr = "TLS handshake failed";
        }

        if (ssl) {
            SSLClose(ssl);
            CFRelease(ssl);
        }
        if (ident) CFRelease(ident);
        if (privKey) CFRelease(privKey);
        if (cert) CFRelease(cert);
    }

    ::close(fd);
    return ok;
}

#pragma clang diagnostic pop

// ---- Cache, persisted last-IP map, and async Wi-Fi workers ------------------------------------

struct CacheEntry {
    ios_battery::Reading reading;
    uint64_t lastAttemptMs = 0;
    uint64_t lastOkMs = 0;
    std::string lastError;
    std::string lastIp;
};

std::mutex g_iosMu;
std::map<std::string, CacheEntry> g_iosCache;
std::map<std::string, std::string> g_iosLastIps;
bool g_lastIpsLoaded = false;
bool g_wifiWorkerRunning = false;
bool g_crossSubnetWorkerRunning = false;
uint64_t g_lastCrossSubnetScanMs = 0;

void LoadIosLastIpsLocked() {
    if (g_lastIpsLoaded) return;
    g_lastIpsLoaded = true;
    auto lines = macos_prefs::GetStringList("IosLastIps");
    for (const auto& wline : lines) {
        std::string line = WideToUtf8(wline);
        size_t tab = line.find('\t');
        if (tab == std::string::npos || tab == 0 || tab + 1 >= line.size()) continue;
        g_iosLastIps[line.substr(0, tab)] = line.substr(tab + 1);
    }
}

void SaveIosLastIpsLocked() {
    std::vector<std::wstring> lines;
    lines.reserve(g_iosLastIps.size());
    for (const auto& [udid, ip] : g_iosLastIps) {
        lines.push_back(Utf8ToWide(udid + "\t" + ip));
    }
    macos_prefs::SetStringList("IosLastIps", lines);
}

void RunCrossSubnetWorker(std::vector<std::string> targetUdids) {
    std::set<std::string> unresolved(targetUdids.begin(), targetUdids.end());

    // Phase 1: Try each device's last-known cross-subnet IP directly (~5 ms on hit).
    for (const auto& udid : targetUdids) {
        if (g_iosStopping.load(std::memory_order_acquire)) break;
        std::string cachedIp;
        {
            std::lock_guard<std::mutex> lk(g_iosMu);
            auto it = g_iosLastIps.find(udid);
            if (it != g_iosLastIps.end()) cachedIp = it->second;
        }
        if (cachedIp.empty()) continue;

        PairRecordData pr;
        if (!ReadUsbmuxPairRecord(udid, pr)) continue;

        ios_battery::Reading r;
        std::string err;
        if (ReadIosDeviceAtIp(cachedIp, udid, pr, r, &err)) {
            std::lock_guard<std::mutex> lk(g_iosMu);
            CacheEntry& ce = g_iosCache[udid];
            ce.reading = std::move(r);
            ce.lastOkMs = GetTickCount64();
            ce.lastError.clear();
            ce.lastIp = cachedIp;
            unresolved.erase(udid);
        }
    }

    // Phase 2: For any still-unresolved UDID, discover upstream router subnets (double-NAT)
    // and scan port 62078 on cooldown.
    if (!unresolved.empty() && !g_iosStopping.load(std::memory_order_acquire)) {
        const uint64_t now = GetTickCount64();
        bool doScan = false;
        {
            std::lock_guard<std::mutex> lk(g_iosMu);
            if (ios_battery::ShouldRunCrossSubnetScan(now, g_lastCrossSubnetScanMs)) {
                g_lastCrossSubnetScanMs = now;
                doScan = true;
            }
        }
        if (doScan) {
            auto subnets = DiscoverUpstreamSubnets();
            for (const auto& prefix : subnets) {
                if (unresolved.empty() || g_iosStopping.load(std::memory_order_acquire)) break;
                auto ips = ScanSubnetForLockdownd(prefix);
                for (const auto& ip : ips) {
                    if (unresolved.empty() || g_iosStopping.load(std::memory_order_acquire)) break;
                    std::vector<std::string> candidates(unresolved.begin(), unresolved.end());
                    for (const auto& udid : candidates) {
                        if (g_iosStopping.load(std::memory_order_acquire)) break;
                        PairRecordData pr;
                        if (!ReadUsbmuxPairRecord(udid, pr)) {
                            unresolved.erase(udid);
                            continue;
                        }
                        ios_battery::Reading r;
                        std::string err;
                        if (ReadIosDeviceAtIp(ip, udid, pr, r, &err)) {
                            std::lock_guard<std::mutex> lk(g_iosMu);
                            CacheEntry& ce = g_iosCache[udid];
                            ce.reading = std::move(r);
                            ce.lastOkMs = GetTickCount64();
                            ce.lastError.clear();
                            ce.lastIp = ip;
                            if (g_iosLastIps[udid] != ip) {
                                g_iosLastIps[udid] = ip;
                                SaveIosLastIpsLocked();
                            }
                            unresolved.erase(udid);
                            break;
                        }
                    }
                }
            }
        }
    }

    std::lock_guard<std::mutex> lk(g_iosMu);
    g_crossSubnetWorkerRunning = false;
}

}  // namespace

void PollIosDevices(PollContext& ctx) {
    if (g_iosStopping.load(std::memory_order_acquire)) return;

    struct Discovered {
        std::string udid;
        ios_battery::Transport transport = ios_battery::Transport::Unknown;
        AMDeviceRef dev = nullptr;
    };

    const MobileDeviceApi* api = GetMobileDeviceApi();
    CFArrayRef list = api ? api->AMDCreateDeviceList() : nullptr;

    std::map<std::string, Discovered> bestByUdid;
    if (list) {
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
    }

    const uint64_t now = GetTickCount64();

    struct WifiJob {
        std::string udid;
        AMDeviceRef dev = nullptr;
    };
    std::vector<WifiJob> wifiJobs;

    for (const auto& [udid, d] : bestByUdid) {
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
            bool ok = ReadOneIosDevice(api, d.dev, d.transport, r, &err);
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
                        bool ok = ReadOneIosDevice(api, job.dev, ios_battery::Transport::Wifi, r, &err);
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

    // Collect known paired UDIDs not currently visible via local USB/Bonjour and poll cross-subnet.
    std::vector<std::wstring> prefKeys;
    for (const auto& [k, p] : device_prefs::All()) {
        (void)p;
        prefKeys.push_back(k);
    }
    auto knownFromPrefs = ios_battery::ExtractKnownIosUdids(prefKeys);

    std::vector<std::string> crossTargets;
    {
        std::lock_guard<std::mutex> lk(g_iosMu);
        LoadIosLastIpsLocked();

        std::set<std::string> candidateUdids(knownFromPrefs.begin(), knownFromPrefs.end());
        for (const auto& [u, ip] : g_iosLastIps) {
            (void)ip;
            candidateUdids.insert(u);
        }
        for (const auto& [u, ce] : g_iosCache) {
            (void)ce;
            candidateUdids.insert(u);
        }

        if (!g_crossSubnetWorkerRunning && !g_iosStopping.load(std::memory_order_acquire)) {
            for (const auto& udid : candidateUdids) {
                if (bestByUdid.count(udid)) continue;
                CacheEntry& ce = g_iosCache[udid];
                if (ios_battery::ShouldPoll(now, ce.lastAttemptMs, ce.lastOkMs, ios_battery::Transport::Wifi)) {
                    ce.lastAttemptMs = now;
                    crossTargets.push_back(udid);
                }
            }
            if (!crossTargets.empty()) {
                g_crossSubnetWorkerRunning = true;
            }
        }
    }

    if (!crossTargets.empty()) {
        std::thread(RunCrossSubnetWorker, std::move(crossTargets)).detach();
    }

    // Emit fresh readings from both local USB/Bonjour and cross-subnet Wi-Fi cache entries.
    const uint64_t emitNow = GetTickCount64();
    std::lock_guard<std::mutex> lk(g_iosMu);
    for (auto it = g_iosCache.begin(); it != g_iosCache.end();) {
        if (bestByUdid.count(it->first) == 0 &&
            !ios_battery::IsFresh(emitNow, it->second.lastOkMs, it->second.reading.transport)) {
            it = g_iosCache.erase(it);
        } else {
            ++it;
        }
    }

    for (const auto& [udid, ce] : g_iosCache) {
        if (!ios_battery::IsFresh(emitNow, ce.lastOkMs, ce.reading.transport)) continue;
        if (!ios_battery::IsSupportedDeviceClass(ce.reading.deviceClass)) continue;
        ctx.out.push_back(ios_battery::ToDeviceStatus(ce.reading));
    }

    if (list) CFRelease(list);
}

std::wstring DumpIosDevices() {
    std::wstring out = L"\niOS devices (iPhone / iPad):\n";
    const MobileDeviceApi* api = GetMobileDeviceApi();
    std::set<std::string> printedUdids;

    if (!api) {
        out += L"  MobileDevice.framework unavailable\n";
    } else {
        CFArrayRef list = api->AMDCreateDeviceList();
        if (list) {
            CFIndex count = CFArrayGetCount(list);
            for (CFIndex i = 0; i < count; ++i) {
                AMDeviceRef dev = CFArrayGetValueAtIndex(list, i);
                if (!dev) continue;
                std::string udid;
                std::wstring udidWide = CopyDeviceUdid(api, dev, udid);
                if (!udid.empty()) printedUdids.insert(udid);
                ios_battery::Transport tr = MapInterfaceType(api->AMDeviceGetInterfaceType(dev));
                const wchar_t* trStr = (tr == ios_battery::Transport::Usb)  ? L"USB"
                                     : (tr == ios_battery::Transport::Wifi) ? L"Wi-Fi"
                                                                            : L"unknown";

                ios_battery::Reading r;
                std::string err;
                bool ok = (tr != ios_battery::Transport::Unknown) && ReadOneIosDevice(api, dev, tr, r, &err);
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
        }
    }

    // Also show cross-subnet cached iOS devices (and last-known IPs).
    std::lock_guard<std::mutex> lk(g_iosMu);
    LoadIosLastIpsLocked();
    for (const auto& [udid, ip] : g_iosLastIps) {
        if (printedUdids.count(udid)) continue;
        out += L"  " + Utf8ToWide(udid) + L"  [Wi-Fi cross-subnet " + Utf8ToWide(ip) + L"]";
        auto it = g_iosCache.find(udid);
        if (it != g_iosCache.end() && it->second.lastOkMs > 0) {
            out += L"  " + (it->second.reading.name.empty() ? it->second.reading.deviceClass : it->second.reading.name) +
                   L"  " + std::to_wstring(it->second.reading.percent) + L"%";
        }
        out += L"\n";
    }
    if (printedUdids.empty() && g_iosLastIps.empty()) {
        out += L"  detected devices: none\n";
    }
    return out;
}

void ShutdownIosDevices() {
    g_iosStopping.store(true, std::memory_order_release);
}
