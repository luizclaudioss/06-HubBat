# hubbat

hubbat is a native macOS menu bar application that monitors battery levels for wireless mice, headsets, keyboards, earbuds, speakers, and game controllers—built directly on macOS system frameworks with zero third-party runtime dependencies.

## Features

- **Native macOS menu bar strip or individual icons**: Choose between a compact combined menu bar strip (`Icon`, `Icon (compact, percentage)`, `Icon (compact, bar)`, `Ring`) or individual menu bar icons per device (percentage or device silhouette), plus an optional floating desktop widget.
- **Broad wireless device support**: Direct read-only HID, USB serial, IORegistry, IOBluetooth, CoreBluetooth, native iOS (`MobileDevice`), and Apple Watch Companion Sync support for Logitech (HID++, G435, G735, Centurion, ASTRO), Razer, SteelSeries, Corsair, HyperX, Keychron, NuPhy, Glorious, Pulsar, LAMZU, Endgame Gear, VAXEE, WLMouse, Finalmouse, Ninjutso, RAWM, Rapoo, MCHOSE, ATK/VGN, PlayStation DualSense/DS4, 8BitDo, GameSir, Apple AirPods/Beats (1% AAP over L2CAP with BLE fallback), Apple iPhone/iPad (USB and Wi-Fi Sync), Apple Watch (paired via iPhone Companion Sync or USB `MobileDevice`), Galaxy Buds, Nothing/CMF Ear, Sony WH/WF/INZONE, Soundcore, Huawei FreeBuds, Jabra, JBL, Cooler Master, and more.
- **Apple Watch Companion Sync (3-step setup)**: Open *Apple Watch...* in the hubbat menu bar dropdown to enable the built-in local HTTP/1.1 + Bonjour (`_hubbat._tcp`) receiver, copy the 1-click iPhone Apple Shortcuts configuration (authenticated with a random 128-bit local pairing token), and receive live battery updates, alerts, dashboard insights, `status.json`, and 30-day history—with clear states for disconnected, stale, unreachable, and unpaired Watches.
- **Low-power design**: Event-driven GCD IPC and signal handling, bounded on-demand CoreBluetooth scan windows, per-poll Bluetooth/IORegistry caching, O(1) IOKit registry-ID device lookup, negative-probe caching for non-battery HID devices, coalesced hotplug debouncing, and lazy background timers.
- **Battery history & intelligence**: Local-only 30-day battery history (`24 h`, `7 d`, `30 d` charts), drain-rate estimates, time-to-empty projections, charging session logs, and battery health tracking when reported by hardware.
- **Smart alerts**: Configurable per-device and default low-battery notifications via `UNUserNotificationCenter`, tiered 10% and 5% follow-up alerts, full-charge and charge-limit notifications, and short-runtime warnings.
- **Audio & shortcuts**: CoreAudio output/input device switching, microphone mute indicator, menu bar volume mixer popover with scroll-wheel control, global macOS keyboard shortcuts (Carbon `RegisterEventHotKey`), and a searchable macOS shortcut catalog.
- **Idle Bluetooth controller disconnect (optional)**: Automatically disconnects idle Bluetooth gamepads after 10–60 minutes without input while keeping them paired.
- **Localization**: Follows the macOS system language with 20+ bundled translations under `lang/`. Custom translations can be placed in `~/Library/Application Support/hubbat/lang`.
- **Login item support**: Toggle *Start at login* using native `SMAppService` (with a `~/Library/LaunchAgents` plist fallback for unbundled runs).

## Requirements

- macOS 13.0 (Ventura) or newer
- Apple Silicon (`arm64`) or Intel (`x86_64`)
- Xcode Command Line Tools (`xcode-select --install`) for building from source

No third-party libraries or package managers are required.

## Build, Test, and Verify

```sh
# Build build/macos/hubbat.app for the host architecture (uname -m)
./build-macos.sh

# Run all macOS and portable unit, protocol, HID, storage, and efficiency tests
./build-macos.sh test

# Verify native architecture, system-only linkage, Info.plist, codesign, CLI, and app lifecycle
./build-macos.sh verify

# Remove build artifacts
./build-macos.sh clean
```

You can also run `make`, `make test`, `make verify`, or `make clean` from the repository root.

## Command-Line Options

Run the bundled executable at `build/macos/hubbat.app/Contents/MacOS/hubbat`:

```text
Usage: hubbat [options]
  --help         Show help text
  --list         Print devices and battery levels
  --json         Print a JSON array of devices and battery levels
  --text         Print compact one-line battery status
  --dump         Print every HID collection and device diagnostics
  --events [sec] Print push events from wireless receivers (default 60 s)
  --demo         Show sample devices
  --history      Open battery history on launch
  --report       Open the "Device diagnostics" window
  --report-bug   Open the "Copy diagnostic report" window
  --trace        Log every poll to ~/Library/Logs/hubbat-trace.log
  --quit         Quit a running instance cleanly
```

## Local Data Storage

All settings, history, and runtime snapshots stay local to your macOS account under:

- `~/Library/Application Support/hubbat/prefs.plist` — preferences, aliases, order, alert overrides, hotkeys, and per-device settings
- `~/Library/Application Support/hubbat/battery_history.tsv` — 30-day battery readings
- `~/Library/Application Support/hubbat/charging_history.tsv` — charging session log
- `~/Library/Application Support/hubbat/battery_health.tsv` — historical battery health readings
- `~/Library/Application Support/hubbat/watch_state.tsv` — persisted Apple Watch Companion Sync state
- `~/Library/Application Support/hubbat/status.json` — live status snapshot (created while running in normal mode, removed on quit)
- `~/Library/Application Support/hubbat/autodetect2.tsv` — experimental auto-detect probe memory (when enabled)

Override the base directory with the `HUBBAT_DATA_DIR` environment variable if needed (for example, in isolated testing).

## Privacy

hubbat runs entirely locally, sends no analytics or telemetry, and makes no outbound Internet requests (no GitHub update checks or remote submission endpoints). See [PRIVACY.md](PRIVACY.md).

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for guidelines on reporting devices, adding read-only drivers, updating translations, and running tests.

## License

See [LICENSE](LICENSE).
