# Credits & Upstream Licenses

This port builds upon open-source work from the iOS-on-Android and Rust ecosystems. Every reused or imported component retains its original license and copyright notice (pinned commit SHAs are recorded in [REFS.toml](REFS.toml)):

1. **ios-angelica (`ssstelarix/ios-angelica`)**
   - **License:** MIT.
   - **Used for:** Direct parent fork for `MT6765G`: Open Mapple build/loader integration, 8-bit `MSDC0` PIO GPT/HFS+ bring-up, and ARMv8.0 LSE atomic emulation (`angelica_lse_emu.h`).

2. **Open Mapple** (`open-mapple/manifest`, `open-mapple/xnu_kernel_mediatek_common`, `open-mapple/mapple_loader`, `open-mapple/mapple_splitboot`, `open-mapple/mapple_releases`)
   - **License:** MIT (`mapple_loader`, `mapple_splitboot`, `manifest`, added MediaTek drivers) & Apple Public Source License 2.0 (`APPLE_LICENSE` for XNU `xnu-8796.141.3` modifications).
   - **Used for:** MediaTek XNU base architecture, `mtkloader` (`lk-chain` dual-boot), SplitBoot non-destructive rootfs hosting, `MT6631` Wi-Fi (`mt6631_wifi.c`), MediaTek Bluetooth (`mtk_bt.c`), MediaTek AFE audio (`mtk_audio.c`, `mapple_audio.c`), and `musb-hdrc` USB link (`usb_link.c`).

3. **OneiOS (`akshaynexus/OneiOS`)**
   - **License:** MIT, Copyright (c) akshaynexus.
   - **Used for:** Imported Cargo crates (`oneios-common`, `oneios-ksym`, `oneios-sym`, `oneios-log`, `oneios-ioslog`, `oneios-a64`, `oneios-image`, `oneios-ios`, `oneios-tweaks`, `oneios-phone`), `oneios-tool` CLI delegation in `tools/g510-tool`, and `AppleVideoToolboxParavirtualizationDriver` HEVC tile-session (`ests`/`epti`/`etil`/`ecti`) specification (`kernel/patches/oneios-hosted/codec/README.md`).

4. **iOSPlus10 (`akshaynexus/iOSPlus10`)**
   - **License:** MIT, Copyright (c) akshaynexus.
   - **Used for:** `op10tool` CLI delegation in `tools/g510-tool` (`bootlog` decode, `ctl` over UDP 5141, `img2simg`/`simg2img`, `hfs-size`, `ipsw-get`, `im4p`), `0367-negroni-bootlog` 8-slot CRC-checked `NEGRBLOG` disk ring layout, and `0360-negroni-panic-usb` `kPEPanicDiagnosticsDone` polled USB panic-hold architecture.

5. **UniXNU-dandelion & NativeMsdc** (`licg89/UniXNU-dandelion`, `mouseos/NativeMsdc`)
   - **License:** BSD-2-Clause-Patent (`mouseos/NativeMsdc`) & UniXNU board documentation.
   - **Used for:** `MT6765` (`blossom` family) `11230000.mmc` eMMC reference (`NativeMsdc`), `GopFramebuffer` legacy display notes, and Cortex-A53 `fairplayd` launchd timeout mitigation.

6. **HakiOS, ios-sweet & ios-viva** (`oosexgang/hakios-xnu-kernel`, `dipa-studio/ios-sweet`, `Nik300/ios-viva`)
   - **License:** MIT (added driver/shim files) & APSL 2.0 (XNU modifications).
   - **Used for:** `-20 dB` speaker protection (`speaker_guard`) and XNU ARM64 mobile patches.

7. **crates.io Rust Libraries**
   - `clap` (MIT OR Apache-2.0), `flate2` (MIT OR Apache-2.0), `crc32fast` (MIT OR Apache-2.0), `sha1` / `sha2` (MIT OR Apache-2.0), `object` (MIT OR Apache-2.0), `addr2line` / `gimli` (MIT OR Apache-2.0), `plist` (MIT), `android-sparse` (MIT OR Apache-2.0), `ureq` (MIT OR Apache-2.0).

8. **Linux Kernel & Mesa 3D** (Hardware Specification Reference Only for GPL-2.0; MIT for Mesa)
   - Linux `drivers/input/touchscreen/nt36523/`, `drivers/power/supply/cw2015_battery.c`, `drivers/gpu/drm/imagination/`, and MediaTek `mt6765` device trees are consulted strictly for hardware register offsets and wire packet formats; no GPL code is copied into MIT/APSL components. Mesa `src/imagination` is MIT-licensed.
