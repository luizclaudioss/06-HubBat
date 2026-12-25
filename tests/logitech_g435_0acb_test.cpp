// macOS unit tests for Logitech G435 (046D:0ACB) protocol framing, Gate, ChargeInference,
// and device_prefs persistence via storage_macos.mm.
#include "../src/device_prefs.h"
#include "../src/drivers/logitech_g435_0acb.h"
#include "../src/macos/storage_macos.h"

#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <unistd.h>
#include <vector>

namespace {

void TestFramingAndParsers() {
    auto enter = G435Acb::Enter();
    auto leave = G435Acb::Leave();
    assert((enter == std::vector<std::uint8_t>{ 0x06, 0x01, 0x03 }));
    assert((leave == std::vector<std::uint8_t>{ 0x06, 0x08, 0x03 }));

    auto pa = G435Acb::Pa(G435Acb::kCatOta, 3, 1, { 0x00, 0x31 });
    assert((pa == std::vector<std::uint8_t>{ 0x50, 0x41, 0x06, 0x03, 0x01, 0x00, 0x31 }));
    auto sent = G435Acb::Send(pa);
    assert(sent.size() == 5 + pa.size());
    assert(sent[0] == 0x06 && sent[1] == 0x04 && sent[2] == 0x03);
    assert(sent[3] == 7 && sent[4] == 0);

    assert(G435Acb::NextSeq(1) == 2);
    assert(G435Acb::NextSeq(127) == 1);

    const std::uint8_t ackOk[] = { 0x06, 0x5A };
    const std::uint8_t ackOther[] = { 0x02, 0x5A };
    assert(G435Acb::ParseAck(ackOk, sizeof(ackOk)) == 0x5A);
    assert(G435Acb::ParseAck(ackOther, sizeof(ackOther)) == -1);

    const std::uint8_t empty[] = { 0x06, 0xFF, 0xFF };
    const std::uint8_t nonEmpty[] = { 0x06, 0x07, 0x00 };
    assert(G435Acb::IsEmpty(empty, sizeof(empty)));
    assert(!G435Acb::IsEmpty(nonEmpty, sizeof(nonEmpty)));

    const std::uint8_t remote[] = { 0x06, 0x02, 0x00, 0xE3, 0x01 };
    assert(G435Acb::ParseRemoteValue(remote, sizeof(remote), G435Acb::kGetConnect) == 1);
    assert(G435Acb::ParseRemoteValue(remote, sizeof(remote), 0xE1) == -1);

    // 3950 mV = 0x0F6E -> lo=0x6E, hi=0x0F
    const std::uint8_t batt[] = { 0x06, 0x07, 0x00, 0x06, 0x83, 0x00, 0x6E, 0x0F };
    assert(G435Acb::ParseBatteryRaw(batt, sizeof(batt)) == 3950);
    assert(G435Acb::IsBatteryMv(3950));
    assert(!G435Acb::IsBatteryMv(210));
}

void TestGateAndChargeInference() {
    G435Acb::Gate g;
    g.Seen(1000, false);
    assert(g.Due(1000, false));
    assert(g.DeferForAudio(1000, false, [] { return true; }));
    assert(g.WaitingForAudio(1000));
    assert(!g.Due(1000, false));
    assert(g.Due(1000, true));  // continuous mode overrides audio deferral
    assert(g.Due(1000 + G435Acb::kBusyRecheckMs, false));
    g.Done(2000, true);
    assert(!g.Due(2000 + G435Acb::kIntervalMs - 1, true));
    assert(g.Due(2000 + G435Acb::kIntervalMs, true));

    G435Acb::Gate gNew;
    gNew.Seen(5000, true);
    assert(!gNew.Due(5000 + G435Acb::kSettleMs - 1, true));
    assert(gNew.Due(5000 + G435Acb::kSettleMs, true));

    G435Acb::ChargeInference ci;
    assert(!ci.Observe(3800, 0));
    assert(ci.Observe(3835, 10000));   // +35 mV -> charging
    assert(ci.Observe(3830, 20000));   // -5 mV below peak -> still charging
    assert(!ci.Observe(3815, 30000));  // -20 mV below peak -> stopped
}

void TestDevicePrefsPersistence() {
    char tmpl[] = "/tmp/bh-g435-test-XXXXXX";
    char* dir = ::mkdtemp(tmpl);
    assert(dir != nullptr);
    ::setenv("HUBBAT_DATA_DIR", dir, 1);
    macos_prefs::ResetForTests();

    device_prefs::Load();
    assert(device_prefs::GetG435Monitoring() == device_prefs::G435Monitoring::Unset);
    assert(!device_prefs::G435ReadDuringAudio());

    device_prefs::SetG435ReadDuringAudio(true);
    device_prefs::Save();
    macos_prefs::ResetForTests();
    device_prefs::Load();
    assert(device_prefs::GetG435Monitoring() == device_prefs::G435Monitoring::Continuous);
    assert(device_prefs::G435ReadDuringAudio());

    device_prefs::SetG435ReadDuringAudio(false);
    device_prefs::Save();
    macos_prefs::ResetForTests();
    device_prefs::Load();
    assert(device_prefs::GetG435Monitoring() == device_prefs::G435Monitoring::Quiet);
    assert(!device_prefs::G435ReadDuringAudio());

    std::string plistPath = std::string(dir) + "/hubbat/prefs.plist";
    ::unlink(plistPath.c_str());
    ::rmdir((std::string(dir) + "/hubbat").c_str());
    ::rmdir(dir);
    ::unsetenv("HUBBAT_DATA_DIR");
    macos_prefs::ResetForTests();
}

}  // namespace

int main() {
    TestFramingAndParsers();
    TestGateAndChargeInference();
    TestDevicePrefsPersistence();
    std::printf("logitech_g435_0acb_test: PASS\n");
    return 0;
}
