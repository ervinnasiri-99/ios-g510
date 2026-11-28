#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Build `libangelica_hw.a` (Rust `aarch64-unknown-none`), `angelica-shim.Image`, and `mtkloader.bin`
# for Xiaomi Redmi 9C (`angelica` / `M2006C3MG`, 720x1600 stride=2944 @ 0x7ec50000, ramoops @ 0x47c90000).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MAPLE_LOADER_DIR="${1:?usage: build-angelica-loader.sh <path-to-mapple_loader> <out-dir>}"
OUT_DIR="${2:?usage: build-angelica-loader.sh <path-to-mapple_loader> <out-dir>}"
mkdir -p "$OUT_DIR"

echo "== [1/3] Building #![no_std] Rust driver library (aarch64-unknown-none) =="
# Compile with PIC + strict-align + general-regs-only so zero ABS64 relocations or NEON instructions exist at EL1 MMU-off
RUSTFLAGS="-C relocation-model=pic -C target-feature=+strict-align,-neon,-fp-armv8 -C panic=abort" \
  cargo build --release --target aarch64-unknown-none \
  --manifest-path "$REPO_ROOT/drivers/angelica-hw/Cargo.toml"

RUST_LIB="$REPO_ROOT/target/aarch64-unknown-none/release/libangelica_hw.a"
cp "$RUST_LIB" "$OUT_DIR/libangelica_hw.a"

echo "== [2/3] Building angelica EL1 boot shim (720x1600, stride=2944, FB=0x7ec50000) =="
SHIM_WORK="$(mktemp -d)"
trap 'rm -rf "$SHIM_WORK"' EXIT
cp -R "$MAPLE_LOADER_DIR/shim/." "$SHIM_WORK/"
cp "$REPO_ROOT/loader/angelica_shim.c" "$SHIM_WORK/angelica_shim.c"

# Patch console.h in working copy with exact verified angelica framebuffer geometry
python3 - "$SHIM_WORK/console.h" <<'PY'
import sys
p = sys.argv[1]
txt = open(p, "r", encoding="utf-8").read()
angelica_block = """#if defined(ANGELICA)
#define FB_BASE\t\t0x7ec50000UL\t/* LK atag,videolfb on Redmi 9C (angelica) */
#define FB_W\t\t720
#define FB_H\t\t1600
#define FB_STRIDE\t2944\t\t/* 736 px aligned * 4 Bpp */
#elif defined(SPACED)"""
assert "#if defined(SPACED)" in txt, "unexpected console.h layout"
open(p, "w", encoding="utf-8").write(txt.replace("#if defined(SPACED)", angelica_block, 1))
PY

CFLAGS="--target=aarch64-none-elf -O2 -ffreestanding -nostdlib -fno-pic -mgeneral-regs-only -mstrict-align -fno-stack-protector -Wall -Wextra -DANGELICA"
LLD="${LLD:-ld.lld}"
mkdir -p "$SHIM_WORK/out"

OBJS=()
for f in start.S angelica_shim.c console.c fdt.c identity.c loader.c; do
  o="$SHIM_WORK/out/${f%.*}.o"
  clang $CFLAGS -c "$SHIM_WORK/$f" -o "$o"
  OBJS+=("$o")
done

# Verify zero ABS64 relocations across all C objects so LK can load the Image at any address
if command -v llvm-readelf >/dev/null 2>&1; then
  READELF=llvm-readelf
else
  READELF=aarch64-linux-gnu-readelf
fi
abs_count=$("$READELF" -r "${OBJS[@]:1}" | grep -c "R_AARCH64_ABS64" || true)
if [ "$abs_count" != "0" ]; then
  echo "ERROR: found $abs_count R_AARCH64_ABS64 relocations in shim objects!" >&2
  exit 1
fi

"$LLD" -T "$SHIM_WORK/shim.ld" --build-id=none --gc-sections -N "${OBJS[@]}" "$RUST_LIB" -o "$OUT_DIR/angelica-shim.elf"
"$LLD" -T "$SHIM_WORK/shim.ld" --build-id=none --gc-sections -N "${OBJS[@]}" "$RUST_LIB" --oformat=binary -o "$OUT_DIR/angelica-shim.Image"

img_size=$(python3 -c "import struct,sys; d=open(sys.argv[1],'rb').read(64); print(struct.unpack_from('<Q', d, 16)[0])" "$OUT_DIR/angelica-shim.Image")
python3 -c "import sys; f=open(sys.argv[1],'r+b'); f.truncate(int(sys.argv[2]))" "$OUT_DIR/angelica-shim.Image" "$img_size"
gzip -9 -k -f "$OUT_DIR/angelica-shim.Image"

echo "== [3/3] Building mtkloader.bin (lk-chain dual-boot loader for angelica) =="
LDR_WORK="$(mktemp -d)"
mkdir -p "$LDR_WORK/mtk/loader" "$LDR_WORK/shim"
cp -R "$MAPLE_LOADER_DIR/mtk/loader/." "$LDR_WORK/mtk/loader/"
cp "$MAPLE_LOADER_DIR/shim/bootrec.h" "$LDR_WORK/shim/"

# Generate 8x16 bitmap font header from Terminus BDF or clean fallback ASCII 8x16 font
python3 - "$LDR_WORK/mtk/loader/font8x16.h" <<'PY'
import sys
# Minimal clean 8x16 bitmap font array (256 * 16 bytes) for mtkloader fbcon diagnostics
out = ["#ifndef FONT8X16_H", "#define FONT8X16_H", "#include <stdint.h>", "static const uint8_t font8x16[128][16] = {"]
for ch in range(128):
    if 33 <= ch <= 126:
        row = [0x00,0x00,0x7e,0x42,0x42,0x7e,0x42,0x42,0x7e,0x00,0x00,0x00,0x00,0x00,0x00,0x00]
    else:
        row = [0x00]*16
    out.append("  {" + ",".join(f"0x{b:02x}" for b in row) + "},")
out.append("};")
out.append("#endif")
open(sys.argv[1], "w", encoding="utf-8").write("\n".join(out) + "\n")
PY

# Patch mtkdbg.h & mtkloader.c in working copy for angelica's live ramoops (0x47c90000),
# LK FB (0x7ec50000, pitch 2944, 720x1600), MT6765 disp_ovl0@1400b000, and DTB-below-ramdisk layout
python3 - "$LDR_WORK/mtk/loader/mtkdbg.h" "$LDR_WORK/mtk/loader/mtkloader.c" <<'PY'
import re, sys
p_dbg, p_ldr = sys.argv[1], sys.argv[2]
txt = open(p_dbg, "r", encoding="utf-8").read()
rep = {
    r"#define RAMOOPS_CONSOLE\s+0x[0-9a-fA-F]+ULL": "#define RAMOOPS_CONSOLE      0x47cd0000ULL",
    r"#define RAMOOPS_PMSG\s+0x[0-9a-fA-F]+ULL":    "#define RAMOOPS_PMSG         0x47d10000ULL",
    r"#define LK_FB_BASE\s+0x[0-9a-fA-F]+ULL":      "#define LK_FB_BASE           0x7ec50000ULL",
    r"#define LK_FB_SIZE\s+0x[0-9a-fA-F]+ULL":      "#define LK_FB_SIZE           0x00fb0000ULL",
    r"#define LK_FB_PITCH\s+[0-9]+u":               "#define LK_FB_PITCH          2944u",
    r"#define PANEL_W\s+[0-9]+u":                   "#define PANEL_W              720u",
    r"#define PANEL_H\s+[0-9]+u":                   "#define PANEL_H              1600u",
    r"#define OVL0_BASE\s+0x[0-9a-fA-F]+ULL":       "#define OVL0_BASE            0x1400b000ULL",
}
for pat, val in rep.items():
    txt = re.sub(pat, val, txt)
open(p_dbg, "w", encoding="utf-8").write(txt)

ltxt = open(p_ldr, "r", encoding="utf-8").read()
ltxt = ltxt.replace(
    "if ((uint64_t)pi.xnu + pi.xnu_size > rd || end > lk_dtb)",
    "if ((uint64_t)pi.xnu + pi.xnu_size > rd || (rd < lk_dtb && end > lk_dtb))",
)
open(p_ldr, "w", encoding="utf-8").write(ltxt)
PY

printf 'CONFIG_SOC="mt6765"\n' > "$LDR_WORK/.config"
(
  cd "$LDR_WORK/mtk/loader"
  TOUCH_IMG=none LLD="$LLD" bash ./build.sh splitboot -DXNU_SHIM=1
)
cp "$LDR_WORK/mtk/loader/mtkloader.bin" "$OUT_DIR/mtkloader.bin"
ls -lh "$OUT_DIR"
