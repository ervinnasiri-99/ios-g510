# angelica-tool

Unified MIT-licensed Rust CLI for the **Xiaomi Redmi 9C (`angelica` / `M2006C3MG`)** iOS port, following the single-binary subcommand architecture of [`akshaynexus/iOSPlus10` (`tools/op10tool`)](https://github.com/akshaynexus/iOSPlus10) and [`akshaynexus/OneiOS` (`tools/oneios-tool`)](https://github.com/akshaynexus/OneiOS).

## Subcommands

- `angelica-tool hw-check [hardware.toml]` — Validates `angelica` DRAM bounds (`0x40000000..0xFFFFFFFF`), checks for overlaps across ATF/TEE/framebuffer reserved regions, and verifies GPT LBA bounds against the 32 GB Samsung `BJTD4R` eMMC (`61,071,360` sectors).
- `angelica-tool adt <hardware.toml> <out.adt.bin>` — Generates the deterministic binary hardware descriptor table (`ANGADT01`) consumed by `mtkloader` and the `MT6765` XNU platform expert (replaces Python `adt.py`).
- `angelica-tool emmc-log <raw-dump.bin>` — Extracts and formats early XNU crash/serial logs written to `flashinfo` (`mmcblk0p43`, LBA `0x3a35fdf`) or `ramoops` (`0x47c90000`).
- `angelica-tool fw-extract [proprietary-files.txt] [out-dir]` — Pulls local `MT6631` Wi-Fi/BT and `FT8632` touch firmware from a connected Redmi 9C over `adb` into git-ignored `firmware-extracted/` and prints SHA-256 digests.
- `angelica-tool boot-info <boot.img>` — Parses Android/MediaTek `BOOT!` v0/v1/v2 image headers (`kernel_addr`, `ramdisk_addr`, `dtb_addr`, page size, total size vs 64 MiB `mmcblk0p33` limit).
- `angelica-tool payload-prep <kernel> <in-xnu.bin> <shim.Image> <out-xnu.bin> <out-xnup.bin> [--cmdline <str>]` — Patches `MAPPLEPL` boot-args (`mp_bootrec=0 mp_mem4g=0 mp_fb_flip=0 ...`) and sets opaque `0xff000000` alpha on `_vc_colors` (32-bpp column) for MediaTek `DISP_OVL0`, then repacks `XNUP`.
- `angelica-tool boot-pack <stock-boot.img> <shim.Image.gz> <xnu.bin> <out-boot.img>` — Packs a standalone Android Boot v2 test image (`angelica-shim.Image.gz` + `xnu.bin` + stock `dtb`) with physical overlap verification and FIPS 180-4 SHA-1 header ID.
- `angelica-tool boot-chain <stock-boot.img> <mtkloader.bin> <xnup.bin> <out-dual-boot.img>` — Pure-Rust implementation of Open Mapple's `lk-chain` dual-boot packer (`mtkloader.bin` @ `+0x0` + stock Android `Image` @ `+0x40000` + `xnup.bin` @ `+0x40000 + align16(android_n)`, RFC 1952 gzip9 OS byte `3`).
- `angelica-tool simg2img <sparse.img> <raw.img>` — Converts Android sparse images (`0xed26ff3a`) to raw images (adapted from MIT `op10tool` sparse specification).
- `angelica-tool im4p-info <file.im4p>` — Inspects Apple ASN.1 DER `IM4P` payload containers (fourcc tag, description, payload offset & size).
