# g510-tool

Rust host tool for the GM 21 Plus (G510) port. No third-party crates.

## hw-check

```
cargo run -p g510-tool -- hw-check [--hardware device/general/g510/hardware.toml]
```

Reads the board file and compares `device.model`, `device.codename` (`ro.product.board`), `device.soc`, the Android major version and the unlocked boot state against the connected phone through `adb shell getprop`. Mismatches exit non-zero. It does not read or write partitions and does not flash anything.
