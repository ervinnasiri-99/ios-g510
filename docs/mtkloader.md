# mtkloader for G510

Source: [open-mapple/mapple_loader](https://github.com/open-mapple/mapple_loader), path `mtk/loader/`, built by `mtk/loader/build.sh`. License MIT (`LICENSE`, `NOTICE`).

Prebuilt used for local format verification: [Open Mapple release `spaced-1.0`](https://github.com/open-mapple/mapple_releases/releases/tag/spaced-1.0), asset `mtkloader.bin`.

| File | Bytes | SHA-256 |
|---|---|---|
| `mtkloader.bin` | 48008 | `8d2257962411564332a20c2c3b84b202219312d2ac122610e3ef5d0abd841535` |
| `mtkloader-split.bin` | 51352 | `6b52a9dc76d67af8a20230fffb3d3b3792beff01f77444dab98afe9c794a066e` |

Both digests match the release's `SHA256SUMS`. `mtkloader.bin` is an ARM64 Image (magic `ARM\x64` at `0x38`, 48008 bytes, under the 0x40000 chain offset).

The binary is kept in the git-ignored `backups/mapple-release/` directory and is never committed. `g510-tool boot-chain` places it at `+0x0` of the chain blob, the stock Android ARM64 Image at `+0x40000`, and the XNUP payload after that.

Verification with the G510 stock `boot_a.img` and the 27,516,928-byte stock kernel:

```
g510-tool boot-chain boot_a.img android.Image mtkloader.bin test.xnup chained.img
  loader=48008 B @ +0x0 | Android=27516928 B @ +0x40000 | XNUP @ +0x1a7e000
chained.img: 23,791,616 B (22.69 MiB), fits 32 MiB boot_a
```

The XNUP in that test was a synthetic 38-byte placeholder used only to prove the chain layout; no XNU kernel or shim was flashed or booted.
