# Ferry

**Works with Android's Quick Share.**

Menu-bar app for Mac that **receives** files, links, and text from Android phones, and **sends** files back, using Android's [Quick Share](https://share.google/) (formerly Nearby Share).

Leave it running. On your phone: Share → Quick Share → pick this Mac. Ferry advertises itself over Bonjour and accepts the transfer over a TCP network connection. The devices need a network path that lets the phone reach the Mac; Bluetooth only helps Ferry notice that a phone is nearby and does not carry the transfer. Cross-network Quick Share transport is not implemented or verified by Ferry.

> **Status:** early beta. Sending is new and experimental. Built and tested on Apple Silicon (macOS 14+). Each [release](https://github.com/DoctorKhan/Ferry/releases) has a `Ferry-vX.Y.Z.zip`, but it isn't notarized yet, so on other Macs Gatekeeper blocks it; building from source avoids that.

## Features

- Appears as a Quick Share target on the local network (Bonjour)
- Accept / decline requests from the menu, a floating panel, or notifications
- Auto-accept from everyone, trusted devices, or ask every time
- Resume interrupted file transfers when the phone supports it
- Saves into Downloads (or a folder you choose); text and links go to the clipboard
- Optional Bluetooth scan so the Mac shows up faster when a phone opens Quick Share
- Launch at login
- Send files to a phone (or another Ferry Mac): pick it from the menu, then choose files or drop them on it

## Requirements

- macOS 14 or later
- [Xcode](https://developer.apple.com/xcode/) (command-line tools alone are not enough to build the app)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)

## Build & install

```bash
git clone https://github.com/DoctorKhan/Ferry.git
cd Ferry
./run.sh build --install --run
```

That generates the Xcode project, builds a Release `Ferry.app`, copies it to `/Applications`, and launches it. On first run, allow **Local Network** (and **Bluetooth** if you want faster discovery) when macOS asks.

Useful commands:

| Command | What it does |
|---------|----------------|
| `./run.sh build` | Build `build/Ferry.app` |
| `./run.sh build --install` | Build and install to `/Applications` |
| `./run.sh build --run` | Build and launch (from `build/` or `/Applications` if you also passed `--install`) |
| `./run.sh test` | Run the FerryKit unit tests |
| `just release [patch\|minor\|major]` | Test, build, tag, push, and publish a GitHub release with the app zip attached |
| `./run.sh protos` | Regenerate Swift from `Protos/` (needs `protoc`) |

## Usage

1. Look for the Ferry icon in the menu bar.
2. Open settings (gear) to set the name phones see, the save folder, and auto-accept.
3. From Android, share something with Quick Share and choose your Mac. Confirm the PIN if prompted.
4. Accept the request on the Mac (unless auto-accept is on).

To send: on the phone, set Quick Share visibility to **Everyone** and keep the screen on. In the Ferry menu, click the share icon, then click the phone and choose files (or drop files on it). Check the PIN matches, then accept on the phone.

## Limits

- **Sending is files only** — no folders, links, or text yet; the phone must be visible to everyone on the same network
- **Network reachability required** — Ferry uses Bonjour discovery and a TCP connection; Bluetooth scanning does not bridge separate networks
- **Unsigned for Gatekeeper** — a local build is fine for you; strangers downloading a zip will hit macOS quarantine until there is a notarized release
- Protocol compatibility depends on the Android Quick Share implementation; treat this as best-effort

## Layout

| Path | Role |
|------|------|
| `App/` | SwiftUI menu-bar app |
| `Sources/FerryKit/` | Receiver, crypto, framing, file store |
| `Protos/` | Google Nearby Share `.proto` definitions (Apache-2.0) |
| `Scripts/` | Build and proto generation |
| `Tests/` | Protocol and receiver tests |

## License

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).

Quick Share / Nearby Share protocol buffers are Copyright Google LLC, also under Apache-2.0. Ferry is not affiliated with Google.
