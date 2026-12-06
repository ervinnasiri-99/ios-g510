# AGENTS.md — ios-g510 (General Mobile GM 21 Plus / `G510`)

Forked from `ssstelarix/ios-angelica` (MIT). Target: General Mobile GM 21 Plus, model `G510`, board `k65v1_64_bsp`, MediaTek `MT6765G` (Helio G37), PowerVR Rogue GE8320, 4 GiB RAM, 64 GB eMMC (`SLD64G`), `720x1600` Novatek `nt36525_hdp_dsi_vdo_boe_drip_incell` DSI video-mode IPS panel, Novatek `NT36525` (`NVT-ts`) SPI1 touch.

## Language & Crate-Import Rules

1. **Do not rewrite logic that already exists in popular Rust libraries or reference crates:**
   - **Popular `crates.io` crates first** for standard formats and protocols (`clap`, `flate2`, `crc32fast`, `sha1`, `sha2`, `android-sparse`, `lzfse_rust`, `lzma-rs`, `zip`, `plist`, `simple_asn1`, `object`, `goblin`, `gimli`, `addr2line`, `macos-unifiedlogs`, `ureq`, `uefi`, etc.).
   - **Import `akshaynexus/OneiOS` library crates directly in `Cargo.toml` as Cargo git dependencies** (MIT, pinned in `REFS.toml`; e.g. `oneios-ksym`, `oneios-sym`, `oneios-log`, `oneios-ioslog`, `oneios-a64`, `oneios-image`, `oneios-ios`, `oneios-tweaks`, `oneios-phone`, `oneios-common`).
   - **Install and invoke existing Rust CLIs via Cargo instead of reimplementing them:** `op10tool` (`cargo install --git https://github.com/akshaynexus/iOSPlus10 op10tool`) and `oneios-tool` (`cargo install --git https://github.com/akshaynexus/OneiOS oneios-tool`), exposed behind our single central debug/build CLI **`g510-tool`** (`boot-log`, `panic`, `log --follow`, `ctl`, `phone`, `hw-check`, `boot-chain`, `boot-info`, `adt`).
2. **Only when nothing above covers it, write new code in Rust:** boot tools, loaders, UEFI apps (`uefi` crate), host and flashing tools, daemons, services, and `#![no_std]` driver logic (`drivers/g510-hw`) behind a thin C/C++ shim.
3. **Use C or C++ only where Rust cannot go:** XNU itself, IOKit's C++ `IOService` interfaces, patches to existing C/C++ code, and vendor ABIs.
4. **No Python in anything that ships or runs on the device.** Python is acceptable only for small host-side dev scripts.
5. **Licenses & Attribution:** preserve licenses and credit every imported or reused crate/repo in `CREDITS.md` and `REFS.toml`. GPL Linux drivers (e.g. `nt36523`, `imagination`, `mt6765` DTS) are hardware register/protocol references only and are never copied into MIT/APSL code.
6. **Safety & Verification:** never flash, `fastboot boot`, resize partitions, or wipe data on the connected phone without asking first and verifying SHA-256 backups exist in git-ignored `backups/`. Never commit API keys, `.env` files, IPSWs, vendor firmware, or extracted blobs. Record firmware SHA-256 hashes only in `proprietary-files.txt`.

## iOSOnAnd tracker

This port is at https://hackios.appaiproxy.com/device/general-mobile-gm-21-plus (repo `ervinnasiri-99/ios-g510`, phone `general-mobile-gm-21-plus`). Follow the `iosonand-tracker` skill (`.claude/skills/iosonand-tracker/SKILL.md`; latest at https://hackios.appaiproxy.com/SKILL.md):

- keep `cli.mjs` outside the repo (`~/.local/share/iosonand/cli.mjs`) and read/verify its `sha256` before running;
- ask once how tracker updates and release posts should go (`auto`, `ask`, `off` in `~/.config/iosonand/agent-prefs.json`; current: `updates: auto`, `posts: ask`), and update after a phone boot or release as chosen;
- always ask and show the exact file and caption before uploading any screenshot or clip (`--photo`, `media-upload`, `update` with files), even with `updates: auto`;
- sign in only by gist proof (`node ~/.local/share/iosonand/cli.mjs login`) or a scoped `TRACKER_TOKEN=ion_...`; never put a key in a tracked file, commit, log, issue, or PR;
- never include personal data, serials, IMEIs, vendor blobs, or keys in a detail, note, or caption; only claim what a build, boot log, capture, or pushed doc on `G510` shows (anything unproven stays `unknown`);
- read before writing (`status-get --device general-mobile-gm-21-plus`, `areas`), and cite a public commit, pushed doc, or release as `--source`;
- if the tracker is unreachable, use `queue ...` and `flush` later.
