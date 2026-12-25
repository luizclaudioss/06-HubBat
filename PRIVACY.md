# hubbat Privacy Policy

*Last updated: December 24, 2026*

hubbat monitors the battery levels of your wireless devices on macOS. It runs locally on your Mac
and does not collect, track, or sell personal data. There are no ads, analytics, user accounts,
update checks, or outbound Internet requests.

## What stays on your Mac

Everything hubbat reads stays on your Mac and is never sent anywhere:

- battery levels, names, and IDs of your connected devices (including paired Apple Watch battery readings sent from your iPhone);
- your preferences, custom device names, keyboard shortcuts, Apple Watch Companion Sync pairing token/state (`watch_state.tsv`), and battery history (stored under `~/Library/Application Support/hubbat`);
- audio device mute/volume states and active media player status (read locally via CoreAudio and AppKit).

## Apple Watch Companion Sync (Local Network Only)

When you opt in to **Apple Watch Companion Sync**:

- hubbat runs a local HTTP/1.1 receiver on your Mac (default port `49321`) and advertises `_hubbat._tcp` on your local network via Bonjour when LAN access is enabled.
- All incoming Watch updates are authenticated with a per-Mac random 128-bit pairing token generated locally using macOS `SecRandomCopyBytes`.
- Readings flow directly from your iPhone to your Mac on your local network (or loopback only if LAN access is unchecked) and are never routed through external servers or cloud relays.

## Diagnostics

The **Device diagnostics** and **Copy diagnostic report** windows only generate local text that you can copy to your clipboard. hubbat never uploads diagnostics to any server or website.

## Children

hubbat is not directed at children and does not knowingly collect information from anyone.
