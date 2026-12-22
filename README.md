# RetroBitchat

<img src="docs/icon.png" width="96" align="right">

A **[bitchat](https://github.com/permissionlesstech/bitchat)-compatible** client for older iPhones: **iOS 12.2 and later**.

Built for **crisis communication when the Internet is down**. Messages hop from phone to phone over Bluetooth (mesh, up to 7 hops), with no server and no cellular network. RetroBitchat talks to people using the official bitchat app.

> **Version 1.2.** Unofficial project, not affiliated with the bitchat authors.

## Installation

One `.ipa` for every device, in [Releases](../../releases):

| Device | Method |
|---|---|
| iOS 12.2 – 13, jailbroken | AppSync Unified |
| iOS 14.0 – 17.0 | TrollStore |
| iOS 17.1 and later | use the official bitchat from the App Store; it works with RetroBitchat |

## What works

**Bluetooth mesh (offline)**
- Public chat with nearby devices, automatic relaying up to 7 hops.
- Signed announcements and messages (Ed25519), identity checkable by fingerprint.
- End-to-end encrypted private messages (Noise XX), with delivered and read receipts.
- Photos and voice notes, public or private (encrypted in private), **in both directions with the official app**. Photos show as previews in the conversation; voice notes play in the bubble (play/pause, seek, duration).
- Automatic catch-up of missed messages, photos and voice notes when two phones meet.
- Hand-carried courier: a private message for someone out of range is handed to neighbours, who deliver it when they meet them. They cannot read it.
- Keeps running in the background while the app is alive. If iOS closes it, reopen it.
- Energy modes: normal, battery saver, and relay-only (an old iPhone left plugged in up high, with a dashboard).
- Unread count per conversation and on the app icon; swipe left to delete a conversation.
- Built-in diagnostic log (Settings) to understand problems in the field.

**Compatibility with the official app**: same binary format, same relay, fragmentation and encryption rules, same capability proof for encrypted private media. Checked on real phones (iPhone 5s on iOS 12.5.8, iPhone SE on iOS 15.8) against the official bitchat 2.2.2 from the App Store: text, photos and voice notes pass both ways, public and private, with delivery receipts.

What it took to send files to the official app (useful to anyone writing a client):
- Bluetooth frames are capped at **512 bytes**, the maximum attribute value. Recent iPhones advertise 514 bytes per write or notification; frames that size never reached the official app.
- One link per peer for private media, and scanning paused during long fragment trains, as the official app does.
- Handshake retries back off (8, 16, 32, 60 s) to stay under the official limit of 10 handshake messages per minute per peer.
- A private photo or voice note with no receipt is sent again after 45 s plus 1 s per KB, up to 3 times: the end of a train can be lost when the link closes right after it. The App Store app acknowledges private files with its own UUID instead of the stable `media-…` ID; such an unknown UUID acknowledges the oldest pending file.
- A whole file must cross in under 2 minutes (the official app checks the 120 s timestamp skew on every fragment); voice notes are 16 kbit/s AAC like the official ones.

## Not implemented

| bitchat feature | Status | Why |
|---|---|---|
| Tor (hide your IP online) | ⏸ later | Bundled in the app, Tor costs about 20 MB and a lot of memory on an iPhone 5s (1 GB). Planned options: a `tor` daemon on jailbroken devices, or bundled Tor. |
| Online mode (Nostr) | 🧪 present, not a priority | Location channels and private messages in them. Without Tor your IP is visible to relays, so this mode is not promoted. |
| Online private messages between mesh favourites | ❌ | Depends on bitchat's favourites system, not ported. |
| Push notifications | ❌ | Require an Apple profile (App Store). Not needed offline: you open the app. |
| LoRa bridge (Meshtastic box) | ⏸ set aside | Needs dedicated hardware. |
| Live walkie-talkie, Wi-Fi Aware, UWB distance | ❌ | Recent APIs or hardware (iOS 16 to 26). |
| Groups, board, prekeys, vouch, Cashu payments | ❌ | Not a priority for crisis communication. These packets are still relayed for other users. |

## Why offline first

The target scenario is occasional communication when the Internet is cut. The Bluetooth mesh needs no infrastructure and exposes no IP address.

Online mode is costly on old iOS: no native WebSocket on iOS 12 (hand-written client), no CryptoKit before iOS 13 (secp256k1, ChaCha20 and NIP-17 envelopes compiled from source), and an IP address visible to relays until Tor is integrated.

## Features by iOS version

One binary. Each feature turns on depending on the iOS version and hardware. Settings › Capabilities shows what is active on your device.

| Version | Adds |
|---|---|
| iOS 12.2 | the whole Bluetooth mesh, private messages, photos and voice notes, catch-up, courier, energy modes |
| iOS 13 | native WebSocket, BGTask background tasks |
| iOS 14 | native WebP images, UWB distance (iPhone 11 and later) |

## Checks

Automated tests on every build:
- official bitchat vectors (Noise, wire format, courier);
- independent vectors for Ed25519, Schnorr (BIP-340), NIP-01 and NIP-44;
- multi-hop network simulations with 182-byte links (iPhone 5s): relaying, fragments, private messages, catch-up, courier, files;
- **interop bench** (`.github/workflows/interop.yml`): the official bitchat source is cloned at a given tag and its own receive pipeline (stream assembler, fragments, Noise, validation, chat view model) is fed with real RetroBitchat sends: private photo, private voice note, public photo, on 514- and 182-byte links, at full speed and at phone pace (one frame every 330 ms).

CI also checks that the binary targets iOS 12.2 and links no iOS 13+ framework.

## Layout

- `Packages/BitchatCore`: protocol, Noise, mesh, sync, Nostr. Code ported from bitchat, with no iOS 13+ dependency: [Monocypher](https://monocypher.org) (BSD-2/CC0), libsecp256k1 (MIT) and CommonCrypto, compiled from source.
- `App/`: UIKit app.
- `docs/`: official test vectors.
- `project.yml`: Xcode project generated by [XcodeGen](https://github.com/yonaskolb/XcodeGen).

## Build

```sh
brew install xcodegen ldid
xcodegen generate
swift test --package-path Packages/BitchatCore
```

Every push to `main` (except README and interop-bench changes) runs the tests, rebuilds the `.ipa` and replaces it in the Release of the current version. The `.ipa` is also copied into the gathered release of [Versions for iOS 12](https://github.com/1992Ade/Versions_for_iOS12_Jailbreak_and_AppSync).

## License

Public domain ([Unlicense](LICENSE)), like bitchat. Protocol code comes from [permissionlesstech/bitchat](https://github.com/permissionlesstech/bitchat).
