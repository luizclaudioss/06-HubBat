#pragma once
// macOS compatibility types and helpers shared by the vendor drivers and core modules.

#include <cerrno>
#include <chrono>
#include <climits>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cwchar>
#include <shared_mutex>
#include <string>
#include <thread>
#include <unistd.h>
#ifdef __OBJC__
#include <objc/objc.h>
#endif

// Standard fixed-width/integer aliases used by the shared vendor drivers.
using BYTE = unsigned char;
using USHORT = unsigned short;
using SHORT = short;
using ULONG = unsigned int;  // matches UInt32 in CoreFoundation/CFPlugInCOM.h
using LONG = long;
using UINT = unsigned int;
using DWORD = unsigned long;
using ULONGLONG = unsigned long long;
using LONGLONG = long long;
#ifndef __OBJC__
using BOOL = int;
#endif
using LPVOID = void*;
using HANDLE = void*;

#ifndef TRUE
#define TRUE 1
#endif
#ifndef FALSE
#define FALSE 0
#endif
#ifndef MAX_PATH
#define MAX_PATH 4096
#endif
#ifndef _countof
template <typename T, size_t N>
constexpr size_t _countof(T (&)[N]) noexcept { return N; }
#endif

inline int _wcsicmp(const wchar_t* a, const wchar_t* b) { return wcscasecmp(a, b); }
inline int _wcsnicmp(const wchar_t* a, const wchar_t* b, size_t n) { return wcsncasecmp(a, b, n); }
inline int _stricmp(const char* a, const char* b) { return strcasecmp(a, b); }
inline int _strnicmp(const char* a, const char* b, size_t n) { return strncasecmp(a, b, n); }

inline ULONGLONG GetTickCount64() {
    using namespace std::chrono;
    return (ULONGLONG)duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}
inline void Sleep(DWORD ms) { std::this_thread::sleep_for(std::chrono::milliseconds(ms)); }
inline unsigned long long PlatNowMs() { return GetTickCount64(); }
inline void PlatSleep(unsigned long ms) { Sleep((DWORD)ms); }

// Convert between UTF-8 and std::wstring (UTF-32 on macOS).
inline std::wstring Utf8ToWide(const std::string& s) {
    std::wstring out;
    out.reserve(s.size());
    size_t i = 0;
    while (i < s.size()) {
        unsigned char c = (unsigned char)s[i];
        unsigned int cp = 0;
        int len = 0;
        if (c < 0x80) { cp = c; len = 1; }
        else if ((c & 0xE0) == 0xC0) { cp = c & 0x1F; len = 2; }
        else if ((c & 0xF0) == 0xE0) { cp = c & 0x0F; len = 3; }
        else if ((c & 0xF8) == 0xF0) { cp = c & 0x07; len = 4; }
        else { cp = 0xFFFD; len = 1; }
        if (i + (size_t)len > s.size()) { cp = 0xFFFD; len = 1; }
        for (int k = 1; k < len; k++) {
            unsigned char d = (unsigned char)s[i + k];
            if ((d & 0xC0) != 0x80) { cp = 0xFFFD; break; }
            cp = (cp << 6) | (d & 0x3F);
        }
        out.push_back((wchar_t)cp);
        i += (size_t)len;
    }
    return out;
}

inline std::string WideToUtf8(const std::wstring& s) {
    std::string out;
    out.reserve(s.size() * 2);
    for (wchar_t wc : s) {
        unsigned int cp = (unsigned int)wc;
        if (cp < 0x80) out.push_back((char)cp);
        else if (cp < 0x800) {
            out.push_back((char)(0xC0 | (cp >> 6)));
            out.push_back((char)(0x80 | (cp & 0x3F)));
        } else if (cp < 0x10000) {
            out.push_back((char)(0xE0 | (cp >> 12)));
            out.push_back((char)(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back((char)(0x80 | (cp & 0x3F)));
        } else if (cp < 0x110000) {
            out.push_back((char)(0xF0 | (cp >> 18)));
            out.push_back((char)(0x80 | ((cp >> 12) & 0x3F)));
            out.push_back((char)(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back((char)(0x80 | (cp & 0x3F)));
        } else {
            out.push_back((char)0xEF);
            out.push_back((char)0xBF);
            out.push_back((char)0xBD);
        }
    }
    return out;
}

struct SRWLOCK {
    std::shared_mutex mu;
};
#define SRWLOCK_INIT {}

inline void AcquireSRWLockExclusive(SRWLOCK* l) { l->mu.lock(); }
inline void ReleaseSRWLockExclusive(SRWLOCK* l) { l->mu.unlock(); }
inline void AcquireSRWLockShared(SRWLOCK* l) { l->mu.lock_shared(); }
inline void ReleaseSRWLockShared(SRWLOCK* l) { l->mu.unlock_shared(); }
