// Integration & unit tests for local Companion Sync HTTP/1.1 + Bonjour bridge,
// TSV persistence, CLI read-only lazy mode, and MobileDevice/Watch emission matrix.
#import "../src/macos/watch_sync_macos.h"
#import "../src/macos/storage_macos.h"
#include "../src/drivers/drivers.h"
#include "../src/platform_compat.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

#include <atomic>
#include <cassert>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <fstream>
#include <string>
#include <vector>

namespace {

std::string MakeTempDir() {
    std::string tmpl = "/tmp/wb_watch_sync_test_XXXXXX";
    std::vector<char> buf(tmpl.begin(), tmpl.end());
    buf.push_back('\0');
    char* res = ::mkdtemp(buf.data());
    assert(res != nullptr);
    return std::string(res);
}

void RemoveRecursive(const std::string& path) {
    if (path.empty()) return;
    std::string cmd = "rm -rf \"" + path + "\"";
    (void)cmd;  // Do NOT shell out; unlink known test files/dirs directly.
}

bool FileExists(const std::string& path) {
    struct stat st{};
    return ::stat(path.c_str(), &st) == 0;
}

std::string ReadWholeFile(const std::string& path) {
    std::ifstream in(path, std::ios::binary);
    assert(in.is_open());
    return std::string((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
}

void WriteWholeFile(const std::string& path, const std::string& bytes) {
    size_t slash = path.find_last_of('/');
    if (slash != std::string::npos) {
        ::mkdir(path.substr(0, slash).c_str(), 0755);
    }
    std::ofstream out(path, std::ios::binary | std::ios::trunc);
    assert(out.is_open());
    out.write(bytes.data(), static_cast<std::streamsize>(bytes.size()));
    assert(out.good());
}

void CleanupTestDir(const std::string& root) {
    const std::string wb = root + "/hubbat";
    ::unlink((wb + "/watch_state.tsv").c_str());
    ::unlink((wb + "/prefs.plist").c_str());
    ::rmdir(wb.c_str());
    ::rmdir(root.c_str());
}

int ConnectLoopback(uint16_t port) {
    int fd = ::socket(AF_INET, SOCK_STREAM, 0);
    assert(fd >= 0);
    struct sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(port);
    int rc = ::connect(fd, reinterpret_cast<const struct sockaddr*>(&addr), sizeof(addr));
    assert(rc == 0);
    return fd;
}

void SendBytes(int fd, const std::string& data) {
    size_t off = 0;
    while (off < data.size()) {
        ssize_t n = ::send(fd, data.data() + off, data.size() - off, 0);
        if (n < 0 && errno == EINTR) continue;
        assert(n > 0);
        off += static_cast<size_t>(n);
    }
}

std::string ReadHttpResponse(int fd, int* outStatusCode, std::string* outBody) {
    std::string raw;
    char buf[4096];
    while (true) {
        struct pollfd pfd{};
        pfd.fd = fd;
        pfd.events = POLLIN;
        int pr = ::poll(&pfd, 1, 2000);
        assert(pr > 0);
        ssize_t n = ::recv(fd, buf, sizeof(buf), 0);
        if (n > 0) {
            raw.append(buf, static_cast<size_t>(n));
        } else if (n == 0) {
            break;
        } else {
            if (errno == EINTR) continue;
            assert(false);
        }
    }
    size_t hdrEnd = raw.find("\r\n\r\n");
    assert(hdrEnd != std::string::npos);
    std::string statusLine = raw.substr(0, raw.find("\r\n"));
    size_t sp1 = statusLine.find(' ');
    assert(sp1 != std::string::npos);
    if (outStatusCode) *outStatusCode = std::atoi(statusLine.c_str() + sp1 + 1);
    if (outBody) *outBody = raw.substr(hdrEnd + 4);
    return raw;
}

void HttpExchange(uint16_t port, const std::string& rawReq, int& outCode, std::string& outBody) {
    int fd = ConnectLoopback(port);
    SendBytes(fd, rawReq);
    (void)ReadHttpResponse(fd, &outCode, &outBody);
    ::close(fd);
}

void TestCliReadOnlyLazyMode() {
    std::string tmp = MakeTempDir();
    ::setenv("HUBBAT_DATA_DIR", tmp.c_str(), 1);
    macos_prefs::ResetForTests();

    const std::string wbDir = tmp + "/hubbat";
    const std::string tsvPath = wbDir + "/watch_state.tsv";
    const std::string plistPath = wbDir + "/prefs.plist";

    // 1. No Initialize() called, empty directory: must NOT bind sockets or create any files.
    PollContext ctx;
    PollWatchDevices(ctx);
    assert(ctx.out.empty());
    std::wstring dumpEmpty = DumpWatchDevices();
    assert(dumpEmpty.find(L"server: not running") != std::wstring::npos);
    ShutdownWatchDevices();

    assert(!FileExists(tsvPath));
    assert(!FileExists(plistPath));
    assert(watch_sync::ActivePort() == 0);
    assert(!watch_sync::Snapshot().running);

    // 2. Populate prefs.plist + watch_state.tsv on disk, reset in-memory prefs,
    //    and verify CLI lazy read-only loading reads state without binding a socket.
    // Bind a dummy socket on an ephemeral port to simulate an already-running GUI server,
    // then verify CLI read-only lazy mode reads prefs & TSV without touching or binding that port.
    int dummyFd = ::socket(AF_INET, SOCK_STREAM, 0);
    assert(dummyFd >= 0);
    struct sockaddr_in dummyAddr{};
    dummyAddr.sin_family = AF_INET;
    dummyAddr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    dummyAddr.sin_port = 0;
    assert(::bind(dummyFd, reinterpret_cast<const struct sockaddr*>(&dummyAddr), sizeof(dummyAddr)) == 0);
    assert(::listen(dummyFd, 4) == 0);
    socklen_t dummyLen = sizeof(dummyAddr);
    assert(::getsockname(dummyFd, reinterpret_cast<struct sockaddr*>(&dummyAddr), &dummyLen) == 0);
    const uint16_t busyPort = ntohs(dummyAddr.sin_port);
    assert(busyPort >= 1024);

    ::mkdir(wbDir.c_str(), 0755);
    const std::string plistXml =
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
        "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
        "<plist version=\"1.0\"><dict>\n"
        "<key>WatchSyncEnabled</key><true/>\n"
        "<key>WatchSyncPort</key><integer>" + std::to_string(busyPort) + "</integer>\n"
        "<key>WatchSyncAllowLan</key><false/>\n"
        "<key>WatchSyncToken</key><string>cli-readonly-tok</string>\n"
        "</dict></plist>\n";
    WriteWholeFile(plistPath, plistXml);

    watch_battery::WatchRecord rec;
    rec.watchId = "primary";
    watch_battery::WatchPayload pl;
    pl.percent = 67;
    pl.watchName = L"CLI Test Watch";
    const int64_t nowEpoch = static_cast<int64_t>(std::time(nullptr));
    watch_battery::ApplyPayload(rec, pl, watch_battery::WatchSource::CompanionSync, 1000, nowEpoch);
    WriteWholeFile(tsvPath, watch_battery::SerializeWatchStore({ rec }));

    macos_prefs::ResetForTests();
    PollContext ctx2;
    PollWatchDevices(ctx2);
    assert(ctx2.out.size() == 1);
    assert(ctx2.out[0].key == L"watch:primary");
    assert(ctx2.out[0].name == L"CLI Test Watch");
    assert(ctx2.out[0].percent == 67);
    assert(ctx2.out[0].connected);

    std::wstring dumpLoaded = DumpWatchDevices();
    assert(dumpLoaded.find(L"CLI Test Watch") != std::wstring::npos);
    assert(dumpLoaded.find(L"server: not running") != std::wstring::npos);

    ShutdownWatchDevices();
    assert(watch_sync::ActivePort() == 0);
    assert(!watch_sync::Snapshot().running);
    ::close(dummyFd);

    CleanupTestDir(tmp);
    (void)RemoveRecursive;
}

void TestServerAuthFramingAndPersistence() {
    std::string tmp = MakeTempDir();
    ::setenv("HUBBAT_DATA_DIR", tmp.c_str(), 1);
    macos_prefs::ResetForTests();

    std::atomic<int> updateCalls{ 0 };
    watch_sync::Initialize(false, [&]() {
        updateCalls.fetch_add(1, std::memory_order_relaxed);
    });

    std::string tok1 = watch_sync::EnsureToken();
    assert(tok1.size() == 32);

    watch_battery::WatchConfig cfg;
    cfg.enabled = true;
    cfg.port = 0;  // ephemeral port
    cfg.allowLan = false;
    cfg.token = tok1;
    std::string err;
    assert(watch_sync::Configure(cfg, &err));

    const uint16_t port = watch_sync::ActivePort();
    assert(port != 0);
    {
        auto liveSnap = watch_sync::Snapshot();
        assert(liveSnap.running);
        assert(liveSnap.port == port);
        assert(!liveSnap.hostName.empty());
        assert(!liveSnap.localIp.empty());
    }

    // Health check.
    std::string healthBody;
    assert(watch_sync::SendLocalHealthCheck(port, &healthBody));
    assert(healthBody.find("\"ok\":true") != std::string::npos);
    assert(healthBody.find("\"service\":\"hubbat\"") != std::string::npos);

    int code = 0;
    std::string body;

    // 404 & 405 checks.
    HttpExchange(port, "GET /api/v1/watch/unknown HTTP/1.1\r\nHost: localhost\r\n\r\n", code, body);
    assert(code == 404);
    HttpExchange(port, "DELETE /api/v1/watch/health HTTP/1.1\r\nHost: localhost\r\n\r\n", code, body);
    assert(code == 405);

    // 411 missing Content-Length on POST, 400 invalid Content-Length, 413 > 16384.
    HttpExchange(port,
                 "POST /api/v1/watch/status HTTP/1.1\r\nHost: localhost\r\nX-HubBat-Token: " + tok1 + "\r\n\r\n{}",
                 code, body);
    assert(code == 411);

    HttpExchange(port,
                 "POST /api/v1/watch/status HTTP/1.1\r\nHost: localhost\r\nContent-Length: abc\r\n\r\n",
                 code, body);
    assert(code == 400);

    HttpExchange(port,
                 "POST /api/v1/watch/status HTTP/1.1\r\nHost: localhost\r\nContent-Length: 16385\r\nX-HubBat-Token: " + tok1 + "\r\n\r\n",
                 code, body);
    assert(code == 413);
    assert(body.find("payload too large") != std::string::npos);

    // Auth rejections (missing token, wrong header token, wrong JSON token).
    const std::string validJson = R"({"percent":82,"charging":true,"watchName":"Test Watch"})";
    HttpExchange(port,
                 "POST /api/v1/watch/status HTTP/1.1\r\nHost: localhost\r\nContent-Length: " +
                     std::to_string(validJson.size()) + "\r\n\r\n" + validJson,
                 code, body);
    assert(code == 401);

    HttpExchange(port,
                 "POST /api/v1/watch/status HTTP/1.1\r\nHost: localhost\r\nX-HubBat-Token: wrong-token\r\nContent-Length: " +
                     std::to_string(validJson.size()) + "\r\n\r\n" + validJson,
                 code, body);
    assert(code == 401);

    const std::string wrongJsonTok = R"({"token":"wrong","percent":82})";
    HttpExchange(port,
                 "POST /api/v1/watch/status HTTP/1.1\r\nHost: localhost\r\nContent-Length: " +
                     std::to_string(wrongJsonTok.size()) + "\r\n\r\n" + wrongJsonTok,
                 code, body);
    assert(code == 401);

    // 400 malformed JSON with valid header token.
    const std::string badJson = R"({"percent":"not-a-number")";
    HttpExchange(port,
                 "POST /api/v1/watch/status HTTP/1.1\r\nHost: localhost\r\nX-HubBat-Token: " + tok1 +
                     "\r\nContent-Length: " + std::to_string(badJson.size()) + "\r\n\r\n" + badJson,
                 code, body);
    assert(code == 400);

    // 1. Valid X-HubBat-Token (case-insensitive header name).
    HttpExchange(port,
                 "POST /api/v1/watch/status HTTP/1.1\r\nHost: localhost\r\nx-hubbat-token: " + tok1 +
                     "\r\nContent-Length: " + std::to_string(validJson.size()) + "\r\n\r\n" + validJson,
                 code, body);
    assert(code == 200);
    assert(body.find("\"key\":\"watch:primary\"") != std::string::npos);
    assert(body.find("\"state\":\"connected\"") != std::string::npos);
    assert(body.find("\"percent\":82") != std::string::npos);
    assert(updateCalls.load() == 1);

    // 2. Valid Authorization: Bearer (case-insensitive) + Shortcuts string float percent.
    const std::string shortcutJson = R"({"percent":"91.0","watchName":"Luiz\u2019s Watch"})";
    HttpExchange(port,
                 "POST /api/v1/watch/status HTTP/1.1\r\nHost: localhost\r\nauthorization: bearer " + tok1 +
                     "\r\ncontent-length: " + std::to_string(shortcutJson.size()) + "\r\n\r\n" + shortcutJson,
                 code, body);
    assert(code == 200);
    assert(body.find("\"percent\":91") != std::string::npos);
    assert(updateCalls.load() == 2);

    // 3. Valid JSON "token" field without auth header + partial/split TCP writes.
    const std::string jsonTokBody = "{\"token\":\"" + tok1 + "\",\"percent\":75,\"charging\":false}";
    const std::string splitReq =
        "POST /api/v1/watch/status HTTP/1.1\r\nHost: localhost\r\nContent-Length: " +
        std::to_string(jsonTokBody.size()) + "\r\n\r\n" + jsonTokBody;
    {
        int fd = ConnectLoopback(port);
        for (size_t off = 0; off < splitReq.size(); off += 11) {
            size_t chunk = std::min<size_t>(11, splitReq.size() - off);
            SendBytes(fd, splitReq.substr(off, chunk));
            ::usleep(5000);
        }
        (void)ReadHttpResponse(fd, &code, &body);
        ::close(fd);
    }
    assert(code == 200);
    assert(body.find("\"percent\":75") != std::string::npos);
    assert(updateCalls.load() == 3);

    // 4. Expect: 100-continue with delayed split body.
    {
        const std::string contBody = R"({"percent":64,"watchName":"Continue Watch"})";
        const std::string contHdr =
            "POST /api/v1/watch/status HTTP/1.1\r\n"
            "Host: localhost\r\n"
            "Expect: 100-continue\r\n"
            "X-HubBat-Token: " + tok1 + "\r\n"
            "Content-Length: " + std::to_string(contBody.size()) + "\r\n\r\n";

        int fd = ConnectLoopback(port);
        SendBytes(fd, contHdr);

        char prelim[256] = {};
        struct pollfd pfd{};
        pfd.fd = fd;
        pfd.events = POLLIN;
        assert(::poll(&pfd, 1, 2000) > 0);
        ssize_t pn = ::recv(fd, prelim, sizeof(prelim) - 1, 0);
        assert(pn > 0);
        prelim[pn] = '\0';
        assert(std::string(prelim).find("100 Continue") != std::string::npos);

        // Send body in two chunks after 20ms.
        ::usleep(20000);
        SendBytes(fd, contBody.substr(0, 15));
        ::usleep(10000);
        SendBytes(fd, contBody.substr(15));
        (void)ReadHttpResponse(fd, &code, &body);
        ::close(fd);
        assert(code == 200);
        assert(body.find("\"percent\":64") != std::string::npos);
        assert(updateCalls.load() == 4);
    }

    // 5. RotateToken invalidates old token and activates new token.
    std::string tok2 = watch_sync::RotateToken();
    assert(tok2.size() == 32 && tok2 != tok1);
    HttpExchange(port,
                 "POST /api/v1/watch/status HTTP/1.1\r\nHost: localhost\r\nX-HubBat-Token: " + tok1 +
                     "\r\nContent-Length: " + std::to_string(validJson.size()) + "\r\n\r\n" + validJson,
                 code, body);
    assert(code == 401);

    // 6. Disconnect endpoint preserves lastKnownPercent and emits watch_disconnected.
    HttpExchange(port,
                 "POST /api/v1/watch/disconnect HTTP/1.1\r\nHost: localhost\r\nX-HubBat-Token: " + tok2 +
                     "\r\nContent-Length: 2\r\n\r\n{}",
                 code, body);
    assert(code == 200);
    assert(body.find("\"state\":\"watch_disconnected\"") != std::string::npos);
    assert(body.find("\"percent\":-1") != std::string::npos);
    assert(updateCalls.load() == 5);

    const std::string tsvPath = tmp + "/hubbat/watch_state.tsv";
    assert(FileExists(tsvPath));
    assert(ReadWholeFile(tsvPath).find("WB_WATCH_V1") == 0);

    // 7. Shutdown & re-Initialize reloads watch_state.tsv with lastKnownPercent == 64.
    watch_sync::Shutdown();
    assert(watch_sync::ActivePort() == 0);

    macos_prefs::ResetForTests();
    watch_sync::Initialize(false, nullptr);
    auto snap = watch_sync::Snapshot();
    assert(snap.watches.size() == 1);
    assert(snap.watches[0].watchId == "primary");
    assert(snap.watches[0].watchName == L"Continue Watch");
    assert(!snap.watches[0].watchConnected);
    assert(snap.watches[0].lastKnownPercent == 64);

    watch_sync::Shutdown();
    CleanupTestDir(tmp);
}

void TestUnifiedPrimaryAndPollEmissionMatrix() {
    std::string tmp = MakeTempDir();
    ::setenv("HUBBAT_DATA_DIR", tmp.c_str(), 1);
    macos_prefs::ResetForTests();

    watch_sync::Initialize(false, nullptr);

    // Start with enabled == false.
    watch_battery::WatchConfig cfg;
    cfg.enabled = false;
    cfg.port = 0;
    assert(watch_sync::Configure(cfg));

    // Hint only + sync disabled -> emits nothing, but Snapshot preserves hint.
    watch_sync::NoteMobileDeviceWatchHint("primary", L"USB Watch", L"Watch7,5", L"Luiz's iPhone");
    {
        PollContext ctx;
        PollWatchDevices(ctx);
        assert(ctx.out.empty());
        auto snap = watch_sync::Snapshot();
        assert(snap.watches.size() == 1);
        assert(snap.watches[0].mobileDeviceWatchDetected);
        assert(snap.watches[0].mobileDeviceWatchName == L"USB Watch");
    }

    // Sync enabled with no readings yet (only hint record) -> emits WaitingForUpdate.
    cfg.enabled = true;
    assert(watch_sync::Configure(cfg));
    {
        PollContext ctx;
        PollWatchDevices(ctx);
        assert(ctx.out.size() == 1);
        assert(ctx.out[0].key == L"watch:primary");
        assert(ctx.out[0].name == L"USB Watch");
        assert(!ctx.out[0].connected);
        assert(ctx.out[0].note == L"Waiting for first reading from iPhone");
    }

    // Live MobileDevice Watch reading -> emitted EVEN when cfg.enabled == false!
    cfg.enabled = false;
    assert(watch_sync::Configure(cfg));
    watch_sync::UpdateMobileDeviceWatchReading("primary", L"USB Watch", L"Watch7,5", L"Luiz's iPhone",
                                               88, true, false);
    {
        PollContext ctx;
        PollWatchDevices(ctx);
        assert(ctx.out.size() == 1);
        assert(ctx.out[0].key == L"watch:primary");
        assert(ctx.out[0].via == L"iPhone (USB)");
        assert(ctx.out[0].percent == 88);
        assert(ctx.out[0].charging);
        assert(ctx.out[0].connected);
    }

    // Enable sync and push CompanionSync update with omitted watchId -> unifies into "primary" (no duplicate).
    cfg.enabled = true;
    cfg.token = watch_sync::EnsureToken();
    assert(watch_sync::Configure(cfg));
    const uint16_t port = watch_sync::ActivePort();
    assert(port != 0);
    {
        auto liveSnap = watch_sync::Snapshot();
        assert(liveSnap.running);
        assert(liveSnap.port == port);
        assert(!liveSnap.hostName.empty());
        assert(!liveSnap.localIp.empty());
    }

    int code = 0;
    std::string body;
    const std::string payload = R"({"percent":87,"charging":false})";
    HttpExchange(port,
                 "POST /api/v1/watch/status HTTP/1.1\r\nHost: localhost\r\nX-HubBat-Token: " + cfg.token +
                     "\r\nContent-Length: " + std::to_string(payload.size()) + "\r\n\r\n" + payload,
                 code, body);
    assert(code == 200);

    {
        PollContext ctx;
        PollWatchDevices(ctx);
        assert(ctx.out.size() == 1);
        assert(ctx.out[0].key == L"watch:primary");
        assert(ctx.out[0].via == L"iPhone (Companion Sync)");
        assert(ctx.out[0].percent == 87);
        assert(!ctx.out[0].charging);
    }

    // ForgetWatchDevice removes it from store and PollWatchDevices emits synthetic WaitingForUpdate while enabled.
    assert(watch_sync::ForgetWatchDevice(L"watch:primary"));
    assert(!watch_sync::ForgetWatchDevice(L"watch:primary"));
    assert(!watch_sync::ForgetWatchDevice(L"razer:demo"));
    assert(watch_sync::Snapshot().watches.empty());
    {
        PollContext ctx;
        PollWatchDevices(ctx);
        assert(ctx.out.size() == 1);
        assert(ctx.out[0].key == L"watch:primary");
        assert(ctx.out[0].note == L"Waiting for first reading from iPhone");
    }

    watch_sync::Shutdown();
    CleanupTestDir(tmp);
}

void TestDemoModeWritesNothing() {
    std::string tmp = MakeTempDir();
    ::setenv("HUBBAT_DATA_DIR", tmp.c_str(), 1);
    macos_prefs::ResetForTests();

    watch_sync::Initialize(true, nullptr);

    watch_battery::WatchConfig cfg;
    cfg.enabled = true;
    cfg.port = 0;
    assert(watch_sync::Configure(cfg));
    assert(watch_sync::ActivePort() == 0);
    assert(!watch_sync::Snapshot().running);
    assert(watch_sync::EnsureToken().size() == 32);
    assert(watch_sync::RotateToken().size() == 32);

    watch_sync::NoteMobileDeviceWatchHint("primary", L"Demo Hint", L"", L"");
    watch_sync::UpdateMobileDeviceWatchReading("primary", L"Demo", L"", L"", 50, false, false);

    PollContext ctx;
    PollWatchDevices(ctx);
    assert(ctx.out.empty());

    watch_sync::Shutdown();

    assert(!FileExists(tmp + "/hubbat/watch_state.tsv"));
    assert(!FileExists(tmp + "/hubbat/prefs.plist"));
    assert(!FileExists(tmp + "/hubbat"));
    CleanupTestDir(tmp);
}

}  // namespace

int main() {
    TestCliReadOnlyLazyMode();
    TestServerAuthFramingAndPersistence();
    TestUnifiedPrimaryAndPollEmissionMatrix();
    TestDemoModeWritesNothing();
    std::printf("macos_watch_sync_test: PASS\n");
    return 0;
}
