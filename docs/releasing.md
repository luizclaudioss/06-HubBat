# Releasing BatteryHub for macOS

BatteryHub builds natively for macOS using Apple Clang, GNU Make, and system frameworks only (no third-party runtime dependencies).

## Local build and verification

Build for the host architecture (`uname -m`):

```sh
./build-macos.sh
```

Run all unit, protocol, driver, storage, and efficiency tests:

```sh
./build-macos.sh test
```

Verify the native architecture, system-only linkage (`otool -L`), `Info.plist` validity, code signature, CLI flags, and isolated-`HOME` live lifecycle:

```sh
./build-macos.sh verify
```

The resulting app bundle is written to `build/macos/BatteryHub.app`.

## Release packaging

1. Set the release version and channel when building:

   ```sh
   make -f macos/Makefile.macos WB_VERSION=1.2.3 WB_CHANNEL=stable all test verify
   ```

2. Sign and notarize `build/macos/BatteryHub.app` with your Developer ID certificate (for local personal builds, ad-hoc signing is applied automatically by `macos/Makefile.macos`).
3. Package the signed app bundle into a disk image (`BatteryHub-1.2.3-macos.dmg`) and generate `SHA256SUMS.txt`:

   ```sh
   shasum -a 256 BatteryHub-1.2.3-macos.dmg > SHA256SUMS.txt
   ```

4. Push a version tag (`git tag v1.2.3 && git push origin v1.2.3`). CI builds and verifies the macOS bundle on `macos-latest` and creates a draft release.
5. Upload the signed/notarized `.dmg` and `SHA256SUMS.txt` to the draft release and publish it.
