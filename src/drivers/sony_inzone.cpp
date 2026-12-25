// Sony INZONE headsets, all speaking the Sony HCI command layer (see sony_inzone_protocol.h):
//   H9 II (054C:0FA8), H5 (054C:0EBF) and the INZONE Buds dongle (054C:0EC2): over HID, report 02
//   (64 bytes) on the vendor collection with usage page FF04.
//   H9 / H7, first generation (054C:0E53): over the dongle's USB serial port, 460800 8N1. INZONE
//   Hub keeps that port open while it runs, so the headset is only read while INZONE Hub is closed;
//   in between the last level stays on screen, dimmed, for up to an hour.
// Battery = event 04, type 01 (GET) to the headset (addr 0x41).
//   Headsets: reply payload [charging][percent], percent FF = headset off.
//   Buds:     reply payload [status][percent] for the left bud, right bud, then case; percent FF =
//             bud is in the case. With both buds in the case the dongle does not respond. No
//             charging flag.
// Protocol from github.com/Sapd/reference protocol (sony_inzone_protocol.hpp, sony_inzone_buds.hpp)
// and INZONE Hub 1.0.20 (serial transport of the first-generation dongle).
// Buds reply layout and left-first order from github.com/kinako19/inzone-buds-battery-tray and
// github.com/takamachi66/inzone-buds-battery-tray (docs/protocol*.md).
#include "drivers.h"
#include "sony_inzone_protocol.h"

#include <algorithm>
#include <cwctype>
#include <string>

namespace {

using SonyHci::Event;

// HID input report: [02][packet length][packet].
bool ParseEvent(const std::vector<BYTE>& b, Event& e) {
    if (b.size() < 15 || b[0] != 0x02) return false;
    int len = b[1];
    if (len < 12 || len > 62 || (int)b.size() < len + 2) return false;
    return SonyHci::ParseEvent(b.data() + 2, len, e);
}

USHORT NextTid() {
    static USHORT tid = 1;
    if (++tid <= 1) tid = 2;  // tid 1 is used by the dongle's own notifications
    return tid;
}

bool IsBatteryReply(const Event& e, USHORT tid, size_t minPayload) {
    if (e.id != SonyHci::kBatteryInfo || e.tid != tid || e.payload.size() < minPayload) return false;
    return e.type == SonyHci::kRet || e.type == SonyHci::kNotifyActive;  // RET or active notification
}

enum class Reply { Ok, NoReply, Failed };

// NoReply/Failed are identical for headset
// For buds, NoReply can imply both buds are in the case
Reply GetBattery(HidDev& d, size_t minPayload, std::vector<BYTE>& payload) {
    USHORT tid = NextTid();
    std::vector<BYTE> req(64, 0);
    std::vector<BYTE> packet = SonyHci::BatteryGet(tid);
    req[0] = 0x02;
    req[1] = (BYTE)packet.size();
    std::copy(packet.begin(), packet.end(), req.begin() + 2);
    d.Flush();
    if (!d.Write(req)) return Reply::Failed;
    ULONGLONG end = GetTickCount64() + 1500;
    std::vector<BYTE> r;
    while ((LONGLONG)end - (LONGLONG)GetTickCount64() > 0) {
        int left = (int)((LONGLONG)end - (LONGLONG)GetTickCount64());
        if (d.Read(r, left) < 15) return Reply::NoReply;
        Event e;
        if (!ParseEvent(r, e) || !IsBatteryReply(e, tid, minPayload)) continue;
        payload = std::move(e.payload);
        return Reply::Ok;
    }
    return Reply::NoReply;
}

int Level(BYTE value) { return value <= 100 ? value : -1; }

std::wstring Pct(int value) { return value >= 0 ? std::to_wstring(value) + L"%" : L"-"; }

// Headset battery reply [charging][percent] -> status; percent FF = headset off.
void SetHeadsetBattery(DeviceStatus& s, const std::vector<BYTE>& p) {
    bool offline = p[1] == 0xFF;
    s.connected = !offline;
    s.percent = offline ? -1 : (p[1] <= 100 ? p[1] : -1);
    s.charging = p[0] != 0;
}

}  // namespace

// Overridden by src/macos/serial_macos.mm in the macOS app; weak fallback keeps standalone
// unit/protocol tests linking sony_inzone.cpp without serial_macos.mm clean.
__attribute__((weak)) void PollSonyInzoneSerial(PollContext&) {}

void PollSonyInzone(PollContext& ctx) {
    // minPayload: headsets reply [charging][percent];
    // buds reply 3x [status][percent] for both buds + case.
    struct Model { USHORT pid; const wchar_t* name; bool buds; size_t minPayload; };
    for (const Model& m : { Model{ 0x0FA8, L"Sony INZONE H9 II", false, 2 },
                            Model{ 0x0EBF, L"Sony INZONE H5", false, 2 },
                            Model{ 0x0EC2, L"Sony INZONE Buds", true, 6 } }) {
        if (ctx.IsClaimed(0x054C, m.pid)) continue;
        auto status = [&] {
            DeviceStatus s;
            s.key = L"inzone:" + Hex4(m.pid);
            s.name = m.name;
            s.kind = DeviceKind::Headset;
            s.via = L"2.4 GHz receiver";
            return s;
        };
        bool added = false, noReply = false;
        auto filter = [](const HidColl& c) { return c.page() == 0xFF04 && c.outLen() >= 64; };
        for (const HidColl* c : ctx.Find(0x054C, m.pid, filter)) {
            HidDev d;
            if (!d.Open(*c)) continue;
            std::vector<BYTE> p;
            Reply reply = GetBattery(d, m.minPayload, p);
            if (reply == Reply::NoReply) noReply = true;
            if (reply != Reply::Ok) continue;
            DeviceStatus s = status();
            if (m.buds) {
                int left = Level(p[1]);
                int right = Level(p[3]);
                int caseLevel = Level(p[5]);
                s.percent = left < 0 || right < 0 ? std::max(left, right) : std::min(left, right);
                s.connected = s.percent >= 0;
                if (s.connected) {
                    s.detail = L"L " + Pct(left) + L", R " + Pct(right);
                    if (caseLevel >= 0) s.detail += L", case " + Pct(caseLevel);
                }
            } else {
                SetHeadsetBattery(s, p);
            }
            ctx.Add(s, 0x054C, m.pid);
            added = true;
            break;
        }
        // Buds: the dongle took the request but no collection answered, which is what it does with both
        // buds in the case. Add them as not connected (hidden) rather than treating the dongle as missing.
        if (m.buds && noReply && !added) {
            DeviceStatus s = status();
            s.connected = false;
            ctx.Add(s, 0x054C, m.pid);
        }
    }

    // First-generation H9 / H7: same packets over the dongle's USB serial port (src/macos/serial_macos.mm).
    if (!ctx.IsClaimed(0x054C, 0x0E53)) {
        PollSonyInzoneSerial(ctx);
    }
}
