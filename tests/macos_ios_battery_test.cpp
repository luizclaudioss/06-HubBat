// Unit tests for pure iOS (iPhone / iPad) battery model & polling policy (src/macos/ios_battery_model.h).
#include "../src/macos/ios_battery_model.h"

#include <cassert>
#include <cstdio>
#include <vector>

namespace {

void TestSelectBestTransport() {
    using namespace ios_battery;
    std::vector<RawDevice> raw = {
        { "", Transport::Usb },
        { "u-unknown", Transport::Unknown },
        { "u-both", Transport::Wifi },
        { "u-both", Transport::Usb },
        { "u-wifi-only", Transport::Wifi },
        { "u-usb-only", Transport::Usb },
        { "u-both", Transport::Wifi },  // must not downgrade USB -> Wi-Fi
    };
    auto out = SelectBestTransport(raw);
    assert(out.size() == 3);
    assert(out[0].udid == "u-both" && out[0].transport == Transport::Usb);
    assert(out[1].udid == "u-usb-only" && out[1].transport == Transport::Usb);
    assert(out[2].udid == "u-wifi-only" && out[2].transport == Transport::Wifi);
}

void TestShouldPollAndFreshness() {
    using namespace ios_battery;
    // Immediate first poll for both transports.
    assert(ShouldPoll(1000, 0, 0, Transport::Usb));
    assert(ShouldPoll(1000, 0, 0, Transport::Wifi));
    assert(!ShouldPoll(1000, 0, 0, Transport::Unknown));

    // USB cadence: 30s on both success and failure.
    assert(!ShouldPoll(1000 + kUsbPollIntervalMs - 1, 1000, 1000, Transport::Usb));
    assert(ShouldPoll(1000 + kUsbPollIntervalMs, 1000, 1000, Transport::Usb));
    assert(!ShouldPoll(1000 + kUsbPollIntervalMs - 1, 1000, 0, Transport::Usb));
    assert(ShouldPoll(1000 + kUsbPollIntervalMs, 1000, 0, Transport::Usb));

    // Wi-Fi cadence: 90s after success, 120s backoff after failure.
    assert(!ShouldPoll(1000 + kWifiPollOkIntervalMs - 1, 1000, 1000, Transport::Wifi));
    assert(ShouldPoll(1000 + kWifiPollOkIntervalMs, 1000, 1000, Transport::Wifi));
    assert(!ShouldPoll(1000 + kWifiPollFailBackoffMs - 1, 1000, 0, Transport::Wifi));
    assert(ShouldPoll(1000 + kWifiPollFailBackoffMs, 1000, 0, Transport::Wifi));

    // Freshness windows.
    assert(!IsFresh(5000, 0, Transport::Usb));
    assert(IsFresh(1000 + kUsbFreshMs - 1, 1000, Transport::Usb));
    assert(!IsFresh(1000 + kUsbFreshMs, 1000, Transport::Usb));
    assert(IsFresh(1000 + kWifiFreshMs - 1, 1000, Transport::Wifi));
    assert(!IsFresh(1000 + kWifiFreshMs, 1000, Transport::Wifi));
}

void TestDeviceClassAndStatusMapping() {
    using namespace ios_battery;
    assert(IsSupportedDeviceClass(L"iPhone"));
    assert(IsSupportedDeviceClass(L"ipad"));
    assert(IsSupportedDeviceClass(L"iPod"));
    assert(IsSupportedDeviceClass(L""));
    assert(!IsSupportedDeviceClass(L"AppleTV"));

    Reading usb;
    usb.udid = L"00008101-AAA";
    usb.name = L"iPhone de Luiz";
    usb.deviceClass = L"iPhone";
    usb.transport = Transport::Usb;
    usb.percent = 84;
    usb.charging = true;
    DeviceStatus su = ToDeviceStatus(usb);
    assert(su.key == L"ios:00008101-AAA");
    assert(su.name == L"iPhone de Luiz");
    assert(su.kind == DeviceKind::Phone);
    assert(su.vid == 0x05AC);
    assert(su.via == L"USB cable");
    assert(su.percent == 84);
    assert(su.charging && !su.full);
    assert(su.connected);
    assert(su.graceSec == 120);

    Reading wifi;
    wifi.udid = L"00008101-BBB";
    wifi.deviceClass = L"iPad";
    wifi.transport = Transport::Wifi;
    wifi.percent = 105;  // clamped to 100
    wifi.fullyCharged = true;
    DeviceStatus sw = ToDeviceStatus(wifi);
    assert(sw.name == L"iPad");
    assert(sw.via == L"Wi-Fi");
    assert(sw.percent == 100);
    assert(sw.charging && sw.full);
    assert(sw.graceSec == 1800);

    Reading fallback;
    fallback.udid = L"00008101-CCC";
    fallback.transport = Transport::Usb;
    fallback.percent = 50;
    assert(ToDeviceStatus(fallback).name == L"iPhone");
}

void TestCrossSubnetHelpers() {
    using namespace ios_battery;
    assert(IsPrivateIpv4HostOrder(0xC0A80101U));   // 192.168.1.1
    assert(IsPrivateIpv4HostOrder(0xC0A81F01U));   // 192.168.31.1
    assert(IsPrivateIpv4HostOrder(0x0A000001U));   // 10.0.0.1
    assert(IsPrivateIpv4HostOrder(0xAC100001U));   // 172.16.0.1
    assert(IsPrivateIpv4HostOrder(0xAC1FFFFEU));   // 172.31.255.254
    assert(!IsPrivateIpv4HostOrder(0xAC200001U));  // 172.32.0.1
    assert(!IsPrivateIpv4HostOrder(0x08080808U));  // 8.8.8.8
    assert(!IsPrivateIpv4HostOrder(0x64400001U));  // 100.64.0.1 (CGNAT)

    assert(Subnet24Prefix(0xC0A80101U) == "192.168.1.");
    assert(Subnet24Prefix(0xC0A81FABU) == "192.168.31.");

    assert(ShouldRunCrossSubnetScan(1000, 0));
    assert(ShouldRunCrossSubnetScan(500, 1000));
    assert(!ShouldRunCrossSubnetScan(1000 + kCrossSubnetScanCooldownMs - 1, 1000));
    assert(ShouldRunCrossSubnetScan(1000 + kCrossSubnetScanCooldownMs, 1000));

    auto udids = ExtractKnownIosUdids({
        L"ios:00008120-001241401107C01E",
        L"logi:unit:1234",
        L"ios:00008120-001241401107C01E",  // duplicate
        L"ios:",
        L"ios:bad udid!",
        L"ios:00008101-000448D23A2BA01E",
    });
    assert(udids.size() == 2);
    assert(udids[0] == "00008101-000448D23A2BA01E");
    assert(udids[1] == "00008120-001241401107C01E");

    // Synthetic PKCS#8 wrapping a fake PKCS#1 payload {0x30, 0x03, 0x02, 0x01, 0x00}
    const std::vector<uint8_t> inner = { 0x30, 0x03, 0x02, 0x01, 0x00 };
    const std::vector<uint8_t> pkcs8 = {
        0x30, 0x0E,              // SEQUENCE len 14
        0x02, 0x01, 0x00,        // version INTEGER 0
        0x30, 0x02, 0x05, 0x00,  // AlgorithmIdentifier SEQUENCE { NULL }
        0x04, 0x05,              // OCTET STRING len 5
        0x30, 0x03, 0x02, 0x01, 0x00,
    };
    assert(UnwrapPkcs8ToPkcs1(pkcs8) == inner);
    assert(UnwrapPkcs8ToPkcs1(inner) == inner);
    const std::vector<uint8_t> truncated = { 0x30, 0x05, 0x02 };
    assert(UnwrapPkcs8ToPkcs1(truncated) == truncated);
}

}  // namespace

int main() {
    TestSelectBestTransport();
    TestShouldPollAndFreshness();
    TestDeviceClassAndStatusMapping();
    TestCrossSubnetHelpers();
    std::printf("macos_ios_battery_test: PASS\n");
    return 0;
}
