# hubbat Privacy Policy

*Last updated: December 28, 2026*

hubbat monitors the battery levels of your wireless devices on macOS. It runs locally on your Mac
and does not collect, track, or sell personal data. There are no ads, analytics, user accounts,
update checks, or outbound Internet requests.

## What stays on your Mac

Everything hubbat reads stays on your Mac and is never sent anywhere:

- battery levels, names, and IDs of your connected wireless devices and paired iPhone/iPad;
- your preferences, custom device names, keyboard shortcuts, last-known local network IPs for paired iPhone/iPad (`IosLastIps`), and battery history (stored under `~/Library/Application Support/hubbat`);
- audio device mute/volume states and active media player status (read locally via CoreAudio and AppKit).

## Local Network (iPhone / iPad)

When a paired iPhone or iPad is on another subnet of your local home network (for example, behind a second router/modem), hubbat reads its battery directly over your local network using macOS's existing pairing record from `usbmuxd` and an encrypted TLS session to port `62078`. No data leaves your home network.

## Diagnostics

The **Device diagnostics** and **Copy diagnostic report** windows only generate local text that you can copy to your clipboard. hubbat never uploads diagnostics to any server or website.

## Children

hubbat is not directed at children and does not knowingly collect information from anyone.
