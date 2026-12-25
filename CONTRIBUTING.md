# Contributing

BatteryHub is a native macOS application written in C++17 and Objective-C++ (`-fobjc-arc`) using Apple system frameworks only.

## Reporting whether a device works

Most drivers are written from protocol documentation and cannot be tested on every model.
Please open an issue with:

- the device name and connection mode (2.4 GHz receiver, USB cable, or Bluetooth)
- the output of `build/macos/BatteryHub.app/Contents/MacOS/BatteryHub --list`
- the output of `build/macos/BatteryHub.app/Contents/MacOS/BatteryHub --dump`
- what the vendor's software reports as the battery level

## Adding a device driver

1. Run `BatteryHub --dump` and note your device's vendor/product IDs and vendor-defined HID collections (`FFxx`).
2. Document the battery protocol (cite the source in a comment at the top of the driver file).
3. If the vendor already has a driver in `src/drivers/`, extend it; otherwise add `src/drivers/<vendor>.cpp`:
   - Send **read-only** battery queries only. Never change device settings, lighting, or firmware.
   - Match devices strictly by vendor/product ID (or a protocol-specific HID collection).
   - Always use bounded timeouts (about 1 second per query; up to 4 seconds with a single absolute deadline for documented passive push protocols).
4. Declare the function in `src/drivers/drivers.h` and call it from `PollAllDevices()` in `src/macos/devices_macos.mm`. `macos/Makefile.macos` automatically compiles all `src/drivers/*.cpp` files.
5. Add unit/mocked-driver tests in `tests/` and register them in `macos/Makefile.macos`.

## Translations

Each language is a UTF-8 file in `lang/` (copy `lang/_template.txt`, fill in `@code`, `@name`, and phrase translations). User-visible text in code goes through `T(L"...")` or `TF(L"... {name} ...", { { L"name", value } })`.

## Code Style & Architecture

- C++17 and Objective-C++ (ARC) targeting macOS 13.0+.
- Apple Clang and macOS system frameworks (`/System/Library/` and `/usr/lib/`) only—zero third-party runtime dependencies.
- 4-space indentation; keep headers self-contained and free of compiler warnings under `-Wall -Wno-missing-field-initializers`.

## Building and Testing

```sh
./build-macos.sh          # Build build/macos/BatteryHub.app
./build-macos.sh test     # Run all macOS and portable unit/integration tests
./build-macos.sh verify   # Verify arch, linkage, plist, codesign, CLI, and app lifecycle
```

## Pull Request Safety

Pull requests are checked for unintended network access, process execution, clipboard/screen reads, startup entries, binaries, or build/release pipeline changes. Explain any flagged items in the PR description.
