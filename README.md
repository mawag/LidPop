# LidPop

**English** | [简体中文](README_zh.md)

[![CI][ci-badge]][ci-url]
[![Release][release-badge]][release-url]
![macOS][macos-badge]
![Rust][rust-badge]
![Swift][swift-badge]
[![License][license-badge]][license-url]

[ci-badge]: https://img.shields.io/github/actions/workflow/status/mawag/LidPop/ci.yml?branch=main&label=CI&logo=githubactions&logoColor=white
[ci-url]: https://github.com/mawag/LidPop/actions/workflows/ci.yml
[release-badge]: https://img.shields.io/github/v/release/mawag/LidPop?include_prereleases&label=Release&logo=github
[release-url]: https://github.com/mawag/LidPop/releases
[macos-badge]: https://img.shields.io/badge/macOS-13%2B%20%28Universal%29-000000?logo=apple&logoColor=white
[rust-badge]: https://img.shields.io/badge/Rust-Core-DEA584?logo=rust&logoColor=white
[swift-badge]: https://img.shields.io/badge/Swift-5.9%2B-F05138?logo=swift&logoColor=white
[license-badge]: https://img.shields.io/github/license/mawag/LidPop?label=License
[license-url]: LICENSE

An open-source Bluetooth headphone companion that lives in the macOS menu bar. Open the case near your Mac and a popup appears with battery levels, one click connects and switches the audio output, and you can change the noise-control mode right from the same panel. It works with Apple / Beats and Xiaomi / Redmi headphones.

> LidPop is in early preview (`v0.1.0`). It is built as a **Rust core engine + UniFFI + native SwiftUI / AppKit** app. The macOS experience comes first; more headphone brands and desktop platforms are planned.

<p align="center"><img src="docs/assets/popup-demo.gif" alt="LidPop proximity popup: the headphones unfold in 3D with live battery and noise-control mode" width="340"></p>

## What it does

- **Lid-open proximity popup with 3D motion.** LidPop listens passively to BLE advertisements and triggers on a signal-strength window plus a cooldown lock. The popup is a native frosted-glass floating panel that does not steal focus from full-screen IDEs or videos. In-ear models play a four-stage damped-spring lid opening with both earbuds rising; over-ear models unfold and settle into a showcase angle. Switching noise-control modes sends an acoustic pulse through the visual, the replay button in the corner plays the opening again, and the auto-dismiss timer pauses while the pointer is over the popup. It stays quiet during screen sharing or full-screen presentations, and any unknown device can be ignored with one click.
- **Live battery and menu bar controls.** Over-ear models get a horizontal battery card; true-wireless models get three ring gauges for left bud, right bud and case. The menu bar can show the lowest battery of the connected headphone, the active device is expanded on top when you open it, and a one-line log strip slides out into a full log drawer. Non-headphone Bluetooth devices are filtered out automatically, and connected headphones refresh their battery levels on system power-source events. If Bluetooth is off or LidPop was denied access, the panel says so and links straight to the right page in System Settings.
- **Switch the output, never the microphone.** Connecting only changes the system default audio *output*. The input is never moved to the headphones, so audio does not drop to low-quality HFP call mode. Once it takes effect, the main button changes to "Already the default output (click to switch back to speakers)".
- **Cross-brand noise control.** Options are rendered from what each device actually supports (segmented capsule plus a three-state acoustic ripple for noise cancelling / transparency), with no hard-coded brand branches. The current state is synced silently right after connecting.
- **Visual proximity calibration and preferences.** A single two-column page shows the live signal bar with the fast-popup and normal thresholds overlaid. You can pause the readout, manage renamed/bound and ignored devices, and set the menu bar style, motion preference, interface language and launch at login.
- **Local popup skins.** The built-in look is procedural vector art. Drop transparent PNG / WebP / HEIC images into `~/Library/Application Support/LidPop/Skins/<name>/` and hit Refresh in Device Manager to swap the popup artwork without restarting; models a skin doesn't cover fall back to the vector art. See the [skin spec](docs/skins.md) (Chinese). You can also pick the look for a single device by hand when its broadcast doesn't reveal the color.
- **Local battery tracking and analytics (V1).** Records only your paired headphones on disk by month—nothing is uploaded, and no extra Bluetooth polling is used. A standalone `Swift Charts` window shows battery curves, measured full runtime by usage profile, TWS left/right balance, and retention trends against your own early baseline, with options to exclude outlier runs, reset the baseline, and export CSV / JSON—without inventing fake battery-health percentages.
- **English and Simplified Chinese.** The interface follows the system language by default, and you can switch between English and 简体中文 in Settings without relaunching.

## Supported devices

| Brand / model | Proximity popup & battery | Connect / switch output | Noise control (off / ANC / transparency) | Notes |
| :--- | :---: | :---: | :---: | :--- |
| **Beats Studio Pro** | ✅ | ✅ | ✅ | Native CoreAudio `'lstm'` control, verified on real hardware |
| **Redmi Buds 5 Pro** | ✅ | ✅ | ✅ | RFCOMM RCSP with mutual authentication, verified on real hardware |
| **AirPods family** | ✅ (AirPods 2 verified) | ✅ | 🚧 Pro / 4 ANC needs verification | Lid-open & connect popups, 1% native battery and auto UUID binding; Pro ANC reports welcome |
| **Bose** | 📋 Planned (researched) | — | — | BMAP protocol, unauthenticated ops and transport plan are documented; see the [Bose protocol research](docs/bose-protocol-research.md) (Chinese) |
| **Huawei / Samsung / Sony** | 📋 Planned | — | — | Protocol research is done and the unified model has room for them, see the [protocol reference](docs/protocols.md) (Chinese) |

See [DEVICES.md](DEVICES.md) for the full compatibility matrix, hardware-verification backlog, and the most wanted capture samples.

### How it compares

| Feature | LidPop | AirBuddy 3 | ToothFairy |
| :--- | :---: | :---: | :---: |
| License / price | Open source (MIT) | Paid | Paid |
| Apple / Beats + Xiaomi / Redmi | ✅ | Apple / Beats only | Generic Bluetooth |
| Switch output without moving mic | ✅ | — | — |
| Cross-brand noise control | ✅ | Apple / Beats | — |
| Local-only battery runtime analytics | ✅ | Alerts / widgets | Battery indicator |

## Download and install (macOS 13+)

1. Download the latest `LidPop-macos-universal.dmg` (and optional `.sha256`) from [Releases](https://github.com/mawag/LidPop/releases). The same package targets both Apple silicon (`arm64`) and Intel (`x86_64`). **Note:** `arm64` is verified on real hardware; `x86_64` passes CI build/link checks but has not yet been run on an Intel Mac (feedback welcome).
2. Open the DMG and drag LidPop into the Applications folder.
3. Optional integrity check: `shasum -a 256 -c LidPop-macos-universal.dmg.sha256`
4. Before the first launch, run `xattr -cr /Applications/LidPop.app` once in a terminal. The app is ad-hoc signed and not notarized, so without this step macOS reports it as "damaged". See "First launch" below for why.
5. Launch LidPop from Applications and allow Bluetooth access when asked.

## Build from source (macOS 13+)

### Requirements
- macOS 13.0 or later
- Rust toolchain (`rustup` / `cargo`). The exact version is pinned in `rust-toolchain.toml` and installed automatically by `rustup`.
- Swift 5.9+ (the one that ships with Xcode or the Xcode Command Line Tools is enough)

### Build and run

```bash
git clone https://github.com/mawag/LidPop.git
cd LidPop

# Run the Rust core unit tests
cargo test --workspace

# Build the Rust FFI, generate the Swift bindings and package target/LidPop.app
./scripts/build-macos.sh
open target/LidPop.app
```

Add `--debug` for faster builds while developing:

```bash
./scripts/build-macos.sh --debug
```

By default only the host architecture is built. To package a universal DMG or the full Release bundle (arm64 + x86_64) in one command:

```bash
# Build universal app and DMG (writes target/LidPop-macos-universal.dmg; host arch without --universal)
./scripts/build-macos.sh --universal --dmg

# Build the full Release bundle (universal .app + DMG + Zip + SHA256)
./scripts/build-macos.sh --release
```

### First launch (Gatekeeper and Bluetooth permission)

1. **Unnotarized app warning.** Local builds and release artifacts are ad-hoc signed for now. A DMG downloaded from the internet carries a quarantine flag, and the app you drag out of it inherits that flag, so installing from the DMG does not skip this step. If macOS says the app is "damaged" or "cannot verify the developer" the first time you open it, run this once in a terminal:
   ```bash
   xattr -cr /Applications/LidPop.app   # or wherever you put LidPop.app
   ```
2. **Bluetooth permission.** LidPop asks for Bluetooth access on first launch; click "Allow". If you missed the prompt, enable `LidPop` under System Settings → Privacy & Security → Bluetooth; the "Open Settings" button in the menu bar panel takes you there. If you grant permission after launching, opening the panel shows a "Bluetooth permission enabled — restart to apply" prompt with a one-click "Restart Now" button.
3. **Logs.** Click "View logs" at the bottom of the menu bar panel (you can switch between error / info / debug levels, or open the log in an external app from the drawer), or read `~/Library/Logs/LidPop/lidpop.log`.

## Standalone device capture CLI

Want to help add support for your headphones without cloning the repo? Download the standalone universal binary `lidpop-capture-macos-universal` from [Releases](https://github.com/mawag/LidPop/releases) and run it (or run `./scripts/capture-device.sh` from a local clone). It guides you through recording battery/status info and Bluetooth packets, automatically sanitizes personal data, and bundles everything into a `.zip`:

```bash
# Build the standalone universal capture CLI locally
./scripts/build-macos.sh --universal --capture

# Or run the wizard directly
./scripts/capture-device.sh
```

For manual scanning or offline replay, you can also run `lidpop-cli` directly:

```bash
# Scan and print nearby Apple / Xiaomi headphone advertisements
cargo run -p lidpop-cli -- scan --vendor all --duration 20

# Record a sample and look for bytes that change
cargo run -p lidpop-cli -- scan --vendor apple --duration 40 --record /tmp/sample.jsonl
cargo run -p lidpop-cli -- inspect /tmp/sample.jsonl
```

## Docs and contributing

The documents under `docs/` are currently written in Chinese only.

- [Supported devices](DEVICES.md): full compatibility matrix and most wanted hardware captures
- [Architecture](docs/architecture.md) (Chinese): layers, directory layout and the proximity debounce state machine
- [Protocol reference](docs/protocols.md) (Chinese): how different brands talk over Bluetooth, with field notes
- [Bose protocol research](docs/bose-protocol-research.md) (Chinese): BMAP protocol breakdown, unauthenticated operations and integration plan
- [Skin spec](docs/skins.md) (Chinese): local popup skin directory layout, naming convention and fallback rules
- [Add a new device](docs/add-a-device.md) (Chinese): record and sanitize advertisement samples for your headphones with the CLI
- [Contributing](CONTRIBUTING.md) (Chinese): local checks, sanitization rules and PR notes
- [Roadmap](docs/roadmap.md) (Chinese): what is planned and what has been decided
- [Security policy](SECURITY.md) and [Code of conduct](CODE_OF_CONDUCT.md)

Issues and pull requests are welcome, in English or Chinese. Support for more models is the most useful thing you can bring.

## Disclaimer and credits

- LidPop is an independent personal open-source project. It is not affiliated with Apple, Beats, Xiaomi, Redmi or any other hardware vendor, and it is not an official client.
- The protocol notes draw on public material from open-source projects including `librepods`, `capod`, `BeatsBar`, `BudsLink`, `MiBudsClient`, `Gadgetbridge`, `OpenFreebuds`, `GalaxyBudsClient`, `SonyHeadphonesClient` and `based-connect`.
- Released under the [MIT License](LICENSE).
