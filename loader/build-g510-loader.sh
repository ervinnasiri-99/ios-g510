#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Build `libg510_hw.a` (Rust `aarch64-unknown-none`), `g510-shim.Image`, and `mtkloader.bin`
# for General Mobile GM 21 Plus (`G510`, 720x1600 stride=2944 @ 0x7e250000, ramoops @ 0x47c90000).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MAPLE_LOADER_DIR="${1:?usage: build-g510-loader.sh <path-to-mapple_loader> <out-dir>}"
OUT_DIR="${2:?usage: build-g510-loader.sh <path-to-mapple_loader> <out-dir>}"
mkdir -p "$OUT_DIR"

echo "== [1/3] Building #![no_std] Rust driver library libg510_hw.a (aarch64-unknown-none) =="
RUSTFLAGS="-C relocation-model=pic -C target-feature=+strict-align,-neon,-fp-armv8 -C panic=abort" \
  cargo build --release --target aarch64-unknown-none \
  --manifest-path "$REPO_ROOT/drivers/g510-hw/Cargo.toml"

RUST_LIB="$REPO_ROOT/target/aarch64-unknown-none/release/libg510_hw.a"
cp "$RUST_LIB" "$OUT_DIR/libg510_hw.a"

echo "== [2/3] Building g510 EL1 boot shim (720x1600, stride=2944, FB=0x7e250000) =="
SHIM_WORK="$(mktemp -d)"
trap 'rm -rf "$SHIM_WORK"' EXIT
cp -R "$MAPLE_LOADER_DIR/shim/." "$SHIM_WORK/"
cp "$REPO_ROOT/loader/g510_shim.c" "$SHIM_WORK/g510_shim.c"

python3 - "$SHIM_WORK/start.S" "$SHIM_WORK/console.h" <<'PY'
import sys
p_s, p_c = sys.argv[1], sys.argv[2]
txt = open(p_s, "r", encoding="utf-8").read()
old_start = """_start:
\tmsr\tdaifset, #0xf
\tmov\tx19, x0\t\t\t/* DTB pointer from ABL */"""
new_start = """_start:
\tmsr\tdaifset, #0xf
\tmov\tx19, x0\t\t\t/* DTB pointer from LK */
\tmrs\tx1, CurrentEL
\tcmp\tx1, #0x8
\tb.ne\t.Lg510_at_el1
\tmrs\tx1, midr_el1
\tmsr\tvpidr_el2, x1
\tmrs\tx1, mpidr_el1
\tmsr\tvmpidr_el1_skip
.Lg510_vmpidr:
\tmsr\tvmpidr_el2, x1
\tmov\tx1, #(1 << 31)
\tmsr\thcr_el2, x1
\tmsr\tvttbr_el2, xzr
\tmsr\tcptr_el2, xzr
\tmsr\tmdcr_el2, xzr
\tmov\tx1, #3
\tmsr\tcnthctl_el2, x1
\tmsr\tcntvoff_el2, xzr
\tmrs\tx1, S3_4_C12_C9_5
\torr\tx1, x1, #9
\tmsr\tS3_4_C12_C9_5, x1
\tisb
\tmovz\tx1, #0x0800
\tmovk\tx1, #0x30d0, lsl #16
\tmsr\tsctlr_el1, x1
\tisb
\tadr\tx1, .Lg510_at_el1
\tmsr\telr_el2, x1
\tmov\tx1, #0x3c5
\tmsr\tspsr_el2, x1
\teret
.Lg510_at_el1:""".replace("\tmsr\tvmpidr_el1_skip\n.Lg510_vmpidr:\n", "")
assert old_start in txt, "unexpected shim/start.S _start header"
open(p_s, "w", encoding="utf-8").write(txt.replace(old_start, new_start, 1))

ctxt = open(p_c, "r", encoding="utf-8").read()
g510_block = """#if defined(G510)
#define FB_BASE\t\t0x7e250000UL\t/* Live LK atag,videolfb on GM 21 Plus (G510) */
#define FB_W\t\t720
#define FB_H\t\t1600
#define FB_STRIDE\t2944
#elif defined(SPACED)"""
assert "#if defined(SPACED)" in ctxt, "unexpected console.h layout"
open(p_c, "w", encoding="utf-8").write(ctxt.replace("#if defined(SPACED)", g510_block, 1))
PY

CFLAGS="--target=aarch64-none-elf -O2 -ffreestanding -nostdlib -fno-pic -mgeneral-regs-only -mstrict-align -fno-stack-protector -Wall -Wextra -DG510"
LLD="${LLD:-ld.lld}"
mkdir -p "$SHIM_WORK/out"

OBJS=()
for f in start.S g510_shim.c console.c fdt.c identity.c loader.c; do
  o="$SHIM_WORK/out/${f%.*}.o"
  clang $CFLAGS -c "$SHIM_WORK/$f" -o "$o"
  OBJS+=("$o")
done

READELF=$(command -v llvm-readelf || command -v aarch64-linux-gnu-readelf)
abs_count=$("$READELF" -r "${OBJS[@]:1}" | grep -c "R_AARCH64_ABS64" || true)
if [ "$abs_count" != "0" ]; then
  echo "ERROR: found $abs_count R_AARCH64_ABS64 relocations in G510 shim objects!" >&2
  exit 1
fi

"$LLD" -T "$SHIM_WORK/shim.ld" --build-id=none --gc-sections -N "${OBJS[@]}" "$RUST_LIB" -o "$OUT_DIR/g510-shim.elf"
"$LLD" -T "$SHIM_WORK/shim.ld" --build-id=none --gc-sections -N "${OBJS[@]}" "$RUST_LIB" --oformat=binary -o "$OUT_DIR/g510-shim.Image"
img_size=$(python3 -c "import struct,sys; d=open(sys.argv[1],'rb').read(64); print(struct.unpack_from('<Q', d, 16)[0])" "$OUT_DIR/g510-shim.Image")
python3 -c "import sys; f=open(sys.argv[1],'r+b'); f.truncate(int(sys.argv[2]))" "$OUT_DIR/g510-shim.Image" "$img_size"
gzip -9 -k -f "$OUT_DIR/g510-shim.Image"

echo "== [3/3] Building mtkloader.bin (lk-chain dual-boot loader for G510, FB=0x7e250000) =="
LDR_WORK="$(mktemp -d)"
mkdir -p "$LDR_WORK/mtk/loader" "$LDR_WORK/shim"
cp -R "$MAPLE_LOADER_DIR/mtk/loader/." "$LDR_WORK/mtk/loader/"
cp "$MAPLE_LOADER_DIR/shim/bootrec.h" "$LDR_WORK/shim/"
cp "$MAPLE_LOADER_DIR/shim/font.h" "$LDR_WORK/mtk/loader/font8x16.h"

python3 - "$LDR_WORK/mtk/loader/mtkdbg.h" "$LDR_WORK/mtk/loader/mtkloader.c" <<'PY'
import re, sys
p_dbg, p_ldr = sys.argv[1], sys.argv[2]
txt = open(p_dbg, "r", encoding="utf-8").read()
rep = {
    r"#define RAMOOPS_CONSOLE\s+0x[0-9a-fA-F]+ULL": "#define RAMOOPS_CONSOLE      0x47c90000ULL",
    r"#define RAMOOPS_PMSG\s+0x[0-9a-fA-F]+ULL":    "#define RAMOOPS_PMSG         0x47cd0000ULL",
    r"#define LK_FB_BASE\s+0x[0-9a-fA-F]+ULL":      "#define LK_FB_BASE           0x7e250000ULL",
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
cp "$LDR_WORK/mtk/loader/mtkloader.bin" "$OUT_DIR/g510-mtkloader.bin"
ls -lh "$OUT_DIR"
