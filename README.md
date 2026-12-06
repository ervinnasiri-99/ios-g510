# ios-g510 — iOS on General Mobile GM 21 Plus (`G510`)

Native XNU / iOS 16.5–16.7.16 dual-boot port for the **General Mobile GM 21 Plus** (`G510` / `k65v1_64_bsp`, MediaTek Helio G37 `MT6765G`), built on the **Open Mapple** MediaTek kernel & `mtkloader` architecture with `MT6765G` bring-up components, 8-slot `flashinfo` persistent boot logging, USB panic diagnostics, and a unified Rust host/debug CLI (`g510-tool`).

- **iOSOnAnd Tracker:** https://hackios.appaiproxy.com/device/general-mobile-gm-21-plus
- **Boot Mode:** Non-destructive A/B + SplitBoot dual-boot (`lk-chain` via `mtkloader` on inactive `boot_b` `mmcblk0p36` + SplitBoot rootfs image inside `userdata` `mmcblk0p44`, keeping Android 12 on `boot_a` untouched)
- **Central CLI:** `g510-tool` (`boot-log`, `panic`, `log --follow`, `ctl`, `phone`, `hw-check`, `boot-chain`, `boot-info`, `adt`) wrapping `akshaynexus/OneiOS` crates/`oneios-tool` and `akshaynexus/iOSPlus10` `op10tool`.

## Verified Target Hardware (`General Mobile GM 21 Plus` / `G510`)

All values below were verified directly on the connected `G510` via ADB and root sysfs/procfs (`device/general/g510/hardware.toml`):

| Component | Verified Hardware Detail |
| :--- | :--- |
| **SoC & CPU** | MediaTek Helio G37 (`MT6765G`, `mediatek,MT6765`), 8× ARM Cortex-A53 (`0xd03`), ARMv8.0-A (no PAC/LSE/FP16) |
| **RAM** | 4 GiB LPDDR4X (`0x40000000..0x13FFFFFFF`; safe high XNU region `0xC0000000..0x126FFFFFF` below `0x127000000` carveout) |
| **Storage** | 64 GB eMMC 5.1 (`SLD64G`, `120,832,000` sectors) on 8-bit `msdc0` (`0x11230000`, IRQ 79); A/B slots (`boot_a` `p23`, `boot_b` `p36`), `userdata` `mmcblk0p44` (`52.73 GiB`) |
| **Display** | 6.53" IPS `720 × 1600` @ 59.42 Hz (`nt36525_hdp_dsi_vdo_boe_drip_incell`, **DSI video mode**, FB `0x7E250000`, `stride = 2944` B), `MT6370` backlight/bias (`I2C5 0x34`) |
| **Touch** | Novatek `NT36525` (`NVT-ts` / `NVTCapacitiveTouchScreen`, `fw_ver=7`, `18×32` in-cell TDDI) on `spi1.0` (`0x1100A000`, rst GPIO `174`) |
| **Buttons** | `mtk-kpd` (`0x10010000`) + `MT6357` PMIC keys (`pwrap@1000d000`) |
| **GPU** | Imagination PowerVR Rogue GE8320 (`OpenGL ES 3.2 build 1.13@5776728`; CPU CoreAnimation → `IOMobileFramebuffer` bring-up first) |
| **Wi-Fi / BT** | MediaTek CONNSYS `0x6765` (`gen4m`, `0x18000000`, IRQ 268) + `MT6631` (`CERVINO_SOC1_0_E1_ASIC`) |
| **Audio** | MediaTek AFE (`0x11220000`, SRAM `0x11221000`) + `MT6357` codec (-20 dB speaker guard) |
| **Battery** | CellWise `CW2015` fuel gauge (`I2C0 0x62`) + `MT6357` gauge + `MT6370` charger (`I2C5 0x34`) |
| **Debug / Reset** | 8-slot `NEGRBLOG` persistent disk ring in `flashinfo` (`mmcblk0p46`, LBA `0x7334000`, 16 MiB) + `ramoops` (`0x47C90000`) + `musb-hdrc` (`0x11200000`) UDP `5140`/`5141` + `toprgu` (`0x10007000`) |

## Repository Layout

- `REFS.toml` — Pinned upstream/reference repositories, branches, commits, and licenses (local clones in git-ignored `refs/`)
- `device/general/g510/` — Live-verified board descriptor (`hardware.toml`) and build config (`device.conf`)
- `drivers/g510-hw/` — `#![no_std]` Rust hardware drivers (`toprgu` watchdog, `msdc0` PIO fence, 8-slot `NEGRBLOG` bootlog header/CRC core, Novatek `NT36525` SPI touch parser, `CW2015` fuel gauge)
- `kernel/mediatek/mt6765/` — Thin C/IOKit XNU platform shims (`g510_msdc.c`, `g510_bootlog.c`, `g510_usb_panic.c`, `mt6765_platform.c`)
- `tools/g510-tool/` — Central Rust host & debug CLI importing `OneiOS` crates and wrapping `op10tool` + `oneios-tool`

## Credits & Licenses

See [CREDITS.md](CREDITS.md) and [REFS.toml](REFS.toml). Vendor firmware, device backups, and Apple IPSW files are never committed to this repository.
