# Real G510 chained boot image (built, not flashed)

All inputs are open-source release artifacts or files supplied by the operator. Binaries stay in git-ignored `backups/` and are never committed.

## Inputs

| File | Source | SHA-256 |
|---|---|---|
| `boot_a.img` | operator stock ROM | from `GM21-Plus-G510` |
| `android.Image` | extracted from `boot_a.img` | `1092d01ed9991e6d3c32199e9fb01a3baaa891814fd03b1538458581b5dcc7fe` |
| `mtkloader.bin` | Open Mapple `spaced-1.0` | `8d2257962411564332a20c2c3b84b202219312d2ac122610e3ef5d0abd841535` |
| `xnu.template` | Open Mapple `spaced-1.0` | `7fba7a1800f056517e23c83a21bb111996a75111279319cbdc2d1724473f2a14` |
| `shim.Image` | Open Mapple `spaced-1.0` | `27ae66f7998b40f4fbe901739bd5a094e72d53dfe69163e283b01803d593f6fb` |
| `kernel` | Open Mapple `spaced-1.0` | `f6a2808131732803b8066cb4f8074928c131b826bdf87ced83639dfb274e5eba` |

All release digests match `SHA256SUMS`.

## Build

```sh
# Host-only split of the stock boot image
python3 scripts/extract_stock.py boot_a.img

# Real XNUP with the G510 command line from device/general/g510/device.conf
angelica-tool payload-prep kernel xnu.template shim.Image real-xnu.bin real.xnup \
  --cmdline "<device.conf cmdline>"

# Real mtkloader + real stock kernel + real XNUP
g510-tool boot-chain boot_a.img android.Image mtkloader.bin real.xnup chained-final.img
```

`payload-prep` reported `phys=0xc0000000+0x7df00000` and `_vc_colors alpha patched=false` — the Mach-O symbol was not found in this release kernel, so the console alpha patch did not apply. The XNU command line was patched into the MAPPLEPL payload.

## Result

- `real.xnup`: 12,695,808 B, sha256 `3523819cb427b203c276e8b9415b1693c2ed9cb2c07615089861a9ec26306894`.
- `chained-final.img`: 28,479,488 B (27.16 MiB), fits the 32 MiB `boot_a`.
- Decompressed chain blob: 40,474,880 B. Loader at `+0x0` with ARM64 magic, Android Image size `0x1a3e000` at `+0x40000`, XNUP at `+0x1a7e000`; the XNUP slice hash equals `real.xnup`.

Nothing was flashed or booted. This is a built artifact, not a device-verified boot.
