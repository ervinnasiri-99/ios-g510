# ios-angelica — iOS on Xiaomi Redmi 9C (`angelica` / `M2006C3MG`)

Native XNU / iOS 16.5–16.7.16 dual-boot port for the **Xiaomi Redmi 9C** (`angelica`, `M2006C3MG`, MediaTek Helio G35 `MT6765G`), built on the **Open Mapple** MediaTek kernel & `mtkloader` architecture with `MT6765` SoC/eMMC bring-up components.

- **iOSOnAnd Tracker:** https://hackios.appaiproxy.com/device/redmi-9c
- **Boot Mode:** Dual-boot (`lk-chain` via `mtkloader` in `boot` `mmcblk0p33` + non-destructive SplitBoot slice in `userdata` `mmcblk0p41`, keeping Android 14 intact)
- **Language Policy:** All new host tools, boot/ADT utilities, daemons, and standalone driver state machines are written in **Rust** (`tools/angelica-tool` + `#![no_std]` staticlibs). C/C++ is used strictly for XNU kernel internals, IOKit C++ `IOService` shims, and upstream patches. No Python ships or runs on the device.

## Verified Target Hardware (`M2006C3MG` / `angelica_global`)

| Component | Hardware Detail |
| :--- | :--- |
| **SoC** | MediaTek Helio G35 (`MT6765G`, `mediatek,MT6765`), 8× Cortex-A53 (`arm64`) |
| **RAM** | 3 GiB LPDDR4X (`0x40000000..0xFFFFFFFF`) |
| **Storage** | 32 GB eMMC 5.1 (`11230000.mmc`, Samsung `BJTD4R`, `61,071,360` sectors × 512 B) |
| **Display** | 6.53" IPS `720 × 1600` @ 60 Hz (`dsi0@14014000`, FB `0x7ec50000`, `stride = 2944` B) |
| **Touch** | FocalTech `FT8632` (`IC ID 0x8632`, FW `0xa5`) on `spi3.0` (`11013000.spi`, rst `503`, int `329`, irq `17`) |
| **Buttons** | `mtk-kpd` (`10010000.kp`, Vol-) + `MT6357` PMIC keys (`1000d000.pwrap`, Power / Vol+) |
| **GPU** | Imagination PowerVR Rogue GE8320 |
| **Wi-Fi / BT** | MediaTek CONNSYS `0x6765` (`gen4m`) + `MT6631` (`wifi@18000000`, FW `CERVINO_SOC1_0_E1_ASIC`) |
| **Audio** | MediaTek AFE (`audio@11220000`) + `MT6357` codec (guarded at -20 dB via `speaker_guard`) |
| **Reset / Log** | MTK `toprgu` (`0x10007000`); early eMMC log at `flashinfo` (`mmcblk0p43`, LBA `0x3a35fdf`) & `ramoops` (`0x47c90000`) |

## Repository Layout

- `device/xiaomi/angelica/` — Board config (`device.conf`, `hardware.toml`, `proprietary-files.txt`)
- `kernel/mediatek/mt6765/` — `MT6765` SoC register map, `toprgu` watchdog, eMMC log console & MSDC glue
- `drivers/` — `#![no_std]` Rust driver logic (`ft8632-touch`, `toprgu-wdt`) + thin C/IOKit shims
- `tools/angelica-tool/` — Unified Rust CLI workspace (ADT builder, eMMC/ramoops log reader, ADB firmware extractor, `boot.img` packer, sparse image & IM4P helpers adapted from MIT `op10tool` & `oneios-tool`)

## Credits & Licenses

See [CREDITS.md](CREDITS.md) for upstream attributions and licenses. Vendor firmware and Apple IPSW files are never committed to this repository.
