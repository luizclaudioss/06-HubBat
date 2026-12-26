#import "watch_sync_macos.h"
#import "storage_macos.h"
#include "../drivers/drivers.h"
#include "../platform_compat.h"

#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <SystemConfiguration/SystemConfiguration.h>
#include <arpa/inet.h>
#include <dns_sd.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <dispatch/dispatch.h>
#include <fstream>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <utility>
#include <vector>

namespace {

constexpr size_t kMaxConcurrentConns = 8;
constexpr size_t kMaxHttpHeaderBytes = 8192;
constexpr uint64_t kReadIdleTimeoutNs = 2ULL * NSEC_PER_SEC;
constexpr uint16_t kDefaultWatchPort = 49321;

const char kNetQueueSpecificKey[] = "local.hubbat.watchsync.netqueue";

dispatch_queue_t NetQueue() {
    static dispatch_queue_t q = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("local.hubbat.watchsync", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(q, kNetQueueSpecificKey, (void*)kNetQueueSpecificKey, nullptr);
    });
    return q;
}

bool IsOnNetQueue() {
    return dispatch_get_specific(kNetQueueSpecificKey) == kNetQueueSpecificKey;
}

std::string AsciiLower(std::string s) {
    for (char& c : s) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return s;
}

std::string TrimAsciiWs(const std::string& s) {
    size_t b = 0;
    size_t e = s.size();
    while (b < e && (s[b] == ' ' || s[b] == '\t' || s[b] == '\r' || s[b] == '\n')) ++b;
    while (e > b && (s[e - 1] == ' ' || s[e - 1] == '\t' || s[e - 1] == '\r' || s[e - 1] == '\n')) --e;
    return s.substr(b, e - b);
}

std::string JsonEscape(const std::string& s) {
    std::string out;
    out.reserve(s.size() + 8);
    for (unsigned char c : s) {
        switch (c) {
            case '"':  out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned>(c));
                    out += buf;
                } else {
                    out.push_back(static_cast<char>(c));
                }
                break;
        }
    }
    return out;
}

const char* LinkStateString(watch_battery::WatchLinkState state) {
    using watch_battery::WatchLinkState;
    switch (state) {
        case WatchLinkState::Connected:            return "connected";
        case WatchLinkState::Stale:                return "stale";
        case WatchLinkState::WatchDisconnected:    return "watch_disconnected";
        case WatchLinkState::CompanionUnreachable: return "companion_unreachable";
        case WatchLinkState::Unpaired:             return "unpaired";
        case WatchLinkState::WaitingForUpdate:
        default:                                   return "waiting_for_update";
    }
}

std::string WatchStorePathUtf8() {
    return WideToUtf8(macos_prefs::AppSupportDir()) + "/watch_state.tsv";
}

void EnsureDirRecursive(const std::string& dir) {
    if (dir.empty()) return;
    std::string cur;
    size_t pos = 0;
    if (dir[0] == '/') {
        cur = "/";
        pos = 1;
    }
    while (pos < dir.size()) {
        size_t slash = dir.find('/', pos);
        std::string part = (slash == std::string::npos) ? dir.substr(pos) : dir.substr(pos, slash - pos);
        if (!part.empty()) {
            if (!cur.empty() && cur.back() != '/') cur += '/';
            cur += part;
            ::mkdir(cur.c_str(), 0755);
        }
        if (slash == std::string::npos) break;
        pos = slash + 1;
    }
}

bool ReadFileUtf8(const std::string& path, std::string& out, size_t maxBytes = 512 * 1024) {
    struct stat st{};
    if (::stat(path.c_str(), &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0 ||
        static_cast<size_t>(st.st_size) > maxBytes) {
        return false;
    }
    std::ifstream in(path, std::ios::binary);
    if (!in.is_open()) return false;
    out.resize(static_cast<size_t>(st.st_size));
    if (st.st_size > 0 && !in.read(out.data(), st.st_size)) {
        out.clear();
        return false;
    }
    return true;
}

bool WriteFileAtomic(const std::string& path, const std::string& bytes) {
    size_t slash = path.find_last_of('/');
    if (slash == std::string::npos || slash == 0) return false;
    EnsureDirRecursive(path.substr(0, slash));
    static std::atomic<uint64_t> s_tmpSeq{ 0 };
    const uint64_t seq = s_tmpSeq.fetch_add(1, std::memory_order_relaxed);
    std::string tmp = path + ".tmp." + std::to_string(::getpid()) + "." + std::to_string(seq);
    int fd = ::open(tmp.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (fd < 0) return false;

    size_t offset = 0;
    bool ok = true;
    while (offset < bytes.size()) {
        ssize_t n = ::write(fd, bytes.data() + offset, bytes.size() - offset);
        if (n < 0) {
            if (errno == EINTR) continue;
            ok = false;
            break;
        }
        if (n == 0) {
            ok = false;
            break;
        }
        offset += static_cast<size_t>(n);
    }
    if (::close(fd) != 0) ok = false;
    if (!ok || ::rename(tmp.c_str(), path.c_str()) != 0) {
        ::unlink(tmp.c_str());
        return false;
    }
    return true;
}

std::string GenerateHexToken128() {
    uint8_t bytes[16] = {};
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(bytes), bytes) != errSecSuccess) {
        // Fallback only if Security framework returns an unexpected error.
        arc4random_buf(bytes, sizeof(bytes));
    }
    static constexpr char kHex[] = "0123456789abcdef";
    std::string out;
    out.reserve(sizeof(bytes) * 2);
    for (uint8_t b : bytes) {
        out.push_back(kHex[(b >> 4) & 0x0F]);
        out.push_back(kHex[b & 0x0F]);
    }
    return out;
}

std::string DiscoverHostName() {
    if (CFStringRef localName = SCDynamicStoreCopyLocalHostName(nullptr)) {
        char buf[256] = {};
        bool ok = CFStringGetCString(localName, buf, sizeof(buf), kCFStringEncodingUTF8);
        CFRelease(localName);
        if (ok && buf[0] != '\0') {
            std::string host(buf);
            while (!host.empty() && host.back() == '.') host.pop_back();
            if (!host.empty()) {
                if (host.find('.') == std::string::npos) host += ".local";
                return host;
            }
        }
    }
    char buf[256] = {};
    if (::gethostname(buf, sizeof(buf) - 1) != 0 || buf[0] == '\0') {
        return "localhost";
    }
    buf[sizeof(buf) - 1] = '\0';
    std::string host(buf);
    while (!host.empty() && host.back() == '.') host.pop_back();
    if (host.empty()) return "localhost";
    if (host.find('.') == std::string::npos) host += ".local";
    return host;
}

bool IsPrivateIpv4(uint32_t hostOrderIp) {
    const uint8_t b0 = static_cast<uint8_t>((hostOrderIp >> 24) & 0xFF);
    const uint8_t b1 = static_cast<uint8_t>((hostOrderIp >> 16) & 0xFF);
    if (b0 == 10) return true;
    if (b0 == 172 && b1 >= 16 && b1 <= 31) return true;
    if (b0 == 192 && b1 == 168) return true;
    return false;
}

std::string DiscoverLocalIp() {
    struct ifaddrs* ifap = nullptr;
    if (::getifaddrs(&ifap) != 0 || !ifap) {
        return "127.0.0.1";
    }

    std::string bestEn;
    std::string bestPrivate;
    std::string bestAny;

    for (struct ifaddrs* ifa = ifap; ifa != nullptr; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
        if ((ifa->ifa_flags & IFF_UP) == 0) continue;
        if ((ifa->ifa_flags & IFF_LOOPBACK) != 0) continue;

        const auto* sin = reinterpret_cast<const struct sockaddr_in*>(ifa->ifa_addr);
        const uint32_t ipHost = ntohl(sin->sin_addr.s_addr);
        // Skip unspecified (0.0.0.0) and link-local (169.254.0.0/16).
        if (ipHost == 0 || ((ipHost >> 16) & 0xFFFFU) == 0xA9FEU) continue;

        char addrBuf[INET_ADDRSTRLEN] = {};
        if (!::inet_ntop(AF_INET, &sin->sin_addr, addrBuf, sizeof(addrBuf))) continue;
        std::string ipStr(addrBuf);
        const std::string ifName = ifa->ifa_name ? ifa->ifa_name : "";

        if (bestAny.empty()) bestAny = ipStr;
        if (bestPrivate.empty() && IsPrivateIpv4(ipHost)) bestPrivate = ipStr;
        if (bestEn.empty() && (ifName == "en0" || ifName == "en1") && IsPrivateIpv4(ipHost)) {
            bestEn = ipStr;
            break;
        }
    }

    ::freeifaddrs(ifap);
    if (!bestEn.empty()) return bestEn;
    if (!bestPrivate.empty()) return bestPrivate;
    if (!bestAny.empty()) return bestAny;
    return "127.0.0.1";
}

bool SetNonBlockingAndCloexec(int fd) {
    int flags = ::fcntl(fd, F_GETFL, 0);
    if (flags < 0) return false;
    if (::fcntl(fd, F_SETFL, flags | O_NONBLOCK) != 0) return false;
    int fdFlags = ::fcntl(fd, F_GETFD, 0);
    if (fdFlags >= 0) (void)::fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC);
    int one = 1;
    (void)::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    return true;
}

bool SendAllNonBlocking(int fd, const char* data, size_t len) {
    size_t sent = 0;
    int pollBudget = 0;
    while (sent < len) {
        ssize_t n = ::send(fd, data + sent, len - sent, 0);
        if (n > 0) {
            sent += static_cast<size_t>(n);
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) && pollBudget < 5) {
            struct pollfd pfd{};
            pfd.fd = fd;
            pfd.events = POLLOUT;
            int pr = ::poll(&pfd, 1, 100);
            if (pr > 0) {
                ++pollBudget;
                continue;
            }
        }
        return false;
    }
    return true;
}

void SendHttpResponse(int fd, int statusCode, const char* statusText, const std::string& jsonBody) {
    std::string resp = "HTTP/1.1 " + std::to_string(statusCode) + " " + statusText + "\r\n";
    resp += "Content-Type: application/json; charset=utf-8\r\n";
    resp += "Content-Length: " + std::to_string(jsonBody.size()) + "\r\n";
    resp += "Connection: close\r\n";
    resp += "Cache-Control: no-store\r\n";
    resp += "\r\n";
    resp += jsonBody;
    (void)SendAllNonBlocking(fd, resp.data(), resp.size());
}

// ---- Global State -------------------------------------------------------------------------------

struct ClientConn {
    int fd = -1;
    uint64_t generation = 0;
    std::string buf;
    bool headersParsed = false;
    size_t bodyStart = 0;
    std::string method;
    std::string path;
    bool hasContentLength = false;
    size_t contentLength = 0;
    bool expect100Continue = false;
    bool sent100Continue = false;
    std::string headerToken;
    dispatch_source_t readSrc = nil;
    dispatch_source_t timerSrc = nil;
    bool closed = false;
};

std::mutex g_mu;
std::mutex g_diskMu;

bool g_initialized = false;
bool g_demo = false;
std::function<void()> g_onUpdate;

watch_battery::WatchConfig g_cfg;
std::map<std::string, watch_battery::WatchRecord> g_records;
struct FileStamp {
    bool exists = false;
    off_t size = 0;
    time_t mtimeSec = 0;
    long mtimeNsec = 0;

    bool operator==(const FileStamp& o) const {
        return exists == o.exists &&
               size == o.size &&
               mtimeSec == o.mtimeSec &&
               mtimeNsec == o.mtimeNsec;
    }
    bool operator!=(const FileStamp& o) const { return !(*this == o); }
};

FileStamp StatFile(const std::string& path) {
    struct stat st{};
    FileStamp fs;
    if (::stat(path.c_str(), &st) == 0 && S_ISREG(st.st_mode)) {
        fs.exists = true;
        fs.size = st.st_size;
        fs.mtimeSec = st.st_mtimespec.tv_sec;
        fs.mtimeNsec = st.st_mtimespec.tv_nsec;
    }
    return fs;
}

bool g_prefsLoaded = false;
bool g_storeLoaded = false;
std::string g_loadedPrefsPath;
FileStamp g_loadedPrefsStamp;
std::string g_loadedStorePath;
FileStamp g_loadedStoreStamp;
uint64_t g_storeSeq = 0;

uint64_t g_serverGen = 0;
bool g_running = false;
uint16_t g_activePort = 0;
int g_listenFd = -1;
dispatch_source_t g_acceptSource = nil;
DNSServiceRef g_dnsRef = nullptr;
std::set<std::shared_ptr<ClientConn>> g_clients;

// Must be called with g_mu held. Reads prefs.plist only (never creates or writes).
void LoadPrefsReadOnlyLocked() {
    std::string prefsPath = WideToUtf8(macos_prefs::AppSupportDir()) + "/prefs.plist";
    FileStamp stamp = StatFile(prefsPath);
    if (g_prefsLoaded && g_loadedPrefsPath == prefsPath) {
        if (g_initialized || g_loadedPrefsStamp == stamp) return;
    }

    watch_battery::WatchConfig loaded;
    loaded.enabled = macos_prefs::GetBool("WatchSyncEnabled", false);
    int rawPort = macos_prefs::GetInt("WatchSyncPort", kDefaultWatchPort);
    loaded.port = (rawPort >= 1024 && rawPort <= 65535) ? static_cast<uint16_t>(rawPort) : kDefaultWatchPort;
    loaded.allowLan = macos_prefs::GetBool("WatchSyncAllowLan", true);
    loaded.token = WideToUtf8(macos_prefs::GetString("WatchSyncToken"));

    g_cfg = std::move(loaded);
    g_loadedPrefsPath = std::move(prefsPath);
    g_loadedPrefsStamp = stamp;
    g_prefsLoaded = true;
}

// Must be called with g_mu held. Reads watch_state.tsv only if present (never creates or writes).
void LoadStoreReadOnlyLocked() {
    const std::string path = WatchStorePathUtf8();
    const FileStamp stamp = StatFile(path);
    if (g_storeLoaded && g_loadedStorePath == path) {
        if (g_initialized || g_loadedStoreStamp == stamp) return;
    }

    g_loadedStorePath = path;
    g_loadedStoreStamp = stamp;
    g_records.clear();
    g_storeLoaded = true;

    std::string bytes;
    if (!stamp.exists || !ReadFileUtf8(path, bytes) || bytes.empty()) return;

    const uint64_t nowMs = GetTickCount64();
    const int64_t nowEpoch = static_cast<int64_t>(std::time(nullptr));
    for (auto& rec : watch_battery::DeserializeWatchStore(bytes, nowMs, nowEpoch)) {
        const std::string id = watch_battery::SanitizeWatchId(rec.watchId);
        rec.watchId = id;
        g_records[id] = std::move(rec);
    }
}

void PersistStoreSnapshot(const std::string& path,
                          const std::string& serialized,
                          uint64_t seq) {
    std::lock_guard<std::mutex> diskLk(g_diskMu);
    // Skip stale writes if a newer mutation occurred while waiting for g_diskMu.
    {
        std::lock_guard<std::mutex> lk(g_mu);
        if (seq < g_storeSeq || g_demo) return;
    }
    (void)WriteFileAtomic(path, serialized);
}

void PersistStoreFromRecordsLocked(std::string& outPath, std::string& outSerialized, uint64_t& outSeq) {
    std::vector<watch_battery::WatchRecord> list;
    list.reserve(g_records.size());
    for (const auto& [id, rec] : g_records) list.push_back(rec);
    outPath = WatchStorePathUtf8();
    outSerialized = watch_battery::SerializeWatchStore(list);
    outSeq = ++g_storeSeq;
}

void PersistPrefsIfLiveLocked() {
    if (!g_initialized || g_demo) return;
    macos_prefs::ScopedBatch batch;
    macos_prefs::SetBool("WatchSyncEnabled", g_cfg.enabled);
    if (g_cfg.port >= 1024) {
        macos_prefs::SetInt("WatchSyncPort", static_cast<int>(g_cfg.port));
    }
    macos_prefs::SetBool("WatchSyncAllowLan", g_cfg.allowLan);
    macos_prefs::SetString("WatchSyncToken", Utf8ToWide(g_cfg.token));
}

void CloseClientOnNetQueue(const std::shared_ptr<ClientConn>& conn) {
    if (!conn || conn->closed) return;
    conn->closed = true;
    if (conn->timerSrc) {
        dispatch_source_cancel(conn->timerSrc);
        conn->timerSrc = nil;
    }
    if (conn->readSrc) {
        dispatch_source_cancel(conn->readSrc);
        conn->readSrc = nil;
    }
    std::lock_guard<std::mutex> lk(g_mu);
    g_clients.erase(conn);
}

void ArmClientIdleTimerOnNetQueue(const std::shared_ptr<ClientConn>& conn) {
    if (!conn || conn->closed || !conn->timerSrc) return;
    dispatch_source_set_timer(conn->timerSrc,
                              dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(kReadIdleTimeoutNs)),
                              DISPATCH_TIME_FOREVER,
                              100 * NSEC_PER_MSEC);
}

bool ParseContentLengthValue(const std::string& raw, size_t& outLen) {
    std::string trimmed = TrimAsciiWs(raw);
    if (trimmed.empty()) return false;
    size_t acc = 0;
    for (char c : trimmed) {
        if (c < '0' || c > '9') return false;
        size_t d = static_cast<size_t>(c - '0');
        if (acc > (SIZE_MAX - d) / 10) return false;
        acc = acc * 10 + d;
    }
    outLen = acc;
    return true;
}

bool ParseDisconnectJson(const std::string& body,
                         watch_battery::WatchPayload& outPayload,
                         std::string& outToken,
                         std::string& outErr) {
    std::string trimmed = TrimAsciiWs(body);
    if (trimmed.empty()) {
        outPayload = watch_battery::WatchPayload{};
        outPayload.watchName.clear();
        outPayload.watchConnected = false;
        outToken.clear();
        outErr.clear();
        return true;
    }
    const bool hasExplicitName = (trimmed.find("\"watchName\"") != std::string::npos ||
                                  trimmed.find("\"name\"") != std::string::npos);
    if (watch_battery::ParseWatchJsonPayload(trimmed, outPayload, outToken, &outErr)) {
        if (!hasExplicitName) outPayload.watchName.clear();
        outPayload.watchConnected = false;
        outPayload.percent = -1;
        outPayload.charging = false;
        outPayload.full = false;
        return true;
    }
    // Allow {"token":"..."} or {} without explicit "watchConnected":false / "percent".
    if (trimmed.front() == '{' && trimmed.back() == '}') {
        std::string inner = TrimAsciiWs(trimmed.substr(1, trimmed.size() - 2));
        std::string normalized = inner.empty()
            ? "{\"watchConnected\":false}"
            : ("{\"watchConnected\":false," + inner + "}");
        if (watch_battery::ParseWatchJsonPayload(normalized, outPayload, outToken, &outErr)) {
            if (!hasExplicitName) outPayload.watchName.clear();
            outPayload.watchConnected = false;
            outPayload.percent = -1;
            outPayload.charging = false;
            outPayload.full = false;
            return true;
        }
    }
    return false;
}

void HandleHttpRequestOnNetQueue(const std::shared_ptr<ClientConn>& conn, const std::string& body) {
    if (conn->method == "GET") {
        if (conn->path == "/api/v1/watch/health") {
            SendHttpResponse(conn->fd, 200, "OK",
                             "{\"ok\":true,\"service\":\"hubbat\",\"version\":1}");
        } else {
            SendHttpResponse(conn->fd, 404, "Not Found", "{\"ok\":false,\"error\":\"not found\"}");
        }
        CloseClientOnNetQueue(conn);
        return;
    }

    if (conn->method != "POST") {
        SendHttpResponse(conn->fd, 405, "Method Not Allowed", "{\"ok\":false,\"error\":\"method not allowed\"}");
        CloseClientOnNetQueue(conn);
        return;
    }

    const bool isStatus = (conn->path == "/api/v1/watch/status");
    const bool isDisconnect = (conn->path == "/api/v1/watch/disconnect");
    if (!isStatus && !isDisconnect) {
        SendHttpResponse(conn->fd, 404, "Not Found", "{\"ok\":false,\"error\":\"not found\"}");
        CloseClientOnNetQueue(conn);
        return;
    }

    std::string expectedToken;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        expectedToken = g_cfg.token;
    }

    if (!conn->headerToken.empty() &&
        !watch_battery::ConstantTimeTokenEquals(conn->headerToken, expectedToken)) {
        SendHttpResponse(conn->fd, 401, "Unauthorized", "{\"ok\":false,\"error\":\"unauthorized\"}");
        CloseClientOnNetQueue(conn);
        return;
    }

    watch_battery::WatchPayload payload;
    std::string jsonToken;
    std::string parseErr;
    bool parsed = isDisconnect
        ? ParseDisconnectJson(body, payload, jsonToken, parseErr)
        : watch_battery::ParseWatchJsonPayload(body, payload, jsonToken, &parseErr);

    if (conn->headerToken.empty()) {
        if (!parsed || !watch_battery::ConstantTimeTokenEquals(jsonToken, expectedToken)) {
            SendHttpResponse(conn->fd, 401, "Unauthorized", "{\"ok\":false,\"error\":\"unauthorized\"}");
            CloseClientOnNetQueue(conn);
            return;
        }
    }

    if (!parsed) {
        const std::string errJson = "{\"ok\":false,\"error\":\"" +
            JsonEscape(parseErr.empty() ? "invalid json" : parseErr) + "\"}";
        SendHttpResponse(conn->fd, 400, "Bad Request", errJson);
        CloseClientOnNetQueue(conn);
        return;
    }

    const uint64_t nowMs = GetTickCount64();
    const int64_t nowEpoch = static_cast<int64_t>(std::time(nullptr));

    std::string watchKey;
    std::string stateStr;
    int resultPercent = -1;
    std::string storePath;
    std::string serializedStore;
    uint64_t storeSeq = 0;
    bool shouldPersist = false;
    std::function<void()> onUpdateCb;

    {
        std::lock_guard<std::mutex> lk(g_mu);
        if (!g_initialized || !g_running || conn->generation != g_serverGen) {
            SendHttpResponse(conn->fd, 503, "Service Unavailable", "{\"ok\":false,\"error\":\"server stopped\"}");
            CloseClientOnNetQueue(conn);
            return;
        }
        if (!g_demo) LoadStoreReadOnlyLocked();

        const std::string id = watch_battery::SanitizeWatchId(payload.watchId);
        watch_battery::WatchRecord& rec = g_records[id];
        if (rec.watchId.empty()) rec.watchId = id;

        watch_battery::ApplyPayload(rec, payload, watch_battery::WatchSource::CompanionSync, nowMs, nowEpoch);
        const auto linkState = watch_battery::EvaluateLinkState(rec, g_cfg, nowMs, nowEpoch);

        watchKey = "watch:" + id;
        stateStr = LinkStateString(linkState);
        resultPercent = rec.percent;
        onUpdateCb = g_onUpdate;

        if (!g_demo) {
            PersistStoreFromRecordsLocked(storePath, serializedStore, storeSeq);
            shouldPersist = true;
        }
    }

    if (shouldPersist) {
        PersistStoreSnapshot(storePath, serializedStore, storeSeq);
    }
    if (onUpdateCb) {
        onUpdateCb();
    }

    const std::string okJson = "{\"ok\":true,\"key\":\"" + JsonEscape(watchKey) +
        "\",\"state\":\"" + stateStr + "\",\"percent\":" + std::to_string(resultPercent) + "}";
    SendHttpResponse(conn->fd, 200, "OK", okJson);
    CloseClientOnNetQueue(conn);
}

void HandleClientReadableOnNetQueue(const std::shared_ptr<ClientConn>& conn) {
    if (!conn || conn->closed) return;

    char tmp[4096];
    bool peerEof = false;
    while (true) {
        ssize_t n = ::recv(conn->fd, tmp, sizeof(tmp), 0);
        if (n > 0) {
            if (conn->buf.size() + static_cast<size_t>(n) >
                kMaxHttpHeaderBytes + watch_battery::kMaxWatchJsonBytes + 1024) {
                SendHttpResponse(conn->fd, 413, "Payload Too Large",
                                 "{\"ok\":false,\"error\":\"payload too large\"}");
                CloseClientOnNetQueue(conn);
                return;
            }
            conn->buf.append(tmp, static_cast<size_t>(n));
            ArmClientIdleTimerOnNetQueue(conn);
        } else if (n == 0) {
            peerEof = true;
            break;
        } else {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            CloseClientOnNetQueue(conn);
            return;
        }
    }

    if (!conn->headersParsed) {
        const size_t hdrEnd = conn->buf.find("\r\n\r\n");
        if (hdrEnd == std::string::npos) {
            if (conn->buf.size() > kMaxHttpHeaderBytes) {
                SendHttpResponse(conn->fd, 400, "Bad Request",
                                 "{\"ok\":false,\"error\":\"headers too large\"}");
                CloseClientOnNetQueue(conn);
                return;
            }
            if (peerEof) CloseClientOnNetQueue(conn);
            return;
        }

        const std::string headerBlock = conn->buf.substr(0, hdrEnd);
        conn->bodyStart = hdrEnd + 4;
        conn->headersParsed = true;

        size_t lineEnd = headerBlock.find("\r\n");
        std::string reqLine = (lineEnd == std::string::npos)
            ? headerBlock
            : headerBlock.substr(0, lineEnd);

        size_t sp1 = reqLine.find(' ');
        size_t sp2 = (sp1 == std::string::npos) ? std::string::npos : reqLine.find(' ', sp1 + 1);
        if (sp1 == std::string::npos || sp2 == std::string::npos || sp1 == 0) {
            SendHttpResponse(conn->fd, 400, "Bad Request",
                             "{\"ok\":false,\"error\":\"malformed request line\"}");
            CloseClientOnNetQueue(conn);
            return;
        }

        conn->method = reqLine.substr(0, sp1);
        std::string target = reqLine.substr(sp1 + 1, sp2 - sp1 - 1);
        size_t qPos = target.find('?');
        conn->path = (qPos == std::string::npos) ? target : target.substr(0, qPos);

        std::string bearerToken;
        std::string xToken;
        bool invalidContentLength = false;

        size_t pos = (lineEnd == std::string::npos) ? headerBlock.size() : lineEnd + 2;
        while (pos < headerBlock.size()) {
            size_t next = headerBlock.find("\r\n", pos);
            std::string line = (next == std::string::npos)
                ? headerBlock.substr(pos)
                : headerBlock.substr(pos, next - pos);
            pos = (next == std::string::npos) ? headerBlock.size() : next + 2;

            size_t colon = line.find(':');
            if (colon == std::string::npos) continue;
            std::string name = AsciiLower(TrimAsciiWs(line.substr(0, colon)));
            std::string val = TrimAsciiWs(line.substr(colon + 1));

            if (name == "content-length") {
                size_t cl = 0;
                if (!ParseContentLengthValue(val, cl)) {
                    invalidContentLength = true;
                } else {
                    conn->hasContentLength = true;
                    conn->contentLength = cl;
                }
            } else if (name == "x-hubbat-token") {
                xToken = val;
            } else if (name == "authorization") {
                std::string lowVal = AsciiLower(val);
                if (lowVal.rfind("bearer ", 0) == 0) {
                    bearerToken = TrimAsciiWs(val.substr(7));
                }
            } else if (name == "expect") {
                if (AsciiLower(val).find("100-continue") != std::string::npos) {
                    conn->expect100Continue = true;
                }
            }
        }

        conn->headerToken = !xToken.empty() ? xToken : bearerToken;

        if (conn->method == "GET") {
            HandleHttpRequestOnNetQueue(conn, {});
            return;
        }

        if (conn->method != "POST") {
            SendHttpResponse(conn->fd, 405, "Method Not Allowed",
                             "{\"ok\":false,\"error\":\"method not allowed\"}");
            CloseClientOnNetQueue(conn);
            return;
        }

        if (invalidContentLength) {
            SendHttpResponse(conn->fd, 400, "Bad Request",
                             "{\"ok\":false,\"error\":\"invalid content-length\"}");
            CloseClientOnNetQueue(conn);
            return;
        }
        if (!conn->hasContentLength) {
            SendHttpResponse(conn->fd, 411, "Length Required",
                             "{\"ok\":false,\"error\":\"length required\"}");
            CloseClientOnNetQueue(conn);
            return;
        }
        if (conn->contentLength > watch_battery::kMaxWatchJsonBytes) {
            SendHttpResponse(conn->fd, 413, "Payload Too Large",
                             "{\"ok\":false,\"error\":\"payload too large\"}");
            CloseClientOnNetQueue(conn);
            return;
        }

        if (conn->expect100Continue && !conn->sent100Continue &&
            conn->buf.size() - conn->bodyStart < conn->contentLength) {
            static constexpr char kContinue[] = "HTTP/1.1 100 Continue\r\n\r\n";
            (void)SendAllNonBlocking(conn->fd, kContinue, sizeof(kContinue) - 1);
            conn->sent100Continue = true;
        }
    }

    if (conn->headersParsed) {
        const size_t have = (conn->buf.size() >= conn->bodyStart)
            ? (conn->buf.size() - conn->bodyStart)
            : 0;
        if (have >= conn->contentLength) {
            std::string body = conn->buf.substr(conn->bodyStart, conn->contentLength);
            HandleHttpRequestOnNetQueue(conn, body);
            return;
        }
        if (peerEof) {
            SendHttpResponse(conn->fd, 400, "Bad Request",
                             "{\"ok\":false,\"error\":\"incomplete request body\"}");
            CloseClientOnNetQueue(conn);
        }
    }
}

void AcceptLoopOnNetQueue(int listenFd, uint64_t expectedGen) {
    while (true) {
        struct sockaddr_storage peer{};
        socklen_t peerLen = sizeof(peer);
        int clientFd = ::accept(listenFd, reinterpret_cast<struct sockaddr*>(&peer), &peerLen);
        if (clientFd < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (!SetNonBlockingAndCloexec(clientFd)) {
            ::close(clientFd);
            continue;
        }

        auto conn = std::make_shared<ClientConn>();
        conn->fd = clientFd;
        conn->generation = expectedGen;

        bool accepted = false;
        {
            std::lock_guard<std::mutex> lk(g_mu);
            if (g_running && g_serverGen == expectedGen && g_clients.size() < kMaxConcurrentConns) {
                g_clients.insert(conn);
                accepted = true;
            }
        }
        if (!accepted) {
            ::close(clientFd);
            continue;
        }

        dispatch_queue_t q = NetQueue();
        dispatch_source_t readSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,
                                                           static_cast<uintptr_t>(clientFd),
                                                           0, q);
        dispatch_source_t timerSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        if (!readSrc || !timerSrc) {
            if (readSrc) dispatch_source_cancel(readSrc);
            if (timerSrc) dispatch_source_cancel(timerSrc);
            {
                std::lock_guard<std::mutex> lk(g_mu);
                g_clients.erase(conn);
            }
            ::close(clientFd);
            continue;
        }

        conn->readSrc = readSrc;
        conn->timerSrc = timerSrc;

        dispatch_source_set_cancel_handler(readSrc, ^{
            if (conn->fd >= 0) {
                ::close(conn->fd);
                conn->fd = -1;
            }
        });
        dispatch_source_set_event_handler(readSrc, ^{
            HandleClientReadableOnNetQueue(conn);
        });
        dispatch_source_set_event_handler(timerSrc, ^{
            if (!conn->closed) {
                SendHttpResponse(conn->fd, 408, "Request Timeout",
                                 "{\"ok\":false,\"error\":\"read timeout\"}");
                CloseClientOnNetQueue(conn);
            }
        });

        ArmClientIdleTimerOnNetQueue(conn);
        dispatch_resume(timerSrc);
        dispatch_resume(readSrc);
    }
}

void StopServer() {
    dispatch_source_t acceptSrc = nil;
    DNSServiceRef dnsRef = nullptr;
    std::set<std::shared_ptr<ClientConn>> clients;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        ++g_serverGen;
        g_running = false;
        g_activePort = 0;
        g_listenFd = -1;
        acceptSrc = g_acceptSource;
        g_acceptSource = nil;
        dnsRef = g_dnsRef;
        g_dnsRef = nullptr;
        clients = std::move(g_clients);
        g_clients.clear();
    }

    if (dnsRef) {
        DNSServiceRefDeallocate(dnsRef);
    }
    if (acceptSrc) {
        dispatch_source_cancel(acceptSrc);
    }

    auto cancelClients = ^{
        for (const auto& c : clients) {
            CloseClientOnNetQueue(c);
        }
    };

    if (IsOnNetQueue()) {
        cancelClients();
    } else {
        dispatch_sync(NetQueue(), cancelClients);
        // Drain pending GCD cancel handlers so bound sockets are fully closed before returning.
        dispatch_sync(NetQueue(), ^{});
    }
}

bool StartServer(uint16_t requestedPort, bool allowLan, uint16_t& outPort, std::string* outErr) {
    StopServer();

    int fd = -1;
    uint16_t actualPort = 0;

    if (allowLan) {
        // Prefer dual-stack IPv6 (accepts both IPv6 and IPv4) so Bonjour .local IPv6 resolution works immediately.
        int v6fd = ::socket(AF_INET6, SOCK_STREAM, 0);
        if (v6fd >= 0) {
            int one = 1;
            int zero = 0;
            (void)::setsockopt(v6fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
            bool configured = (::setsockopt(v6fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof(zero)) == 0) &&
                              SetNonBlockingAndCloexec(v6fd);
            struct sockaddr_in6 addr6{};
            addr6.sin6_family = AF_INET6;
            addr6.sin6_addr = in6addr_any;
            addr6.sin6_port = htons(requestedPort);
            if (configured && ::bind(v6fd, reinterpret_cast<const struct sockaddr*>(&addr6), sizeof(addr6)) == 0) {
                struct sockaddr_in6 bound6{};
                socklen_t bound6Len = sizeof(bound6);
                if (::getsockname(v6fd, reinterpret_cast<struct sockaddr*>(&bound6), &bound6Len) == 0) {
                    fd = v6fd;
                    actualPort = ntohs(bound6.sin6_port);
                } else {
                    ::close(v6fd);
                }
            } else {
                ::close(v6fd);
            }
        }
    }

    if (fd < 0) {
        fd = ::socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) {
            if (outErr) *outErr = std::string("socket failed: ") + std::strerror(errno);
            return false;
        }

        int one = 1;
        (void)::setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        if (!SetNonBlockingAndCloexec(fd)) {
            if (outErr) *outErr = "failed to configure socket";
            ::close(fd);
            return false;
        }

        struct sockaddr_in addr{};
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = allowLan ? htonl(INADDR_ANY) : htonl(INADDR_LOOPBACK);
        addr.sin_port = htons(requestedPort);

        if (::bind(fd, reinterpret_cast<const struct sockaddr*>(&addr), sizeof(addr)) != 0) {
            if (outErr) *outErr = std::string("bind failed: ") + std::strerror(errno);
            ::close(fd);
            return false;
        }

        struct sockaddr_in bound{};
        socklen_t boundLen = sizeof(bound);
        if (::getsockname(fd, reinterpret_cast<struct sockaddr*>(&bound), &boundLen) != 0) {
            if (outErr) *outErr = std::string("getsockname failed: ") + std::strerror(errno);
            ::close(fd);
            return false;
        }
        actualPort = ntohs(bound.sin_port);
    }

    if (::listen(fd, 16) != 0) {
        if (outErr) *outErr = std::string("listen failed: ") + std::strerror(errno);
        ::close(fd);
        return false;
    }

    dispatch_source_t acceptSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,
                                                         static_cast<uintptr_t>(fd),
                                                         0, NetQueue());
    if (!acceptSrc) {
        if (outErr) *outErr = "failed to create dispatch source";
        ::close(fd);
        return false;
    }

    uint64_t gen = 0;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        gen = ++g_serverGen;
        g_listenFd = fd;
        g_acceptSource = acceptSrc;
        g_activePort = actualPort;
        g_running = true;
    }

    dispatch_source_set_cancel_handler(acceptSrc, ^{
        ::close(fd);
    });
    dispatch_source_set_event_handler(acceptSrc, ^{
        AcceptLoopOnNetQueue(fd, gen);
    });
    dispatch_resume(acceptSrc);

    // Advertise _hubbat._tcp. over Bonjour DNS-SD when LAN access is enabled.
    if (allowLan) {
        DNSServiceRef dnsRef = nullptr;
        DNSServiceErrorType err = DNSServiceRegister(&dnsRef,
                                                     0,
                                                     0,
                                                     nullptr,
                                                     "_hubbat._tcp",
                                                     nullptr,
                                                     nullptr,
                                                     htons(actualPort),
                                                     0,
                                                     nullptr,
                                                     nullptr,
                                                     nullptr);
        if (err == kDNSServiceErr_NoError && dnsRef) {
            bool keepDns = false;
            {
                std::lock_guard<std::mutex> lk(g_mu);
                if (g_running && g_serverGen == gen) {
                    g_dnsRef = dnsRef;
                    keepDns = true;
                }
            }
            if (!keepDns) DNSServiceRefDeallocate(dnsRef);
        }
    }

    outPort = actualPort;
    if (outErr) outErr->clear();
    return true;
}

}  // namespace

namespace watch_sync {

void Initialize(bool demo, std::function<void()> onUpdate) {
    StopServer();
    std::lock_guard<std::mutex> lk(g_mu);
    g_initialized = true;
    g_demo = demo;
    g_onUpdate = std::move(onUpdate);
    g_prefsLoaded = false;
    g_storeLoaded = false;
    g_loadedPrefsPath.clear();
    g_loadedPrefsStamp = FileStamp{};
    g_loadedStorePath.clear();
    g_loadedStoreStamp = FileStamp{};
    g_records.clear();

    if (demo) {
        g_cfg = watch_battery::WatchConfig{};
        g_cfg.enabled = false;
        g_prefsLoaded = true;
        g_storeLoaded = true;
        return;
    }

    LoadPrefsReadOnlyLocked();
    LoadStoreReadOnlyLocked();
}

void Shutdown() {
    StopServer();
    std::lock_guard<std::mutex> lk(g_mu);
    g_initialized = false;
    g_demo = false;
    g_onUpdate = nullptr;
}

bool Configure(const watch_battery::WatchConfig& cfg, std::string* outErr) {
    if (cfg.port != 0 && cfg.port < 1024) {
        if (outErr) *outErr = "port must be 0 or in 1024..65535";
        return false;
    }

    watch_battery::WatchConfig next = cfg;
    bool demoMode = false;
    bool isInit = false;

    {
        std::lock_guard<std::mutex> lk(g_mu);
        isInit = g_initialized;
        demoMode = g_demo;
        if (!demoMode) LoadPrefsReadOnlyLocked();
        if (next.token.empty()) {
            next.token = g_cfg.token.empty() ? GenerateHexToken128() : g_cfg.token;
        }
        g_cfg = next;
        g_prefsLoaded = true;
        if (isInit && !demoMode) {
            PersistPrefsIfLiveLocked();
        }
    }

    if (!next.enabled || !isInit || demoMode) {
        StopServer();
        if (outErr) outErr->clear();
        return true;
    }

    uint16_t boundPort = 0;
    if (!StartServer(next.port, next.allowLan, boundPort, outErr)) {
        return false;
    }
    return true;
}

watch_battery::WatchConfig CurrentConfig() {
    std::lock_guard<std::mutex> lk(g_mu);
    if (!g_demo) LoadPrefsReadOnlyLocked();
    return g_cfg;
}

uint16_t ActivePort() {
    std::lock_guard<std::mutex> lk(g_mu);
    return g_running ? g_activePort : 0;
}

std::string EnsureToken() {
    std::lock_guard<std::mutex> lk(g_mu);
    if (!g_demo) LoadPrefsReadOnlyLocked();
    if (g_cfg.token.empty()) {
        g_cfg.token = GenerateHexToken128();
        if (g_initialized && !g_demo) {
            macos_prefs::SetString("WatchSyncToken", Utf8ToWide(g_cfg.token));
        }
    }
    return g_cfg.token;
}

std::string RotateToken() {
    std::lock_guard<std::mutex> lk(g_mu);
    if (!g_demo) LoadPrefsReadOnlyLocked();
    g_cfg.token = GenerateHexToken128();
    if (g_initialized && !g_demo) {
        macos_prefs::SetString("WatchSyncToken", Utf8ToWide(g_cfg.token));
    }
    return g_cfg.token;
}

BridgeSnapshot Snapshot() {
    BridgeSnapshot snap;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        if (!g_demo) {
            LoadPrefsReadOnlyLocked();
            LoadStoreReadOnlyLocked();
        }
        snap.running = g_running;
        snap.port = g_running ? g_activePort : g_cfg.port;
        snap.allowLan = g_cfg.allowLan;
        snap.token = g_cfg.token;
        snap.watches.reserve(g_records.size());
        for (const auto& [id, rec] : g_records) {
            snap.watches.push_back(rec);
        }
    }
    snap.hostName = DiscoverHostName();
    snap.localIp = DiscoverLocalIp();
    return snap;
}

void NoteMobileDeviceWatchHint(const std::string& watchId,
                               const std::wstring& watchName,
                               const std::wstring& model,
                               const std::wstring& companionName) {
    const std::string id = watch_battery::SanitizeWatchId(watchId);
    const uint64_t nowMs = GetTickCount64();

    std::string storePath;
    std::string serializedStore;
    uint64_t storeSeq = 0;
    bool shouldPersist = false;

    {
        std::lock_guard<std::mutex> lk(g_mu);
        if (g_demo) return;
        LoadStoreReadOnlyLocked();

        watch_battery::WatchRecord& rec = g_records[id];
        if (rec.watchId.empty()) rec.watchId = id;

        const bool changed = !rec.mobileDeviceWatchDetected ||
                             (!watchName.empty() && rec.mobileDeviceWatchName != watchName) ||
                             (rec.watchName.empty() && !watchName.empty()) ||
                             (rec.model.empty() && !model.empty()) ||
                             (rec.companionName.empty() && !companionName.empty());

        rec.mobileDeviceWatchDetected = true;
        if (!watchName.empty()) rec.mobileDeviceWatchName = watchName;
        if (rec.watchName.empty() && !watchName.empty()) rec.watchName = watchName;
        if (rec.model.empty() && !model.empty()) rec.model = model;
        if (rec.companionName.empty() && !companionName.empty()) rec.companionName = companionName;
        rec.lastMobileDeviceHintMs = nowMs;

        if (g_initialized && changed) {
            PersistStoreFromRecordsLocked(storePath, serializedStore, storeSeq);
            shouldPersist = true;
        }
    }

    if (shouldPersist) {
        PersistStoreSnapshot(storePath, serializedStore, storeSeq);
    }
}

void UpdateMobileDeviceWatchReading(const std::string& watchId,
                                  const std::wstring& watchName,
                                  const std::wstring& model,
                                  const std::wstring& companionName,
                                  int percent,
                                  bool charging,
                                  bool full) {
    if (percent < 0 || percent > 100) return;

    const std::string id = watch_battery::SanitizeWatchId(watchId);
    const uint64_t nowMs = GetTickCount64();
    const int64_t nowEpoch = static_cast<int64_t>(std::time(nullptr));

    watch_battery::WatchPayload payload;
    payload.watchId = id;
    if (!watchName.empty()) payload.watchName = watchName;
    payload.model = model;
    payload.companionName = companionName;
    payload.percent = percent;
    payload.charging = charging;
    payload.full = full;
    payload.watchConnected = true;
    payload.paired = true;

    std::string storePath;
    std::string serializedStore;
    uint64_t storeSeq = 0;
    bool shouldPersist = false;

    {
        std::lock_guard<std::mutex> lk(g_mu);
        if (g_demo) return;
        LoadStoreReadOnlyLocked();

        watch_battery::WatchRecord& rec = g_records[id];
        if (rec.watchId.empty()) rec.watchId = id;
        watch_battery::ApplyPayload(rec, payload, watch_battery::WatchSource::MobileDevice, nowMs, nowEpoch);
        rec.mobileDeviceWatchDetected = true;
        if (!watchName.empty()) rec.mobileDeviceWatchName = watchName;
        rec.lastMobileDeviceHintMs = nowMs;

        if (g_initialized) {
            PersistStoreFromRecordsLocked(storePath, serializedStore, storeSeq);
            shouldPersist = true;
        }
    }

    if (shouldPersist) {
        PersistStoreSnapshot(storePath, serializedStore, storeSeq);
    }
}

bool ForgetWatchDevice(const std::wstring& deviceKey) {
    if (deviceKey.rfind(L"watch:", 0) != 0) return false;
    const std::string rawId = WideToUtf8(deviceKey.substr(6));
    const std::string cleanId = watch_battery::SanitizeWatchId(rawId);

    std::string storePath;
    std::string serializedStore;
    uint64_t storeSeq = 0;
    bool removed = false;
    bool shouldPersist = false;

    {
        std::lock_guard<std::mutex> lk(g_mu);
        if (!g_demo) LoadStoreReadOnlyLocked();

        auto it = g_records.find(rawId);
        if (it == g_records.end()) it = g_records.find(cleanId);
        if (it != g_records.end()) {
            g_records.erase(it);
            removed = true;
            if (!g_demo) {
                PersistStoreFromRecordsLocked(storePath, serializedStore, storeSeq);
                shouldPersist = true;
            }
        }
    }

    if (shouldPersist) {
        PersistStoreSnapshot(storePath, serializedStore, storeSeq);
    }
    return removed;
}

bool SendLocalHealthCheck(uint16_t port, std::string* outBody) {
    if (outBody) outBody->clear();
    if (port == 0) return false;

    int fd = ::socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return false;
    if (!SetNonBlockingAndCloexec(fd)) {
        ::close(fd);
        return false;
    }

    struct sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(port);

    int rc = ::connect(fd, reinterpret_cast<const struct sockaddr*>(&addr), sizeof(addr));
    if (rc < 0 && errno != EINPROGRESS) {
        ::close(fd);
        return false;
    }
    if (rc < 0) {
        struct pollfd pfd{};
        pfd.fd = fd;
        pfd.events = POLLOUT;
        if (::poll(&pfd, 1, 1000) <= 0 || (pfd.revents & POLLOUT) == 0) {
            ::close(fd);
            return false;
        }
        int soErr = 0;
        socklen_t soLen = sizeof(soErr);
        if (::getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) != 0 || soErr != 0) {
            ::close(fd);
            return false;
        }
    }

    const std::string req =
        "GET /api/v1/watch/health HTTP/1.1\r\n"
        "Host: 127.0.0.1:" + std::to_string(port) + "\r\n"
        "Connection: close\r\n\r\n";

    if (!SendAllNonBlocking(fd, req.data(), req.size())) {
        ::close(fd);
        return false;
    }

    std::string resp;
    char buf[2048];
    while (resp.size() < 32768) {
        struct pollfd pfd{};
        pfd.fd = fd;
        pfd.events = POLLIN;
        int pr = ::poll(&pfd, 1, 1000);
        if (pr <= 0) break;
        ssize_t n = ::recv(fd, buf, sizeof(buf), 0);
        if (n > 0) {
            resp.append(buf, static_cast<size_t>(n));
        } else if (n == 0) {
            break;
        } else if (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
            break;
        }
    }
    ::close(fd);

    size_t hdrEnd = resp.find("\r\n\r\n");
    if (hdrEnd == std::string::npos) return false;
    std::string statusLine = resp.substr(0, resp.find("\r\n"));
    std::string body = resp.substr(hdrEnd + 4);
    if (outBody) *outBody = body;

    return statusLine.find(" 200 ") != std::string::npos &&
           body.find("\"ok\":true") != std::string::npos;
}

}  // namespace watch_sync

// ---- Drivers Integration ------------------------------------------------------------------------

void PollWatchDevices(PollContext& ctx) {
    watch_battery::WatchConfig cfg;
    std::vector<watch_battery::WatchRecord> records;
    bool isDemo = false;

    {
        std::lock_guard<std::mutex> lk(g_mu);
        isDemo = g_demo;
        if (!isDemo) {
            // Read-only lazy load when watch_sync::Initialize() was not called (CLI one-shot mode).
            LoadPrefsReadOnlyLocked();
            LoadStoreReadOnlyLocked();
        }
        cfg = g_cfg;
        records.reserve(g_records.size());
        for (const auto& [id, rec] : g_records) {
            records.push_back(rec);
        }
    }

    if (isDemo) return;

    const uint64_t nowMs = GetTickCount64();
    const int64_t nowEpoch = static_cast<int64_t>(std::time(nullptr));

    bool emittedAny = false;
    for (const auto& rec : records) {
        const auto linkState = watch_battery::EvaluateLinkState(rec, cfg, nowMs, nowEpoch);
        const bool isLiveMobileDevice =
            (rec.source == watch_battery::WatchSource::MobileDevice &&
             rec.percent >= 0 &&
             linkState == watch_battery::WatchLinkState::Connected);

        if (isLiveMobileDevice || cfg.enabled) {
            ctx.out.push_back(watch_battery::ToDeviceStatus(rec, cfg, nowMs, nowEpoch));
            emittedAny = true;
        }
    }

    if (cfg.enabled && !emittedAny) {
        watch_battery::WatchRecord waiting;
        waiting.watchId = "primary";
        waiting.watchName = L"Apple Watch";
        for (const auto& rec : records) {
            if (rec.mobileDeviceWatchDetected && !rec.mobileDeviceWatchName.empty()) {
                waiting.watchName = rec.mobileDeviceWatchName;
                break;
            }
        }
        ctx.out.push_back(watch_battery::ToDeviceStatus(waiting, cfg, nowMs, nowEpoch));
    }
}

std::wstring DumpWatchDevices() {
    watch_battery::WatchConfig cfg;
    std::vector<watch_battery::WatchRecord> records;
    bool running = false;
    uint16_t port = 0;

    {
        std::lock_guard<std::mutex> lk(g_mu);
        if (!g_demo) {
            LoadPrefsReadOnlyLocked();
            LoadStoreReadOnlyLocked();
        }
        cfg = g_cfg;
        running = g_running;
        port = g_running ? g_activePort : cfg.port;
        for (const auto& [id, rec] : g_records) {
            records.push_back(rec);
        }
    }

    const uint64_t nowMs = GetTickCount64();
    const int64_t nowEpoch = static_cast<int64_t>(std::time(nullptr));

    std::wstring out = L"\nApple Watch (Companion Sync / MobileDevice):\n";
    out += L"  sync enabled: " + std::wstring(cfg.enabled ? L"yes" : L"no") +
           L"  server: " + std::wstring(running ? L"listening" : L"not running") +
           L"  port: " + std::to_wstring(port) + L"\n";

    if (records.empty()) {
        out += L"  watches: none\n";
        return out;
    }

    for (const auto& rec : records) {
        const auto st = watch_battery::EvaluateLinkState(rec, cfg, nowMs, nowEpoch);
        const std::wstring name = !rec.watchName.empty()
            ? rec.watchName
            : (!rec.mobileDeviceWatchName.empty() ? rec.mobileDeviceWatchName : L"Apple Watch");
        out += L"  watch:" + Utf8ToWide(watch_battery::SanitizeWatchId(rec.watchId)) +
               L"  \"" + name + L"\"  state=" + Utf8ToWide(LinkStateString(st));
        if (rec.percent >= 0) {
            out += L"  " + std::to_wstring(rec.percent) + L"%";
            if (rec.charging) out += L" (charging)";
        } else if (rec.lastKnownPercent >= 0) {
            out += L"  last=" + std::to_wstring(rec.lastKnownPercent) + L"%";
        }
        if (rec.mobileDeviceWatchDetected) {
            out += L"  [mobiledevice-hint]";
        }
        out += L"\n";
    }
    return out;
}

void ShutdownWatchDevices() {
    bool isInit = false;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        isInit = g_initialized;
    }
    if (isInit) {
        watch_sync::Shutdown();
    }
}
