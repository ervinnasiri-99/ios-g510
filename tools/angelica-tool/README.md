# angelica-tool

Unified MIT-licensed Rust CLI for the **Xiaomi Redmi 9C (`angelica` / `M2006C3MG`)** iOS port, following the single-binary subcommand architecture of [`akshaynexus/iOSPlus10` (`tools/op10tool`)](https://github.com/akshaynexus/iOSPlus10) and [`akshaynexus/OneiOS` (`tools/oneios-tool`)](https://github.com/akshaynexus/OneiOS).

## Subcommands

- `angelica-tool hw-check [hardware.toml]` — Validates `angelica` DRAM bounds (`0x40000000..0xFFFFFFFF`), checks for overlaps across ATF/TEE/framebuffer reserved regions, and verifies GPT LBA bounds against the 32 GB Samsung `BJTD4R` eMMC (`61,071,360` sectors).
- `angelica-tool adt <hardware.toml> <out.adt.bin>` — Generates the deterministic binary hardware descriptor table (`ANGADT01`) consumed by `mtkloader` and the `MT6765` XNU platform expert (replaces Python `adt.py`).
- `angelica-tool emmc-log <raw-dump.bin>` — Extracts and formats early XNU crash/serial logs written to `flashinfo` (`mmcblk0p43`, LBA `0x3a35fdf`) or `ramoops` (`0x47c90000`).
- `angelica-tool fw-extract [proprietary-files.txt] [out-dir]` — Pulls local `MT6631` Wi-Fi/BT and `FT8632` touch firmware from a connected Redmi 9C over `adb` into git-ignored `firmware-extracted/` and prints SHA-256 digests.
- `angelica-tool boot-info <boot.img>` — Parses Android/MediaTek `BOOT!` v0/v1/v2 image headers (`kernel_addr`, `ramdisk_addr`, `dtb_addr`, page size, total size vs 64 MiB `mmcblk0p33` limit).
- `angelica-tool simg2img <sparse.img> <raw.img>` — Converts Android sparse images (`0xed26ff3a`) to raw images (adapted from MIT `op10tool` sparse specification).
- `angelica-tool im4p-info <file.im4p>` — Inspects Apple ASN.1 DER `IM4P` payload containers (fourcc tag, description, payload offset & size).
