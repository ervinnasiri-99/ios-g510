#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Applies General Mobile GM 21 Plus (`G510` / `MT6765G`, 4 GiB RAM, `0x7e250000` video-mode FB,
# `flashinfo` `0x07334000` 8-slot bootlog) adaptations on top of `apply-angelica-xnu.sh`.
set -euo pipefail

XNU_DIR="${1:?usage: apply-g510-xnu.sh <path-to-xnu-tree>}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

bash "$SCRIPT_DIR/apply-angelica-xnu.sh" "$XNU_DIR"

cp "$SCRIPT_DIR/../../../drivers/g510-hw/include/g510_hw.h" "$XNU_DIR/bsd/dev/g510_hw.h"
cp "$SCRIPT_DIR/g510_msdc.c" "$XNU_DIR/bsd/dev/g510_msdc.c"
cp "$SCRIPT_DIR/g510_bootlog.c" "$XNU_DIR/bsd/dev/g510_bootlog.c"
cp "$SCRIPT_DIR/g510_usb_panic.c" "$XNU_DIR/bsd/dev/g510_usb_panic.c"
cp "$SCRIPT_DIR/g510_rootfs_prep.c" "$XNU_DIR/bsd/dev/g510_rootfs_prep.c"
cp "$SCRIPT_DIR/g510_battery.c" "$XNU_DIR/bsd/dev/g510_battery.c"
cp "$SCRIPT_DIR/NVT36525Touch.cpp" "$XNU_DIR/iokit/Kernel/arm/hid/NVT36525Touch.cpp"

echo "== Retargeting MT6765G XNU tree to G510 (FB 0x7e250000, L2 0x7e200000, live 4 GiB DRAM holes) =="

python3 - "$XNU_DIR" <<'PY'
import pathlib, sys

xnu = pathlib.Path(sys.argv[1])

# 1. Point early bootstrap console and start.s diagnostic bars at G510's live LK FB (0x7e250000 inside 2MB L2 0x7e200000)
for rel in ("osfmk/arm64/early_console.h", "osfmk/arm64/early_console.c", "osfmk/arm64/start.s"):
    p = xnu / rel
    t = p.read_text(encoding="utf-8")
    t = t.replace("0x7ec50000", "0x7e250000").replace("0x7ec00000", "0x7e200000").replace("#0x7ec5", "#0x7e25")
    t = t.replace("ANGELICA EARLY ", "G510 EARLY ")
    p.write_text(t, encoding="utf-8")

# 2. Replace Redmi 9C's 3 GiB mblock holes in arm_vm_init.c with live G510 `/proc/iomem` holes (64 KiB aligned)
avm = xnu / "osfmk/arm64/arm_vm_init.c"
atxt = avm.read_text(encoding="utf-8")
old_holes = """\t\tstatic const pmap_paddr_t angelica_holes[][2] = {
\t\t\t{ 0x8f000000ULL, 0x8f300000ULL }, /* 3,072 KiB mblock EMI-MPU */
\t\t\t{ 0x8fa00000ULL, 0x90000000ULL }, /* 6,144 KiB mblock EMI-MPU */
\t\t\t{ 0x9fee0000ULL, 0xa0000000ULL }, /* 1,152 KiB mblock EMI-MPU (64K aligned) */
\t\t\t{ 0xbe000000ULL, 0xbe400000ULL }, /* 4,096 KiB mblock EMI-MPU */
\t\t\t{ 0xbf000000ULL, 0xbf300000ULL }, /* 3,072 KiB mblock EMI-MPU */
\t\t\t{ 0xbfc00000ULL, 0xbfc20000ULL }, /*   128 KiB mblock EMI-MPU */
\t\t\t{ 0xbfe00000ULL, 0xbfe40000ULL }, /*   256 KiB mblock EMI-MPU */
\t\t\t{ 0xbff80000ULL, 0xc0000000ULL }, /*   512 KiB mblock EMI-MPU */
\t\t\t{ 0xcfff0000ULL, 0xd0000000ULL }, /*    64 KiB mblock EMI-MPU (64K aligned) */
\t\t};"""
new_holes = """\t\tstatic const pmap_paddr_t angelica_holes[][2] = {
\t\t\t{ 0x8d000000ULL, 0x8d300000ULL }, /* G510 /proc/iomem gap */
\t\t\t{ 0x8e000000ULL, 0x9e000000ULL }, /* G510 MD1 modem carveout (256 MiB) */
\t\t\t{ 0x9f3f0000ULL, 0x9ff00000ULL }, /* G510 /proc/iomem gap */
\t\t\t{ 0x9fff0000ULL, 0xa0000000ULL }, /* G510 64 KiB boundary gap */
\t\t\t{ 0xbe000000ULL, 0xbe400000ULL }, /* G510 4,096 KiB mblock EMI-MPU */
\t\t\t{ 0xbf000000ULL, 0xbf300000ULL }, /* G510 3,072 KiB mblock EMI-MPU */
\t\t\t{ 0xbfc00000ULL, 0xbfc20000ULL }, /* G510   128 KiB mblock EMI-MPU */
\t\t\t{ 0xbfe00000ULL, 0xbfe40000ULL }, /* G510   256 KiB mblock EMI-MPU */
\t\t\t{ 0xbff80000ULL, 0xc0000000ULL }, /* G510   512 KiB mblock EMI-MPU */
\t\t\t{ 0xcfff0000ULL, 0xd0000000ULL }, /* G510    64 KiB mblock EMI-MPU */
\t\t\t{ 0xfeff0000ULL, 0x100000000ULL }, /* G510 sub-4G reserved hole */
\t\t\t{ 0x127000000ULL, 0x140000000ULL }, /* G510 high DRAM reserved carveout */
\t\t};"""
assert old_holes in atxt, "angelica_holes block not matched in arm_vm_init.c"
avm.write_text(atxt.replace(old_holes, new_holes, 1), encoding="utf-8")

# 3. Register g510_msdc.c, g510_bootlog.c, g510_usb_panic.c in bsd/conf/files
bsd_files = xnu / "bsd/conf/files"
bftxt = bsd_files.read_text(encoding="utf-8")
old_usb_entry = "bsd/dev/usb_link.c\t\t\tstandard"
new_usb_entries = old_usb_entry + "\nbsd/dev/g510_msdc.c\t\t\tstandard\nbsd/dev/g510_bootlog.c\t\tstandard\nbsd/dev/g510_usb_panic.c\t\tstandard\nbsd/dev/g510_rootfs_prep.c\t\tstandard"
assert old_usb_entry in bftxt, "bsd/conf/files missing usb_link.c entry"
bsd_files.write_text(bftxt.replace(old_usb_entry, new_usb_entries, 1), encoding="utf-8")

# 4. Link kernel against Rust #![no_std] staticlib libg510_hw.a
makeinc = xnu / "makedefs/MakeInc.def"
mtxt = makeinc.read_text(encoding="utf-8")
old_arch_lib = "LD_KERNEL_ARCHIVES = $(LDFLAGS_KERNEL_SDK) -lfirehose_kernel"
new_arch_lib = "LD_KERNEL_ARCHIVES = $(LDFLAGS_KERNEL_SDK) -lfirehose_kernel -lg510_hw"
assert old_arch_lib in mtxt, "MakeInc.def missing LD_KERNEL_ARCHIVES line"
makeinc.write_text(mtxt.replace(old_arch_lib, new_arch_lib, 1), encoding="utf-8")

# 5. Retarget MT6781 USB T-PHY MMIO (0x11ca0300) to live G510 DTB usb-phy@11210000 (0x11cc0800)
usblink = xnu / "bsd/dev/usb_link.c"
utxt = usblink.read_text(encoding="utf-8")
assert "#define TPHY_PA         0x11ca0000u" in utxt, "usb_link.c TPHY_PA not matched"
utxt = utxt.replace("#define TPHY_PA         0x11ca0000u", "#define TPHY_PA         0x11cc0000u", 1)
utxt = utxt.replace("#define U2PORT          0x300", "#define U2PORT          0x800", 1)
usblink.write_text(utxt, encoding="utf-8")

# 6. Wire g510_xnu_bootlog_start() and g510_xnu_panic_hook() into MapplePlatformExpert
mpe = xnu / "iokit/Kernel/arm/MapplePlatformExpert.cpp"
mpetxt = mpe.read_text(encoding="utf-8")
old_decl = 'extern "C" void mapple_mem4g_report(void);        /* arm_vm_init.c: mp_mem4g\'s holes (MT6781 only) */'
new_decl = old_decl + '\nextern "C" void g510_xnu_bootlog_start(void);\nextern "C" void g510_xnu_panic_hook(unsigned int type);'
assert old_decl in mpetxt, "MapplePlatformExpert.cpp mapple_mem4g_report decl not matched"
mpetxt = mpetxt.replace(old_decl, new_decl, 1)

old_halt = "MapplePlatformExpert::haltRestart(unsigned int type)\n{\n\tstatic vm_offset_t toprgu;"
new_halt = (
    "MapplePlatformExpert::haltRestart(unsigned int type)\n{\n"
    "\tstatic vm_offset_t toprgu;\n\n"
    "\tif (type == kPEPanicDiagnosticsDone || type == kPEPanicRestartCPU || type == kPEPanicRestartCPUNoCallouts) {\n"
    "\t\tg510_xnu_panic_hook(type);\n"
    "\t}"
)
assert old_halt in mpetxt, "MapplePlatformExpert.cpp haltRestart not matched"
mpetxt = mpetxt.replace(old_halt, new_halt, 1)

old_start_end = "#if defined(MT6781)\n\tmapple_mem4g_report();\n#endif\n\treturn true;"
new_start_end = "#if defined(MT6781)\n\tmapple_mem4g_report();\n#endif\n\tg510_xnu_bootlog_start();\n\treturn true;"
assert old_start_end in mpetxt, "MapplePlatformExpert.cpp start() tail not matched"
mpe.write_text(mpetxt.replace(old_start_end, new_start_end, 1), encoding="utf-8")

# 7. Sync flashinfo bootlog immediately if root disk init fails
mtkufs = xnu / "bsd/dev/mtk_ufs.c"
mfstxt = mtkufs.read_text(encoding="utf-8")
old_root_err = "\tif (!su.ready) {\n\t\tint error = mtk_ufs_init();\n\t\tif (error) {\n\t\t\treturn error;\n\t\t}\n\t}"
new_root_err = (
    "\tif (!su.ready) {\n\t\tint error = mtk_ufs_init();\n\t\tif (error) {\n"
    "\t\t\textern void g510_xnu_bootlog_sync(void);\n"
    "\t\t\tg510_xnu_bootlog_sync();\n"
    "\t\t\treturn error;\n\t\t}\n\t}"
)
assert old_root_err in mfstxt, "mtk_ufs.c mtk_ufs_rootdev error path not matched"
mtkufs.write_text(mfstxt.replace(old_root_err, new_root_err, 1), encoding="utf-8")

# 8. Map G510 console-ramoops-0 (0x47c00000 2 MiB block @ 0x47d1f000) in start.s
starts = xnu / "osfmk/arm64/start.s"
stxt = starts.read_text(encoding="utf-8")
old_start_fb = (
    "\tMOV64\tx10, 0x7e200000\t/* 2MB 4K-granule L2 block holding angelica 0x7e250000 FB */\n"
    "\tcreate_l1_table_entry\tx10, x1, x2, x11, x12, x13\n"
    "\tMOV64\tx11, (ARM_TTE_TYPE_BLOCK | ARM_TTE_VALID | ARM_TTE_BLOCK_SH(SH_OUTER_MEMORY) | ARM_TTE_BLOCK_ATTRINDX(CACHE_ATTRINDX_DISABLE) | ARM_TTE_BLOCK_AF | ARM_TTE_BLOCK_PNX | ARM_TTE_BLOCK_NX)\n"
    "\torr\t\tx11, x11, x10\n"
    "\tand\t\tx12, x10, #(ARM_TT_L2_INDEX_MASK)\n"
    "\tlsr\t\tx12, x12, #(ARM_TT_L2_SHIFT)\n"
    "\tstr\t\tx11, [x2, x12, lsl #TTE_SHIFT]"
)
new_start_fb = old_start_fb + (
    "\n\tMOV64\tx10, 0x47c00000\t/* G510 2MB L2 block holding 0x47d1f000 console-ramoops-0 */\n"
    "\tMOV64\tx11, (ARM_TTE_TYPE_BLOCK | ARM_TTE_VALID | ARM_TTE_BLOCK_SH(SH_OUTER_MEMORY) | ARM_TTE_BLOCK_ATTRINDX(CACHE_ATTRINDX_DISABLE) | ARM_TTE_BLOCK_AF | ARM_TTE_BLOCK_PNX | ARM_TTE_BLOCK_NX)\n"
    "\torr\t\tx11, x11, x10\n"
    "\tand\t\tx12, x10, #(ARM_TT_L2_INDEX_MASK)\n"
    "\tlsr\t\tx12, x12, #(ARM_TT_L2_SHIFT)\n"
    "\tstr\t\tx11, [x2, x12, lsl #TTE_SHIFT]"
)
assert old_start_fb in stxt, "start.s G510 early FB block not matched"
starts.write_text(stxt.replace(old_start_fb, new_start_fb, 1), encoding="utf-8")

# 9. Map static post-relocate L2 blocks in arm_vm_init.c (ramoops, TopRGU, MUSB/MSDC0, T-PHY)
avm = xnu / "osfmk/arm64/arm_vm_init.c"
avmtxt = avm.read_text(encoding="utf-8")
old_map_final = (
    "\t*slot = EARLY_CONSOLE_FB_BLOCK | ARM_TTE_VALID | ARM_TTE_TYPE_BLOCK |\n"
    "\t    ARM_TTE_BLOCK_SH(SH_OUTER_MEMORY) |\n"
    "\t    ARM_TTE_BLOCK_ATTRINDX(CACHE_ATTRINDX_DISABLE) |\n"
    "\t    ARM_TTE_BLOCK_AF | ARM_TTE_BLOCK_PNX | ARM_TTE_BLOCK_NX;\n"
    "\t__asm__ volatile(\"dsb ishst\" ::: \"memory\");"
)
new_map_final = (
    "\t*slot = EARLY_CONSOLE_FB_BLOCK | ARM_TTE_VALID | ARM_TTE_TYPE_BLOCK |\n"
    "\t    ARM_TTE_BLOCK_SH(SH_OUTER_MEMORY) |\n"
    "\t    ARM_TTE_BLOCK_ATTRINDX(CACHE_ATTRINDX_DISABLE) |\n"
    "\t    ARM_TTE_BLOCK_AF | ARM_TTE_BLOCK_PNX | ARM_TTE_BLOCK_NX;\n"
    "\tstatic const uint64_t g510_blocks[4] = {\n"
    "\t\t0x47c00000ULL, /* +2: console-ramoops-0 @ 0x47d1f000 */\n"
    "\t\t0x10000000ULL, /* +3: TopRGU @ 0x10007000 */\n"
    "\t\t0x11200000ULL, /* +4: MUSB @ 0x11200000, MSDC0 @ 0x11230000 */\n"
    "\t\t0x11c00000ULL, /* +5: T-PHY @ 0x11cc0800 */\n"
    "\t};\n"
    "\tfor (unsigned i = 0; i < 4; i++) {\n"
    "\t\tvm_map_address_t bva = 0xfffffff000000000ULL + (vm_map_address_t)(i + 2) * ARM_TT_L2_SIZE;\n"
    "\t\tassert(bva + ARM_TT_L2_SIZE <= gVirtBase);\n"
    "\t\ttt_entry_t *bslot = &l2[(bva & ARM_TT_L2_INDEX_MASK) >> ARM_TT_L2_SHIFT];\n"
    "\t\tassert(*bslot == ARM_TTE_EMPTY);\n"
    "\t\t*bslot = g510_blocks[i] | ARM_TTE_VALID | ARM_TTE_TYPE_BLOCK |\n"
    "\t\t    ARM_TTE_BLOCK_SH(SH_OUTER_MEMORY) |\n"
    "\t\t    ARM_TTE_BLOCK_ATTRINDX(CACHE_ATTRINDX_DISABLE) |\n"
    "\t\t    ARM_TTE_BLOCK_AF | ARM_TTE_BLOCK_PNX | ARM_TTE_BLOCK_NX;\n"
    "\t}\n"
    "\t__asm__ volatile(\"dsb ishst\" ::: \"memory\");"
)
assert old_map_final in avmtxt, "arm_vm_init.c early_console_map_final() not matched"
avm.write_text(avmtxt.replace(old_map_final, new_map_final, 1), encoding="utf-8")

# 10. Always-on ramoops writer + early_console_sleh panic hook (early_console.{h,c}, serial_console.c)
ech = xnu / "osfmk/arm64/early_console.h"
echtxt = ech.read_text(encoding="utf-8")
old_ech = (
    "void early_console_disable(void);\n"
    "void early_console_sleh(uint32_t esr, uint64_t far, uint64_t elr);\n"
    "#else"
)
new_ech = (
    "void early_console_disable(void);\n"
    "void early_console_sleh(uint32_t esr, uint64_t far, uint64_t elr);\n"
    "void early_ramoops_write(const char *s, int len);\n"
    "int early_console_is_relocated(void);\n"
    "#else"
)
old_ech2 = "static inline void early_console_disable(void) {}"
new_ech2 = (
    "static inline void early_console_disable(void) {}\n"
    "static inline void early_ramoops_write(const char *s, int len) { (void)s; (void)len; }\n"
    "static inline int early_console_is_relocated(void) { return 0; }"
)
assert old_ech in echtxt and old_ech2 in echtxt, "early_console.h prototypes not matched"
echtxt = echtxt.replace(old_ech, new_ech, 1).replace(old_ech2, new_ech2, 1)
ech.write_text(echtxt, encoding="utf-8")

ecc = xnu / "osfmk/arm64/early_console.c"
ecctxt = ecc.read_text(encoding="utf-8")
old_ec_fb = "static volatile uint32_t *early_fb = (volatile uint32_t *)(uintptr_t)EARLY_CONSOLE_FB_PHYS;"
new_ec_fb = (
    "static volatile uint32_t *early_fb = (volatile uint32_t *)(uintptr_t)EARLY_CONSOLE_FB_PHYS;\n"
    "static volatile uint8_t *early_ramoops = (volatile uint8_t *)(uintptr_t)0x47d1f000ULL;\n"
    "static int early_relocated_flag = 0;\n\n"
    "int early_console_is_relocated(void) {\n"
    "\treturn early_relocated_flag;\n"
    "}\n\n"
    "void early_ramoops_write(const char *s, int len) {\n"
    "\tvolatile uint8_t *base = early_ramoops;\n"
    "\tif (!base || !s || len <= 0) {\n"
    "\t\treturn;\n"
    "\t}\n"
    "\tvolatile uint32_t *hdr = (volatile uint32_t *)base;\n"
    "\tvolatile uint8_t *data = base + 12u;\n"
    "\tconst uint32_t cap = 0x40000u - 12u;\n"
    "\tuint32_t sig = hdr[0], at = hdr[1], size = hdr[2];\n"
    "\tif (sig != 0x43474244u || at >= cap || size > cap) {\n"
    "\t\thdr[0] = 0x43474244u;\n"
    "\t\tat = 0;\n"
    "\t\tsize = 0;\n"
    "\t}\n"
    "\tfor (int i = 0; i < len; i++) {\n"
    "\t\tchar ch = s[i];\n"
    "\t\tif (ch == '\\0') {\n"
    "\t\t\tcontinue;\n"
    "\t\t}\n"
    "\t\tdata[at] = (uint8_t)ch;\n"
    "\t\tif (++at >= cap) {\n"
    "\t\t\tat = 0;\n"
    "\t\t}\n"
    "\t\tif (size < cap) {\n"
    "\t\t\tsize++;\n"
    "\t\t}\n"
    "\t}\n"
    "\thdr[1] = at;\n"
    "\thdr[2] = size;\n"
    "\t__asm__ volatile(\"dsb sy\" ::: \"memory\");\n"
    "}"
)
old_ec_putc = "void\nearly_console_putc(char c)\n{\n\tif (early_disabled) {\n\t\treturn;\n\t}"
new_ec_putc = "void\nearly_console_putc(char c)\n{\n\tif (early_disabled) {\n\t\treturn;\n\t}\n\tearly_ramoops_write(&c, 1);"
old_ec_reloc = "early_fb = (volatile uint32_t *)(uintptr_t)base;"
new_ec_reloc = (
    "early_fb = (volatile uint32_t *)(uintptr_t)base;\n"
    "\tearly_ramoops = (volatile uint8_t *)(uintptr_t)0xfffffff00051f000ULL;\n"
    "\tearly_relocated_flag = 1;"
)
old_ec_sleh = "\tfor (;;) {\n\t\t__asm__ volatile(\"wfe\");\n\t}"
new_ec_sleh = (
    "\t{\n"
    "\t\textern void g510_xnu_panic_hook(unsigned int type);\n"
    "\t\tg510_xnu_panic_hook(0);\n"
    "\t}\n"
    "\tfor (;;) {\n\t\t__asm__ volatile(\"wfe\");\n\t}"
)
assert old_ec_fb in ecctxt, "early_console.c early_fb not matched"
assert old_ec_putc in ecctxt, "early_console.c early_console_putc not matched"
assert old_ec_reloc in ecctxt, "early_console.c early_console_relocate not matched"
assert old_ec_sleh in ecctxt, "early_console.c early_console_sleh not matched"
ecctxt = (
    ecctxt.replace(old_ec_fb, new_ec_fb, 1)
    .replace(old_ec_putc, new_ec_putc, 1)
    .replace(old_ec_reloc, new_ec_reloc, 1)
    .replace(old_ec_sleh, new_ec_sleh, 1)
)
ecc.write_text(ecctxt, encoding="utf-8")

ser = xnu / "osfmk/console/serial_console.c"
sertxt = ser.read_text(encoding="utf-8")
old_ser_ext = "extern void mapple_log_append(const char *c, int size);  /* bsd/dev/mtk_ufs.c */"
new_ser_ext = (
    "extern void mapple_log_append(const char *c, int size);  /* bsd/dev/mtk_ufs.c */\n"
    "#if defined(ARM64_BOARD_CONFIG_MT6781)\n"
    "extern void early_ramoops_write(const char *s, int len);\n"
    "#endif"
)
old_ser_call = "#if defined(ARM64_BOARD_CONFIG_MT6781)\n\tmapple_log_append(c, size);"
new_ser_call = "#if defined(ARM64_BOARD_CONFIG_MT6781)\n\tmapple_log_append(c, size);\n\tearly_ramoops_write(c, size);"
assert old_ser_ext in sertxt and old_ser_call in sertxt, "serial_console.c _cnputs hook not matched"
sertxt = sertxt.replace(old_ser_ext, new_ser_ext, 1).replace(old_ser_call, new_ser_call, 1)
ser.write_text(sertxt, encoding="utf-8")

# 11. Invoke G510 panic hook in osfmk/kern/debug.c before panicDebugging spin and in kdp_machine_reboot_type
dbg = xnu / "osfmk/kern/debug.c"
dbgtxt = dbg.read_text(encoding="utf-8")
old_kdp = "\t} else {\n\t\tPEHaltRestart(type);\n\t}\n\thalt_all_cpus(TRUE);"
new_kdp = (
    "\t} else {\n\t\tPEHaltRestart(type);\n\t}\n"
    "#if defined(ARM64_BOARD_CONFIG_MT6781)\n"
    "\t{\n"
    "\t\textern void g510_xnu_panic_hook(unsigned int type);\n"
    "\t\tg510_xnu_panic_hook(type);\n"
    "\t}\n"
    "#endif\n"
    "\thalt_all_cpus(TRUE);"
)
old_dbg = "\tif (!panicDebugging) {\n\t\tkdp_machine_reboot_type(kPEPanicRestartCPU, debugger_panic_options);\n\t}"
new_dbg = (
    "#if defined(ARM64_BOARD_CONFIG_MT6781)\n"
    "\t{\n"
    "\t\textern void g510_xnu_panic_hook(unsigned int type);\n"
    "\t\tg510_xnu_panic_hook(kPEPanicDiagnosticsDone);\n"
    "\t}\n"
    "#endif\n"
    "\tif (!panicDebugging) {\n\t\tkdp_machine_reboot_type(kPEPanicRestartCPU, debugger_panic_options);\n\t}"
)
assert old_kdp in dbgtxt, "debug.c kdp_machine_reboot_type hook not matched"
assert old_dbg in dbgtxt, "debug.c panicDebugging hook not matched"
dbg.write_text(dbgtxt.replace(old_kdp, new_kdp, 1).replace(old_dbg, new_dbg, 1), encoding="utf-8")

# 12. Polled MUSB panic server (1209:0002 Mapple link) in bsd/dev/usb_link.c
usbl = xnu / "bsd/dev/usb_link.c"
utxt = usbl.read_text(encoding="utf-8")

old_vl_tool = "static void\nvl_tool_set(bool active)\n{"
new_vl_tool = (
    "static bool vl_in_panic = false;\n"
    "static int vl_panic_cmd = -1;\n\n"
    "static void\n"
    "vl_udelay(unsigned us, bool in_panic)\n"
    "{\n"
    "\tif (!in_panic) {\n"
    "\t\tdelay(us);\n"
    "\t\treturn;\n"
    "\t}\n"
    "\tuint64_t f = 0, s = 0, n = 0;\n"
    "\t__asm__ volatile(\"mrs %0, cntfrq_el0\" : \"=r\"(f));\n"
    "\tif (f == 0) {\n"
    "\t\tf = 13000000ull;\n"
    "\t}\n"
    "\t__asm__ volatile(\"mrs %0, cntpct_el0\" : \"=r\"(s));\n"
    "\tuint64_t ticks = ((uint64_t)us * f) / 1000000ull;\n"
    "\tdo {\n"
    "\t\t__asm__ volatile(\"mrs %0, cntpct_el0\" : \"=r\"(n));\n"
    "\t} while ((n - s) < ticks);\n"
    "}\n\n"
    "static void\nvl_tool_set(bool active)\n{\n"
    "\tif (vl_in_panic) {\n"
    "\t\tvl.tool_active = active;\n"
    "\t\treturn;\n"
    "\t}"
)
old_vf_rst = "static void\nvf_reset_all(int err)\n{"
new_vf_rst = "static void\nvf_reset_all(int err)\n{\n\tif (vl_in_panic) {\n\t\treturn;\n\t}"
old_setcfg_prt = "\t\tif (vl.configured) {\n\t\t\tprintf(\"LINK: configured, %s speed, %s persona\\n\", vl.hs ? \"high\" : \"full\", std ? \"std\" : \"link\");\n\t\t}"
new_setcfg_prt = "\t\tif (vl.configured && !vl_in_panic) {\n\t\t\tprintf(\"LINK: configured, %s speed, %s persona\\n\", vl.hs ? \"high\" : \"full\", std ? \"std\" : \"link\");\n\t\t}"
old_mappled_out = "static uint32_t\nvl_mappled_out(uint8_t *out, uint32_t max)\n{"
new_mappled_out = "static uint32_t\nvl_mappled_out(uint8_t *out, uint32_t max)\n{\n\tif (vl_in_panic) {\n\t\treturn 0;\n\t}"
old_vl_rx_cmd = (
    "\t/* \"wifi join SSID PASSPHRASE\" is not logged as typed */\n"
    "\tprintf(\"LINK: command \\\"%s\\\"\\n\", strnstr(vl.cmd, \"join\", sizeof(vl.cmd)) != NULL ? \"wifi join ...\" : vl.cmd);\n"
    "\tvl_command();"
)
new_vl_rx_cmd = (
    "\tif (vl_in_panic) {\n"
    "\t\tchar *p = vl.cmd;\n"
    "\t\twhile (*p == ' ') {\n"
    "\t\t\tp++;\n"
    "\t\t}\n"
    "\t\tvl.reply_len = vl.reply_pos = 0;\n"
    "\t\tvl.reply_end = true;\n"
    "\t\tif (strcmp(p, \"ping\") == 0) {\n"
    "\t\t\tvl_reply(\"pong\\n\");\n"
    "\t\t} else if (strcmp(p, \"stat\") == 0) {\n"
    "\t\t\tstatic char stat_reply[2048];\n"
    "\t\t\tusblink_stat(stat_reply, sizeof(stat_reply));\n"
    "\t\t\tvl_reply(\"%s\", stat_reply);\n"
    "\t\t} else if (strcmp(p, \"reboot fastboot\") == 0) {\n"
    "\t\t\tvl_reply(\"rebooting to fastboot\\n\");\n"
    "\t\t\tvl_panic_cmd = 2;\n"
    "\t\t} else if (strcmp(p, \"reboot\") == 0) {\n"
    "\t\t\tvl_reply(\"rebooting\\n\");\n"
    "\t\t\tvl_panic_cmd = 0;\n"
    "\t\t} else {\n"
    "\t\t\tvl_reply(\"panic mode: ping | stat | reboot [fastboot]\\n\");\n"
    "\t\t}\n"
    "\t\treturn;\n"
    "\t}\n"
    "\t/* \"wifi join SSID PASSPHRASE\" is not logged as typed */\n"
    "\tprintf(\"LINK: command \\\"%s\\\"\\n\", strnstr(vl.cmd, \"join\", sizeof(vl.cmd)) != NULL ? \"wifi join ...\" : vl.cmd);\n"
    "\tvl_command();"
)
old_vl_thread_full = (
    "static void\n"
    "vl_thread(void *arg __unused, wait_result_t wr __unused)\n"
    "{\n"
    "\tfor (;;) {\n"
    "\t\tuint8_t usb = rd8(vl.musb, MUSB_INTRUSB);\n"
    "\t\tuint16_t tx = rd16(vl.musb, MUSB_INTRTX);\n"
    "\t\tuint16_t rx = rd16(vl.musb, MUSB_INTRRX);\n"
    "\t\tif (usb) {\n"
    "\t\t\twr8(vl.musb, MUSB_INTRUSB, usb);\n"
    "\t\t}\n"
    "\t\tif (tx) {\n"
    "\t\t\twr16(vl.musb, MUSB_INTRTX, tx);\n"
    "\t\t}\n"
    "\t\tif (rx) {\n"
    "\t\t\twr16(vl.musb, MUSB_INTRRX, rx);\n"
    "\t\t}\n"
    "\t\tif (usb & INTR_RESET) {\n"
    "\t\t\tvl.resets++;\n"
    "\t\t\tvl.ep0 = EP0_IDLE;\n"
    "\t\t\tvl.new_addr = 0;\n"
    "\t\t\tvl.configured = false;\n"
    "\t\t\tvl_tool_set(false);\n"
    "\t\t\tvf_reset_all(ECONNRESET);\n"
    "\t\t\tvl.hs = (rd8(vl.musb, MUSB_POWER) & POWER_HSMODE) != 0;\n"
    "\t\t\twr8(vl.musb, MUSB_FADDR, 0);\n"
    "\t\t\tprintf(\"LINK: bus reset (%s speed)\\n\", vl.hs ? \"high\" : \"full\");\n"
    "\t\t}\n"
    "\t\tif (usb & INTR_DISCON) {\n"
    "\t\t\tvl.configured = false;\n"
    "\t\t\tvl_tool_set(false);\n"
    "\t\t\tvf_reset_all(ECONNRESET);\n"
    "\t\t}\n"
    "\t\tif (vl.tool_active && vl_now_ms() - vl.tool_ms > VL_TOOL_MS) {\n"
    "\t\t\tvl_tool_set(false);\n"
    "\t\t}\n"
    "\t\tif (vl.want_std && vl.persona == P_LINK) {\n"
    "\t\t\tvl_persona_std();\n"
    "\t\t\tcontinue;\n"
    "\t\t}\n"
    "\t\t/* ep0: on its interrupt, and on a waiting SETUP in case the bit was missed */\n"
    "\t\twr8(vl.musb, MUSB_INDEX, 0);\n"
    "\t\tif ((tx & 1) || (vl.ep0 == EP0_IDLE && (rd16(vl.musb, MUSB_CSR0) & CSR0_RXPKTRDY))) {\n"
    "\t\t\tvl_ep0();\n"
    "\t\t}\n"
    "\t\tvl_mappled_node();\n"
    "\t\tif (vpush.active && vl_now_ms() - vpush.last_ms > VL_PUSH_IDLE_MS) {\n"
    "\t\t\tvl_push_finish(\"no data for 10 s\");\n"
    "\t\t}\n"
    "\t\tif (vl.configured) {\n"
    "\t\t\twr8(vl.musb, MUSB_INDEX, 1);\n"
    "\t\t\tvl_rx();\n"
    "\t\t\t/* up to 64 packets per wakeup, while the host keeps reading */\n"
    "\t\t\tfor (int i = 0; i < 64; i++) {\n"
    "\t\t\t\tif (!vl_tx()) {\n"
    "\t\t\t\t\tdelay(20);\n"
    "\t\t\t\t\tif (!vl_tx()) {\n"
    "\t\t\t\t\t\tbreak;\n"
    "\t\t\t\t\t}\n"
    "\t\t\t\t}\n"
    "\t\t\t}\n"
    "\t\t\twr8(vl.musb, MUSB_INDEX, 0);\n"
    "\t\t\tif (vl.persona == P_STD) {\n"
    "\t\t\t\tfor (unsigned i = 0; i < 2; i++) {\n"
    "\t\t\t\t\tvf_service_rx(&vfn[i]);\n"
    "\t\t\t\t\tvf_service_tx(&vfn[i]);\n"
    "\t\t\t\t}\n"
    "\t\t\t\tvf_service_events();\n"
    "\t\t\t}\n"
    "\t\t}\n"
    "\t\tvl_sleep_ms(1);\n"
    "\t}\n"
    "}"
)
new_vl_thread_full = (
    "static void\n"
    "vl_step(bool in_panic)\n"
    "{\n"
    "\tuint8_t usb = rd8(vl.musb, MUSB_INTRUSB);\n"
    "\tuint16_t tx = rd16(vl.musb, MUSB_INTRTX);\n"
    "\tuint16_t rx = rd16(vl.musb, MUSB_INTRRX);\n"
    "\tif (usb) {\n"
    "\t\twr8(vl.musb, MUSB_INTRUSB, usb);\n"
    "\t}\n"
    "\tif (tx) {\n"
    "\t\twr16(vl.musb, MUSB_INTRTX, tx);\n"
    "\t}\n"
    "\tif (rx) {\n"
    "\t\twr16(vl.musb, MUSB_INTRRX, rx);\n"
    "\t}\n"
    "\tif (usb & INTR_RESET) {\n"
    "\t\tvl.resets++;\n"
    "\t\tvl.ep0 = EP0_IDLE;\n"
    "\t\tvl.new_addr = 0;\n"
    "\t\tvl.configured = false;\n"
    "\t\tvl_tool_set(false);\n"
    "\t\tvf_reset_all(ECONNRESET);\n"
    "\t\tvl.hs = (rd8(vl.musb, MUSB_POWER) & POWER_HSMODE) != 0;\n"
    "\t\twr8(vl.musb, MUSB_FADDR, 0);\n"
    "\t\tif (!in_panic) {\n"
    "\t\t\tprintf(\"LINK: bus reset (%s speed)\\n\", vl.hs ? \"high\" : \"full\");\n"
    "\t\t}\n"
    "\t}\n"
    "\tif (usb & INTR_DISCON) {\n"
    "\t\tvl.configured = false;\n"
    "\t\tvl_tool_set(false);\n"
    "\t\tvf_reset_all(ECONNRESET);\n"
    "\t}\n"
    "\tif (!in_panic) {\n"
    "\t\tif (vl.tool_active && vl_now_ms() - vl.tool_ms > VL_TOOL_MS) {\n"
    "\t\t\tvl_tool_set(false);\n"
    "\t\t}\n"
    "\t\tif (vl.want_std && vl.persona == P_LINK) {\n"
    "\t\t\tvl_persona_std();\n"
    "\t\t\treturn;\n"
    "\t\t}\n"
    "\t}\n"
    "\t/* ep0: on its interrupt, and on a waiting SETUP in case the bit was missed */\n"
    "\twr8(vl.musb, MUSB_INDEX, 0);\n"
    "\tif ((tx & 1) || (vl.ep0 == EP0_IDLE && (rd16(vl.musb, MUSB_CSR0) & CSR0_RXPKTRDY))) {\n"
    "\t\tvl_ep0();\n"
    "\t}\n"
    "\tif (!in_panic) {\n"
    "\t\tvl_mappled_node();\n"
    "\t\tif (vpush.active && vl_now_ms() - vpush.last_ms > VL_PUSH_IDLE_MS) {\n"
    "\t\t\tvl_push_finish(\"no data for 10 s\");\n"
    "\t\t}\n"
    "\t}\n"
    "\tif (vl.configured) {\n"
    "\t\twr8(vl.musb, MUSB_INDEX, 1);\n"
    "\t\tvl_rx();\n"
    "\t\t/* packet burst while host keeps reading */\n"
    "\t\tfor (int i = 0; i < (in_panic ? 16 : 64); i++) {\n"
    "\t\t\tif (!vl_tx()) {\n"
    "\t\t\t\tvl_udelay(20, in_panic);\n"
    "\t\t\t\tif (!vl_tx()) {\n"
    "\t\t\t\t\tbreak;\n"
    "\t\t\t\t}\n"
    "\t\t\t}\n"
    "\t\t}\n"
    "\t\twr8(vl.musb, MUSB_INDEX, 0);\n"
    "\t\tif (!in_panic && vl.persona == P_STD) {\n"
    "\t\t\tfor (unsigned i = 0; i < 2; i++) {\n"
    "\t\t\t\tvf_service_rx(&vfn[i]);\n"
    "\t\t\t\tvf_service_tx(&vfn[i]);\n"
    "\t\t\t}\n"
    "\t\t\tvf_service_events();\n"
    "\t\t}\n"
    "\t}\n"
    "}\n\n"
    "static void\n"
    "vl_thread(void *arg __unused, wait_result_t wr __unused)\n"
    "{\n"
    "\tfor (;;) {\n"
    "\t\tvl_step(false);\n"
    "\t\tvl_sleep_ms(1);\n"
    "\t}\n"
    "}"
)
old_usb_start = (
    "static void\n"
    "usblink_start(vm_offset_t tphy, vm_offset_t musb)\n"
    "{\n"
    "\tthread_t thread;\n\n"
    "\tvl.musb = musb;\n"
    "\tvl.toprgu = ml_io_map(TOPRGU_PA, 0x1000);\n"
    "\tvl.log_pos = 0;                 /* whole ring: the boot so far */\n"
    "\tuint32_t std = 1;\n"
    "\tPE_parse_boot_argn_alias(\"mp_usblink_std\", \"vivausbstd\", &std, sizeof(std));\n"
    "\tvl.std_allowed = std != 0;\n"
    "\tstrlcpy(vl.serial, \"0000000000000000000000000000000000000000\", sizeof(vl.serial));\n"
    "\tprintf(\"LINK: FIFO RAM %u bytes, standard persona %s\\n\", 4u << (rd8(musb, MUSB_RAMINFO) & 0xf),\n"
    "\t    vl.std_allowed ? \"when mapple-usbd attaches\" : \"off (mp_usblink_std=0)\");\n\n"
    "\t/* T-PHY u2: MediaTek usb_phy_recover (leave suspend, USB function, no BC1.1) */\n"
    "\tclr32(tphy, U3P_USBPHYACR7, 1u << 12);          /* PUPD_BIST_EN */\n"
    "\tclr32(tphy, U3P_U2PHYDTM0, 1u << 26);           /* FORCE_UART_EN */\n"
    "\tclr32(tphy, U3P_U2PHYDTM1, 1u << 16);           /* RG_UART_EN */\n"
    "\tclr32(tphy, U3P_U2PHYACR4, 3u << 8);            /* GPIO_CTL, USB20_GPIO_MODE */\n"
    "\tclr32(tphy, U3P_USBPHYACR6, 1u << 23);          /* BC11_SW_EN */\n"
    "\tset32(tphy, U3P_U2PHYACR4, 1u << 18);           /* DP_100K_MODE */\n"
    "\tclr32(tphy, U3P_U2PHYACR4, 3u << 16);           /* DP/DM_100K_EN */\n"
    "\tclr32(tphy, U3P_USBPHYACR5, 1u << 11);          /* HS_100U_U3_EN */\n"
    "\tset32(tphy, U3P_USBPHYACR6, 1u << 20);          /* OTG_VBUSCMP_EN */\n"
    "\tclr32(tphy, U3P_U2PHYDTM0, 1u << 18);           /* FORCE_SUSPENDM */\n"
    "\tclr32(tphy, U3P_U2PHYDTM0, (3u << 6) | (3u << 4) | (1u << 2) | (0xfu << 10));\n"
    "\tclr32(tphy, U3P_U2PHYDTM0, (1u << 17) | (1u << 19) | (1u << 20) | (1u << 21) | (1u << 23));\n"
    "\tdelay(800);\n"
    "\t/* device mode: VBUSVALID, AVALID, BVALID, IDDIG, IDPULLUP = 1, SESSEND = 0, all forced */\n"
    "\tclr32(tphy, U3P_U2PHYDTM1, 1u << 4);\n"
    "\tset32(tphy, U3P_U2PHYDTM1, 0x2fu);\n"
    "\tset32(tphy, U3P_U2PHYDTM1, 0x3fu << 8);\n"
    "\tdelay(1000);\n"
    "\tprintf(\"LINK: phy dtm0 0x%08x dtm1 0x%08x acr6 0x%08x\\n\",\n"
    "\t    rd32(tphy, U3P_U2PHYDTM0), rd32(tphy, U3P_U2PHYDTM1), rd32(tphy, U3P_USBPHYACR6));\n\n"
    "\t/* MUSB: disconnected, interrupts masked at the MediaTek level, then connect */\n"
    "\twr8(musb, MUSB_POWER, rd8(musb, MUSB_POWER) & ~POWER_SOFTCONN);\n"
    "\twr32(musb, MTK_L1INTM, 0);\n"
    "\twr8(musb, MUSB_INTRUSBE, 0);\n"
    "\twr16(musb, MUSB_INTRTXE, 0);\n"
    "\twr16(musb, MUSB_INTRRXE, 0);\n"
    "\twr8(musb, MUSB_INTRUSB, rd8(musb, MUSB_INTRUSB));\n"
    "\twr16(musb, MUSB_INTRTX, rd16(musb, MUSB_INTRTX));\n"
    "\twr16(musb, MUSB_INTRRX, rd16(musb, MUSB_INTRRX));\n"
    "\twr8(musb, MUSB_FADDR, 0);\n"
    "\twr8(musb, MUSB_INDEX, 0);\n"
    "\twr16(musb, MUSB_INTRTXE, 0x0003);               /* ep0, ep1 IN */\n"
    "\twr16(musb, MUSB_INTRRXE, 0x0002);               /* ep1 OUT */\n"
    "\twr8(musb, MUSB_INTRUSBE, INTR_RESET | INTR_RESUME | INTR_SUSPEND | INTR_DISCON);\n"
    "\twr8(musb, MUSB_DEVCTL, rd8(musb, MUSB_DEVCTL) | DEVCTL_SESSION);\n"
    "\twr8(musb, MUSB_POWER, POWER_HSENAB | POWER_SOFTCONN);\n"
    "\tprintf(\"LINK: connected (power 0x%02x devctl 0x%02x), waiting for the host\\n\",\n"
    "\t    rd8(musb, MUSB_POWER), rd8(musb, MUSB_DEVCTL));\n\n"
    "\tif (kernel_thread_start(vl_thread, NULL, &thread) == KERN_SUCCESS) {\n"
    "\t\tthread_deallocate(thread);\n"
    "\t}\n"
    "}\n"
    "#endif /* ARM64_BOARD_CONFIG_MT6781 */"
)
new_usb_start = (
    "static void\n"
    "usblink_hw_init(vm_offset_t tphy, vm_offset_t musb, bool in_panic)\n"
    "{\n"
    "\t/* T-PHY u2: MediaTek usb_phy_recover (leave suspend, USB function, no BC1.1) */\n"
    "\tclr32(tphy, U3P_USBPHYACR7, 1u << 12);          /* PUPD_BIST_EN */\n"
    "\tclr32(tphy, U3P_U2PHYDTM0, 1u << 26);           /* FORCE_UART_EN */\n"
    "\tclr32(tphy, U3P_U2PHYDTM1, 1u << 16);           /* RG_UART_EN */\n"
    "\tclr32(tphy, U3P_U2PHYACR4, 3u << 8);            /* GPIO_CTL, USB20_GPIO_MODE */\n"
    "\tclr32(tphy, U3P_USBPHYACR6, 1u << 23);          /* BC11_SW_EN */\n"
    "\tset32(tphy, U3P_U2PHYACR4, 1u << 18);           /* DP_100K_MODE */\n"
    "\tclr32(tphy, U3P_U2PHYACR4, 3u << 16);           /* DP/DM_100K_EN */\n"
    "\tclr32(tphy, U3P_USBPHYACR5, 1u << 11);          /* HS_100U_U3_EN */\n"
    "\tset32(tphy, U3P_USBPHYACR6, 1u << 20);          /* OTG_VBUSCMP_EN */\n"
    "\tclr32(tphy, U3P_U2PHYDTM0, 1u << 18);           /* FORCE_SUSPENDM */\n"
    "\tclr32(tphy, U3P_U2PHYDTM0, (3u << 6) | (3u << 4) | (1u << 2) | (0xfu << 10));\n"
    "\tclr32(tphy, U3P_U2PHYDTM0, (1u << 17) | (1u << 19) | (1u << 20) | (1u << 21) | (1u << 23));\n"
    "\tvl_udelay(800, in_panic);\n"
    "\t/* device mode: VBUSVALID, AVALID, BVALID, IDDIG, IDPULLUP = 1, SESSEND = 0, all forced */\n"
    "\tclr32(tphy, U3P_U2PHYDTM1, 1u << 4);\n"
    "\tset32(tphy, U3P_U2PHYDTM1, 0x2fu);\n"
    "\tset32(tphy, U3P_U2PHYDTM1, 0x3fu << 8);\n"
    "\tvl_udelay(1000, in_panic);\n"
    "\tif (!in_panic) {\n"
    "\t\tprintf(\"LINK: phy dtm0 0x%08x dtm1 0x%08x acr6 0x%08x\\n\",\n"
    "\t\t    rd32(tphy, U3P_U2PHYDTM0), rd32(tphy, U3P_U2PHYDTM1), rd32(tphy, U3P_USBPHYACR6));\n"
    "\t}\n\n"
    "\t/* MUSB: disconnected, interrupts masked at the MediaTek level, then connect */\n"
    "\twr8(musb, MUSB_POWER, rd8(musb, MUSB_POWER) & ~POWER_SOFTCONN);\n"
    "\tif (in_panic) {\n"
    "\t\tvl_udelay(5000, true);\n"
    "\t}\n"
    "\twr32(musb, MTK_L1INTM, 0);\n"
    "\twr8(musb, MUSB_INTRUSBE, 0);\n"
    "\twr16(musb, MUSB_INTRTXE, 0);\n"
    "\twr16(musb, MUSB_INTRRXE, 0);\n"
    "\twr8(musb, MUSB_INTRUSB, rd8(musb, MUSB_INTRUSB));\n"
    "\twr16(musb, MUSB_INTRTX, rd16(musb, MUSB_INTRTX));\n"
    "\twr16(musb, MUSB_INTRRX, rd16(musb, MUSB_INTRRX));\n"
    "\twr8(musb, MUSB_FADDR, 0);\n"
    "\twr8(musb, MUSB_INDEX, 0);\n"
    "\twr16(musb, MUSB_INTRTXE, 0x0003);               /* ep0, ep1 IN */\n"
    "\twr16(musb, MUSB_INTRRXE, 0x0002);               /* ep1 OUT */\n"
    "\twr8(musb, MUSB_INTRUSBE, INTR_RESET | INTR_RESUME | INTR_SUSPEND | INTR_DISCON);\n"
    "\twr8(musb, MUSB_DEVCTL, rd8(musb, MUSB_DEVCTL) | DEVCTL_SESSION);\n"
    "\twr8(musb, MUSB_POWER, POWER_HSENAB | POWER_SOFTCONN);\n"
    "\tif (!in_panic) {\n"
    "\t\tprintf(\"LINK: connected (power 0x%02x devctl 0x%02x), waiting for the host\\n\",\n"
    "\t\t    rd8(musb, MUSB_POWER), rd8(musb, MUSB_DEVCTL));\n"
    "\t}\n"
    "}\n\n"
    "static void\n"
    "usblink_start(vm_offset_t tphy, vm_offset_t musb)\n"
    "{\n"
    "\tthread_t thread;\n\n"
    "\tvl.musb = musb;\n"
    "\tvl.toprgu = ml_io_map(TOPRGU_PA, 0x1000);\n"
    "\tvl.log_pos = 0;                 /* whole ring: the boot so far */\n"
    "\tuint32_t std = 1;\n"
    "\tPE_parse_boot_argn_alias(\"mp_usblink_std\", \"vivausbstd\", &std, sizeof(std));\n"
    "\tvl.std_allowed = std != 0;\n"
    "\tstrlcpy(vl.serial, \"0000000000000000000000000000000000000000\", sizeof(vl.serial));\n"
    "\tprintf(\"LINK: FIFO RAM %u bytes, standard persona %s\\n\", 4u << (rd8(musb, MUSB_RAMINFO) & 0xf),\n"
    "\t    vl.std_allowed ? \"when mapple-usbd attaches\" : \"off (mp_usblink_std=0)\");\n\n"
    "\tusblink_hw_init(tphy, musb, false);\n\n"
    "\tif (kernel_thread_start(vl_thread, NULL, &thread) == KERN_SUCCESS) {\n"
    "\t\tthread_deallocate(thread);\n"
    "\t}\n"
    "}\n\n"
    "extern int early_console_is_relocated(void);\n"
    "int g510_musb_panic_begin(void);\n"
    "int g510_musb_panic_poll(void);\n\n"
    "int\n"
    "g510_musb_panic_begin(void)\n"
    "{\n"
    "\tif (!early_console_is_relocated()) {\n"
    "\t\treturn 0;\n"
    "\t}\n"
    "\tvl_in_panic = true;\n"
    "\tvl_panic_cmd = -1;\n"
    "\tvm_offset_t musb = (vm_offset_t)0xfffffff000800000ULL;\n"
    "\tvm_offset_t tphy = (vm_offset_t)0xfffffff000ac0800ULL;\n"
    "\tvl.musb = musb;\n"
    "\tvl.ep0 = EP0_IDLE;\n"
    "\tvl.new_addr = 0;\n"
    "\tvl.configured = false;\n"
    "\tvl.hs = false;\n"
    "\tvl.persona = P_LINK;\n"
    "\tvl.link_if = 0;\n"
    "\tvl.want_std = false;\n"
    "\tvl.tool_active = false;\n"
    "\tvl.reply_len = vl.reply_pos = 0;\n"
    "\tvl.reply_end = false;\n"
    "\tvpull.active = false;\n"
    "\tvpush.active = false;\n"
    "\tvl.log_pos = 0;\n"
    "\tusblink_hw_init(tphy, musb, true);\n"
    "\treturn 1;\n"
    "}\n\n"
    "int\n"
    "g510_musb_panic_poll(void)\n"
    "{\n"
    "\tif (!vl.musb) {\n"
    "\t\treturn -1;\n"
    "\t}\n"
    "\tvl_step(true);\n"
    "\treturn vl_panic_cmd;\n"
    "}\n"
    "#endif /* ARM64_BOARD_CONFIG_MT6781 */"
)
old_dev_desc = "\t0x09, 0x12, 0x02, 0x00, 0x00, 0x01, 1, 2, 3, 1,"
new_dev_desc = "\t0x09, 0x12, 0x02, 0x00, 0x01, 0x01, 1, 2, 3, 1,"
old_ms_compat = (
    "static const uint8_t vl_ms_compat_id[40] = {\n"
    "\t40, 0, 0, 0, 0x00, 0x01, 0x04, 0x00, 1, 0, 0, 0, 0, 0, 0, 0,    /* header: length, bcd 1.00, index 4, 1 function */\n"
    "\t0, 1, 'M', 'T', 'P', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,   /* interface 0: \"MTP\" */\n"
    "};"
)
new_ms_compat = old_ms_compat + (
    "\nstatic const uint8_t vl_ms_winusb_compat_id[40] = {\n"
    "\t40, 0, 0, 0, 0x00, 0x01, 0x04, 0x00, 1, 0, 0, 0, 0, 0, 0, 0,    /* header: length, bcd 1.00, index 4, 1 function */\n"
    "\t0, 1, 'W', 'I', 'N', 'U', 'S', 'B', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,\n"
    "};"
)
old_vl_str0 = (
    "\tif (idx == 0) {\n"
    "\t\tout[0] = 4; out[1] = 3; out[2] = 0x09; out[3] = 0x04;   /* en-US */\n"
    "\t\treturn 4;\n"
    "\t}"
)
new_vl_str0 = (
    "\tif (idx == 0) {\n"
    "\t\tout[0] = 4; out[1] = 3; out[2] = 0x09; out[3] = 0x04;   /* en-US */\n"
    "\t\treturn 4;\n"
    "\t}\n"
    "\tif (idx == 0xee) {\n"
    "\t\tmemcpy(out, vl_ms_os_string, sizeof(vl_ms_os_string));\n"
    "\t\treturn sizeof(vl_ms_os_string);\n"
    "\t}"
)
old_vl_ms_req = (
    "\t} else if (kind == 0x40 && type == 0xc0 && req == VL_MS_VENDOR && std && index == 4) {\n"
    "\t\tdata = vl_ms_compat_id; n = sizeof(vl_ms_compat_id);   /* Windows: interface 0 is MTP */"
)
new_vl_ms_req = (
    "\t} else if (kind == 0x40 && type == 0xc0 && req == VL_MS_VENDOR && index == 4) {\n"
    "\t\tdata = std ? vl_ms_compat_id : vl_ms_winusb_compat_id; n = sizeof(vl_ms_compat_id);"
)
assert old_dev_desc in utxt, "usb_link.c vl_dev_desc not matched"
assert old_ms_compat in utxt, "usb_link.c vl_ms_compat_id not matched"
assert old_vl_str0 in utxt, "usb_link.c vl_string idx 0 not matched"
assert old_vl_ms_req in utxt, "usb_link.c VL_MS_VENDOR compat_id not matched"
assert old_vl_tool in utxt, "usb_link.c vl_tool_set not matched"
assert old_vf_rst in utxt, "usb_link.c vf_reset_all not matched"
assert old_setcfg_prt in utxt, "usb_link.c setcfg printf not matched"
assert old_mappled_out in utxt, "usb_link.c vl_mappled_out not matched"
assert old_vl_rx_cmd in utxt, "usb_link.c vl_rx not matched"
assert old_vl_thread_full in utxt, "usb_link.c vl_thread not matched"
assert old_usb_start in utxt, "usb_link.c usblink_start not matched"
utxt = (
    utxt.replace(old_dev_desc, new_dev_desc, 1)
    .replace(old_ms_compat, new_ms_compat, 1)
    .replace(old_vl_str0, new_vl_str0, 1)
    .replace(old_vl_ms_req, new_vl_ms_req, 1)
    .replace(old_vl_tool, new_vl_tool, 1)
    .replace(old_vf_rst, new_vf_rst, 1)
    .replace(old_setcfg_prt, new_setcfg_prt, 1)
    .replace(old_mappled_out, new_mappled_out, 1)
    .replace(old_vl_rx_cmd, new_vl_rx_cmd, 1)
    .replace(old_vl_thread_full, new_vl_thread_full, 1)
    .replace(old_usb_start, new_usb_start, 1)
)
usbl.write_text(utxt, encoding="utf-8")

# 13. Prepare spaced-1.0 rootfs for gpu=none in bsd/kern/bsd_init.c right before launchd
binit = xnu / "bsd/kern/bsd_init.c"
btxt = binit.read_text(encoding="utf-8")
old_init = "\tload_init_program(p);"
new_init = (
    "#if defined(ARM64_BOARD_CONFIG_MT6781)\n"
    "\t{\n"
    "\t\textern void g510_rootfs_prep(void);\n"
    "\t\tg510_rootfs_prep();\n"
    "\t}\n"
    "#endif\n"
    "\tload_init_program(p);"
)
assert old_init in btxt, "bsd_init.c load_init_program(p) not matched"
binit.write_text(btxt.replace(old_init, new_init, 1), encoding="utf-8")

# 14. Fix MT6765G display/MDP MMIO map + guard MT6781 DSI DCS backlight / CCORR matrix + default CPU scaler
mfb = xnu / "iokit/Kernel/arm/MappleFramebuffer.cpp"
mfbtxt = mfb.read_text(encoding="utf-8")
mfb_subs = [
    ("#define SMI_LARB1_PA            0x14004000ull", "#define SMI_LARB1_PA            0x17010000ull"),
    ("#define DISP_DSI0_PA            0x14013000ull", "#define DISP_DSI0_PA            0x14014000ull"),
    ("#define DISP_CCORR0_PA          0x1400b000ull", "#define DISP_CCORR0_PA          0x14010000ull"),
    ("#define DISP_RDMA0_PA           0x14007000ull", "#define DISP_RDMA0_PA           0x1400d000ull"),
    ("#define DISP_RSZ0_PA            0x14008000ull", "#define DISP_RSZ0_PA            0x14015000ull"),
    (
        "AppleCLCD::dsiSendDcs(const uint8_t *b, uint32_t n, bool vbp, bool wait)\n{",
        """AppleCLCD::dsiSendDcs(const uint8_t *b, uint32_t n, bool vbp, bool wait)
{
#if defined(MT6765_ANGELICA)
\t(void)vbp; (void)wait;
\tif (b != NULL && n == 3 && b[0] == 0x51) {
\t\tstatic IOMemoryMap *g510_pwm_map = NULL;
\t\tstatic vm_offset_t g510_pwm_va = 0;
\t\tif (g510_pwm_va == 0) {
\t\t\tIOMemoryDescriptor *md = IOMemoryDescriptor::withPhysicalAddress(0x1100e000ULL, 0x1000, kIODirectionInOut);
\t\t\tif (md != NULL) {
\t\t\t\tg510_pwm_map = md->map(kIOMapInhibitCache);
\t\t\t\tmd->release();
\t\t\t\tif (g510_pwm_map != NULL) {
\t\t\t\t\tg510_pwm_va = (vm_offset_t)g510_pwm_map->getVirtualAddress();
\t\t\t\t}
\t\t\t}
\t\t}
\t\tif (g510_pwm_va != 0) {
\t\t\tuint32_t pl = ((uint32_t)b[1] << 8) | (uint32_t)b[2];
\t\t\tif (pl > 2047u) pl = 2047u;
\t\t\tuint32_t con1 = *(volatile uint32_t *)(g510_pwm_va + 0x1c);
\t\t\tuint32_t period = con1 & 0xFFFu;
\t\t\tif (period == 0) period = 0x3FFu;
\t\t\tuint32_t high = (pl * period + 1023u) / 2047u;
\t\t\t*(volatile uint32_t *)(g510_pwm_va + 0x00) = (high > 0) ? 1u : 0u;
\t\t\t*(volatile uint32_t *)(g510_pwm_va + 0x1c) = (high << 16) | period;
\t\t\t*(volatile uint32_t *)(g510_pwm_va + 0x10) = 1u;
\t\t\t*(volatile uint32_t *)(g510_pwm_va + 0x10) = 0u;
\t\t\t__asm__ volatile ("dsb sy" ::: "memory");
\t\t}
\t}
\treturn true;
#endif""",
    ),
    (
        "AppleCLCD::setMatrix(uint32_t type, const uint64_t bits[9])\n{",
        "AppleCLCD::setMatrix(uint32_t type, const uint64_t bits[9])\n{\n#if defined(MT6765_ANGELICA)\n\t(void)type; (void)bits;\n\treturn;\n#endif",
    ),
]
for old_s, new_s in mfb_subs:
    assert old_s in mfbtxt, f"MappleFramebuffer.cpp pattern not matched: {old_s!r}"
    mfbtxt = mfbtxt.replace(old_s, new_s, 1)
mfb.write_text(mfbtxt, encoding="utf-8")

msc = xnu / "iokit/Kernel/arm/MTKScaler.cpp"
if msc.exists():
    msctxt = msc.read_text(encoding="utf-8")
    old_msc = "AppleM2ScalerCSCDriver::start(IOService *provider)\n{\n\tint mode = 2;"
    new_msc = "AppleM2ScalerCSCDriver::start(IOService *provider)\n{\n#if defined(MT6765_ANGELICA)\n\tint mode = 1;\n#else\n\tint mode = 2;\n#endif"
    assert old_msc in msctxt, "MTKScaler.cpp default mode=2 not matched"
    msc.write_text(msctxt.replace(old_msc, new_msc, 1), encoding="utf-8")

# 15. Accept MT6357 (HWCID 0x57xx) in MT6358PMIC.cpp so MT6358Keys (Power + VolUp) attaches on G510
pmic_cpp = xnu / "iokit/Kernel/arm/MT6358PMIC.cpp"
ptxt = pmic_cpp.read_text(encoding="utf-8")
old_hwcid = 'if (read(MT6358_PMIC_HWCID, &id) != kIOReturnSuccess || (id & 0xff00) != 0x6600) {'
new_hwcid = 'if (read(MT6358_PMIC_HWCID, &id) != kIOReturnSuccess || ((id & 0xff00) != 0x6600 && (id & 0xff00) != 0x5700)) {'
assert old_hwcid in ptxt, "MT6358PMIC.cpp HWCID check not matched"
pmic_cpp.write_text(ptxt.replace(old_hwcid, new_hwcid, 1), encoding="utf-8")

# 16. Register NVT36525Touch (Novatek NT36525B SPI0 touch) and g510_battery.c (CW2015 + MT6370)
fa = xnu / "iokit/conf/files.arm64"
fatxt = fa.read_text(encoding="utf-8")
old_fts_fa = "iokit/Kernel/arm/hid/FT8632Touch.cpp                       optional iokitcpp"
new_fts_fa = old_fts_fa + "\niokit/Kernel/arm/hid/NVT36525Touch.cpp                     optional iokitcpp"
assert old_fts_fa in fatxt, "iokit/conf/files.arm64 missing FT8632Touch.cpp"
fa.write_text(fatxt.replace(old_fts_fa, new_fts_fa, 1), encoding="utf-8")

kct = xnu / "iokit/KernelConfigTables.cpp"
kcttxt = kct.read_text(encoding="utf-8")
old_fts_kct = """    "   {"
    "     'IOClass'         = FT8632Touch;"
    "     'IOProviderClass' = IOPlatformDevice;"
    "     'IONameMatch'     = 'focaltech,ft8006s';"
    "   },\""""
new_fts_kct = old_fts_kct + """
    "   {"
    "     'IOClass'         = NVT36525Touch;"
    "     'IOProviderClass' = IOPlatformDevice;"
    "     'IONameMatch'     = 'novatek,nt36525-spi';"
    "   },\""""
assert old_fts_kct in kcttxt, "iokit/KernelConfigTables.cpp missing FT8632Touch personality"
kct.write_text(kcttxt.replace(old_fts_kct, new_fts_kct, 1), encoding="utf-8")

bfiles = xnu / "bsd/conf/files"
bftxt = bfiles.read_text(encoding="utf-8")
old_gauge_bf = "bsd/dev/mt6358_gauge.c"
assert old_gauge_bf in bftxt, "bsd/conf/files missing mt6358_gauge.c"
for line in bftxt.splitlines():
    if line.startswith(old_gauge_bf):
        bftxt = bftxt.replace(line, line + "\n" + line.replace("mt6358_gauge.c", "g510_battery.c"), 1)
        break
bfiles.write_text(bftxt, encoding="utf-8")

# 17. Wire MapplePowerSource.cpp to G510 CW2015 + MT6370 fuel gauge under MT6765_ANGELICA
mps = xnu / "iokit/Kernel/arm/MapplePowerSource.cpp"
mpstxt = mps.read_text(encoding="utf-8")
old_mps_ext = "extern \"C\" bool mt6358_gauge_init(void);"
new_mps_ext = old_mps_ext + "\n#if defined(MT6765_ANGELICA)\nextern \"C\" bool g510_cw2015_read(int32_t *percent_hundredths, int32_t *mv, int32_t *ma, bool *external, bool *current, int *status, int32_t *temp_decic, bool *temp);\n#endif"
assert old_mps_ext in mpstxt, "MapplePowerSource.cpp extern not matched"
mpstxt = mpstxt.replace(old_mps_ext, new_mps_ext, 1)

old_mps_poll = "\tif (fGauge && mt6358_gauge_read(&hundredths, &gmv, &gma, &gexternal, &gcurrent, &status, &decic, &gtemp)) {"
new_mps_poll = """#if defined(MT6765_ANGELICA)
\tif (fGauge && g510_cw2015_read(&hundredths, &gmv, &gma, &gexternal, &gcurrent, &status, &decic, &gtemp)) {
#else
\tif (fGauge && mt6358_gauge_read(&hundredths, &gmv, &gma, &gexternal, &gcurrent, &status, &decic, &gtemp)) {
#endif"""
assert old_mps_poll in mpstxt, "MapplePowerSource.cpp poll() not matched"
mpstxt = mpstxt.replace(old_mps_poll, new_mps_poll, 1)

old_mps_start = "\tfGauge = mt6358_gauge_init();"
new_mps_start = """#if defined(MT6765_ANGELICA)
\tfGauge = true;
#else
\tfGauge = mt6358_gauge_init();
#endif"""
assert old_mps_start in mpstxt, "MapplePowerSource.cpp start() not matched"
mps.write_text(mpstxt.replace(old_mps_start, new_mps_start, 1), encoding="utf-8")

# 18. Guard MT6781-only usb_link.c commands on MT6765_ANGELICA and wire G510 touch/bat handlers
utxt = usbl.read_text(encoding="utf-8")
old_ul_touch = """\t} else if (IS("touch")) {
\t\tstatic char touch_reply[512];
\t\tmapple_touch_link(touch_reply, sizeof(touch_reply));
\t\tvl_reply("%s", touch_reply);"""
new_ul_touch = """\t} else if (IS("touch")) {
\t\tstatic char touch_reply[512];
#if defined(MT6765_ANGELICA)
\t\textern void g510_nvt_touch_link(char *out, size_t len);
\t\tg510_nvt_touch_link(touch_reply, sizeof(touch_reply));
#else
\t\tmapple_touch_link(touch_reply, sizeof(touch_reply));
#endif
\t\tvl_reply("%s", touch_reply);"""
assert old_ul_touch in utxt, "usb_link.c touch handler not matched"
utxt = utxt.replace(old_ul_touch, new_ul_touch, 1)

old_ul_bat = """\t} else if (IS("bat")) {
\t\tstatic char bat_reply[4000];
\t\tbq27z561_link(rest, bat_reply, sizeof(bat_reply));
\t\tvl_reply("%s", bat_reply);"""
new_ul_bat = """\t} else if (IS("bat")) {
\t\tstatic char bat_reply[4000];
#if defined(MT6765_ANGELICA)
\t\textern void g510_battery_link(const char *arg, char *out, size_t len);
\t\tg510_battery_link(rest, bat_reply, sizeof(bat_reply));
#else
\t\tbq27z561_link(rest, bat_reply, sizeof(bat_reply));
#endif
\t\tvl_reply("%s", bat_reply);"""
assert old_ul_bat in utxt, "usb_link.c bat handler not matched"
utxt = utxt.replace(old_ul_bat, new_ul_bat, 1)

for cmd_name, call_line in [
    ("wifi", "mt6631_wifi_link(rest, wifi_reply, sizeof(wifi_reply));"),
    ("torch", "mtk_torch_link(rest, torch_reply, sizeof(torch_reply));"),
    ("cam", "mtk_cam_link(rest, cam_reply, sizeof(cam_reply));"),
    ("bt", "mtk_bt_link(rest, bt_reply, sizeof(bt_reply));"),
    ("cpu", "mt6781_cpufreq_link(rest, cpu_reply, sizeof(cpu_reply));"),
    ("gpu", "mapple_gpu_link(rest, gpu_reply, sizeof(gpu_reply));"),
]:
    assert call_line in utxt, f"usb_link.c {cmd_name} call not matched"
    guarded = (
        f"#if defined(MT6765_ANGELICA)\n"
        f"\t\tsnprintf({cmd_name}_reply, sizeof({cmd_name}_reply), \"{cmd_name}: MT6781 handler disabled on G510 (MT6765G)\\n\");\n"
        f"#else\n"
        f"\t\t{call_line}\n"
        f"#endif"
    )
    utxt = utxt.replace(call_line, guarded, 1)
usbl.write_text(utxt, encoding="utf-8")
PY
