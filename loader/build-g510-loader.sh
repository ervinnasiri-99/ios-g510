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
\torr\tx1, x1, #1
\torr\tx1, x1, #8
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
.Lg510_at_el1:"""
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
    r"#define RAMOOPS_CONSOLE\s+0x[0-9a-fA-F]+ULL": "#define RAMOOPS_CONSOLE      0x47d1f000ULL",
    r"#define RAMOOPS_PMSG\s+0x[0-9a-fA-F]+ULL":    "#define RAMOOPS_PMSG         0x47d60000ULL",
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

# Dynamically locate LK's active OVL0 framebuffer layer (0..3) scanning 0x7e250000 on MT6765G.
old_disp = """static uint64_t fb_base;
static uint32_t fb_pitch;

/* LK's layer as OVL0 scans it, if it is where LK said; LK's values otherwise. */
static void display_find(void)
{
\tuint32_t addr = rd32(OVL0_BASE + OVL_FB(OVL_L0_ADDR));
\tuint32_t pitch = rd32(OVL0_BASE + OVL_FB(OVL_L0_PITCH)) & 0xffff;

\tfb_base = LK_FB_BASE;
\tfb_pitch = LK_FB_PITCH;
\tif (addr >= LK_FB_BASE && addr < LK_FB_BASE + LK_FB_SIZE && pitch >= PANEL_W * 4 && pitch <= LK_FB_PITCH_MAX) {
\t\tfb_base = addr;
\t\tfb_pitch = pitch;
\t}
}

/* Opaque pixels only from here on: XNU's console writes alpha 0. */
static void display_alpha_off(void)
{
\tuint32_t con = rd32(OVL0_BASE + OVL_FB(OVL_L0_CON));
\twr32(OVL0_BASE + OVL_FB(OVL_L0_CON), con & ~(1u << 8));
\tout("OVL0 layer CON ");
\tout_hex(con);
\tout(" -> ");
\tout_hex(rd32(OVL0_BASE + OVL_FB(OVL_L0_CON)));

\t/*
\t * LK composes two layers: layer 0 is the picture, and layer 3 is its own overlay with the
\t * warning it prints on an unlocked phone ("Orange State: your device has been unlocked"),
\t * from a buffer of its own. Nothing of iOS writes to that buffer, so the words stayed on
\t * top of the home screen. Leave the overlay's layers out of what the hardware composes.
\t */
\tuint32_t src = rd32(OVL0_BASE + OVL_SRC_CON);
\twr32(OVL0_BASE + OVL_SRC_CON, src & (1u << OVL_FB_LAYER));"""

new_disp = """static uint64_t fb_base;
static uint32_t fb_pitch;
static uint32_t ovl_fb_layer = 0;
#undef OVL_FB
#define OVL_FB(reg) ((reg) + 0x20u * ovl_fb_layer)

/* Dynamically scan OVL0 layers 0..3 for LK's active 0x7e250000 framebuffer layer on MT6765G. */
static void display_find(void)
{
\tuint32_t src = rd32(OVL0_BASE + OVL_SRC_CON);
\tfb_base = LK_FB_BASE;
\tfb_pitch = LK_FB_PITCH;
\tfor (uint32_t l = 0; l < 4u; l++) {
\t\tif (!(src & (1u << l)))
\t\t\tcontinue;
\t\tuint32_t addr = rd32(OVL0_BASE + OVL_L0_ADDR + 0x20u * l);
\t\tuint32_t pitch = rd32(OVL0_BASE + OVL_L0_PITCH + 0x20u * l) & 0xffffu;
\t\tif (addr >= LK_FB_BASE && addr < LK_FB_BASE + LK_FB_SIZE && pitch >= PANEL_W * 4 && pitch <= LK_FB_PITCH_MAX) {
\t\t\tovl_fb_layer = l;
\t\t\tfb_base = addr;
\t\t\tfb_pitch = pitch;
\t\t\treturn;
\t\t}
\t}
}

/* Opaque pixels only from here on: XNU's console writes alpha 0. */
static void display_alpha_off(void)
{
\tuint32_t con = rd32(OVL0_BASE + OVL_FB(OVL_L0_CON));
\twr32(OVL0_BASE + OVL_FB(OVL_L0_CON), con & ~(1u << 8));
\tout("OVL0 layer CON ");
\tout_hex(con);
\tout(" -> ");
\tout_hex(rd32(OVL0_BASE + OVL_FB(OVL_L0_CON)));

\tuint32_t src = rd32(OVL0_BASE + OVL_SRC_CON);
\tif (src & (1u << ovl_fb_layer))
\t\twr32(OVL0_BASE + OVL_SRC_CON, src & (1u << ovl_fb_layer));"""

assert old_disp in ltxt, "display_find/display_alpha_off block not matched in mtkloader.c"
ltxt = ltxt.replace(old_disp, new_disp, 1)

# Baseline-relative Volume Down detector on mtk-kpd (0x10010004..0x10010008) with 5s on-screen prompt.
old_vol = """static int volume_down_held(const char *what)
{
\tuint32_t run = 0;

\tout("hold volume down now for ");
\tout(what);
\tout(" (3 s)\\n");
\tfor (uint32_t t = 0; t < 30; t++) {
\t\trun = (rd32(0x10010004ULL) & (1u << 1)) ? 0 : run + 1;
\t\tif (run == 3) {
\t\t\treturn 1;
\t\t}
\t\tdbg_delay_ms(100);
\t}
\treturn 0;
}"""

new_vol = """#include "mtkpwrap.h"
#define G510_MT6357_TOPSTATUS 0x024u
#define G510_PMIC_VOLUP_MASK  (1u << 3)

static void g510_power_off(void)
{
\tuint16_t st = 0;
\tout("poweroff: VOL+ pressed, shutting down via PSCI SYSTEM_OFF\\n");
\tfb_rect(0, 560, PANEL_W, 240, 0xff201010u);
\tfbc.scale = 2;
\tfbc.x = 24;
\tfbc.y = 630;
\tfbc.fg = 0xffffaa40u;
\tfor (const char *c = "Powering off... (release VOL+)"; *c; c++)
\t\tfbcon_putc(*c);
\tfbc.scale = 1;
\t/* Wait up to 1.5s for VOL+ release so held key does not re-trigger */
\tfor (uint32_t i = 0; i < 30; i++) {
\t\tif (!pwrap_read(G510_MT6357_TOPSTATUS, &st) || (st & G510_PMIC_VOLUP_MASK))
\t\t\tbreak;
\t\tdbg_delay_ms(50);
\t}
\twdt_disable();
\tfb_rect(0, 0, PANEL_W, PANEL_H, 0xff000000u);
\tfor (;;) {
\t\tregister uint64_t x0 __asm__("x0") = 0x84000008ULL; /* PSCI_0_2_FN_SYSTEM_OFF */
\t\t__asm__ volatile("dsb sy\\n\\tisb\\n\\tsmc #0" : "+r"(x0) :: "x1", "x2", "x3", "memory");
\t\t__asm__ volatile("wfi");
\t}
}

static int volume_down_held(const char *what)
{
\tuint32_t run_dn = 0, run_up = 0;
\tuint32_t idle1 = rd32(0x10010004ULL), idle2 = rd32(0x10010008ULL);
\tuint16_t idle_pmic = 0;
\tint pmic_ok = pwrap_read(G510_MT6357_TOPSTATUS, &idle_pmic) && (idle_pmic & G510_PMIC_VOLUP_MASK);

\tout("press VOL- for ");
\tout(what);
\tout(" or VOL+ for poweroff (5 s), KP_MEM1=");
\tout_hex(idle1);
\tout(" TOPSTATUS=");
\tout_hex(idle_pmic);
\tout("\\n");
\tfb_rect(0, 560, PANEL_W, 230, 0xff102040u);
\tfbc.scale = 2;
\tfbc.x = 24;
\tfbc.y = 590;
\tfbc.fg = 0xff40ff40u;
\tfor (const char *c = "Press VOL- now for iOS/XNU (5s)"; *c; c++)
\t\tfbcon_putc(*c);
\tfbc.x = 24;
\tfbc.y = 645;
\tfbc.fg = 0xffffaa40u;
\tfor (const char *c = "Press VOL+ now to Power Off"; *c; c++)
\t\tfbcon_putc(*c);
\tfbc.x = 24;
\tfbc.y = 700;
\tfbc.fg = 0xffffffffu;
\tfor (const char *c = "No key = boot Android 12"; *c; c++)
\t\tfbcon_putc(*c);
\tfbc.scale = 1;

\tfor (uint32_t t = 0; t < 50; t++) {
\t\tuint32_t down1 = idle1 & ~rd32(0x10010004ULL);
\t\tuint32_t down2 = idle2 & ~rd32(0x10010008ULL);
\t\tuint16_t pmic_st = idle_pmic;
\t\tint up = pmic_ok && pwrap_read(G510_MT6357_TOPSTATUS, &pmic_st) && !(pmic_st & G510_PMIC_VOLUP_MASK);
\t\trun_dn = (down1 || down2) ? run_dn + 1 : 0;
\t\trun_up = up ? run_up + 1 : 0;
\t\tif (run_dn >= 2) {
\t\t\treturn 1;
\t\t}
\t\tif (run_up >= 2) {
\t\t\tg510_power_off();
\t\t}
\t\tdbg_delay_ms(100);
\t}
\treturn 0;
}"""

assert old_vol in ltxt, "volume_down_held block not matched in mtkloader.c"
ltxt = ltxt.replace(old_vol, new_vol, 1)

old_plog_rst = "\t}\n\n\tplog_reset();\n#if UFS_PROBE && SOC_IS_MT6781"
new_plog_rst = "\t}\n\n\t/* G510: preserve prior XNU console-ramoops-0 when booting Android */\n#if UFS_PROBE && SOC_IS_MT6781"
old_boot_choice = "\tif (!boot_choice()) {\n\t\tchain_android();\n\t}"
new_boot_choice = "\tif (!boot_choice()) {\n\t\tchain_android();\n\t}\n\tplog_reset();"
assert old_plog_rst in ltxt, "plog_reset anchor not matched in mtkloader.c"
assert old_boot_choice in ltxt, "boot_choice anchor not matched in mtkloader.c"
ltxt = ltxt.replace(old_plog_rst, new_plog_rst, 1).replace(old_boot_choice, new_boot_choice, 1)

old_pmsg = """static int pmsg_take(const char *flag, uint32_t n)
{
\tvolatile struct ramoops_hdr *h = (volatile struct ramoops_hdr *)RAMOOPS_PMSG;
\tvolatile char *d = (volatile char *)(RAMOOPS_PMSG + sizeof(struct ramoops_hdr));
\tuint32_t cap = RAMOOPS_PMSG_SIZE - sizeof(struct ramoops_hdr);
\tint found = 0;

\tif (h->sig != RAMOOPS_SIG || h->size > cap) {
\t\treturn 0;
\t}
\tfor (uint32_t at = 0; at + n <= cap; at++) {
\t\tuint32_t k = 0;
\t\twhile (k < n && d[at + k] == flag[k]) {
\t\t\tk++;
\t\t}
\t\tif (k == n) {
\t\t\tfor (k = 0; k < n; k++) {
\t\t\t\td[at + k] = '-';
\t\t\t}
\t\t\tfound = 1;
\t\t}
\t}
\treturn found;
}"""

new_pmsg = """static int pmsg_take_zone(uint64_t base, uint32_t zone_size, const char *flag, uint32_t n)
{
\tvolatile struct ramoops_hdr *h = (volatile struct ramoops_hdr *)base;
\tvolatile char *d = (volatile char *)(base + sizeof(struct ramoops_hdr));
\tuint32_t cap = zone_size - sizeof(struct ramoops_hdr);
\tint found = 0;

\tif (h->sig != RAMOOPS_SIG || h->size > cap) {
\t\treturn 0;
\t}
\tfor (uint32_t at = 0; at + n <= cap; at++) {
\t\tuint32_t k = 0;
\t\twhile (k < n && d[at + k] == flag[k]) {
\t\t\tk++;
\t\t}
\t\tif (k == n) {
\t\t\tfor (k = 0; k < n; k++) {
\t\t\t\td[at + k] = '-';
\t\t\t}
\t\t\tfound = 1;
\t\t}
\t}
\tif (found) {
\t\t__asm__ volatile("dsb sy" ::: "memory");
\t}
\treturn found;
}

static int pmsg_take(const char *flag, uint32_t n)
{
\tint a = pmsg_take_zone(RAMOOPS_PMSG, RAMOOPS_PMSG_SIZE, flag, n);
\tint b = pmsg_take_zone(RAMOOPS_CONSOLE, RAMOOPS_CONSOLE_SIZE, flag, n);
\treturn a || b;
}"""

assert old_pmsg in ltxt, "pmsg_take block not matched in mtkloader.c"
ltxt = ltxt.replace(old_pmsg, new_pmsg, 1)

open(p_ldr, "w", encoding="utf-8").write(ltxt)
PY

printf 'CONFIG_SOC="mt6765"\n' > "$LDR_WORK/.config"
(
  cd "$LDR_WORK/mtk/loader"
  TOUCH_IMG=none LLD="$LLD" bash ./build.sh splitboot -DXNU_SHIM=1
)
cp "$LDR_WORK/mtk/loader/mtkloader.bin" "$OUT_DIR/g510-mtkloader.bin"
ls -lh "$OUT_DIR"
