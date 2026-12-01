# g510-tool

Rust host tool for the GM 21 Plus (G510) port. No third-party crates.

## hw-check

```
cargo run -p g510-tool -- hw-check [--hardware device/general/g510/hardware.toml]
```

Reads the board file and compares `device.model`, `device.codename` (`ro.product.board`), `device.soc`, the Android major version and the unlocked boot state against the connected phone through `adb shell getprop`. Mismatches exit non-zero. It does not read or write partitions and does not flash anything.

## boot-pack

```
cargo run -p g510-tool -- boot-pack <stock_boot.img> <shim.gz> <xnu.bin> <out_boot.img>
```

Builds an Android Boot Image v2 with the shim in the kernel slot and the MAPPLEPL XNU payload in the ramdisk slot, keeping the stock DTB. Layout checks use the G510's 32 MiB `boot_a` partition and the lower of the two measured framebuffer bases. The output is a file only; nothing is flashed. Boot-image parsing, SHA-1 image ID and page alignment follow the MIT `angelica-tool` in this repository.

## boot-chain

```
cargo run -p g510-tool -- boot-chain <stock_boot.img> <android.Image> <mtkloader.Image> <xnup.bin> <out_boot.img>
```

Builds Open Mapple's `lk-chain` layout: mtkloader at `+0x0`, the stock Android ARM64 Image at `+0x40000`, XNUP after it, gzip-wrapped into the stock boot image's kernel slot. The caller supplies an already-decompressed Android Image; the tool never decompresses vendor images. Gzip is level 9 with the Unix OS byte (`flate2`, MIT), matching Open Mapple's `gzip9()` and fitting the G510's 32 MiB `boot_a`. With the real 27,516,928-byte stock Image the chained boot image assembled to 23,769,088 bytes (22.67 MiB) and the decompressed chain blob was verified: loader ARM64 magic, Android size `0x1a3e000`, XNUP at `+0x1a7e000`.
