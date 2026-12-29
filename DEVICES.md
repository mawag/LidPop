# Supported Devices

This document tracks headphone compatibility across LidPop releases. If your headphones are not listed (or need real-hardware verification), please help by submitting a sanitized capture!

## Most Wanted Hardware Captures

We currently need real-hardware samples for:

1. **AirPods Pro / AirPods Pro 2 / AirPods 4 (ANC)** — verify CoreAudio `'lstm'` noise-control switching (ANC / Transparency / Adaptive / Off) and lid-open bytes.
2. **Bose QuietComfort / QC Ultra** — real RFCOMM / BLE GATT `0xFEBE` captures to validate our [BMAP protocol research](docs/bose-protocol-research.md) before writing the driver.
3. **More Xiaomi / Redmi earbuds** — confirm RCSP auth/command variants and `0xFD2D` pairing-mode flags across firmware versions.

### How to Submit a Sample

No source checkout or dev toolchain is required:

1. Download `lidpop-capture-macos-universal` from [Releases](https://github.com/mawag/LidPop/releases).
2. Run it in Terminal:
   ```bash
   chmod +x ~/Downloads/lidpop-capture-macos-universal
   xattr -cr ~/Downloads/lidpop-capture-macos-universal
   ~/Downloads/lidpop-capture-macos-universal
   ```
3. Open an issue with the [Device Support template](https://github.com/mawag/LidPop/issues/new?template=device_support.yml), drag in the generated `.zip`, and paste `report.md`.

The tool strips real MAC addresses, host address tails, and personal names locally before zipping. See [Add a New Device](docs/add-a-device.md) (Chinese) for details.

---

## Verified on Real Hardware

Tested on **Apple Silicon (`arm64`)**. Intel (`x86_64`) builds are included in the universal bundle and pass CI compilation, but have not yet been run on Intel hardware.

| Brand / Model | Protocol / Control Path | Popup & Battery | Connect (Output Only) | Noise Control | Wear / In-Ear | Notes |
| :--- | :--- | :---: | :---: | :---: | :---: | :--- |
| **Beats Studio Pro** | Apple Continuity + CoreAudio `'lstm'` | ✅ | ✅ | ✅ | ✅ | Full cycle verified on real hardware |
| **Redmi Buds 5 Pro** | Xiaomi `0xFD2D`/`0xFF00` + RFCOMM RCSP | ✅ | ✅ | ✅ | ✅ | Mutual auth, ANC levels and exact hardware ID verified |
| **AirPods (2nd gen)** | Apple Continuity + IOPS native priority | ✅ | ✅ | N/A | ✅ | 1% IOPS battery, lid open/close calibration, zero-guess UUID binding and system name sync |

---

## Definitions Ready — Needs Hardware Verification

These models already have identifiers and capability definitions in `lidpop-core`, but still need community hardware verification:

| Brand / Model | Expected Capabilities | Missing Verification |
| :--- | :--- | :--- |
| **AirPods Pro / Pro 2** | Popup, 1% IOPS battery, ANC / Transparency / Adaptive | Real-hardware `'lstm'` mode switching & lid-open bytes |
| **AirPods 3 / AirPods 4** | Popup, 1% IOPS battery, wear state | Real-hardware lid-open bytes & UUID binding |
| **AirPods 4 (ANC)** | Popup, 1% IOPS battery, ANC / Transparency / Adaptive | Real-hardware `'lstm'` mode switching & lid-open bytes |
| **AirPods Max (Lightning / USB-C)** | Over-ear popup, 1% IOPS battery, ANC / Transparency | Real-hardware verification & USB-C product ID confirmation |
| **Beats Solo 4 / Studio Buds+** | Popup, battery, (ANC on Studio Buds+) | Real-hardware product ID & mode switching |

---

## Researched & Planned Brands

We follow a sample-driven policy: no speculative driver skeletons without real captures or hardware.

| Brand | Status | Reference |
| :--- | :--- | :--- |
| **Bose** | Protocol researched (BMAP over RFCOMM / BLE GATT `0xFEBE`) | [docs/bose-protocol-research.md](docs/bose-protocol-research.md) (Chinese) |
| **Huawei** | Protocol notes recorded; awaiting real captures | [docs/protocols.md](docs/protocols.md) (Chinese) |
| **Samsung** | Protocol notes recorded; awaiting real captures | [docs/protocols.md](docs/protocols.md) (Chinese) |
| **Sony** | Protocol notes recorded; awaiting real captures | [docs/protocols.md](docs/protocols.md) (Chinese) |
