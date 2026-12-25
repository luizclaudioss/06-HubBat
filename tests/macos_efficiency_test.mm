// Unit tests for macOS runtime efficiency primitives (src/macos/poll_cache.h)
// and macos_prefs no-op write elision / ScopedBatch (src/macos/storage_macos.mm).
#import "../src/macos/poll_cache.h"
#import "../src/macos/storage_macos.h"

#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <map>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#include <unordered_set>

namespace {

void TestTtlCache() {
    macos_eff::TtlCache<int> cache;
    int out = -1;
    assert(!cache.TryGet("a", 1000, out));

    cache.Store("a", 42, 1000, 5000);
    assert(cache.Valid("a", 1000));
    assert(cache.TryGet("a", 5999, out) && out == 42);
    assert(!cache.TryGet("a", 6000, out));     // expired at TTL boundary
    assert(!cache.TryGet("b", 2000, out));     // invalidated by different key

    cache.Invalidate();
    assert(!cache.TryGet("a", 1000, out));
}

void TestBleScanGate() {
    macos_eff::BleScanGate gate;
    uint64_t dur = 0;

    // First request succeeds.
    assert(gate.TryRequestScan("airpods", 1000, 3500, 30000, dur));
    assert(dur == 3500);
    assert(gate.ScanUntilMs() == 4500);

    // Same reason within cooldown is suppressed.
    assert(!gate.TryRequestScan("airpods", 5000, 3500, 30000, dur));

    // Different reason while scan window still has >= half duration left is suppressed (reuses active window).
    assert(!gate.TryRequestScan("marshall", 1500, 3500, 30000, dur));

    // Different reason after active window ended succeeds.
    assert(gate.TryRequestScan("jbl", 4600, 3500, 30000, dur));
    assert(gate.ScanUntilMs() == 8100);

    // Same reason after cooldown expires succeeds.
    assert(gate.TryRequestScan("airpods", 31000, 3500, 30000, dur));
    assert(gate.ScanUntilMs() == 34500);

    gate.ClearScanActive();
    assert(gate.ScanUntilMs() == 0);
}

void TestPruneAndCapByTick() {
    struct Entry { uint64_t tick; int val; };
    std::map<std::string, Entry> m = {
        { "stale", { 100, 1 } },
        { "old1",  { 5000, 2 } },
        { "old2",  { 6000, 3 } },
        { "mid",   { 7000, 4 } },
        { "new1",  { 8000, 5 } },
        { "new2",  { 9000, 6 } },
    };
    macos_eff::PruneAndCapByTick(m, 10000, 6000, 3, [](const Entry& e) { return e.tick; });
    // "stale" pruned by age (10000 - 100 = 9900 > 6000); oldest remaining ("old1", "old2") evicted to cap at 3.
    assert(m.size() == 3);
    assert(m.count("stale") == 0);
    assert(m.count("old1") == 0);
    assert(m.count("old2") == 0);
    assert(m.count("mid") == 1);
    assert(m.count("new1") == 1);
    assert(m.count("new2") == 1);
}

void TestNegativeProbeCache() {
    macos_eff::NegativeProbeCache neg;
    neg.Insert(0);  // ignored
    assert(!neg.Contains(0));
    assert(neg.Size() == 0);

    neg.Insert(101);
    neg.Insert(202);
    neg.Insert(303);
    assert(neg.Contains(101));
    assert(neg.Contains(202));
    assert(!neg.Contains(999));

    std::unordered_set<uint64_t> live = { 202, 404 };
    neg.PruneTo(live);
    assert(neg.Size() == 1);
    assert(!neg.Contains(101));
    assert(neg.Contains(202));
    assert(!neg.Contains(303));

    neg.Clear();
    assert(neg.Size() == 0);
}

void TestChangeMemoAndCoalescedDeadline() {
    macos_eff::ChangeMemo memo;
    assert(memo.Update("sig1"));
    assert(!memo.Update("sig1"));
    assert(memo.Update("sig2"));
    memo.Reset();
    assert(memo.Update("sig2"));

    macos_eff::CoalescedDeadline cd;
    uint64_t eff = 0;
    assert(cd.Schedule(1000, 2000, eff) && eff == 2000);
    assert(cd.Pending() && cd.DeadlineMs() == 3000);
    // Later deadline does not overwrite earlier one.
    assert(!cd.Schedule(1200, 2500, eff) && eff == 1800);
    assert(cd.DeadlineMs() == 3000);
    // Earlier deadline pulls timer forward.
    assert(cd.Schedule(1200, 500, eff) && eff == 500);
    assert(cd.DeadlineMs() == 1700);
    assert(cd.Fire());
    assert(!cd.Pending());
    assert(!cd.Fire());
}

void TestPrefsWriteElisionAndBatch() {
    char tmpl[] = "/tmp/bh-eff-test-XXXXXX";
    char* dir = ::mkdtemp(tmpl);
    assert(dir != nullptr);
    ::setenv("HUBBAT_DATA_DIR", dir, 1);
    macos_prefs::ResetForTests();

    std::string plistPath = std::string(dir) + "/hubbat/prefs.plist";
    macos_prefs::SetInt("PollIntervalSeconds", 60);
    macos_prefs::SetBool("BrandColors", true);
    macos_prefs::SetString("Language", L"en");
    macos_prefs::SetStringList("Order", { L"a", L"b" });
    macos_prefs::ChargeRecord rec{ 100, 20, 80 };
    macos_prefs::SetChargeRecord(L"dev:1", rec);

    struct stat st1{};
    assert(::stat(plistPath.c_str(), &st1) == 0);

    // Repeating identical writes must NOT rewrite the file (inode & mtime stay identical).
    macos_prefs::SetInt("PollIntervalSeconds", 60);
    macos_prefs::SetBool("BrandColors", true);
    macos_prefs::SetString("Language", L"en");
    macos_prefs::SetStringList("Order", { L"a", L"b" });
    macos_prefs::SetChargeRecord(L"dev:1", rec);

    struct stat st2{};
    assert(::stat(plistPath.c_str(), &st2) == 0);
    assert(st1.st_ino == st2.st_ino);
    assert(st1.st_mtimespec.tv_sec == st2.st_mtimespec.tv_sec);
    assert(st1.st_mtimespec.tv_nsec == st2.st_mtimespec.tv_nsec);

    // ScopedBatch defers writes until the outermost scope exits.
    {
        macos_prefs::ScopedBatch b1;
        macos_prefs::SetInt("BatchA", 1);
        {
            macos_prefs::ScopedBatch b2;
            macos_prefs::SetInt("BatchB", 2);
            macos_prefs::SetInt("BatchC", 3);
        }
        // Still inside b1 -> file inode has not changed yet.
        struct stat stMid{};
        assert(::stat(plistPath.c_str(), &stMid) == 0);
        assert(stMid.st_ino == st1.st_ino);
    }
    struct stat st3{};
    assert(::stat(plistPath.c_str(), &st3) == 0);
    assert(st3.st_ino != st1.st_ino);  // atomic rename wrote a new file once
    assert(macos_prefs::GetInt("BatchA", 0) == 1);
    assert(macos_prefs::GetInt("BatchB", 0) == 2);
    assert(macos_prefs::GetInt("BatchC", 0) == 3);

    // Clean up temp dir.
    ::unlink(plistPath.c_str());
    ::rmdir((std::string(dir) + "/hubbat").c_str());
    ::rmdir(dir);
    ::unsetenv("HUBBAT_DATA_DIR");
    macos_prefs::ResetForTests();
}

}  // namespace

int main() {
    TestTtlCache();
    TestBleScanGate();
    TestPruneAndCapByTick();
    TestNegativeProbeCache();
    TestChangeMemoAndCoalescedDeadline();
    TestPrefsWriteElisionAndBatch();
    std::printf("macos_efficiency_test: PASS\n");
    return 0;
}
