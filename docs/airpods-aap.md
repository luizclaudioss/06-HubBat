# AirPods & Beats Battery on macOS (AAP + BLE Fallback)

On macOS, BatteryHub reads AirPods and Beats battery levels using three native layers in priority order:

1. **AAP over IOBluetooth L2CAP (1% precision)**: When AirPods or Beats are connected over Bluetooth Classic, BatteryHub opens a read-only L2CAP AAP session using Apple's `IOBluetooth` framework, completes the notification handshake (`HANDSHAKE` -> `HOST_CAPABILITIES` -> `REQUEST_NOTIFICATIONS`), and parses `0x04` battery notifications at 1% granularity (left, right, and case).
2. **IORegistry battery properties**: Reads macOS-reported Bluetooth battery attributes from `IORegistry` when available.
3. **Bounded CoreBluetooth BLE fallback**: If neither AAP nor IORegistry provides a reading for a paired Apple audio device, BatteryHub triggers a short, rate-limited CoreBluetooth scan window to capture Apple proximity-pairing advertisements (company `0x004C`, type `0x07`, 10% step granularity).

## Diagnostics

Run the built binary directly from Terminal:

- `build/macos/BatteryHub.app/Contents/MacOS/BatteryHub --list` — prints current battery levels and connection source.
- `build/macos/BatteryHub.app/Contents/MacOS/BatteryHub --dump` — prints paired Apple audio devices, active AAP session status, and cached BLE advertisements.
