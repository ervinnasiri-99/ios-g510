# AGENTS.md — ios-g510 (General Mobile GM 21 Plus / `G510`)

Forked from `ssstelarix/ios-angelica` (MIT). Target: General Mobile GM 21 Plus, model `G510`, board `k65v1_64_bsp`, MediaTek `MT6765G` (Helio G35), PowerVR Rogue GE8320, 4 GB RAM, 64 GB eMMC, 720x1600 IPS panel.

## Language & Engineering Rules

1. **Write new code in Rust:** boot tools, loaders, UEFI apps (`uefi` crate), host and flashing tools, daemons, services, and driver logic behind a thin C/C++ shim MUST be Rust.
2. **Use C or C++ only where Rust cannot go:** XNU itself, IOKit's C++ `IOService` interfaces, patches to existing C/C++ code, vendor ABIs.
3. **No Python in anything that ships or runs on the device.** Python is acceptable for small host-only dev scripts.
4. **Reuse before writing:** extend the MIT Rust tools `akshaynexus/iOSPlus10` (`tools/op10tool`) and `akshaynexus/OneiOS` (`tools/oneios-tool`, `runtime/`) as subcommands in `tools/g510-tool`, preserving licenses and credits in `CREDITS.md`. GPL Linux drivers are a hardware reference, not code to copy.
5. **Safety & Verification:** never flash, resize partitions, or wipe data on the connected phone without asking first and verifying backups exist in `backups/` (git-ignored). Never commit API keys, `.env` files, IPSWs, vendor firmware or extracted blobs. Record firmware SHA-256 hashes only in the device's `proprietary-files.txt`. Only claim hardware areas work when a build, boot log, photo or video on `G510` shows it; unproven stays `unknown`.

## iOSOnAnd tracker

This port is at https://hackios.appaiproxy.com/device/general-mobile-gm-21-plus (repo `ervinnasiri-99/ios-g510`, phone `general-mobile-gm-21-plus`). Follow the `iosonand-tracker` skill (`.claude/skills/iosonand-tracker/SKILL.md`; latest at https://hackios.appaiproxy.com/SKILL.md):

- keep `cli.mjs` outside the repo (`~/.local/share/iosonand/cli.mjs`) and read/verify its sha256 before running;
- tracker prefs for this repo and phone: `updates: auto`, `posts: ask`, `asked: 2026-11-30` in `~/.config/iosonand/agent-prefs.json`. After a phone boot or release, update areas, features, GPU record and GPU issues when `auto`, and report what changed; publish release/progress text only after a yes;
- always ask and show the exact file and caption before uploading any screenshot or clip (`--photo`, `media-upload`, `update` with files), even with `updates: auto`;
- sign in only by gist proof (`node ~/.local/share/iosonand/cli.mjs login`) or a scoped `TRACKER_TOKEN=ion_...`; never put a key in a tracked file, commit, log, issue or PR;
- never include personal data, serials, IMEIs, vendor blobs or keys in a detail, note or caption; only claim what a log, capture or pushed doc shows;
- read before writing (`<CLI> status-get --device general-mobile-gm-21-plus`, `<CLI> areas`), and cite a public commit, pushed doc or release as `--source`;
- if the tracker is unreachable, use `<CLI> queue ...` and flush later.
