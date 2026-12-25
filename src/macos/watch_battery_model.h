#pragma once
// Pure C++17 model, JSON payload parser, link-state machine, and TSV store
// serialization for paired Apple Watch battery monitoring on macOS.
// Kept independent of Objective-C / Foundation / AppKit so standalone unit tests run cleanly.

#include "../devices.h"
#include "../platform_compat.h"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <string>
#include <vector>

namespace watch_battery {

constexpr size_t kMaxWatchJsonBytes = 16384;
constexpr size_t kMaxWatchIdLength = 64;

enum class WatchSource : int {
    None = 0,
    CompanionSync = 1,
    MobileDevice = 2,
};

enum class WatchLinkState : int {
    Unpaired = 0,
    WaitingForUpdate = 1,
    Connected = 2,
    WatchDisconnected = 3,
    CompanionUnreachable = 4,
    Stale = 5,
};

struct WatchConfig {
    bool enabled = false;
    uint16_t port = 49321;
    bool allowLan = true;
    std::string token;
    uint64_t staleAfterMs = 15ULL * 60 * 1000;
    uint64_t disconnectAfterMs = 45ULL * 60 * 1000;
};

struct WatchPayload {
    std::string watchId = "primary";
    std::wstring watchName = L"Apple Watch";
    bool watchNameExplicit = true;
    std::wstring model;
    std::wstring companionName;
    int percent = -1;
    bool charging = false;
    bool full = false;
    bool watchConnected = true;
    bool paired = true;
    int64_t reportedAtEpoch = 0;
};

struct WatchRecord {
    std::string watchId;
    std::wstring watchName;
    std::wstring model;
    std::wstring companionName;
    WatchSource source = WatchSource::None;
    int percent = -1;
    int lastKnownPercent = -1;
    bool charging = false;
    bool full = false;
    bool watchConnected = false;
    bool paired = true;
    uint64_t lastUpdateMs = 0;
    int64_t lastUpdateEpoch = 0;
    bool mobileDeviceWatchDetected = false;
    std::wstring mobileDeviceWatchName;
    uint64_t lastMobileDeviceHintMs = 0;
};

inline std::string SanitizeWatchId(const std::string& raw) {
    std::string out;
    out.reserve(std::min(raw.size(), kMaxWatchIdLength));
    for (unsigned char ch : raw) {
        const bool ok = (ch >= 'A' && ch <= 'Z') ||
                        (ch >= 'a' && ch <= 'z') ||
                        (ch >= '0' && ch <= '9') ||
                        ch == '.' || ch == '_' || ch == '-';
        if (ok) {
            out.push_back(static_cast<char>(ch));
            if (out.size() >= kMaxWatchIdLength) break;
        }
    }
    if (out.empty()) return "primary";
    return out;
}

inline bool ConstantTimeTokenEquals(const std::string& a, const std::string& b) {
    if (a.empty() || b.empty()) return false;
    const size_t maxLen = std::max(a.size(), b.size());
    volatile unsigned char diff = (a.size() == b.size()) ? 0 : 1;
    for (size_t i = 0; i < maxLen; ++i) {
        const unsigned char ca = (i < a.size()) ? static_cast<unsigned char>(a[i]) : 0;
        const unsigned char cb = (i < b.size()) ? static_cast<unsigned char>(b[i]) : 0;
        diff = static_cast<unsigned char>(diff | (ca ^ cb));
    }
    return diff == 0;
}

namespace detail {

inline bool IsJsonWs(char c) {
    return c == ' ' || c == '\t' || c == '\r' || c == '\n';
}

inline int HexDigitValue(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return 10 + (c - 'a');
    if (c >= 'A' && c <= 'F') return 10 + (c - 'A');
    return -1;
}

inline void AppendUtf8CodePoint(uint32_t cp, std::string& out) {
    if (cp < 0x80U) {
        out.push_back(static_cast<char>(cp));
    } else if (cp < 0x800U) {
        out.push_back(static_cast<char>(0xC0U | (cp >> 6)));
        out.push_back(static_cast<char>(0x80U | (cp & 0x3FU)));
    } else if (cp < 0x10000U) {
        out.push_back(static_cast<char>(0xE0U | (cp >> 12)));
        out.push_back(static_cast<char>(0x80U | ((cp >> 6) & 0x3FU)));
        out.push_back(static_cast<char>(0x80U | (cp & 0x3FU)));
    } else if (cp < 0x110000U) {
        out.push_back(static_cast<char>(0xF0U | (cp >> 18)));
        out.push_back(static_cast<char>(0x80U | ((cp >> 12) & 0x3FU)));
        out.push_back(static_cast<char>(0x80U | ((cp >> 6) & 0x3FU)));
        out.push_back(static_cast<char>(0x80U | (cp & 0x3FU)));
    } else {
        out.push_back(static_cast<char>(0xEF));
        out.push_back(static_cast<char>(0xBF));
        out.push_back(static_cast<char>(0xBD));
    }
}

class JsonCursor {
public:
    explicit JsonCursor(const std::string& src) : src_(src) {}

    void SkipWs() {
        while (pos_ < src_.size() && IsJsonWs(src_[pos_])) ++pos_;
    }

    bool AtEnd() const { return pos_ >= src_.size(); }
    char Peek() const { return pos_ < src_.size() ? src_[pos_] : '\0'; }

    bool Consume(char expected) {
        if (pos_ < src_.size() && src_[pos_] == expected) {
            ++pos_;
            return true;
        }
        return false;
    }

    bool ParseHex4(uint32_t& out) {
        if (pos_ + 4 > src_.size()) return false;
        uint32_t v = 0;
        for (int i = 0; i < 4; ++i) {
            int d = HexDigitValue(src_[pos_ + static_cast<size_t>(i)]);
            if (d < 0) return false;
            v = (v << 4) | static_cast<uint32_t>(d);
        }
        pos_ += 4;
        out = v;
        return true;
    }

    bool ParseString(std::string& out, std::string& err) {
        out.clear();
        if (!Consume('"')) {
            err = "expected string";
            return false;
        }
        while (pos_ < src_.size()) {
            const unsigned char c = static_cast<unsigned char>(src_[pos_++]);
            if (c == '"') return true;
            if (c < 0x20) {
                err = "unescaped control character in string";
                return false;
            }
            if (c == '\\') {
                if (pos_ >= src_.size()) {
                    err = "unterminated escape sequence";
                    return false;
                }
                const char esc = src_[pos_++];
                switch (esc) {
                    case '"':  out.push_back('"'); break;
                    case '\\': out.push_back('\\'); break;
                    case '/':  out.push_back('/'); break;
                    case 'b':  out.push_back('\b'); break;
                    case 'f':  out.push_back('\f'); break;
                    case 'n':  out.push_back('\n'); break;
                    case 'r':  out.push_back('\r'); break;
                    case 't':  out.push_back('\t'); break;
                    case 'u': {
                        uint32_t cp = 0;
                        if (!ParseHex4(cp)) {
                            err = "invalid \\uXXXX escape";
                            return false;
                        }
                        if (cp >= 0xD800U && cp <= 0xDBFFU) {
                            if (pos_ + 2 > src_.size() || src_[pos_] != '\\' || src_[pos_ + 1] != 'u') {
                                err = "unpaired high surrogate in \\uXXXX escape";
                                return false;
                            }
                            pos_ += 2;
                            uint32_t low = 0;
                            if (!ParseHex4(low) || low < 0xDC00U || low > 0xDFFFU) {
                                err = "invalid low surrogate in \\uXXXX escape";
                                return false;
                            }
                            cp = 0x10000U + (((cp - 0xD800U) << 10) | (low - 0xDC00U));
                        } else if (cp >= 0xDC00U && cp <= 0xDFFFU) {
                            err = "unexpected low surrogate in \\uXXXX escape";
                            return false;
                        }
                        AppendUtf8CodePoint(cp, out);
                        break;
                    }
                    default:
                        err = "invalid escape sequence";
                        return false;
                }
            } else {
                out.push_back(static_cast<char>(c));
            }
        }
        err = "unterminated string";
        return false;
    }

    // Locale-independent JSON number parser.
    bool ParseNumberToken(std::string& rawToken, bool& isPureInt, int64_t& intVal, double& dblVal, std::string& err) {
        const size_t start = pos_;
        bool neg = false;
        if (pos_ < src_.size() && src_[pos_] == '-') {
            neg = true;
            ++pos_;
        }
        if (pos_ >= src_.size()) {
            err = "invalid number";
            return false;
        }
        if (src_[pos_] == '0') {
            ++pos_;
            if (pos_ < src_.size() && std::isdigit(static_cast<unsigned char>(src_[pos_]))) {
                err = "leading zero in number";
                return false;
            }
        } else if (src_[pos_] >= '1' && src_[pos_] <= '9') {
            while (pos_ < src_.size() && std::isdigit(static_cast<unsigned char>(src_[pos_]))) ++pos_;
        } else {
            err = "invalid number";
            return false;
        }

        bool hasDot = false;
        if (pos_ < src_.size() && src_[pos_] == '.') {
            hasDot = true;
            ++pos_;
            if (pos_ >= src_.size() || !std::isdigit(static_cast<unsigned char>(src_[pos_]))) {
                err = "invalid fraction in number";
                return false;
            }
            while (pos_ < src_.size() && std::isdigit(static_cast<unsigned char>(src_[pos_]))) ++pos_;
        }

        bool hasExp = false;
        if (pos_ < src_.size() && (src_[pos_] == 'e' || src_[pos_] == 'E')) {
            hasExp = true;
            ++pos_;
            if (pos_ < src_.size() && (src_[pos_] == '+' || src_[pos_] == '-')) ++pos_;
            if (pos_ >= src_.size() || !std::isdigit(static_cast<unsigned char>(src_[pos_]))) {
                err = "invalid exponent in number";
                return false;
            }
            while (pos_ < src_.size() && std::isdigit(static_cast<unsigned char>(src_[pos_]))) ++pos_;
        }

        rawToken = src_.substr(start, pos_ - start);
        isPureInt = !hasDot && !hasExp;

        // Parse numeric value in a locale-independent way.
        size_t idx = 0;
        if (rawToken[idx] == '-') ++idx;
        double mant = 0.0;
        uint64_t uacc = 0;
        bool uoverflow = false;
        while (idx < rawToken.size() && std::isdigit(static_cast<unsigned char>(rawToken[idx]))) {
            const uint64_t d = static_cast<uint64_t>(rawToken[idx] - '0');
            mant = mant * 10.0 + static_cast<double>(d);
            if (!uoverflow) {
                const uint64_t limit = neg ? 9223372036854775808ULL : 9223372036854775807ULL;
                if (uacc > (limit - d) / 10ULL) {
                    uoverflow = true;
                } else {
                    uacc = uacc * 10ULL + d;
                }
            }
            ++idx;
        }
        if (idx < rawToken.size() && rawToken[idx] == '.') {
            ++idx;
            double place = 0.1;
            while (idx < rawToken.size() && std::isdigit(static_cast<unsigned char>(rawToken[idx]))) {
                mant += static_cast<double>(rawToken[idx] - '0') * place;
                place *= 0.1;
                ++idx;
            }
        }
        int expVal = 0;
        bool expNeg = false;
        bool expOverflow = false;
        if (idx < rawToken.size() && (rawToken[idx] == 'e' || rawToken[idx] == 'E')) {
            ++idx;
            if (idx < rawToken.size() && (rawToken[idx] == '+' || rawToken[idx] == '-')) {
                expNeg = (rawToken[idx] == '-');
                ++idx;
            }
            while (idx < rawToken.size() && std::isdigit(static_cast<unsigned char>(rawToken[idx]))) {
                if (expVal < 10000) expVal = expVal * 10 + (rawToken[idx] - '0');
                else expOverflow = true;
                ++idx;
            }
        }

        if (isPureInt) {
            if (uoverflow) {
                err = "integer overflow";
                return false;
            }
            if (neg) {
                intVal = (uacc == 9223372036854775808ULL)
                    ? INT64_MIN
                    : -static_cast<int64_t>(uacc);
            } else {
                intVal = static_cast<int64_t>(uacc);
            }
        } else {
            intVal = 0;
        }

        if (expOverflow) {
            dblVal = expNeg ? 0.0 : (neg ? -INFINITY : INFINITY);
        } else {
            const int signedExp = expNeg ? -expVal : expVal;
            dblVal = mant * std::pow(10.0, signedExp);
            if (neg) dblVal = -dblVal;
        }
        return true;
    }

    bool ParseLiteral(const char* lit, size_t len) {
        if (pos_ + len <= src_.size() && src_.compare(pos_, len, lit) == 0) {
            pos_ += len;
            return true;
        }
        return false;
    }

    bool SkipValue(int depth, std::string& err) {
        if (depth > 32) {
            err = "json nesting too deep";
            return false;
        }
        SkipWs();
        if (AtEnd()) {
            err = "unexpected end of json";
            return false;
        }
        const char c = Peek();
        if (c == '"') {
            std::string tmp;
            return ParseString(tmp, err);
        }
        if (c == '{') {
            ++pos_;
            SkipWs();
            if (Consume('}')) return true;
            while (true) {
                SkipWs();
                std::string key;
                if (!ParseString(key, err)) return false;
                SkipWs();
                if (!Consume(':')) {
                    err = "expected ':' in object";
                    return false;
                }
                if (!SkipValue(depth + 1, err)) return false;
                SkipWs();
                if (Consume('}')) return true;
                if (!Consume(',')) {
                    err = "expected ',' or '}' in object";
                    return false;
                }
            }
        }
        if (c == '[') {
            ++pos_;
            SkipWs();
            if (Consume(']')) return true;
            while (true) {
                if (!SkipValue(depth + 1, err)) return false;
                SkipWs();
                if (Consume(']')) return true;
                if (!Consume(',')) {
                    err = "expected ',' or ']' in array";
                    return false;
                }
            }
        }
        if (c == 't') {
            if (!ParseLiteral("true", 4)) {
                err = "invalid literal";
                return false;
            }
            return true;
        }
        if (c == 'f') {
            if (!ParseLiteral("false", 5)) {
                err = "invalid literal";
                return false;
            }
            return true;
        }
        if (c == 'n') {
            if (!ParseLiteral("null", 4)) {
                err = "invalid literal";
                return false;
            }
            return true;
        }
        if (c == '-' || (c >= '0' && c <= '9')) {
            std::string raw;
            bool isInt = false;
            int64_t iv = 0;
            double dv = 0.0;
            return ParseNumberToken(raw, isInt, iv, dv, err);
        }
        err = "unexpected token in json";
        return false;
    }

private:
    const std::string& src_;
    size_t pos_ = 0;
};

inline bool ParsePercentFromNumeric(bool isPureInt, int64_t intVal, double dblVal, int& outPercent, std::string& err) {
    if (isPureInt) {
        if (intVal < -1 || intVal > 100) {
            err = "percent out of range (-1..100)";
            return false;
        }
        outPercent = static_cast<int>(intVal);
        return true;
    }
    if (!std::isfinite(dblVal) || std::floor(dblVal) != dblVal) {
        err = "percent must be an integer";
        return false;
    }
    if (dblVal < -1.0 || dblVal > 100.0) {
        err = "percent out of range (-1..100)";
        return false;
    }
    outPercent = static_cast<int>(std::llround(dblVal));
    return true;
}

inline bool ParsePercentFromString(const std::string& s, int& outPercent, std::string& err) {
    size_t begin = 0;
    size_t end = s.size();
    while (begin < end && IsJsonWs(s[begin])) ++begin;
    while (end > begin && IsJsonWs(s[end - 1])) --end;
    if (begin >= end) {
        err = "empty percent string";
        return false;
    }
    const std::string trimmed = s.substr(begin, end - begin);
    JsonCursor cur(trimmed);
    std::string raw;
    bool isInt = false;
    int64_t iv = 0;
    double dv = 0.0;
    std::string numErr;
    if (!cur.ParseNumberToken(raw, isInt, iv, dv, numErr) || !cur.AtEnd()) {
        err = "percent string is not a valid integer";
        return false;
    }
    return ParsePercentFromNumeric(isInt, iv, dv, outPercent, err);
}

inline std::string HexEncodeUtf8(const std::string& bytes) {
    static constexpr char kHex[] = "0123456789abcdef";
    std::string out;
    out.reserve(bytes.size() * 2);
    for (unsigned char b : bytes) {
        out.push_back(kHex[(b >> 4) & 0x0F]);
        out.push_back(kHex[b & 0x0F]);
    }
    return out;
}

inline bool HexDecodeUtf8(const std::string& hex, std::string& out) {
    out.clear();
    if (hex.size() % 2 != 0) return false;
    out.reserve(hex.size() / 2);
    for (size_t i = 0; i < hex.size(); i += 2) {
        int hi = HexDigitValue(hex[i]);
        int lo = HexDigitValue(hex[i + 1]);
        if (hi < 0 || lo < 0) return false;
        out.push_back(static_cast<char>((hi << 4) | lo));
    }
    return true;
}

inline std::vector<std::string> SplitTabs(const std::string& line) {
    std::vector<std::string> cols;
    size_t start = 0;
    while (true) {
        size_t tab = line.find('\t', start);
        if (tab == std::string::npos) {
            cols.push_back(line.substr(start));
            break;
        }
        cols.push_back(line.substr(start, tab - start));
        start = tab + 1;
    }
    return cols;
}

inline bool ParseSignedInt64(const std::string& s, int64_t& out) {
    if (s.empty()) return false;
    size_t i = 0;
    bool neg = false;
    if (s[i] == '-') {
        neg = true;
        ++i;
    }
    if (i >= s.size()) return false;
    uint64_t acc = 0;
    const uint64_t limit = neg ? 9223372036854775808ULL : 9223372036854775807ULL;
    for (; i < s.size(); ++i) {
        if (s[i] < '0' || s[i] > '9') return false;
        uint64_t d = static_cast<uint64_t>(s[i] - '0');
        if (acc > (limit - d) / 10ULL) return false;
        acc = acc * 10ULL + d;
    }
    out = neg ? (acc == 9223372036854775808ULL ? INT64_MIN : -static_cast<int64_t>(acc))
              : static_cast<int64_t>(acc);
    return true;
}

inline bool ParseUnsignedUint64(const std::string& s, uint64_t& out) {
    if (s.empty()) return false;
    uint64_t acc = 0;
    for (char c : s) {
        if (c < '0' || c > '9') return false;
        uint64_t d = static_cast<uint64_t>(c - '0');
        if (acc > (UINT64_MAX - d) / 10ULL) return false;
        acc = acc * 10ULL + d;
    }
    out = acc;
    return true;
}

}  // namespace detail

inline bool ParseWatchJsonPayload(const std::string& body,
                                  WatchPayload& outPayload,
                                  std::string& outToken,
                                  std::string* outErr = nullptr) {
    outPayload = WatchPayload{};
    outPayload.watchNameExplicit = false;
    outToken.clear();
    std::string err;
    auto fail = [&](const std::string& msg) {
        if (outErr) *outErr = msg;
        return false;
    };

    if (body.size() > kMaxWatchJsonBytes) {
        return fail("payload too large");
    }

    detail::JsonCursor cur(body);
    cur.SkipWs();
    if (!cur.Consume('{')) {
        return fail("expected json object");
    }
    cur.SkipWs();
    if (cur.Consume('}')) {
        cur.SkipWs();
        if (!cur.AtEnd()) return fail("trailing data after json object");
        return fail("missing percent");
    }

    bool hasWatchConnectedExplicit = false;
    bool hasPercentExplicit = false;

    while (true) {
        cur.SkipWs();
        std::string key;
        if (!cur.ParseString(key, err)) return fail(err);
        cur.SkipWs();
        if (!cur.Consume(':')) return fail("expected ':'");
        cur.SkipWs();
        if (cur.AtEnd()) return fail("unexpected end of json");

        const char c = cur.Peek();
        if (key == "token") {
            if (c == '"') {
                if (!cur.ParseString(outToken, err)) return fail(err);
            } else if (c == 'n') {
                if (!cur.ParseLiteral("null", 4)) return fail("invalid token");
                outToken.clear();
            } else {
                return fail("token must be a string");
            }
        } else if (key == "watchId" || key == "id") {
            if (c == '"') {
                std::string rawId;
                if (!cur.ParseString(rawId, err)) return fail(err);
                outPayload.watchId = SanitizeWatchId(rawId);
            } else if (c == 'n') {
                if (!cur.ParseLiteral("null", 4)) return fail("invalid watchId");
            } else {
                return fail("watchId must be a string");
            }
        } else if (key == "watchName" || key == "name") {
            if (c == '"') {
                std::string nameUtf8;
                if (!cur.ParseString(nameUtf8, err)) return fail(err);
                if (!nameUtf8.empty()) {
                    outPayload.watchName = Utf8ToWide(nameUtf8);
                    outPayload.watchNameExplicit = true;
                }
            } else if (c == 'n') {
                if (!cur.ParseLiteral("null", 4)) return fail("invalid watchName");
            } else {
                return fail("watchName must be a string");
            }
        } else if (key == "model") {
            if (c == '"') {
                std::string modelUtf8;
                if (!cur.ParseString(modelUtf8, err)) return fail(err);
                outPayload.model = Utf8ToWide(modelUtf8);
            } else if (c == 'n') {
                if (!cur.ParseLiteral("null", 4)) return fail("invalid model");
            } else {
                return fail("model must be a string");
            }
        } else if (key == "companionName" || key == "companion" || key == "iphone") {
            if (c == '"') {
                std::string compUtf8;
                if (!cur.ParseString(compUtf8, err)) return fail(err);
                outPayload.companionName = Utf8ToWide(compUtf8);
            } else if (c == 'n') {
                if (!cur.ParseLiteral("null", 4)) return fail("invalid companionName");
            } else {
                return fail("companionName must be a string");
            }
        } else if (key == "percent") {
            if (c == '-' || (c >= '0' && c <= '9')) {
                std::string rawNum;
                bool isInt = false;
                int64_t iv = 0;
                double dv = 0.0;
                if (!cur.ParseNumberToken(rawNum, isInt, iv, dv, err)) return fail(err);
                if (!detail::ParsePercentFromNumeric(isInt, iv, dv, outPayload.percent, err)) return fail(err);
                hasPercentExplicit = true;
            } else if (c == '"') {
                std::string pctStr;
                if (!cur.ParseString(pctStr, err)) return fail(err);
                if (!detail::ParsePercentFromString(pctStr, outPayload.percent, err)) return fail(err);
                hasPercentExplicit = true;
            } else if (c == 'n') {
                if (!cur.ParseLiteral("null", 4)) return fail("invalid percent");
                outPayload.percent = -1;
            } else {
                return fail("percent must be an integer or numeric string");
            }
        } else if (key == "charging") {
            if (cur.ParseLiteral("true", 4)) outPayload.charging = true;
            else if (cur.ParseLiteral("false", 5)) outPayload.charging = false;
            else return fail("charging must be a boolean");
        } else if (key == "full") {
            if (cur.ParseLiteral("true", 4)) outPayload.full = true;
            else if (cur.ParseLiteral("false", 5)) outPayload.full = false;
            else return fail("full must be a boolean");
        } else if (key == "watchConnected") {
            if (cur.ParseLiteral("true", 4)) outPayload.watchConnected = true;
            else if (cur.ParseLiteral("false", 5)) outPayload.watchConnected = false;
            else return fail("watchConnected must be a boolean");
            hasWatchConnectedExplicit = true;
        } else if (key == "connected") {
            bool val = true;
            if (cur.ParseLiteral("true", 4)) val = true;
            else if (cur.ParseLiteral("false", 5)) val = false;
            else return fail("connected must be a boolean");
            if (!hasWatchConnectedExplicit) outPayload.watchConnected = val;
        } else if (key == "paired") {
            if (cur.ParseLiteral("true", 4)) outPayload.paired = true;
            else if (cur.ParseLiteral("false", 5)) outPayload.paired = false;
            else return fail("paired must be a boolean");
        } else if (key == "reportedAtEpoch") {
            if (c == '-' || (c >= '0' && c <= '9')) {
                std::string rawNum;
                bool isInt = false;
                int64_t iv = 0;
                double dv = 0.0;
                if (!cur.ParseNumberToken(rawNum, isInt, iv, dv, err)) return fail(err);
                if (isInt) {
                    outPayload.reportedAtEpoch = iv;
                } else if (std::isfinite(dv) && std::floor(dv) == dv &&
                           dv >= static_cast<double>(INT64_MIN) && dv < 9223372036854775808.0) {
                    outPayload.reportedAtEpoch = static_cast<int64_t>(std::llround(dv));
                } else {
                    return fail("reportedAtEpoch must be an integer");
                }
            } else if (c == 'n') {
                if (!cur.ParseLiteral("null", 4)) return fail("invalid reportedAtEpoch");
            } else {
                return fail("reportedAtEpoch must be an integer");
            }
        } else {
            if (!cur.SkipValue(0, err)) return fail(err);
        }

        cur.SkipWs();
        if (cur.Consume('}')) break;
        if (!cur.Consume(',')) return fail("expected ',' or '}'");
    }

    cur.SkipWs();
    if (!cur.AtEnd()) return fail("trailing data after json object");

    outPayload.watchId = SanitizeWatchId(outPayload.watchId);
    if (outPayload.watchName.empty()) outPayload.watchName = L"Apple Watch";

    if (outPayload.paired && outPayload.watchConnected && (!hasPercentExplicit || outPayload.percent < 0)) {
        return fail("percent 0..100 is required when watch is paired and connected");
    }

    if (outErr) outErr->clear();
    return true;
}

inline WatchLinkState EvaluateLinkState(const WatchRecord& rec,
                                        const WatchConfig& cfg,
                                        uint64_t nowMs,
                                        int64_t nowEpoch) {
    if (!rec.paired) return WatchLinkState::Unpaired;
    if (rec.lastUpdateMs == 0 && rec.lastUpdateEpoch <= 0) return WatchLinkState::WaitingForUpdate;
    if (!rec.watchConnected) return WatchLinkState::WatchDisconnected;

    uint64_t ageMs = 0;
    if (rec.lastUpdateEpoch > 0 && nowEpoch > 0) {
        if (nowEpoch + 60 < rec.lastUpdateEpoch) return WatchLinkState::Stale;
        ageMs = (nowEpoch >= rec.lastUpdateEpoch)
            ? static_cast<uint64_t>(nowEpoch - rec.lastUpdateEpoch) * 1000ULL
            : 0ULL;
    } else {
        if (nowMs < rec.lastUpdateMs) return WatchLinkState::Stale;
        ageMs = nowMs - rec.lastUpdateMs;
    }

    if (ageMs >= cfg.disconnectAfterMs) return WatchLinkState::CompanionUnreachable;
    if (ageMs >= cfg.staleAfterMs) return WatchLinkState::Stale;
    return WatchLinkState::Connected;
}

inline void ApplyPayload(WatchRecord& rec,
                         const WatchPayload& payload,
                         WatchSource src,
                         uint64_t nowMs,
                         int64_t nowEpoch) {
    rec.watchId = SanitizeWatchId(payload.watchId);
    if (payload.watchNameExplicit && !payload.watchName.empty()) rec.watchName = payload.watchName;
    else if (rec.watchName.empty()) rec.watchName = L"Apple Watch";
    if (!payload.model.empty()) rec.model = payload.model;
    if (!payload.companionName.empty()) rec.companionName = payload.companionName;

    if (!payload.paired) {
        rec.paired = false;
        rec.watchConnected = false;
        rec.percent = -1;
        rec.lastKnownPercent = -1;
        rec.charging = false;
        rec.full = false;
    } else if (!payload.watchConnected) {
        rec.paired = true;
        rec.watchConnected = false;
        rec.percent = -1;
        rec.charging = false;
        rec.full = false;
    } else {
        rec.paired = true;
        rec.watchConnected = true;
        if (payload.percent >= 0) {
            const int pct = std::clamp(payload.percent, 0, 100);
            rec.percent = pct;
            rec.lastKnownPercent = pct;
            rec.charging = payload.charging;
            rec.full = payload.full || (payload.charging && pct >= 100);
        }
    }

    rec.source = src;
    rec.lastUpdateMs = nowMs;
    rec.lastUpdateEpoch = nowEpoch;
}

inline DeviceStatus ToDeviceStatus(const WatchRecord& rec,
                                   const WatchConfig& cfg,
                                   uint64_t nowMs,
                                   int64_t nowEpoch) {
    DeviceStatus s;
    s.key = L"watch:" + Utf8ToWide(SanitizeWatchId(rec.watchId));
    if (!rec.watchName.empty()) {
        s.name = rec.watchName;
    } else if (!rec.mobileDeviceWatchName.empty()) {
        s.name = rec.mobileDeviceWatchName;
    } else {
        s.name = L"Apple Watch";
    }
    s.kind = DeviceKind::Watch;
    s.vid = 0x05AC;
    s.graceSec = 1800;
    s.via = (rec.source == WatchSource::MobileDevice) ? L"iPhone (USB)" : L"iPhone (Companion Sync)";

    const WatchLinkState state = EvaluateLinkState(rec, cfg, nowMs, nowEpoch);
    switch (state) {
        case WatchLinkState::Connected:
            s.connected = true;
            s.asleep = false;
            s.percent = (rec.percent >= 0) ? std::clamp(rec.percent, 0, 100) : -1;
            s.charging = rec.charging;
            s.full = rec.full;
            break;
        case WatchLinkState::Stale:
            s.connected = true;
            s.asleep = true;
            s.percent = -1;
            s.charging = false;
            s.full = false;
            s.showLastBatteryOffline = true;
            break;
        case WatchLinkState::WatchDisconnected:
            s.connected = false;
            s.percent = -1;
            s.charging = false;
            s.full = false;
            s.showLastBatteryOffline = true;
            s.note = L"Watch disconnected from iPhone";
            break;
        case WatchLinkState::CompanionUnreachable:
            s.connected = false;
            s.percent = -1;
            s.charging = false;
            s.full = false;
            s.showLastBatteryOffline = true;
            s.note = L"Waiting for update from iPhone";
            break;
        case WatchLinkState::Unpaired:
            s.connected = false;
            s.percent = -1;
            s.charging = false;
            s.full = false;
            s.showLastBatteryOffline = false;
            s.note = L"No Apple Watch paired to iPhone";
            break;
        case WatchLinkState::WaitingForUpdate:
        default:
            s.connected = false;
            s.percent = -1;
            s.charging = false;
            s.full = false;
            s.showLastBatteryOffline = false;
            s.note = L"Waiting for first reading from iPhone";
            break;
    }
    return s;
}

inline std::string SerializeWatchStore(const std::vector<WatchRecord>& records) {
    std::string out = "WB_WATCH_V1\n";
    for (const auto& r : records) {
        out += detail::HexEncodeUtf8(SanitizeWatchId(r.watchId));
        out.push_back('\t');
        out += detail::HexEncodeUtf8(WideToUtf8(r.watchName));
        out.push_back('\t');
        out += detail::HexEncodeUtf8(WideToUtf8(r.model));
        out.push_back('\t');
        out += detail::HexEncodeUtf8(WideToUtf8(r.companionName));
        out.push_back('\t');
        out += std::to_string(static_cast<int>(r.source));
        out.push_back('\t');
        out += std::to_string(r.percent);
        out.push_back('\t');
        out += std::to_string(r.lastKnownPercent);
        out.push_back('\t');
        out.push_back(r.charging ? '1' : '0');
        out.push_back('\t');
        out.push_back(r.full ? '1' : '0');
        out.push_back('\t');
        out.push_back(r.watchConnected ? '1' : '0');
        out.push_back('\t');
        out.push_back(r.paired ? '1' : '0');
        out.push_back('\t');
        out += std::to_string(r.lastUpdateMs);
        out.push_back('\t');
        out += std::to_string(r.lastUpdateEpoch);
        out.push_back('\t');
        out.push_back(r.mobileDeviceWatchDetected ? '1' : '0');
        out.push_back('\t');
        out += detail::HexEncodeUtf8(WideToUtf8(r.mobileDeviceWatchName));
        out.push_back('\t');
        out += std::to_string(r.lastMobileDeviceHintMs);
        out.push_back('\n');
    }
    return out;
}

inline std::vector<WatchRecord> DeserializeWatchStore(const std::string& data,
                                                      uint64_t nowMs,
                                                      int64_t nowEpoch) {
    std::vector<WatchRecord> out;
    size_t pos = 0;
    while (pos < data.size()) {
        size_t nl = data.find('\n', pos);
        std::string line = (nl == std::string::npos) ? data.substr(pos) : data.substr(pos, nl - pos);
        pos = (nl == std::string::npos) ? data.size() : nl + 1;
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (line.empty() || line[0] == '#' || line == "WB_WATCH_V1") continue;

        std::vector<std::string> cols = detail::SplitTabs(line);
        if (cols.size() < 16) continue;

        std::string idUtf8;
        std::string nameUtf8;
        std::string modelUtf8;
        std::string companionUtf8;
        std::string hintNameUtf8;
        if (!detail::HexDecodeUtf8(cols[0], idUtf8) ||
            !detail::HexDecodeUtf8(cols[1], nameUtf8) ||
            !detail::HexDecodeUtf8(cols[2], modelUtf8) ||
            !detail::HexDecodeUtf8(cols[3], companionUtf8) ||
            !detail::HexDecodeUtf8(cols[14], hintNameUtf8)) {
            continue;
        }

        int64_t srcVal = 0;
        int64_t pctVal = -1;
        int64_t lastPctVal = -1;
        int64_t epochVal = 0;
        uint64_t updateMsVal = 0;
        uint64_t hintMsVal = 0;
        if (!detail::ParseSignedInt64(cols[4], srcVal) ||
            !detail::ParseSignedInt64(cols[5], pctVal) ||
            !detail::ParseSignedInt64(cols[6], lastPctVal) ||
            !detail::ParseUnsignedUint64(cols[11], updateMsVal) ||
            !detail::ParseSignedInt64(cols[12], epochVal) ||
            !detail::ParseUnsignedUint64(cols[15], hintMsVal)) {
            continue;
        }

        WatchRecord rec;
        rec.watchId = SanitizeWatchId(idUtf8);
        rec.watchName = Utf8ToWide(nameUtf8);
        rec.model = Utf8ToWide(modelUtf8);
        rec.companionName = Utf8ToWide(companionUtf8);
        if (srcVal == static_cast<int64_t>(WatchSource::CompanionSync)) rec.source = WatchSource::CompanionSync;
        else if (srcVal == static_cast<int64_t>(WatchSource::MobileDevice)) rec.source = WatchSource::MobileDevice;
        else rec.source = WatchSource::None;

        rec.percent = (pctVal >= 0 && pctVal <= 100) ? static_cast<int>(pctVal) : -1;
        rec.lastKnownPercent = (lastPctVal >= 0 && lastPctVal <= 100) ? static_cast<int>(lastPctVal) : -1;
        rec.charging = (cols[7] == "1");
        rec.full = (cols[8] == "1");
        rec.watchConnected = (cols[9] == "1");
        rec.paired = (cols[10] == "1");
        rec.lastUpdateEpoch = epochVal;
        rec.mobileDeviceWatchDetected = (cols[13] == "1");
        rec.mobileDeviceWatchName = Utf8ToWide(hintNameUtf8);
        rec.lastMobileDeviceHintMs = hintMsVal;

        if (rec.lastUpdateEpoch > 0 && nowEpoch > 0) {
            if (nowEpoch >= rec.lastUpdateEpoch) {
                const uint64_t ageMs = static_cast<uint64_t>(nowEpoch - rec.lastUpdateEpoch) * 1000ULL;
                rec.lastUpdateMs = (ageMs <= nowMs) ? (nowMs - ageMs) : 0ULL;
            } else {
                rec.lastUpdateMs = 1ULL;
            }
        } else {
            rec.lastUpdateMs = updateMsVal;
        }

        out.push_back(std::move(rec));
    }
    return out;
}

}  // namespace watch_battery
