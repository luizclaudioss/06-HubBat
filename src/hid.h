#pragma once
// Thin macOS IOKit HID layer shared by all drivers.
//
// Report buffers follow hidapi conventions:
//  * Write/SetFeature: data[0] is the report ID (0 when the device does not number its reports);
//    the buffer is zero-padded to the report length.
//  * Read: a leading 0 report ID is stripped, so data[0] is the first payload byte for
//    unnumbered reports and the report ID for numbered ones.
#include "platform_compat.h"

#include <cstdint>
#include <initializer_list>
#include <string>
#include <vector>

#include "devices.h"

struct HIDP_CAPS {
    USHORT UsagePage = 0, Usage = 0;
    USHORT InputReportByteLength = 0;
    USHORT OutputReportByteLength = 0;
    USHORT FeatureReportByteLength = 0;
};

struct HidColl {
    std::wstring path;
    std::wstring product;
    uint64_t registryId = 0;  // IORegistry entry ID for O(1) IOKit lookup
    USHORT vid = 0, pid = 0, version = 0;
    int iface = -1;  // USB interface number, -1 when unknown or Bluetooth
    HIDP_CAPS caps{};
    USHORT page() const { return caps.UsagePage; }
    USHORT usage() const { return caps.Usage; }
    USHORT inLen() const { return caps.InputReportByteLength; }
    USHORT outLen() const { return caps.OutputReportByteLength; }
    USHORT featLen() const { return caps.FeatureReportByteLength; }
};

std::vector<HidColl> EnumHid();

class HidDev {
public:
    HidDev() = default;
    ~HidDev() { Close(); }
    HidDev(const HidDev&) = delete;
    HidDev& operator=(const HidDev&) = delete;

    bool Open(const HidColl& c);
    bool OpenReadOnly(const HidColl& c);
    bool OpenFeatureOnly(const HidColl& c);
    void Close();
    bool ok() const { return impl_ != nullptr || fd_ >= 0; }
    const HidColl& coll() const { return c_; }

    bool Write(const std::vector<BYTE>& data, int timeoutMs = 500);
    bool Write(std::initializer_list<BYTE> data, int timeoutMs = 500) { return Write(std::vector<BYTE>(data), timeoutMs); }
    int WriteAndRead(const std::vector<BYTE>& data, std::vector<BYTE>& buf, int timeoutMs,
                     bool* writeSucceeded = nullptr);
    int Read(std::vector<BYTE>& buf, int timeoutMs);
    int SetOutputAndRead(const std::vector<BYTE>& data, std::vector<BYTE>& buf, int timeoutMs);
    void Flush();

    bool SetFeature(const std::vector<BYTE>& data);
    bool GetFeature(BYTE reportId, std::vector<BYTE>& out);  // out[0] = report ID
    bool GetFeatureByte(BYTE reportId, BYTE& value);  // numbered 2-byte report on a read handle
    bool GetInputReport(BYTE reportId, std::vector<BYTE>& out);  // current input report; out[0] = report ID

private:
    int fd_ = -1;          // used by unit-test mocks
    void* impl_ = nullptr; // opaque MacHidSession* owned by hid_macos.mm
    HidColl c_;
};

std::wstring HidProduct(const HidColl& c);
std::wstring Hex4(USHORT v);
int Clamp100(int v);
int MapTo100(int v, int lo, int hi);  // linear map lo..hi -> 0..100, clamped
// Piecewise-linear interpolation through (mv[i], pct[i]); tables sorted by descending voltage.
int Interpolate(int mv, const int* mvTable, const int* pctTable, int n);
DeviceKind GuessKind(const std::wstring& name);
// Device type from the top-level collections a device exposes (mouse > gamepad > keyboard).
DeviceKind KindFromCollections(const std::vector<HidColl>& all, USHORT vid, USHORT pid);
std::wstring HidContainer(const std::wstring& path);
std::wstring DumpMacosExtras();
