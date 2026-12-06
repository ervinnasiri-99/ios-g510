# `g510-tool` — Central Build, Phone & Boot-Debug CLI for `G510`

`g510-tool` is the single Rust entry point for developing, staging, and debugging the General Mobile GM 21 Plus (`G510` / `MT6765G`) iOS port. Instead of reimplementing standard formats or symbolizers, it imports `crates.io` libraries (`clap`, `flate2`, `crc32fast`, `sha1`, `sha2`, `object`, `addr2line`, `plist`, `android-sparse`, `lzfse_rust`, `ureq`) and `akshaynexus/OneiOS` MIT crates (`oneios-json`, plus `oneios-ksym`, `oneios-sym`, `oneios-log`, `oneios-ioslog`, `oneios-a64`, `oneios-image`, `oneios-ios`, `oneios-tweaks`, `oneios-phone` on Unix), and delegates to installed `op10tool` (`akshaynexus/iOSPlus10`) and `oneios-tool` (`akshaynexus/OneiOS`).

## Subcommands

### Central Boot Debugging & Phone Management
- `g510-tool boot-log [--adb | --usb | --file <dump.bin>] [--out <dir>] [--count <N>] [--mkarea <super.bin>]`
  - Pulls `flashinfo` (`mmcblk0p46`, LBA `0x07334000`, 16 MiB) and `/sys/fs/pstore` (`ramoops`) over `adb` (when booted into Android 12 `slot _a`), or queries the live USB command server on `192.168.7.2:5141`, and decodes every `NEGRBLOG`/`NEGRBOOT` boot slot using `op10tool bootlog`.
- `g510-tool panic [--file <log_or_dump>] [--kernel <kernel.macho>]`
  - Extracts the latest `panic(cpu ...)` report and backtrace from `flashinfo`/`ramoops`/log files and symbolizes kernel addresses via `oneios-tool sym kernel` / `oneios-ksym` (Unix) or `object` + `addr2line` Mach-O/DWARF lookup (cross-platform).
- `g510-tool log [--follow] [--mode usb|adb] [--host 192.168.7.2] [--port 5140]`
  - Live console viewer: binds UDP `0.0.0.0:5140` (sending a `settime` wake frame to `192.168.7.2:5141` for native USB Ethernet gadget boots) or streams `adb` kernel/session logs (`pstore` / `dmesg` / `oneios-tool phone log`).
- `g510-tool ctl <args...>`
  - Delegates directly to `op10tool ctl` (`ping`, `log`, `bootlog`, `settime`, `reboot`, `bootloader`, `poweroff`) over UDP `5141`.
- `g510-tool phone <status | backup-pull | backup-check | oneios ...>`
  - Inspects connected `G510` slot/bootloader/partition state over ADB, pulls read-only partition backups (`boot_a`, `boot_b`, `lk_a`, `lk_b`, `dtbo_a`, `vbmeta_a`, `flashinfo`) into git-ignored `backups/` with SHA-256 manifest verification, or forwards hosted commands to `oneios-tool phone`.

### Board & Boot Image Packaging
- `g510-tool hw-check [--hardware device/general/g510/hardware.toml]`
- `g510-tool boot-chain <stock_boot.img> <android.Image> <mtkloader.Image> <xnup.bin> <out_boot.img>`
- `g510-tool boot-pack <stock_boot.img> <shim.gz> <xnu.bin> <out_boot.img>`
- `g510-tool boot-info <boot.img>`
- `g510-tool emmc-log <dump.bin>`
- `g510-tool adt <hardware.toml> <out.bin>`
- `g510-tool adt-check <out.bin>`
