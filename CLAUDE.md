# CLAUDE.md — ios-g510 (General Mobile GM 21 Plus / `G510`)

See [AGENTS.md](AGENTS.md) and [REFS.toml](REFS.toml) for the complete hardware map, reference commits, crate-import rules, and tracker workflow.

## Language & Crate-Import Rules

1. **Import before writing:** use popular `crates.io` libraries (`clap`, `flate2`, `crc32fast`, `sha1`, `sha2`, `object`, `addr2line`, `plist`, `ureq`, `android-sparse`, `lzfse_rust`, etc.) and `akshaynexus/OneiOS` MIT crates (`oneios-ksym`, `oneios-sym`, `oneios-log`, `oneios-ioslog`, `oneios-a64`, `oneios-image`, `oneios-ios`, `oneios-tweaks`, `oneios-phone`, `oneios-common`) via `Cargo.toml`, and call `op10tool` (`akshaynexus/iOSPlus10`) and `oneios-tool` (`akshaynexus/OneiOS`) behind the central **`g510-tool`** CLI (`boot-log`, `panic`, `log --follow`, `ctl`, `phone`).
2. **Write new code in Rust** only when no crate above covers it (boot tools, loaders, UEFI apps, host tools, services, and `#![no_std]` hardware drivers in `drivers/g510-hw` behind thin C/C++ shims).
3. **C/C++ strictly where Rust cannot go:** XNU kernel internals, IOKit C++ `IOService` classes, patches to existing C/C++ code, and vendor ABIs. No Python in anything shipped or run on the device.
4. **Safety & Attribution:** credit all reused crates/repos in `CREDITS.md`; GPL Linux drivers are hardware references only. Never flash, `fastboot boot`, or wipe partitions without explicit user approval and verified backups in `backups/`. Never commit keys, `.env`, IPSWs, or vendor blobs.

## iOSOnAnd tracker

This port is at https://hackios.appaiproxy.com/device/general-mobile-gm-21-plus (repo `ervinnasiri-99/ios-g510`, phone `general-mobile-gm-21-plus`). Follow `.claude/skills/iosonand-tracker/SKILL.md` (latest at https://hackios.appaiproxy.com/SKILL.md):

- keep `cli.mjs` outside the repo (`~/.local/share/iosonand/cli.mjs`) and read/verify its `sha256` before running;
- follow `~/.config/iosonand/agent-prefs.json` (`updates: auto`, `posts: ask`); ask once if missing;
- always ask and show the exact file and caption before uploading any image or video (`--photo`, `media-upload`, `update` with files);
- never include personal data, vendor files, or API keys; only claim what a log, capture, or pushed doc shows.
