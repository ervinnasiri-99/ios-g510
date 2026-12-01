# Credits & Upstream Licenses

This port builds upon open-source work from the iOS-on-Android community. Every reused component retains its original license and copyright notice:

1. **Open Mapple** (`open-mapple/manifest`, `open-mapple/xnu_kernel_mediatek_common`, `open-mapple/mapple_loader`, `open-mapple/xnu_device_realme_spaced`)
   - **License:** MIT (`mapple_loader`, `manifest`, added MediaTek files) & Apple Public Source License 2.0 (`APPLE_LICENSE` for XNU `xnu-8796.141.3` modifications).
   - **Used for:** MediaTek XNU base architecture, `mtkloader` (`lk-chain` dual-boot), `MT6631` Wi-Fi (`mt6631_wifi.c`, `mt6631_wlan.c`, `mt6631_wpa.c`), MediaTek Bluetooth (`mtk_bt.c`, `MappleBluetooth.cpp`), MediaTek AFE audio (`mtk_audio.c`), and PMIC drivers.

2. **UniXNU-dandelion & NativeMsdc** (`licg89/UniXNU-dandelion`, `licg89/UniXNU-mt6765-common`, `mouseos/NativeMsdc`)
   - **License:** BSD-2-Clause-Patent (`mouseos/NativeMsdc`) & UniXNU board documentation.
   - **Used for:** `MT6765` (`blossom` family) hardware discoveries: `11230000.mmc` eMMC host driver (`NativeMsdc`), `toprgu` (`0x10007000`) hardware reset sequence, eMMC sector crash logging concept, and `vm_compressor=2` 3–4 GB RAM tuning.

3. **iOSPlus10 (`op10tool`)** (`akshaynexus/iOSPlus10`, `tools/op10tool`)
   - **License:** MIT, Copyright (c) akshaynexus.
   - **Used for:** Rust host CLI architecture and sparse image / IPSW / IM4P handling patterns in `tools/angelica-tool`.

4. **OneiOS (`oneios-tool` & `codec`)** (`akshaynexus/OneiOS`, `tools/oneios-tool`, `runtime/bridges/encoder`, `kernel/patches/oneios-hosted/codec/README.md`)
   - **License:** MIT, Copyright (c) akshaynexus.
   - **Used for:** Unified Rust subcommand workspace layout, kernel/panic log tooling patterns, and `AppleVideoToolboxParavirtualizationDriver` HEVC snapshot (`white-widgets`) specification.

5. **HakiOS, ios-sweet & ios-viva** (`oosexgang/hakios-xnu-kernel`, `dipa-studio/ios-sweet`, `Nik300/ios-viva`, `wyruzz/ios-SM-A037F`)
   - **License:** MIT (added driver/shim files) & APSL 2.0 (XNU modifications).
   - **Used for:** `speaker_guard.c` (-20 dB speaker protection), XNU ARM64 mobile patches, and `MT6765` `720x1600` CPU `IOMobileFramebuffer` validation reference.

6. **Open Mapple release `spaced-1.0` prebuilt loader** (`open-mapple/mapple_releases`, `mtkloader.bin`)
   - **License:** MIT, from `open-mapple/mapple_loader` (`mtk/loader/`, `LICENSE`, `NOTICE`).
   - **Used for:** `lk-chain` format verification and the loader slot in `g510-tool boot-chain`. SHA-256 and provenance are in `docs/mtkloader.md`; the binary stays in git-ignored `backups/` and is never committed.

7. **Linux Kernel & Mesa 3D** (Hardware Reference Only for GPL-2.0; MIT for Mesa)
   - Linux `drivers/gpu/drm/imagination/`, FocalTech `fts_ts`, and MediaTek `mt6765` device trees are consulted strictly as hardware register/protocol specifications; no GPL code is copied into MIT/APSL kernel or Rust components. Mesa `src/imagination` is MIT-licensed.
