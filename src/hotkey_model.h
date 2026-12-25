#pragma once
// Keyboard shortcuts (global hotkeys) for the "Keyboard shortcuts" window: key names, parsing, the saved
// bindings and a searchable catalog of shortcuts macOS and common apps already use. Header-only so unit
// tests can compile and verify it directly.
#include <cstdlib>
#include <cwchar>
#include <cwctype>
#include <string>
#include <vector>

namespace hotkeys {

// Modifier bits preserved for saved preferences compatibility.
constexpr unsigned kAlt = 0x1, kCtrl = 0x2, kShift = 0x4, kCmd = 0x8;

struct Combo {
    unsigned mods = 0;
    unsigned vk = 0;  // portable virtual-key code; 0 = no key yet
    bool operator==(const Combo& o) const { return mods == o.mods && vk == o.vk; }
    bool operator!=(const Combo& o) const { return !(*this == o); }
};

struct KeyNameEntry { unsigned vk; const wchar_t* name; };

// Display names first; later entries with the same key are extra spellings accepted when parsing.
inline const std::vector<KeyNameEntry>& KeyNames() {
    static const std::vector<KeyNameEntry> names = [] {
        std::vector<KeyNameEntry> v = {
            { 0x08, L"Backspace" }, { 0x09, L"Tab" }, { 0x0D, L"Enter" }, { 0x13, L"Pause" }, { 0x1B, L"Esc" },
            { 0x20, L"Space" }, { 0x21, L"Page Up" }, { 0x22, L"Page Down" }, { 0x23, L"End" }, { 0x24, L"Home" },
            { 0x25, L"Left" }, { 0x26, L"Up" }, { 0x27, L"Right" }, { 0x28, L"Down" }, { 0x2C, L"PrtScn" },
            { 0x2D, L"Insert" }, { 0x2E, L"Delete" }, { 0x90, L"Num Lock" }, { 0x91, L"Scroll Lock" },
            { 0x60, L"Num 0" }, { 0x61, L"Num 1" }, { 0x62, L"Num 2" }, { 0x63, L"Num 3" }, { 0x64, L"Num 4" },
            { 0x65, L"Num 5" }, { 0x66, L"Num 6" }, { 0x67, L"Num 7" }, { 0x68, L"Num 8" }, { 0x69, L"Num 9" },
            { 0x6A, L"Num *" }, { 0x6B, L"Num +" }, { 0x6D, L"Num -" }, { 0x6E, L"Num ." }, { 0x6F, L"Num /" },
            { 0xBB, L"Plus" }, { 0xBD, L"Minus" }, { 0xBC, L"," }, { 0xBE, L"." }, { 0xBA, L";" }, { 0xBF, L"/" },
            { 0xC0, L"`" }, { 0xDB, L"[" }, { 0xDC, L"\\" }, { 0xDD, L"]" }, { 0xDE, L"'" },
            { 0xAD, L"Mute" }, { 0xAE, L"Volume Down" }, { 0xAF, L"Volume Up" }, { 0xB0, L"Next Track" },
            { 0xB1, L"Previous Track" }, { 0xB3, L"Play/Pause" },
            // extra spellings
            { 0x20, L"Spacebar" }, { 0x2E, L"Del" }, { 0x1B, L"Escape" }, { 0x21, L"PgUp" }, { 0x22, L"PgDn" },
            { 0x2C, L"Print Screen" }, { 0x0D, L"Return" }, { 0xBB, L"=" }, { 0xBD, L"-" }, { 0xBC, L"Comma" },
            { 0xBE, L"Period" }, { 0xBA, L"Semicolon" }, { 0xBF, L"Slash" },
        };
        static const wchar_t* fkeys[] = { L"F1", L"F2", L"F3", L"F4", L"F5", L"F6", L"F7", L"F8", L"F9", L"F10", L"F11", L"F12",
                                          L"F13", L"F14", L"F15", L"F16", L"F17", L"F18", L"F19", L"F20", L"F21", L"F22", L"F23", L"F24" };
        for (unsigned i = 0; i < 24; i++) v.push_back({ 0x70 + i, fkeys[i] });
        return v;
    }();
    return names;
}

inline std::wstring KeyName(unsigned vk) {
    if ((vk >= 'A' && vk <= 'Z') || (vk >= '0' && vk <= '9')) return std::wstring(1, (wchar_t)vk);
    for (auto& k : KeyNames())
        if (k.vk == vk) return k.name;
    wchar_t buf[16];
    swprintf(buf, 16, L"Key %02X", vk);
    return buf;
}

// Human-readable portable combo string, e.g. "Cmd+Ctrl+Option+Shift+K".
inline std::wstring ComboText(const Combo& c) {
    std::wstring s;
    if (c.mods & kCmd) s += L"Cmd+";
    if (c.mods & kCtrl) s += L"Ctrl+";
    if (c.mods & kAlt) s += L"Alt+";
    if (c.mods & kShift) s += L"Shift+";
    if (c.vk) s += KeyName(c.vk);
    else if (!s.empty()) s.pop_back();
    return s;
}

inline std::wstring Lower(std::wstring s) {
    for (auto& ch : s) ch = (wchar_t)std::towlower(ch);
    return s;
}

inline std::wstring Trim(const std::wstring& s) {
    size_t a = s.find_first_not_of(L" \t"), b = s.find_last_not_of(L" \t");
    return a == std::wstring::npos ? L"" : s.substr(a, b - a + 1);
}

// One part of a combo: a modifier name sets `mod`, a key name sets `vk`. False for anything else.
inline bool ParsePart(const std::wstring& raw, unsigned& mod, unsigned& vk) {
    std::wstring p = Lower(Trim(raw));
    mod = 0; vk = 0;
    if (p.empty()) return false;
    if (p == L"ctrl" || p == L"control" || p == L"strg") { mod = kCtrl; return true; }
    if (p == L"alt" || p == L"option" || p == L"opt") { mod = kAlt; return true; }
    if (p == L"shift") { mod = kShift; return true; }
    if (p == L"cmd" || p == L"command" || p == L"meta" || p == L"super") { mod = kCmd; return true; }
    if (p.size() == 1 && ((p[0] >= L'a' && p[0] <= L'z') || (p[0] >= L'0' && p[0] <= L'9'))) { vk = (unsigned)std::towupper(p[0]); return true; }
    for (auto& k : KeyNames())
        if (Lower(k.name) == p) { vk = k.vk; return true; }
    return false;
}

// "Ctrl+Alt+M", "cmd + shift + s", "Ctrl+Plus". A trailing "+" alone means the Plus key ("Cmd++").
// `partial` accepts modifiers without a key ("Ctrl+Alt"). False when any part is not a key name.
inline bool ParseCombo(const std::wstring& text, Combo& out, bool partial = false) {
    std::wstring t = Trim(text);
    if (t.empty()) return false;
    std::vector<std::wstring> raw;
    for (size_t start = 0;;) {
        size_t plus = t.find(L'+', start);
        raw.push_back(t.substr(start, plus == std::wstring::npos ? std::wstring::npos : plus - start));
        if (plus == std::wstring::npos) break;
        start = plus + 1;
    }
    // An empty piece is a "+" that is itself a key: "Num +" or "Cmd++".
    std::vector<std::wstring> parts;
    for (size_t i = 0; i < raw.size(); i++) {
        std::wstring piece = Trim(raw[i]);
        if (!piece.empty()) { parts.push_back(piece); continue; }
        if (!parts.empty() && Lower(parts.back()) == L"num") { parts.back() = L"Num +"; continue; }
        if (i + 1 < raw.size() && Trim(raw[i + 1]).empty()) { parts.push_back(L"Plus"); i++; continue; }
        return false;
    }
    Combo c;
    for (auto& part : parts) {
        unsigned mod = 0, vk = 0;
        if (!ParsePart(part, mod, vk)) return false;
        if (vk && c.vk) return false;  // two keys
        c.mods |= mod;
        if (vk) c.vk = vk;
    }
    if (!c.vk && (!partial || !c.mods)) return false;
    out = c;
    return true;
}

// ---- saved bindings -----------------------------------------------------------------------------

enum class Action { MicMute = 0, Deafen = 1, MuteDevice = 2, DefaultDevice = 3, SwitchOutput = 4, SwitchInput = 5, AppVolumes = 6 };
constexpr long kLastAction = 6;

struct DeviceRef {
    std::wstring id;    // CoreAudio DeviceUID
    std::wstring name;  // friendly name, shown while the device is unplugged
};

struct Binding {
    bool enabled = true;
    Action action = Action::MicMute;
    Combo combo;
    std::wstring deviceId;         // MuteDevice / DefaultDevice: CoreAudio DeviceUID
    std::wstring deviceName;       // shown while the device is unplugged
    std::vector<DeviceRef> cycle;  // SwitchOutput / SwitchInput: the devices to go through, in order
};

inline bool NeedsDevice(Action a) { return a == Action::MuteDevice || a == Action::DefaultDevice; }
inline bool NeedsDeviceList(Action a) { return a == Action::SwitchOutput || a == Action::SwitchInput; }

inline Combo DefaultCombo(Action a) {
    unsigned key = a == Action::Deafen ? 'D' : a == Action::SwitchOutput ? 'O' : a == Action::SwitchInput ? 'I' : a == Action::AppVolumes ? 'V' : 'M';
    return { kCtrl | kAlt | kShift, key };
}

// "Switch output/input device": the index in `list` of the device the next press makes the default.
// The device after `current` in the list (wrapping around), skipping ones not in `available`; when
// `current` is not in the list, the first available one. -1 when fewer than two listed devices are available.
inline int NextDevice(const std::vector<std::wstring>& list, const std::wstring& current, const std::vector<std::wstring>& available) {
    auto isAvailable = [&](const std::wstring& id) {
        for (auto& a : available)
            if (a == id) return true;
        return false;
    };
    std::vector<size_t> usable;
    for (size_t i = 0; i < list.size(); i++) {
        bool dup = false;
        for (size_t u : usable) dup |= list[u] == list[i];
        if (!dup && isAvailable(list[i])) usable.push_back(i);
    }
    if (usable.size() < 2) return -1;
    int pos = -1;
    for (size_t i = 0; i < list.size() && pos < 0; i++)
        if (!current.empty() && list[i] == current) pos = (int)i;
    if (pos < 0) return (int)usable.front();
    for (size_t step = 1; step <= list.size(); step++) {
        size_t i = (pos + step) % list.size();
        if (list[i] != current && isAvailable(list[i])) return (int)i;
    }
    return -1;
}

// The two shortcuts the app starts with; `micOn`/`deafenOn` carry over the earlier on/off settings.
inline std::vector<Binding> DefaultBindings(bool micOn, bool deafenOn) {
    Binding mic, deafen;
    mic.enabled = micOn;
    mic.action = Action::MicMute;
    mic.combo = DefaultCombo(Action::MicMute);
    deafen.enabled = deafenOn;
    deafen.action = Action::Deafen;
    deafen.combo = DefaultCombo(Action::Deafen);
    return { mic, deafen };
}

inline std::wstring NoTabs(std::wstring s) {
    for (auto& ch : s) if (ch == L'\t' || ch == L'\n' || ch == L'\r') ch = L' ';
    return s;
}

// One persisted entry: "enabled<TAB>action<TAB>mods<TAB>vk<TAB>device id<TAB>device name"; the switch
// actions list every device as an "id<TAB>name" pair instead.
inline std::wstring ToLine(const Binding& b) {
    std::wstring line = std::wstring(b.enabled ? L"1" : L"0") + L"\t" + std::to_wstring((int)b.action) + L"\t" +
                        std::to_wstring(b.combo.mods) + L"\t" + std::to_wstring(b.combo.vk);
    if (NeedsDeviceList(b.action)) {
        for (auto& d : b.cycle) line += L"\t" + NoTabs(d.id) + L"\t" + NoTabs(d.name);
        return line;
    }
    return line + L"\t" + b.deviceId + L"\t" + NoTabs(b.deviceName);
}

inline bool FromLine(const std::wstring& line, Binding& out) {
    std::vector<std::wstring> f;
    size_t start = 0;
    for (;;) {
        size_t tab = line.find(L'\t', start);
        f.push_back(line.substr(start, tab == std::wstring::npos ? std::wstring::npos : tab - start));
        if (tab == std::wstring::npos) break;
        start = tab + 1;
    }
    if (f.size() < 4) return false;
    auto num = [](const std::wstring& s, long& v) {
        if (s.empty()) return false;
        wchar_t* end = nullptr;
        v = wcstol(s.c_str(), &end, 10);
        return end && !*end;
    };
    long en, act, mods, vk;
    if (!num(f[0], en) || !num(f[1], act) || !num(f[2], mods) || !num(f[3], vk)) return false;
    if (act < 0 || act > kLastAction || mods < 0 || mods > 0xF || vk <= 0 || vk > 0xFE) return false;
    Binding b;
    b.enabled = en != 0;
    b.action = (Action)act;
    b.combo = { (unsigned)mods, (unsigned)vk };
    if (NeedsDeviceList(b.action)) {
        for (size_t i = 4; i + 1 < f.size(); i += 2)
            if (!f[i].empty()) b.cycle.push_back({ f[i], f[i + 1] });
        if (b.cycle.size() < 2) return false;
        out = b;
        return true;
    }
    if (f.size() > 4) b.deviceId = f[4];
    if (f.size() > 5) b.deviceName = f[5];
    if (NeedsDevice(b.action) && b.deviceId.empty()) return false;
    out = b;
    return true;
}

// ---- catalog of macOS and common app shortcuts --------------------------------------------------

struct KnownShortcut {
    Combo combo;
    std::wstring keys;   // as listed ("Cmd+Digit (1-9)" stays one row)
    std::wstring what;
    std::wstring where;  // "macOS", "Finder", "Discord", ...
    bool global;         // true = system-wide; false = only while that app is in front
};

struct CatalogRow { const wchar_t* keys; const wchar_t* what; const wchar_t* where; bool global; };

inline const CatalogRow* CatalogRows(size_t& count) {
    static const CatalogRow rows[] = {
        // Global macOS system shortcuts
        { L"Cmd+Space", L"Open Spotlight search", L"macOS", true },
        { L"Cmd+Alt+Space", L"Open Finder search window", L"macOS", true },
        { L"Cmd+Tab", L"Switch between open apps", L"macOS", true },
        { L"Cmd+Shift+Tab", L"Switch apps backwards", L"macOS", true },
        { L"Cmd+Alt+Esc", L"Force Quit Applications", L"macOS", true },
        { L"Cmd+Ctrl+Q", L"Lock screen immediately", L"macOS", true },
        { L"Cmd+Shift+Q", L"Log out of macOS user account", L"macOS", true },
        { L"Cmd+Shift+3", L"Save full-screen screenshot", L"macOS", true },
        { L"Cmd+Shift+4", L"Save selected screenshot area", L"macOS", true },
        { L"Cmd+Shift+5", L"Open Screenshot & Screen Recording", L"macOS", true },
        { L"Cmd+Ctrl+Space", L"Open Character Viewer (Emoji & Symbols)", L"macOS", true },
        { L"Cmd+Alt+D", L"Show or hide the Dock", L"macOS", true },
        { L"Ctrl+Up", L"Mission Control", L"macOS", true },
        { L"Ctrl+Down", L"Application windows (App Expose)", L"macOS", true },
        { L"Ctrl+Left", L"Move left a Space", L"macOS", true },
        { L"Ctrl+Right", L"Move right a Space", L"macOS", true },
        { L"Cmd+Ctrl+F", L"Toggle full screen", L"macOS", true },
        { L"Ctrl+Space", L"Select previous input source", L"macOS", true },
        { L"Ctrl+Alt+Space", L"Select next input source", L"macOS", true },
        // Standard macOS application shortcuts
        { L"Cmd+Q", L"Quit the active app", L"Most macOS apps", false },
        { L"Cmd+W", L"Close the front window / tab", L"Most macOS apps", false },
        { L"Cmd+H", L"Hide the windows of the front app", L"Most macOS apps", false },
        { L"Cmd+Alt+H", L"Hide all other apps", L"Most macOS apps", false },
        { L"Cmd+M", L"Minimize the front window", L"Most macOS apps", false },
        { L"Cmd+Alt+M", L"Minimize all windows of the front app", L"Most macOS apps", false },
        { L"Cmd+A", L"Select all", L"Most macOS apps", false },
        { L"Cmd+C", L"Copy", L"Most macOS apps", false },
        { L"Cmd+V", L"Paste", L"Most macOS apps", false },
        { L"Cmd+X", L"Cut", L"Most macOS apps", false },
        { L"Cmd+Z", L"Undo", L"Most macOS apps", false },
        { L"Cmd+Shift+Z", L"Redo", L"Most macOS apps", false },
        { L"Cmd+S", L"Save", L"Most macOS apps", false },
        { L"Cmd+O", L"Open", L"Most macOS apps", false },
        { L"Cmd+N", L"New window / document", L"Most macOS apps", false },
        { L"Cmd+T", L"New tab", L"Most macOS apps", false },
        { L"Cmd+F", L"Find", L"Most macOS apps", false },
        { L"Cmd+P", L"Print", L"Most macOS apps", false },
        { L"Cmd+R", L"Reload / Refresh", L"Browsers", false },
        { L"Cmd+Shift+T", L"Reopen closed tab", L"Browsers", false },
        { L"Cmd+Digit", L"Switch to that tab", L"Browsers", false },
        { L"Cmd+,", L"Open Settings", L"Most macOS apps", false },
        { L"Cmd+Plus", L"Zoom in", L"Most macOS apps", false },
        { L"Cmd+Minus", L"Zoom out", L"Most macOS apps", false },
        // Voice and conferencing apps on macOS
        { L"Cmd+Shift+M", L"Mute the microphone", L"Discord, Teams", false },
        { L"Cmd+Shift+D", L"Deafen", L"Discord", false },
        { L"Cmd+Shift+A", L"Mute or unmute audio", L"Zoom", false },
        { L"Cmd+Shift+V", L"Start or stop video", L"Zoom", false },
        { L"Cmd+Shift+O", L"Toggle camera", L"Teams", false },
        { L"Cmd+Shift+K", L"Raise hand", L"Teams", false },
    };
    count = sizeof(rows) / sizeof(rows[0]);
    return rows;
}

// The catalog with each row's combo parsed; "Digit" rows become one entry per digit.
inline const std::vector<KnownShortcut>& Catalog() {
    static const std::vector<KnownShortcut> list = [] {
        std::vector<KnownShortcut> v;
        size_t n = 0;
        const CatalogRow* rows = CatalogRows(n);
        for (size_t i = 0; i < n; i++) {
            std::wstring keys = rows[i].keys;
            size_t d = keys.find(L"Digit");
            if (d != std::wstring::npos) {
                for (wchar_t digit = L'0'; digit <= L'9'; digit++) {
                    Combo c;
                    if (ParseCombo(keys.substr(0, d) + digit, c)) v.push_back({ c, keys.substr(0, d) + L"1-9, 0", rows[i].what, rows[i].where, rows[i].global });
                }
                continue;
            }
            Combo c;
            if (ParseCombo(keys, c)) v.push_back({ c, ComboText(c), rows[i].what, rows[i].where, rows[i].global });
        }
        return v;
    }();
    return list;
}

inline std::vector<const KnownShortcut*> Lookup(const Combo& c) {
    std::vector<const KnownShortcut*> hits;
    for (auto& k : Catalog())
        if (k.combo == c) hits.push_back(&k);
    return hits;
}

// Search box: a combo ("ctrl+alt+m") finds that exact shortcut, modifiers alone ("cmd+shift") find every
// shortcut using them, anything else matches words in the keys, the description or the app.
// Rows of a "Digit" group are shown once.
inline std::vector<const KnownShortcut*> Search(const std::wstring& query) {
    std::vector<const KnownShortcut*> hits;
    std::wstring q = Lower(Trim(query));
    Combo c;
    bool isCombo = !q.empty() && ParseCombo(q, c, true);
    std::wstring lastGroup;
    for (auto& k : Catalog()) {
        bool match;
        if (q.empty()) match = true;
        else if (isCombo && c.vk) match = k.combo == c;
        else if (isCombo) match = (k.combo.mods & c.mods) == c.mods;
        else match = Lower(k.keys).find(q) != std::wstring::npos || Lower(k.what).find(q) != std::wstring::npos ||
                     Lower(k.where).find(q) != std::wstring::npos;
        if (!match) continue;
        bool group = k.keys.find(L"1-9, 0") != std::wstring::npos;
        if (group && !(isCombo && c.vk)) {
            std::wstring id = k.keys + k.what;
            if (id == lastGroup) continue;
            lastGroup = id;
        }
        hits.push_back(&k);
    }
    return hits;
}

}  // namespace hotkeys
