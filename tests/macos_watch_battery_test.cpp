// Unit tests for pure C++17 Apple Watch battery model, JSON parser, link state, and TSV store.
#include "../src/macos/watch_battery_model.h"

#include <cassert>
#include <cstdio>
#include <string>
#include <vector>

namespace {

using namespace watch_battery;

void TestSanitizeWatchId() {
    assert(SanitizeWatchId("") == "primary");
    assert(SanitizeWatchId("   ///:::   ") == "primary");
    assert(SanitizeWatchId("watch_1.dev-A") == "watch_1.dev-A");
    assert(SanitizeWatchId("a/b:c?d=e") == "abcde");

    std::string longId(100, 'x');
    std::string sanitized = SanitizeWatchId(longId);
    assert(sanitized.size() == 64);
    assert(sanitized == std::string(64, 'x'));
}

void TestConstantTimeTokenEquals() {
    assert(!ConstantTimeTokenEquals("", ""));
    assert(!ConstantTimeTokenEquals("abc", ""));
    assert(!ConstantTimeTokenEquals("", "abc"));
    assert(ConstantTimeTokenEquals("secret-token-123", "secret-token-123"));
    assert(!ConstantTimeTokenEquals("secret-token-123", "xecret-token-123"));
    assert(!ConstantTimeTokenEquals("secret-token-123", "secret-t0ken-123"));
    assert(!ConstantTimeTokenEquals("secret-token-123", "secret-token-124"));
    assert(!ConstantTimeTokenEquals("secret-token-123", "secret-token-12"));
    assert(!ConstantTimeTokenEquals("secret-token-12", "secret-token-123"));
}

void TestParseJsonValidAndShortcutsVariants() {
    WatchPayload p;
    std::string tok;
    std::string err;

    // Minimal valid payload.
    assert(ParseWatchJsonPayload(R"({"percent":82})", p, tok, &err));
    assert(tok.empty());
    assert(p.watchId == "primary");
    assert(p.watchName == L"Apple Watch");
    assert(p.percent == 82);
    assert(!p.charging);
    assert(!p.full);
    assert(p.watchConnected);
    assert(p.paired);

    // Full payload with escapes, UTF-8, surrogate pair, and unknown fields.
    const std::string fullBody =
        "{\n"
        "  \"token\": \"tok-abc\",\n"
        "  \"watchId\": \"ultra/2!\",\n"
        "  \"watchName\": \"Luiz\\u2019s \\\"Apple\\\" Watch \\\\ \\uD83D\\uDD0B\\n\\t\",\n"
        "  \"model\": \"Watch7,5\",\n"
        "  \"companionName\": \"iPhone 16 Pro \xE2\x80\x94 Luiz\",\n"
        "  \"percent\": 100.0,\n"
        "  \"charging\": true,\n"
        "  \"full\": true,\n"
        "  \"watchConnected\": true,\n"
        "  \"paired\": true,\n"
        "  \"reportedAtEpoch\": 1795000123,\n"
        "  \"extraMeta\": {\"nested\": [1, true, null, \"ok\"]}\n"
        "}";
    assert(ParseWatchJsonPayload(fullBody, p, tok, &err));
    assert(tok == "tok-abc");
    assert(p.watchId == "ultra2");
    assert(p.watchName.find(L"Luiz\u2019s \"Apple\" Watch \\") == 0);
    assert(p.model == L"Watch7,5");
    assert(p.companionName == L"iPhone 16 Pro \u2014 Luiz");
    assert(p.percent == 100);
    assert(p.charging);
    assert(p.full);
    assert(p.watchConnected);
    assert(p.paired);
    assert(p.reportedAtEpoch == 1795000123);

    // String integer and string integer-float (Apple Shortcuts compatibility).
    assert(ParseWatchJsonPayload(R"({"percent":"82"})", p, tok, &err));
    assert(p.percent == 82);
    assert(ParseWatchJsonPayload(R"({"percent":" 82.0 "})", p, tok, &err));
    assert(p.percent == 82);
    assert(ParseWatchJsonPayload(R"({"percent":"0"})", p, tok, &err));
    assert(p.percent == 0);
    assert(ParseWatchJsonPayload(R"({"percent":0.0})", p, tok, &err));
    assert(p.percent == 0);

    // Disconnected and unpaired payloads with omitted, -1, or null percent.
    assert(ParseWatchJsonPayload(R"({"watchConnected":false})", p, tok, &err));
    assert(!p.watchConnected && p.paired && p.percent == -1);
    assert(ParseWatchJsonPayload(R"({"connected":false,"percent":-1})", p, tok, &err));
    assert(!p.watchConnected && p.percent == -1);
    assert(ParseWatchJsonPayload(R"({"connected":false,"percent":"-1"})", p, tok, &err));
    assert(!p.watchConnected && p.percent == -1);
    assert(ParseWatchJsonPayload(R"({"paired":false,"percent":null})", p, tok, &err));
    assert(!p.paired && p.percent == -1);
}

void TestParseJsonRejections() {
    WatchPayload p;
    std::string tok;
    std::string err;

    // Oversized body (> 16384).
    std::string huge = "{\"percent\":50,\"pad\":\"";
    huge.append(kMaxWatchJsonBytes + 10, 'a');
    huge += "\"}";
    assert(huge.size() > kMaxWatchJsonBytes);
    assert(!ParseWatchJsonPayload(huge, p, tok, &err));

    // Malformed / non-object / trailing garbage.
    assert(!ParseWatchJsonPayload("", p, tok, &err));
    assert(!ParseWatchJsonPayload("[]", p, tok, &err));
    assert(!ParseWatchJsonPayload("\"hello\"", p, tok, &err));
    assert(!ParseWatchJsonPayload("{}", p, tok, &err));
    assert(!ParseWatchJsonPayload(R"({"percent":50} extra)", p, tok, &err));
    assert(!ParseWatchJsonPayload(R"({"percent":50,})", p, tok, &err));
    assert(!ParseWatchJsonPayload(R"({"watchName":"\uD83D"})", p, tok, &err));
    assert(!ParseWatchJsonPayload(R"({"watchName":"\uDC00"})", p, tok, &err));
    assert(!ParseWatchJsonPayload(R"({"watchName":"\q"})", p, tok, &err));
    assert(!ParseWatchJsonPayload("{\"watchName\":\"line\nbreak\",\"percent\":50}", p, tok, &err));

    // Invalid percent forms.
    assert(!ParseWatchJsonPayload(R"({"percent":true})", p, tok, &err));
    assert(!ParseWatchJsonPayload(R"({"percent":false})", p, tok, &err));
    assert(!ParseWatchJsonPayload(R"({"percent":82.5})", p, tok, &err));
    assert(!ParseWatchJsonPayload(R"({"percent":"82.5"})", p, tok, &err));
    assert(!ParseWatchJsonPayload(R"({"percent":"abc"})", p, tok, &err));
    assert(!ParseWatchJsonPayload(R"({"percent":"82%"})", p, tok, &err));
    assert(!ParseWatchJsonPayload(R"({"percent":""})", p, tok, &err));
    assert(!ParseWatchJsonPayload(R"({"percent":-2})", p, tok, &err));
    assert(!ParseWatchJsonPayload(R"({"percent":101})", p, tok, &err));
    assert(!ParseWatchJsonPayload(R"({"percent":"101"})", p, tok, &err));
    assert(!ParseWatchJsonPayload(R"({"percent":-1})", p, tok, &err));  // connected & paired requires 0..100
    assert(!ParseWatchJsonPayload(R"({"charging":true})", p, tok, &err));
    assert(!ParseWatchJsonPayload(R"({"charging":"yes","percent":50})", p, tok, &err));
}

void TestLinkStateAndRebootAndClockEdgeCases() {
    WatchConfig cfg;
    cfg.enabled = true;
    cfg.staleAfterMs = 15ULL * 60 * 1000;
    cfg.disconnectAfterMs = 45ULL * 60 * 1000;

    // 1. WaitingForUpdate initially.
    WatchRecord rec;
    rec.watchId = "primary";
    assert(EvaluateLinkState(rec, cfg, 1000, 1795000000) == WatchLinkState::WaitingForUpdate);

    // 2. Unpaired dominates everything.
    rec.paired = false;
    rec.watchConnected = true;
    rec.lastUpdateMs = 1000;
    rec.lastUpdateEpoch = 1795000000;
    assert(EvaluateLinkState(rec, cfg, 1000, 1795000000) == WatchLinkState::Unpaired);

    // 3. Apply connected reading -> Connected -> Stale -> CompanionUnreachable.
    WatchPayload p;
    p.percent = 77;
    p.charging = true;
    ApplyPayload(rec, p, WatchSource::CompanionSync, 100000, 1795000000);
    assert(EvaluateLinkState(rec, cfg, 100000, 1795000000) == WatchLinkState::Connected);
    assert(EvaluateLinkState(rec, cfg, 100000, 1795000000 + 899) == WatchLinkState::Connected);
    assert(EvaluateLinkState(rec, cfg, 100000, 1795000000 + 900) == WatchLinkState::Stale);
    assert(EvaluateLinkState(rec, cfg, 100000, 1795000000 + 2699) == WatchLinkState::Stale);
    assert(EvaluateLinkState(rec, cfg, 100000, 1795000000 + 2700) == WatchLinkState::CompanionUnreachable);

    // 4. Epoch-anchored reboot safety: monotonic clock reset (nowMs < lastUpdateMs) stays Connected if epoch is fresh.
    assert(EvaluateLinkState(rec, cfg, 500, 1795000060) == WatchLinkState::Connected);

    // 5. Backwards wall-clock jump guard: small NTP skew (-10s) stays Connected; large jump (-61s) -> Stale.
    assert(EvaluateLinkState(rec, cfg, 100000, 1795000000 - 10) == WatchLinkState::Connected);
    assert(EvaluateLinkState(rec, cfg, 100000, 1795000000 - 61) == WatchLinkState::Stale);

    // 6. Pure monotonic fallback when epoch == 0.
    WatchRecord mono;
    ApplyPayload(mono, p, WatchSource::CompanionSync, 50000, 0);
    assert(EvaluateLinkState(mono, cfg, 50000 + cfg.staleAfterMs - 1, 0) == WatchLinkState::Connected);
    assert(EvaluateLinkState(mono, cfg, 50000 + cfg.staleAfterMs, 0) == WatchLinkState::Stale);
    assert(EvaluateLinkState(mono, cfg, 50000 + cfg.disconnectAfterMs, 0) == WatchLinkState::CompanionUnreachable);
    // Monotonic wrap/reboot without epoch -> Stale.
    assert(EvaluateLinkState(mono, cfg, 1000, 0) == WatchLinkState::Stale);

    // 7. WatchDisconnected preserves lastKnownPercent.
    WatchPayload disc;
    disc.watchConnected = false;
    ApplyPayload(rec, disc, WatchSource::CompanionSync, 200000, 1795000100);
    assert(rec.percent == -1);
    assert(rec.lastKnownPercent == 77);
    assert(!rec.charging);
    assert(EvaluateLinkState(rec, cfg, 200000, 1795000100) == WatchLinkState::WatchDisconnected);
}

void TestApplyPayloadAndToDeviceStatus() {
    WatchConfig cfg;
    cfg.enabled = true;

    WatchRecord rec;
    WatchPayload p;
    p.watchId = "series10";
    p.watchName = L"Apple Watch Series 10";
    p.model = L"Watch7,5";
    p.companionName = L"iPhone";
    p.percent = 105;  // clamped to 100
    p.charging = true;
    ApplyPayload(rec, p, WatchSource::MobileDevice, 10000, 1795000000);

    assert(rec.percent == 100);
    assert(rec.lastKnownPercent == 100);
    assert(rec.charging);
    assert(rec.full);

    DeviceStatus stConn = ToDeviceStatus(rec, cfg, 10000, 1795000000);
    assert(stConn.key == L"watch:series10");
    assert(stConn.name == L"Apple Watch Series 10");
    assert(stConn.kind == DeviceKind::Watch);
    assert(stConn.vid == 0x05AC);
    assert(stConn.graceSec == 1800);
    assert(stConn.via == L"iPhone (USB)");
    assert(stConn.connected && !stConn.asleep);
    assert(stConn.percent == 100 && stConn.charging && stConn.full);

    // Stale.
    DeviceStatus stStale = ToDeviceStatus(rec, cfg, 10000, 1795000000 + 1000);
    assert(stStale.connected && stStale.asleep);
    assert(stStale.percent == -1 && !stStale.charging && !stStale.full);
    assert(stStale.showLastBatteryOffline);

    // CompanionUnreachable.
    DeviceStatus stUnreach = ToDeviceStatus(rec, cfg, 10000, 1795000000 + 3000);
    assert(!stUnreach.connected && stUnreach.percent == -1);
    assert(stUnreach.showLastBatteryOffline);
    assert(stUnreach.note == L"Waiting for update from iPhone");

    // WatchDisconnected (via CompanionSync).
    WatchPayload disc;
    disc.watchId = "series10";
    disc.watchName = L"";  // keeps existing name
    disc.watchConnected = false;
    ApplyPayload(rec, disc, WatchSource::CompanionSync, 20000, 1795003000);
    DeviceStatus stDisc = ToDeviceStatus(rec, cfg, 20000, 1795003000);
    assert(stDisc.name == L"Apple Watch Series 10");
    assert(stDisc.via == L"iPhone (Companion Sync)");
    assert(!stDisc.connected && stDisc.percent == -1);
    assert(stDisc.showLastBatteryOffline);
    assert(stDisc.note == L"Watch disconnected from iPhone");

    // Unpaired.
    WatchPayload unp;
    unp.watchId = "series10";
    unp.paired = false;
    ApplyPayload(rec, unp, WatchSource::CompanionSync, 30000, 1795003100);
    DeviceStatus stUnp = ToDeviceStatus(rec, cfg, 30000, 1795003100);
    assert(rec.lastKnownPercent == -1);
    assert(!stUnp.connected && stUnp.percent == -1);
    assert(!stUnp.showLastBatteryOffline);
    assert(stUnp.note == L"No Apple Watch paired to iPhone");

    // Regression: partial JSON update ({"percent":55} or {"paired":false}) preserves existing watchName
    // and unpair resets lastKnownPercent to -1.
    WatchRecord partialRec;
    WatchPayload namedPayload;
    std::string tok;
    std::string err;
    assert(ParseWatchJsonPayload(R"({"watchName":"Test Apple Watch","percent":84})", namedPayload, tok, &err));
    assert(namedPayload.watchNameExplicit);
    ApplyPayload(partialRec, namedPayload, WatchSource::CompanionSync, 40000, 1795004000);
    assert(partialRec.watchName == L"Test Apple Watch");
    assert(partialRec.percent == 84);
    assert(partialRec.lastKnownPercent == 84);

    WatchPayload pctOnly;
    assert(ParseWatchJsonPayload(R"({"percent":55})", pctOnly, tok, &err));
    assert(!pctOnly.watchNameExplicit);
    assert(pctOnly.watchName == L"Apple Watch");
    ApplyPayload(partialRec, pctOnly, WatchSource::CompanionSync, 41000, 1795004010);
    assert(partialRec.watchName == L"Test Apple Watch");
    assert(partialRec.percent == 55);
    assert(partialRec.lastKnownPercent == 55);

    WatchPayload unpairJson;
    assert(ParseWatchJsonPayload(R"({"paired":false})", unpairJson, tok, &err));
    assert(!unpairJson.watchNameExplicit);
    ApplyPayload(partialRec, unpairJson, WatchSource::CompanionSync, 42000, 1795004020);
    assert(partialRec.watchName == L"Test Apple Watch");
    assert(partialRec.percent == -1);
    assert(partialRec.lastKnownPercent == -1);
    DeviceStatus stPartialUnp = ToDeviceStatus(partialRec, cfg, 42000, 1795004020);
    assert(!stPartialUnp.showLastBatteryOffline);
    assert(stPartialUnp.percent == -1);
    assert(stPartialUnp.name == L"Test Apple Watch");

    // WaitingForUpdate.
    WatchRecord fresh;
    fresh.watchId = "primary";
    fresh.mobileDeviceWatchDetected = true;
    fresh.mobileDeviceWatchName = L"Luiz Watch";
    DeviceStatus stWait = ToDeviceStatus(fresh, cfg, 30000, 1795003100);
    assert(stWait.key == L"watch:primary");
    assert(stWait.name == L"Luiz Watch");
    assert(!stWait.connected && stWait.percent == -1);
    assert(!stWait.showLastBatteryOffline);
    assert(stWait.note == L"Waiting for first reading from iPhone");
}

void TestStoreSerializationRoundTripAndReconcile() {
    WatchRecord r1;
    WatchPayload p1;
    p1.watchId = "primary";
    p1.watchName = L"Luiz\u2019s Apple Watch";
    p1.model = L"Watch7,5";
    p1.companionName = L"iPhone 16";
    p1.percent = 64;
    p1.charging = false;
    ApplyPayload(r1, p1, WatchSource::CompanionSync, 900000, 1795000000);
    r1.mobileDeviceWatchDetected = true;
    r1.mobileDeviceWatchName = L"Luiz\u2019s Apple Watch";
    r1.lastMobileDeviceHintMs = 850000;

    WatchRecord r2;
    WatchPayload p2;
    p2.watchId = "work";
    p2.watchName = L"Work Watch";
    p2.percent = 45;
    ApplyPayload(r2, p2, WatchSource::MobileDevice, 800000, 1794999000);
    WatchPayload p2Disc;
    p2Disc.watchId = "work";
    p2Disc.watchConnected = false;
    ApplyPayload(r2, p2Disc, WatchSource::MobileDevice, 810000, 1794999500);

    const std::string tsv = SerializeWatchStore({r1, r2});
    assert(tsv.find("WB_WATCH_V1\n") == 0);

    // Simulate reboot: nowMs = 500000 (smaller than pre-reboot 900000), nowEpoch = 1795000120 (120s later).
    const uint64_t rebootNowMs = 500000;
    const int64_t rebootNowEpoch = 1795000120;
    auto loaded = DeserializeWatchStore(tsv + "\ncorrupt_line_ignored\n", rebootNowMs, rebootNowEpoch);
    assert(loaded.size() == 2);

    assert(loaded[0].watchId == "primary");
    assert(loaded[0].watchName == L"Luiz\u2019s Apple Watch");
    assert(loaded[0].model == L"Watch7,5");
    assert(loaded[0].companionName == L"iPhone 16");
    assert(loaded[0].source == WatchSource::CompanionSync);
    assert(loaded[0].percent == 64);
    assert(loaded[0].lastKnownPercent == 64);
    assert(loaded[0].watchConnected && loaded[0].paired);
    assert(loaded[0].mobileDeviceWatchDetected);
    assert(loaded[0].mobileDeviceWatchName == L"Luiz\u2019s Apple Watch");
    assert(loaded[0].lastUpdateMs == rebootNowMs - 120ULL * 1000ULL);

    assert(loaded[1].watchId == "work");
    assert(loaded[1].source == WatchSource::MobileDevice);
    assert(!loaded[1].watchConnected && loaded[1].paired);
    assert(loaded[1].percent == -1);
    assert(loaded[1].lastKnownPercent == 45);
    assert(loaded[1].lastUpdateMs == 0);  // age 620s > nowMs 500s -> clamped to 0

    // Clock in future relative to nowEpoch -> reconciled lastUpdateMs == 1.
    auto futureLoaded = DeserializeWatchStore(tsv, 500000, 1794990000);
    assert(futureLoaded.size() == 2);
    assert(futureLoaded[0].lastUpdateMs == 1ULL);
}

}  // namespace

int main() {
    TestSanitizeWatchId();
    TestConstantTimeTokenEquals();
    TestParseJsonValidAndShortcutsVariants();
    TestParseJsonRejections();
    TestLinkStateAndRebootAndClockEdgeCases();
    TestApplyPayloadAndToDeviceStatus();
    TestStoreSerializationRoundTripAndReconcile();
    std::printf("macos_watch_battery_test: PASS\n");
    return 0;
}
