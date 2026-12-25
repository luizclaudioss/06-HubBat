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

}  // namespace

int main() {
    TestSelectBestTransport();
    TestShouldPollAndFreshness();
    TestDeviceClassAndStatusMapping();
    std::printf("macos_ios_battery_test: PASS\n");
    return 0;
}
