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
