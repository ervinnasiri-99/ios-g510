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
cp "$SCRIPT_DIR/g510_gpu.c" "$XNU_DIR/bsd/dev/g510_gpu.c"
cp "$SCRIPT_DIR/NVT36525Touch.cpp" "$XNU_DIR/iokit/Kernel/arm/hid/NVT36525Touch.cpp"
cp "$SCRIPT_DIR/g510_cpufreq.c" "$XNU_DIR/osfmk/arm64/mt6781_cpufreq.c"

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
new_usb_entries = old_usb_entry + "\nbsd/dev/g510_msdc.c\t\t\tstandard\nbsd/dev/g510_bootlog.c\t\tstandard\nbsd/dev/g510_usb_panic.c\t\tstandard\nbsd/dev/g510_rootfs_prep.c\t\tstandard\nbsd/dev/g510_gpu.c\t\t\tstandard"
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
    "extern int mapple_console_muted;\n"
    "extern void early_ramoops_write(const char *s, int len);\n"
    "#endif"
)
old_ser_call = "#if defined(ARM64_BOARD_CONFIG_MT6781)\n\tmapple_log_append(c, size);"
new_ser_call = "#if defined(ARM64_BOARD_CONFIG_MT6781)\n\tmapple_log_append(c, size);\n\tif (!mapple_console_muted) {\n\t\tearly_ramoops_write(c, size);\n\t}"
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

for cmd_name, call_line, g510_line in [
    ("torch", "mtk_torch_link(rest, torch_reply, sizeof(torch_reply));", 'snprintf(torch_reply, sizeof(torch_reply), "torch: MT6781 handler disabled on G510 (MT6765G)\\n");'),
    ("cam", "mtk_cam_link(rest, cam_reply, sizeof(cam_reply));", 'snprintf(cam_reply, sizeof(cam_reply), "cam: MT6781 handler disabled on G510 (MT6765G)\\n");'),
    ("gpu", "mapple_gpu_link(rest, gpu_reply, sizeof(gpu_reply));", "extern void g510_gpu_link(const char *args, char *out, size_t outLen); g510_gpu_link(rest, gpu_reply, sizeof(gpu_reply));"),
]:
    assert call_line in utxt, f"usb_link.c {cmd_name} call not matched"
    guarded = (
        f"#if defined(MT6765_ANGELICA)\n"
        f"\t\t{g510_line}\n"
        f"#else\n"
        f"\t\t{call_line}\n"
        f"#endif"
    )
    utxt = utxt.replace(call_line, guarded, 1)
usbl.write_text(utxt, encoding="utf-8")

# 19. Full-screen 1125x2436 -> 720x1600 scaling (MappleLetterbox.h + MappleFramebuffer.cpp) & 1:1 touch (MappleHID.cpp)
mlh = xnu / "iokit/Kernel/arm/MappleLetterbox.h"
mlhtxt = mlh.read_text(encoding="utf-8")
old_lb_zero = "\tif (arg == 0 || pw <= 0 || ph <= 0 || lw <= 0 || lh <= 0) {\n\t\treturn r;\n\t}"
new_lb_zero = (
    old_lb_zero
    + "\n\tif (arg == 9999) {\n"
    "\t\tstruct mapple_lb full = { 0, 0, pw, ph };\n"
    "\t\treturn full;\n"
    "\t}"
)
assert old_lb_zero in mlhtxt, "MappleLetterbox.h mapple_lb_rect arg==0 not matched"
mlh.write_text(mlhtxt.replace(old_lb_zero, new_lb_zero, 1), encoding="utf-8")

mfb = xnu / "iokit/Kernel/arm/MappleFramebuffer.cpp"
mfbtxt = mfb.read_text(encoding="utf-8")
old_lbbars = "AppleCLCD::lbBars(uintptr_t dst)\n{"
new_lbbars = (
    "AppleCLCD::lbBars(uintptr_t dst)\n{\n"
    "\tif (fLb.x == 0 && fLb.y == 0 && fLb.w == (int32_t)fWidth && fLb.h == (int32_t)fHeight) {\n"
    "\t\treturn;\n"
    "\t}"
)
assert old_lbbars in mfbtxt, "MappleFramebuffer.cpp lbBars not matched"
mfbtxt = mfbtxt.replace(old_lbbars, new_lbbars, 1)

old_lbblit_loop = """\tfor (j1 = j0; j1 < fLb.h && (int32_t)((fLbRow[j1] + 0x8000) >> 16) < dy + h; j1++) {
\t}
\tuintptr_t base = src + s->offset + (size_t)sx * bpe;
\tuint32_t *conv[2] = { fLbConv[0], fLbConv[1] };
\tint32_t convY[2] = { -1, -1 };
\tfor (int32_t j = j0; j < j1; j++) {
\t\tint32_t ya = (int32_t)(fLbRow[j] >> 16) - dy;
\t\tya = ya < 0 ? 0 : ya > h - 1 ? h - 1 : ya;
\t\tint32_t yb = ya < h - 1 ? ya + 1 : ya;
\t\tuint32_t wy = (fLbRow[j] >> 8) & 0xff;
\t\tuintptr_t pa = base + (size_t)(sy + ya) * s->bytesPerRow;
\t\tuintptr_t pb = base + (size_t)(sy + yb) * s->bytesPerRow;
\t\tconst uint32_t *ra, *rb;
\t\tif (convert) {
\t\t\tif (convY[0] != ya && convY[1] == ya) {
\t\t\t\tuint32_t *t = conv[0];
\t\t\t\tconv[0] = conv[1];
\t\t\t\tconv[1] = t;
\t\t\t\tconvY[1] = convY[0];
\t\t\t\tconvY[0] = ya;
\t\t\t}
\t\t\tif (convY[0] != ya) {
\t\t\t\tmapple_fb_convert_row(conv[0], (const uint8_t *)pa, w, fmt);
\t\t\t\tconvY[0] = ya;
\t\t\t}
\t\t\tif (convY[1] != yb) {
\t\t\t\tmapple_fb_convert_row(conv[1], (const uint8_t *)pb, w, fmt);
\t\t\t\tconvY[1] = yb;
\t\t\t}
\t\t\tra = conv[0];
\t\t\trb = conv[1];
\t\t} else {
\t\t\tra = (const uint32_t *)pa;
\t\t\trb = (const uint32_t *)pb;
\t\t}
\t\tfor (int32_t x = 0; x < w; x++) {
\t\t\tuint64_t a = mapple_lb_spread(ra[x]);
\t\t\tfLbLine[x] = wy ? mapple_lb_mix(a, mapple_lb_spread(rb[x]), wy) : a;
\t\t}
\t\tuint32_t *to = (uint32_t *)(dst + (uint64_t)(fLb.y + j) * fRowBytes) + fLb.x;
\t\tfor (int32_t i = i0; i < i1; i++) {
\t\t\tint32_t xa = (int32_t)(fLbCol[i] >> 16) - dx;
\t\t\txa = xa < 0 ? 0 : xa > w - 1 ? w - 1 : xa;
\t\t\tint32_t xb = xa < w - 1 ? xa + 1 : xa;
\t\t\tto[i] = mapple_lb_pack(mapple_lb_mix(fLbLine[xa], fLbLine[xb], (fLbCol[i] >> 8) & 0xff));
\t\t}
\t}"""
new_lbblit_loop = """\tfor (j1 = j0; j1 < fLb.h && (int32_t)((fLbRow[j1] + 0x8000) >> 16) < dy + h; j1++) {
\t}
\tif (i0 >= i1 || j0 >= j1) {
\t\treturn;
\t}
\tint32_t x0 = (int32_t)(fLbCol[i0] >> 16) - dx;
\tif (x0 < 0) x0 = 0;
\tif (x0 > w - 1) x0 = w - 1;
\tint32_t x1 = (int32_t)(fLbCol[i1 - 1] >> 16) - dx + 1;
\tif (x1 < x0) x1 = x0;
\tif (x1 > w - 1) x1 = w - 1;
\tuintptr_t base = src + s->offset + (size_t)sx * bpe;
\tuint32_t *conv[2] = { fLbConv[0], fLbConv[1] };
\tint32_t convY[2] = { -1, -1 };
\tif (!convert && i1 <= 1200) {
\t\t/* G510 60fps fast path: direct cacheable-IOSurface gather + prefetch + 128-bit unrolled WC burst stores */
\t\tuint16_t colIdx[1200];
\t\tfor (int32_t i = i0; i < i1; i++) {
\t\t\tint32_t xa = (int32_t)((fLbCol[i] + 0x8000) >> 16) - dx;
\t\t\txa = xa < 0 ? 0 : xa > w - 1 ? w - 1 : xa;
\t\t\tcolIdx[i] = (uint16_t)xa;
\t\t}
\t\tfor (int32_t j = j0; j < j1; j++) {
\t\t\tint32_t ya = (int32_t)((fLbRow[j] + 0x8000) >> 16) - dy;
\t\t\tya = ya < 0 ? 0 : ya > h - 1 ? h - 1 : ya;
\t\t\tconst uint32_t *ra = (const uint32_t *)(base + (size_t)(sy + ya) * s->bytesPerRow);
\t\t\tif (j + 1 < j1) {
\t\t\t\tint32_t yn = (int32_t)((fLbRow[j + 1] + 0x8000) >> 16) - dy;
\t\t\t\tyn = yn < 0 ? 0 : yn > h - 1 ? h - 1 : yn;
\t\t\t\tif (yn != ya) {
\t\t\t\t\tconst char *pn = (const char *)(base + (size_t)(sy + yn) * s->bytesPerRow) + (size_t)x0 * 4u;
\t\t\t\t\t__builtin_prefetch(pn, 0, 0);
\t\t\t\t\t__builtin_prefetch(pn + 256, 0, 0);
\t\t\t\t}
\t\t\t}
\t\t\tuint32_t *to = (uint32_t *)(dst + (uint64_t)(fLb.y + j) * fRowBytes) + fLb.x;
\t\t\tint32_t i = i0;
\t\t\tif (i < i1 && (((uintptr_t)&to[i]) & 7u)) {
\t\t\t\tto[i] = ra[colIdx[i]];
\t\t\t\ti++;
\t\t\t}
\t\t\tfor (; i + 3 < i1; i += 4) {
\t\t\t\tuint64_t q0 = (uint64_t)ra[colIdx[i]] | ((uint64_t)ra[colIdx[i + 1]] << 32);
\t\t\t\tuint64_t q1 = (uint64_t)ra[colIdx[i + 2]] | ((uint64_t)ra[colIdx[i + 3]] << 32);
\t\t\t\tuint64_t *dst64 = (uint64_t *)&to[i];
\t\t\t\tdst64[0] = q0;
\t\t\t\tdst64[1] = q1;
\t\t\t}
\t\t\tfor (; i + 1 < i1; i += 2) {
\t\t\t\t*(uint64_t *)&to[i] = (uint64_t)ra[colIdx[i]] | ((uint64_t)ra[colIdx[i + 1]] << 32);
\t\t\t}
\t\t\tif (i < i1) {
\t\t\t\tto[i] = ra[colIdx[i]];
\t\t\t}
\t\t}
\t\treturn;
\t}
\tfor (int32_t j = j0; j < j1; j++) {
\t\tint32_t ya = (int32_t)(fLbRow[j] >> 16) - dy;
\t\tya = ya < 0 ? 0 : ya > h - 1 ? h - 1 : ya;
\t\tint32_t yb = ya < h - 1 ? ya + 1 : ya;
\t\tuint32_t wy = (fLbRow[j] >> 8) & 0xff;
\t\tuintptr_t pa = base + (size_t)(sy + ya) * s->bytesPerRow;
\t\tuintptr_t pb = base + (size_t)(sy + yb) * s->bytesPerRow;
\t\tconst uint32_t *ra, *rb;
\t\tif (convert) {
\t\t\tif (convY[0] != ya && convY[1] == ya) {
\t\t\t\tuint32_t *t = conv[0];
\t\t\t\tconv[0] = conv[1];
\t\t\t\tconv[1] = t;
\t\t\t\tconvY[1] = convY[0];
\t\t\t\tconvY[0] = ya;
\t\t\t}
\t\t\tif (convY[0] != ya) {
\t\t\t\tmapple_fb_convert_row(conv[0], (const uint8_t *)pa, w, fmt);
\t\t\t\tconvY[0] = ya;
\t\t\t}
\t\t\tif (convY[1] != yb) {
\t\t\t\tmapple_fb_convert_row(conv[1], (const uint8_t *)pb, w, fmt);
\t\t\t\tconvY[1] = yb;
\t\t\t}
\t\t\tra = conv[0];
\t\t\trb = conv[1];
\t\t} else {
\t\t\t/* G510: stage each unique source row once from the write-combined IOSurface into cached memory */
\t\t\tsize_t span = (size_t)(x1 - x0 + 1) * 4u;
\t\t\tif (convY[0] != ya && convY[1] == ya) {
\t\t\t\tuint32_t *t = conv[0];
\t\t\t\tconv[0] = conv[1];
\t\t\t\tconv[1] = t;
\t\t\t\tconvY[1] = convY[0];
\t\t\t\tconvY[0] = ya;
\t\t\t}
\t\t\tif (convY[0] != ya) {
\t\t\t\tmemcpy(conv[0] + x0, (const uint32_t *)pa + x0, span);
\t\t\t\tconvY[0] = ya;
\t\t\t}
\t\t\tif (wy != 0 && convY[1] != yb) {
\t\t\t\tmemcpy(conv[1] + x0, (const uint32_t *)pb + x0, span);
\t\t\t\tconvY[1] = yb;
\t\t\t}
\t\t\tra = conv[0];
\t\t\trb = conv[1];
\t\t}
\t\tif (wy == 0) {
\t\t\tfor (int32_t x = x0; x <= x1; x++) {
\t\t\t\tfLbLine[x] = mapple_lb_spread(ra[x]);
\t\t\t}
\t\t} else for (int32_t x = x0; x <= x1; x++) {
\t\t\tuint64_t a = mapple_lb_spread(ra[x]);
\t\t\tfLbLine[x] = wy ? mapple_lb_mix(a, mapple_lb_spread(rb[x]), wy) : a;
\t\t}
\t\tuint32_t *to = (uint32_t *)(dst + (uint64_t)(fLb.y + j) * fRowBytes) + fLb.x;
\t\tint32_t i = i0;
\t\tif (i < i1 && (((uintptr_t)&to[i]) & 7u)) {
\t\t\tint32_t xa = (int32_t)(fLbCol[i] >> 16) - dx;
\t\t\txa = xa < 0 ? 0 : xa > w - 1 ? w - 1 : xa;
\t\t\tint32_t xb = xa < w - 1 ? xa + 1 : xa;
\t\t\tto[i] = mapple_lb_pack(mapple_lb_mix(fLbLine[xa], fLbLine[xb], (fLbCol[i] >> 8) & 0xff));
\t\t\ti++;
\t\t}
\t\tfor (; i + 1 < i1; i += 2) {
\t\t\tint32_t xa0 = (int32_t)(fLbCol[i] >> 16) - dx;
\t\t\txa0 = xa0 < 0 ? 0 : xa0 > w - 1 ? w - 1 : xa0;
\t\t\tint32_t xb0 = xa0 < w - 1 ? xa0 + 1 : xa0;
\t\t\tuint32_t p0 = mapple_lb_pack(mapple_lb_mix(fLbLine[xa0], fLbLine[xb0], (fLbCol[i] >> 8) & 0xff));
\t\t\tint32_t xa1 = (int32_t)(fLbCol[i + 1] >> 16) - dx;
\t\t\txa1 = xa1 < 0 ? 0 : xa1 > w - 1 ? w - 1 : xa1;
\t\t\tint32_t xb1 = xa1 < w - 1 ? xa1 + 1 : xa1;
\t\t\tuint32_t p1 = mapple_lb_pack(mapple_lb_mix(fLbLine[xa1], fLbLine[xb1], (fLbCol[i + 1] >> 8) & 0xff));
\t\t\t*(uint64_t *)&to[i] = (uint64_t)p0 | ((uint64_t)p1 << 32);
\t\t}
\t\tif (i < i1) {
\t\t\tint32_t xa = (int32_t)(fLbCol[i] >> 16) - dx;
\t\t\txa = xa < 0 ? 0 : xa > w - 1 ? w - 1 : xa;
\t\t\tint32_t xb = xa < w - 1 ? xa + 1 : xa;
\t\t\tto[i] = mapple_lb_pack(mapple_lb_mix(fLbLine[xa], fLbLine[xb], (fLbCol[i] >> 8) & 0xff));
\t\t}
\t}"""
assert old_lbblit_loop in mfbtxt, "MappleFramebuffer.cpp lbBlit loop not matched"
mfbtxt = mfbtxt.replace(old_lbblit_loop, new_lbblit_loop, 1)

old_bl_send = """\t\tuint32_t pl = blPanel(bl);
\t\tuint8_t cmd[3] = { 0x51, (uint8_t)(pl >> 8), (uint8_t)pl };
\t\tif (bl == fBlLevel && fBlSent != 0 && !fBlResend) {
\t\t\tblLog(bl, dark ? "display off" : fBlFrom, ": already there");
\t\t\tfBlWant = 0xffffffffu;
\t\t} else if (dsiSendDcs(cmd, 3, false, false)) {"""
new_bl_send = """\t\tuint32_t pl = blPanel(bl);
\t\tuint8_t cmd[2] = { 0x51, (uint8_t)(pl >> 3) };
\t\tif (bl == fBlLevel && fBlSent != 0 && !fBlResend) {
\t\t\tblLog(bl, dark ? "display off" : fBlFrom, ": already there");
\t\t\tfBlWant = 0xffffffffu;
\t\t} else if (dsiSendDcs(cmd, 2, false, false)) {
\t\t\t/* G510: also drive MT6370 PMU BLED (I2C5 @ 0x34, 11-bit 0xA4 LSB + 0xA5 MSB) */
\t\t\tuint8_t bl_i2c[3] = { 0xa4, (uint8_t)(pl & 0x7u), (uint8_t)((pl >> 3) & 0xffu) };
\t\t\t(void)mapple_i2c_xfer_bus(5u, 0x34u, bl_i2c, 3u, NULL, 0u);"""
assert old_bl_send in mfbtxt, "MappleFramebuffer.cpp lightTick bl send not matched"
mfbtxt = mfbtxt.replace(old_bl_send, new_bl_send, 1)
old_mfb_hdr = "#include <IOKit/IOLib.h>"
new_mfb_hdr = (
    "#include <IOKit/IOLib.h>\n"
    'extern "C" int mapple_i2c_xfer_bus(uint32_t bus, uint8_t addr, const uint8_t *wbuf, uint32_t wlen, uint8_t *rbuf, uint32_t rlen);'
)
assert old_mfb_hdr in mfbtxt, "MappleFramebuffer.cpp IOLib.h header not matched"
mfb.write_text(mfbtxt.replace(old_mfb_hdr, new_mfb_hdr, 1), encoding="utf-8")

mhid = xnu / "iokit/Kernel/arm/hid/MappleHID.cpp"
mhidtxt = mhid.read_text(encoding="utf-8")
old_hid_start = """\tint native = 0;
\tPE_parse_boot_argn_alias("mp_fb_native", "sweetfb_native", &native, sizeof(native));
\tfLogicalW = native ? 1080 : 1125;
\tfLogicalH = native ? 2400 : 2436;
\tfOffX = (fLogicalW - 1080) / 2;
\tfOffY = (fLogicalH - 2400) / 2;
\tuint32_t lb = 0, rsz = mapple_rsz_mode();
\tPE_parse_boot_argn("mp_fb_letterbox", &lb, sizeof(lb));
\tif (lb == 0 && rsz >= 2) {
\t\tlb = 1;                 /* the resizer shows the letterbox's picture */
\t}
\tif (!native && lb != 0) {
\t\tPE_Video video;
\t\tPE_current_console(&video);
\t\tfLb = mapple_lb_rect((int32_t)video.v_width, (int32_t)video.v_height, fLogicalW, fLogicalH, lb);
\t}"""
new_hid_start = """\tPE_Video video;
\tPE_current_console(&video);
\tint pw = video.v_width ? (int)video.v_width : 720;
\tint ph = video.v_height ? (int)video.v_height : 1600;
\tint native = 0;
\tPE_parse_boot_argn_alias("mp_fb_native", "sweetfb_native", &native, sizeof(native));
\tfLogicalW = native ? pw : 1125;
\tfLogicalH = native ? ph : 2436;
\tfOffX = (fLogicalW - pw) / 2;
\tfOffY = (fLogicalH - ph) / 2;
\tuint32_t lb = 0, rsz = mapple_rsz_mode();
\tPE_parse_boot_argn("mp_fb_letterbox", &lb, sizeof(lb));
\tif (lb == 0 && rsz >= 2) {
\t\tlb = 1;                 /* the resizer shows the letterbox's picture */
\t}
\tif (!native && lb != 0) {
\t\tfLb = mapple_lb_rect((int32_t)pw, (int32_t)ph, fLogicalW, fLogicalH, lb);
\t}"""
old_hid_max = "\tint maxX = 1079, maxY = 2399;"
new_hid_max = (
    "\tPE_Video video;\n"
    "\tPE_current_console(&video);\n"
    "\tint maxX = (video.v_width ? (int)video.v_width : 720) - 1;\n"
    "\tint maxY = (video.v_height ? (int)video.v_height : 1600) - 1;"
)
assert old_hid_start in mhidtxt, "MappleHID.cpp start() dimensions not matched"
assert old_hid_max in mhidtxt, "MappleHID.cpp touch() maxX/maxY not matched"
mhid.write_text(mhidtxt.replace(old_hid_start, new_hid_start, 1).replace(old_hid_max, new_hid_max, 1), encoding="utf-8")

# 20. Re-enable CPU DVFS in MTKPwrap.cpp & add MT6357 VPROC/VSRAM/VCN18/VCN33/VCN28 regulator entries
pwrap = xnu / "iokit/Kernel/arm/MTKPwrap.cpp"
pwtxt = pwrap.read_text(encoding="utf-8")
old_pw_cpu = "#if !defined(MT6765_ANGELICA)\n\tmt6781_cpufreq_start();"
new_pw_cpu = "\tmt6781_cpufreq_start();\n#if !defined(MT6765_ANGELICA)"
assert old_pw_cpu in pwtxt, "MTKPwrap.cpp cpufreq guard not matched"
pwtxt = pwtxt.replace(old_pw_cpu, new_pw_cpu, 1)

old_pw_regs_end = "\t{ 0x1d90, 0x0002, 0x01 },       /* LDO_VCN28_OP_CFG: HW0_OP_CFG */\n};"
new_pw_regs_end = (
    "\t{ 0x1d90, 0x0002, 0x01 },       /* LDO_VCN28_OP_CFG: HW0_OP_CFG */\n"
    "\t/* MT6357 (G510 MT6765G) CPU DVFS + CONNSYS rails */\n"
    "\t{ 0x14aa, 0x007f, 0x60 },       /* MT6357 BUCK_VPROC_ELR0: <= 1.11875 V (OPP15 vsel 96) */\n"
    "\t{ 0x19fa, 0x007f, 0x70 },       /* MT6357 LDO_VSRAM_PROC_VOSEL: <= 1.21875 V (vsel 112) */\n"
    "\t{ 0x1a58, 0x0003, 0x03 },       /* MT6357 LDO_VCN18_CON0 */\n"
    "\t{ 0x1a5a, 0x000f, 0x0f },       /* MT6357 LDO_VCN18_OP_EN (allow clearing HW0..2 bits) */\n"
    "\t{ 0x1a60, 0x0002, 0x02 },       /* MT6357 LDO_VCN18_OP_CFG */\n"
    "\t{ 0x1b1c, 0x0003, 0x03 },       /* MT6357 LDO_VCN33_CON0_0 (BT) */\n"
    "\t{ 0x1b2a, 0x0003, 0x03 },       /* MT6357 LDO_VCN33_CON0_1 (WIFI) */\n"
    "\t{ 0x1b1e, 0x0003, 0x03 },       /* MT6357 LDO_VCN33_OP_EN */\n"
    "\t{ 0x1b24, 0x0002, 0x01 },       /* MT6357 LDO_VCN33_OP_CFG */\n"
    "\t{ 0x1c1c, 0x0300, 0x01 },       /* MT6357 VCN33_ANA_CON0: 3.3 V */\n"
    "\t{ 0x1b88, 0x0001, 0x01 },       /* MT6357 LDO_VCN28_CON0 */\n"
    "\t{ 0x1b8a, 0x0002, 0x01 },       /* MT6357 LDO_VCN28_OP_EN */\n"
    "\t{ 0x1b90, 0x0002, 0x01 },       /* MT6357 LDO_VCN28_OP_CFG */\n"
    "};"
)
old_pw_skip = "addr != 0x13a6 && addr != 0x1426"
new_pw_skip = "addr != 0x13a6 && addr != 0x1426 && addr != 0x14aa && addr != 0x19fa"
assert old_pw_regs_end in pwtxt, "MTKPwrap.cpp gMappleRegulatorRegs end not matched"
assert old_pw_skip in pwtxt, "MTKPwrap.cpp DVFS log skip not matched"
pwrap.write_text(pwtxt.replace(old_pw_regs_end, new_pw_regs_end, 1).replace(old_pw_skip, new_pw_skip, 1), encoding="utf-8")

# 21. Retarget MT6631WiFi.cpp EMI allocation size to 4 MiB (0xbe000000..0xbe3fffff) and add mp_wifi_dma=PA (0xbf000000 wifi-reserve-memory)
wificpp = xnu / "iokit/Kernel/arm/MT6631WiFi.cpp"
wctxt = wificpp.read_text(encoding="utf-8")
old_emi_sz = "#define MT6631_WIFI_EMI_SIZE      0x500000"
new_emi_sz = "#define MT6631_WIFI_EMI_SIZE      0x400000"
assert old_emi_sz in wctxt, "MT6631WiFi.cpp MT6631_WIFI_EMI_SIZE not matched"
wctxt = wctxt.replace(old_emi_sz, new_emi_sz, 1)
old_dma_blk = """static IOBufferMemoryDescriptor *gMappleWiFiDMA;

extern "C" void *
mt6631_wifi_dma_alloc(uint32_t size, uint64_t *pa)
{
\tif (gMappleWiFiDMA == NULL) {
\t\tgMappleWiFiDMA = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(kernel_task,
\t\t    kIODirectionInOut | kIOMemoryPhysicallyContiguous, size, 0x00000000fffff000ull);
\t\tif (gMappleWiFiDMA == NULL) {
\t\t\treturn NULL;
\t\t}
\t}
\tif (gMappleWiFiDMA->getLength() < size) {
\t\treturn NULL;
\t}
\t*pa = gMappleWiFiDMA->getPhysicalSegment(0, NULL, kIOMemoryMapperNone);
\treturn gMappleWiFiDMA->getBytesNoCopy();
}"""
new_dma_blk = """static IOMemoryDescriptor *gMappleWiFiDMA;
static IOMemoryMap *gMappleWiFiDMAMap;

extern "C" void *
mt6631_wifi_dma_alloc(uint32_t size, uint64_t *pa)
{
\tuint64_t fixed = 0;
\tif (gMappleWiFiDMA == NULL && PE_parse_boot_argn("mp_wifi_dma", &fixed, sizeof(fixed)) && fixed != 0) {
\t\tif ((fixed & 0xfff) || !mapple_pa_in_hole(fixed) || !mapple_pa_in_hole(fixed + size - 1)) {
\t\t\tIOLog("WIFI: mp_wifi_dma 0x%llx refused: not 4 KiB aligned inside one memory hole\\n", fixed);
\t\t\treturn NULL;
\t\t}
\t\tgMappleWiFiDMA = IOMemoryDescriptor::withPhysicalAddress(fixed, size, kIODirectionInOut);
\t\tgMappleWiFiDMAMap = gMappleWiFiDMA ? gMappleWiFiDMA->map(kIOMapCopybackCache) : NULL;
\t\tif (gMappleWiFiDMAMap == NULL) {
\t\t\tOSSafeReleaseNULL(gMappleWiFiDMA);
\t\t\treturn NULL;
\t\t}
\t\tvolatile uint64_t *w = (volatile uint64_t *)gMappleWiFiDMAMap->getVirtualAddress();
\t\tfor (uint32_t i = 0; i < size / 8; i++) {
\t\t\tw[i] = 0;
\t\t}
\t\tflush_dcache((vm_offset_t)w, size, FALSE);
\t}
\tif (gMappleWiFiDMAMap != NULL) {
\t\tif (gMappleWiFiDMA->getLength() < size) {
\t\t\treturn NULL;
\t\t}
\t\t*pa = gMappleWiFiDMA->getPhysicalSegment(0, NULL, kIOMemoryMapperNone);
\t\treturn (void *)gMappleWiFiDMAMap->getVirtualAddress();
\t}
\tif (gMappleWiFiDMA == NULL) {
\t\tgMappleWiFiDMA = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(kernel_task,
\t\t    kIODirectionInOut | kIOMemoryPhysicallyContiguous, size, 0x00000000fffff000ull);
\t\tif (gMappleWiFiDMA == NULL) {
\t\t\treturn NULL;
\t\t}
\t}
\tif (gMappleWiFiDMA->getLength() < size) {
\t\treturn NULL;
\t}
\t*pa = gMappleWiFiDMA->getPhysicalSegment(0, NULL, kIOMemoryMapperNone);
\treturn ((IOBufferMemoryDescriptor *)gMappleWiFiDMA)->getBytesNoCopy();
}"""
old_dma_flush = """extern "C" void
mt6631_wifi_dma_flush(uint32_t offset, uint32_t len)
{
\tif (gMappleWiFiDMA != NULL) {
\t\tgMappleWiFiDMA->performOperation(kIOMemoryIncoherentIOFlush, offset, len);
\t}
}"""
new_dma_flush = """extern "C" void
mt6631_wifi_dma_flush(uint32_t offset, uint32_t len)
{
\tif (gMappleWiFiDMAMap != NULL) {
\t\tflush_dcache((vm_offset_t)gMappleWiFiDMAMap->getVirtualAddress() + offset, len, FALSE);
\t} else if (gMappleWiFiDMA != NULL) {
\t\tgMappleWiFiDMA->performOperation(kIOMemoryIncoherentIOFlush, offset, len);
\t}
}"""
assert old_dma_blk in wctxt, "MT6631WiFi.cpp dma_alloc block not matched"
assert old_dma_flush in wctxt, "MT6631WiFi.cpp dma_flush block not matched"
wctxt = wctxt.replace(old_dma_blk, new_dma_blk, 1).replace(old_dma_flush, new_dma_flush, 1)
old_wcpp_end = "#endif /* MT6781 */"
new_wcpp_end = """#if defined(MT6765_ANGELICA)
/* G510 GE8320 MIPS firmware memory (bsd/dev/g510_gpu.c): one contiguous, page-aligned range below 4 GiB */
static IOBufferMemoryDescriptor *gG510GpuMem;

extern "C" void *
g510_gpu_dma_alloc(uint32_t size, uint64_t *pa)
{
\tif (gG510GpuMem == NULL) {
\t\tgG510GpuMem = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(kernel_task,
\t\t    kIODirectionInOut | kIOMemoryPhysicallyContiguous, size, 0x00000000fffff000ull);
\t\tif (gG510GpuMem == NULL) {
\t\t\treturn NULL;
\t\t}
\t}
\tif (gG510GpuMem->getLength() < size) {
\t\treturn NULL;
\t}
\t*pa = gG510GpuMem->getPhysicalSegment(0, NULL, kIOMemoryMapperNone);
\treturn gG510GpuMem->getBytesNoCopy();
}

extern "C" void
g510_gpu_dma_flush(uint32_t offset, uint32_t len)
{
\tif (gG510GpuMem != NULL) {
\t\tgG510GpuMem->performOperation(kIOMemoryIncoherentIOFlush, offset, len);
\t}
}
#endif
#endif /* MT6781 */"""
assert wctxt.count(old_wcpp_end) == 1, "MT6631WiFi.cpp #endif /* MT6781 */ not matched once"
wctxt = wctxt.replace(old_wcpp_end, new_wcpp_end, 1)
wificpp.write_text(wctxt, encoding="utf-8")

# 22. Retarget mt6631_wifi.c & mtk_bt.c to MT6765G (soc1_0 + MT6357) CONNSYS Wi-Fi & Bluetooth
wific = xnu / "bsd/dev/mt6631_wifi.c"
wftxt = wific.read_text(encoding="utf-8")

wftxt_subs = [
    ("#define EMI_SIZE                0x500000", "#define EMI_SIZE                0x400000"),
    ("#define SPM_CONN_PWR_CON        0x10006304", "#define SPM_CONN_PWR_CON        0x1000632c"),
    ("#define SPM_PWR_STATUS          0x1000616c", "#define SPM_PWR_STATUS          0x10006180"),
    ("#define SPM_PWR_STATUS_2ND      0x10006170", "#define SPM_PWR_STATUS_2ND      0x10006184"),
    ("#define GPIO_MODE23             0x10005470", "#define GPIO_MODE23             0x100053e0"),
    ("#define GPIO_MODE24             0x10005480", "#define GPIO_MODE24             0x100053f0"),
    ("#define IOCFG_LT_DRV            0x10002c00", "#define IOCFG_LT_DRV            0x10002c00\n#define IOCFG_LT_DRV1           0x10002c10"),
    ("#define CONN_VERSION_VALUE      0x100b0000", "#define CONN_VERSION_VALUE      0x10020300"),
    ("#define PMIC_VCN18_CON0         0x1c58", "#define PMIC_VCN18_CON0         0x1a58"),
    ("#define PMIC_VCN18_OP_EN        0x1c5a", "#define PMIC_VCN18_OP_EN        0x1a5a"),
    ("#define PMIC_VCN18_OP_CFG       0x1c60", "#define PMIC_VCN18_OP_CFG       0x1a60"),
    ("#define PMIC_VCN18_CON1         0x1c66", "#define PMIC_VCN18_CON1         0x1a66"),
    ("#define PMIC_VCN18_ANA          0x1e8c", "#define PMIC_VCN18_ANA          0x1a66"),
    ("#define PMIC_VCN33_CON0_0       0x1d1c", "#define PMIC_VCN33_CON0_0       0x1b1c"),
    ("#define PMIC_VCN33_OP_EN        0x1d1e", "#define PMIC_VCN33_OP_EN        0x1b1e"),
    ("#define PMIC_VCN33_OP_CFG       0x1d24", "#define PMIC_VCN33_OP_CFG       0x1b24"),
    ("#define PMIC_VCN28_OP_EN        0x1d8a", "#define PMIC_VCN28_OP_EN        0x1b8a"),
    ("#define PMIC_VCN28_OP_CFG       0x1d90", "#define PMIC_VCN28_OP_CFG       0x1b90"),
    ("#define PMIC_VCN33_CON0_1       0x1d2a", "#define PMIC_VCN33_CON0_1       0x1b2a"),
    ("#define PMIC_VCN33_CON1         0x1d2c", "#define PMIC_VCN33_CON1         0x1b2c"),
    ("#define PMIC_VCN33_ANA          0x1e28", "#define PMIC_VCN33_ANA          0x1c1c"),
    ("#define PMIC_VCN28_CON0         0x1d88", "#define PMIC_VCN28_CON0         0x1b88"),
    ("#define PMIC_VCN28_CON1         0x1d96", "#define PMIC_VCN28_CON1         0x1b96"),
    ("#define PMIC_VS2_VOSEL          0x172e", "#define PMIC_VS2_VOSEL          0x14aa"),
    (
        '\tuint32_t ana18 = pmic(PMIC_VCN18_ANA);\n'
        '\tsay("pmic: vcn18 con0 %04x op %04x cfg %04x qi %u vosel %u (%s);',
        '\tuint32_t ana18 = pmic(PMIC_VCN18_CON1);\n'
        '\tsay("pmic: vcn18 con0 %04x op %04x cfg %04x qi %u (fixed %u/%s);',
    ),
    (
        '((ana18 >> 8) & 0xf) == 12 ? "1.8 V" : "NOT 1.8 V",',
        '!!(ana18 & 0x8000) ? "1.8 V" : "off",',
    ),
    (
        '\tstatic const struct { uint64_t set, sta; uint32_t bit; } prot[] = {\n'
        '\t\t{ INFRA_PROT1_SET, INFRA_PROT1_STA1, 0x40000 }, { INFRA_PROT_SET, INFRA_PROT_STA1, 0x4000 },\n'
        '\t\t{ INFRA_PROT_SET, INFRA_PROT_STA1, 0x2000 }, { INFRA_PROT_SET, INFRA_PROT_STA1, 0x10000 },\n'
        '\t};',
        '\tstatic const struct { uint64_t set, sta; uint32_t bit; } prot[] = {\n'
        '\t\t{ INFRA_PROT_SET, INFRA_PROT_STA1, 0x2000 }, { INFRA_PROT1_SET, INFRA_PROT1_STA1, 0x40000 },\n'
        '\t\t{ INFRA_PROT_SET, INFRA_PROT_STA1, 0x14000 },\n'
        '\t};',
    ),
    (
        '\tuint32_t ana18 = pmic(PMIC_VCN18_ANA);\n'
        '\tif (((ana18 >> 8) & 0xf) != 12) {\n'
        '\t\tsay("detect: VCN18 voltage select %u is not 1.8 V: refused (no voltage writes here)\\n", (ana18 >> 8) & 0xf);\n'
        '\t\treturn o;\n'
        '\t}',
        '\t/* MT6357 VCN18 is fixed 1.8 V */',
    ),
    (
        '\tuint32_t oldM23 = rd(GPIO_MODE23), oldM24 = rd(GPIO_MODE24), oldDrv = rd(IOCFG_LT_DRV);',
        '\tuint32_t oldM23 = rd(GPIO_MODE23), oldM24 = rd(GPIO_MODE24), oldDrv = rd(IOCFG_LT_DRV), oldDrv1 = rd(IOCFG_LT_DRV1);',
    ),
    (
        '\trmw(GPIO_MODE24, 0x77777777, 0x11111111);\n'
        '\trmw(GPIO_MODE23, 0x70000000, 0x10000000);\n'
        '\trmw(IOCFG_LT_DRV, 0x07ffffff, 0x1209);',
        '\trmw(GPIO_MODE23, 0x77777770, 0x11111110);\n'
        '\trmw(GPIO_MODE24, 0x00000077, 0x00000011);\n'
        '\trmw(IOCFG_LT_DRV, 0x38fc0000, 0x08240000);\n'
        '\trmw(IOCFG_LT_DRV1, 0x7, 0x1);',
    ),
    (
        '\twr(INFRA_CCIF4_CG_CLR, 1u << 24);',
        '\t/* MT6765: no INFRA_CCIF4_CG_CLR */',
    ),
    (
        '\t\tstatic const struct { uint64_t clr, sta; uint32_t bit; } prot[] = {\n'
        '\t\t\t{ INFRA_PROT_CLR, INFRA_PROT_STA1, 0x10000 }, { INFRA_PROT_CLR, INFRA_PROT_STA1, 0x4000 },\n'
        '\t\t\t{ INFRA_PROT1_CLR, INFRA_PROT1_STA1, 0x40000 }, { INFRA_PROT_CLR, INFRA_PROT_STA1, 0x2000 },\n'
        '\t\t};',
        '\t\tstatic const struct { uint64_t clr, sta; uint32_t bit; } prot[] = {\n'
        '\t\t\t{ INFRA_PROT_CLR, INFRA_PROT_STA1, 0x14000 }, { INFRA_PROT_CLR, INFRA_PROT_STA1, 0x2000 },\n'
        '\t\t\t{ INFRA_PROT1_CLR, INFRA_PROT1_STA1, 0x40000 },\n'
        '\t\t};',
    ),
    (
        '\twr(INFRA_CONN_CCU_CONFIG, 0);\n\tdelay(10);',
        '\tdelay(10);',
    ),
    (
        '\trmw(CONN_MCU_EMI_SLPPROT, 1u << 0, 1u << 0);\n'
        '\twr(CONN_AFE_WBG_PLL_04, 0x00040088);\n'
        '\twr(CONN_AFE_WBG_GL5_02, 0xa8808800);\n'
        '\trmw(CONN_XO_1240, 1u << 7, 0);\n'
        '\trmw(CONN_XO_1204, 0xff00, 0x0600);\n'
        '\trmw(CONN_XO_1200, 0xffff, 0x0708);\n'
        '\trmw(CONN_XO_1204, 1u << 0, 0);',
        '\t(void)rd(CONN_HW_VER);\n'
        '\t(void)rd(CONN_FW_VER);\n'
        '\trmw(0x18002114, 0xffff, 0x0017);\n'
        '\trmw(CONN_XO_1204, 1u << 1, 0);\n'
        '\trmw(0x18002150, 0x00208001, 0x00208001);',
    ),
    (
        '\twr(GPIO_MODE24, (rd(GPIO_MODE24) & ~0x77777777u) | (oldM24 & 0x77777777u));\n'
        '\twr(GPIO_MODE23, (rd(GPIO_MODE23) & ~0x70000000u) | (oldM23 & 0x70000000u));\n'
        '\twr(IOCFG_LT_DRV, (rd(IOCFG_LT_DRV) & ~0x07ffffffu) | (oldDrv & 0x07ffffffu));',
        '\twr(GPIO_MODE23, (rd(GPIO_MODE23) & ~0x77777770u) | (oldM23 & 0x77777770u));\n'
        '\twr(GPIO_MODE24, (rd(GPIO_MODE24) & ~0x00000077u) | (oldM24 & 0x00000077u));\n'
        '\twr(IOCFG_LT_DRV, (rd(IOCFG_LT_DRV) & ~0x38fc0000u) | (oldDrv & 0x38fc0000u));\n'
        '\twr(IOCFG_LT_DRV1, (rd(IOCFG_LT_DRV1) & ~0x7u) | (oldDrv1 & 0x7u));',
    ),
    (
        '\tuint32_t old18, old18Op, old18Cfg, old33, old33Op, old33Cfg, old28, old28Op, old28Cfg;\n'
        '\tuint32_t oldM23, oldM24, oldDrv;',
        '\tuint32_t old18, old18Op, old18Cfg, old33, old33_1, old33Op, old33Cfg, old28, old28Op, old28Cfg;\n'
        '\tuint32_t oldM23, oldM24, oldDrv, oldDrv1;',
    ),
    (
        '\tif (fw_open("soc2_2_ram_mcu_2_1_hdr.bin", &f) != 0) {\n'
        '\t\treturn false;\n'
        '\t}',
        '\tif (fw_open("soc1_0_ram_mcu_1_1_hdr.bin", &f) != 0) {\n'
        '\t\treturn false;\n'
        '\t}\n'
        '\tfw_close(&f);\n'
        '\tif (fw_open("soc1_0_patch_mcu_1_1_hdr.bin", &f) != 0) {\n'
        '\t\treturn false;\n'
        '\t}',
    ),
    (
        '\tmtk_pwrap_write_regulator(PMIC_VCN33_CON0_0, 0x3, vw.old33 & 0x3);',
        '\tmtk_pwrap_write_regulator(PMIC_VCN33_CON0_1, 0x3, vw.old33_1 & 0x3);\n'
        '\tmtk_pwrap_write_regulator(PMIC_VCN33_CON0_0, 0x3, vw.old33 & 0x3);',
    ),
    (
        '\twr(GPIO_MODE24, (rd(GPIO_MODE24) & ~0x77777777u) | (vw.oldM24 & 0x77777777u));\n'
        '\twr(GPIO_MODE23, (rd(GPIO_MODE23) & ~0x70000000u) | (vw.oldM23 & 0x70000000u));\n'
        '\twr(IOCFG_LT_DRV, (rd(IOCFG_LT_DRV) & ~0x07ffffffu) | (vw.oldDrv & 0x07ffffffu));',
        '\twr(GPIO_MODE23, (rd(GPIO_MODE23) & ~0x77777770u) | (vw.oldM23 & 0x77777770u));\n'
        '\twr(GPIO_MODE24, (rd(GPIO_MODE24) & ~0x00000077u) | (vw.oldM24 & 0x00000077u));\n'
        '\twr(IOCFG_LT_DRV, (rd(IOCFG_LT_DRV) & ~0x38fc0000u) | (vw.oldDrv & 0x38fc0000u));\n'
        '\twr(IOCFG_LT_DRV1, (rd(IOCFG_LT_DRV1) & ~0x7u) | (vw.oldDrv1 & 0x7u));',
    ),
    (
        '\tif (((pmic(PMIC_VCN18_ANA) >> 8) & 0xf) != 12) {\n'
        '\t\tsay("on: VCN18 is not 1.8 V: refused\\n");\n'
        '\t\treturn o;\n'
        '\t}',
        '\t/* MT6357 VCN18 is fixed 1.8 V */',
    ),
    (
        '\tif (load_patch("soc2_2_ram_mcu_2_1_hdr.bin", 0x000000, 0x88320, out, len, &o) ||\n'
        '\t    load_patch("soc2_2_ram_bt_2_1_hdr.bin", 0x170000, 0x88300, out, len, &o) ||\n'
        '\t    load_patch("soc2_2_ram_wifi_2_1_hdr.bin", 0x2a0000, 0x88310, out, len, &o)) {\n'
        '\t\treturn o;\n'
        '\t}\n'
        '\trmw(INFRA_EMI_MAPPING, 0xfffff, (uint32_t)(vw.emiPA >> 16));\n'
        '\trmw(INFRA_PERI_MAPPING, 0xfffff, 0x1000);',
        '\tif (load_patch("soc1_0_ram_mcu_1_1_hdr.bin", 0x000000, 0x68320, out, len, &o) ||\n'
        '\t    load_patch("soc1_0_ram_bt_1_1_hdr.bin", 0x080000, 0x68300, out, len, &o) ||\n'
        '\t    load_patch("soc1_0_ram_wifi_1_1_hdr.bin", 0x140000, 0x68310, out, len, &o)) {\n'
        '\t\treturn o;\n'
        '\t}\n'
        '\trmw(INFRA_EMI_MAPPING, 0xfff, (uint32_t)(vw.emiPA >> 24));\n'
        '\trmw(INFRA_PERI_MAPPING, 0x0fff0000, 0x00100000);',
    ),
    (
        '\tvw.old33 = pmic(PMIC_VCN33_CON0_0);',
        '\tvw.old33 = pmic(PMIC_VCN33_CON0_0);\n\tvw.old33_1 = pmic(PMIC_VCN33_CON0_1);',
    ),
    (
        '\tvw.oldDrv = rd(IOCFG_LT_DRV);',
        '\tvw.oldDrv = rd(IOCFG_LT_DRV);\n\tvw.oldDrv1 = rd(IOCFG_LT_DRV1);',
    ),
    (
        '\te |= mtk_pwrap_write_regulator(PMIC_VCN18_OP_EN, 0x3, 0x3);\n'
        '\te |= mtk_pwrap_write_regulator(PMIC_VCN18_OP_CFG, 0x2, 0x2);',
        '\te |= mtk_pwrap_write_regulator(PMIC_VCN18_OP_EN, 0xf, 0x1);\n'
        '\te |= mtk_pwrap_write_regulator(PMIC_VCN18_OP_CFG, 0x2, 0x0);',
    ),
    (
        '\tmtk_pwrap_write_regulator(PMIC_VCN18_OP_EN, 0x3, vw.old18Op & 0x3);',
        '\tmtk_pwrap_write_regulator(PMIC_VCN18_OP_EN, 0xf, vw.old18Op & 0xf);',
    ),
    (
        '\tif (!vw.on || rd(CONN_MCU_COM_REG0) != CONN_IDLE_MAGIC) {\n'
        '\t\tsay("fw: CONNSYS not on with the MCU idle (wifi on first)\\n");',
        '\tuint32_t mcu_reg0 = rd(CONN_MCU_COM_REG0);\n'
        '\tif (!vw.on || (mcu_reg0 != CONN_IDLE_MAGIC && mcu_reg0 != 0x00001d1fu)) {\n'
        '\t\tsay("fw: CONNSYS not on with the MCU idle (com_reg0 0x%08x; wifi on first)\\n", mcu_reg0);',
    ),
    (
        '\te |= mtk_pwrap_write_regulator(PMIC_VCN33_CON0_0, 0x3, 0x1);',
        '\te |= mtk_pwrap_write_regulator(PMIC_VCN33_CON0_0, 0x3, 0x1);\n'
        '\te |= mtk_pwrap_write_regulator(PMIC_VCN33_CON0_1, 0x3, 0x1);',
    ),
    (
        '\trmw(CONN_MCU_EMI_SLPPROT, 1u << 0, 1u << 0);           /* 11. EMI HW mode */\n'
        '\twr(CONN_AFE_WBG_PLL_04, 0x00040088);                    /* 13. AFE */\n'
        '\twr(CONN_AFE_WBG_GL5_02, 0xa8808800);\n'
        '\twr(CONN_BT_EMI_ENTRY, EMI_CONN_BASE + 0x170000);        /* 14. EMI entries */\n'
        '\twr(CONN_WF_EMI_ENTRY, EMI_CONN_BASE + 0x2a0000);\n'
        '\trmw(CONN_XO_1240, 1u << 7, 0);                          /* 15. XO, legacy co-clock */\n'
        '\trmw(CONN_XO_1204, 0xff00, 0x0600);\n'
        '\trmw(CONN_XO_1200, 0xffff, 0x0708);\n'
        '\trmw(CONN_XO_1204, 1u << 0, 0);\n'
        '\trmw(CONN_ADIE_SEL, 0x300, 0x100);                       /* 16. A-die = MT6631 */\n'
        '\twr(CONN_BUSHANGCR, 0x90000002);                         /* 18. bus timeout */\n'
        '\trmw(CONN_RGU_DLY_CHAIN, 0xf0000, 0x40000);              /* 19. MCU mem PDN delay */',
        '\t(void)rd(CONN_HW_VER);\n'
        '\t(void)rd(CONN_FW_VER);\n'
        '\trmw(0x18002114, 0xffff, 0x0017);\n'
        '\trmw(CONN_XO_1204, 1u << 1, 0);\n'
        '\trmw(0x18002150, 0x00208001, 0x00208001);',
    ),
    (
        '\t\tfor (t = 0; t < 41 && !(idle = rd(CONN_MCU_COM_REG0) == CONN_IDLE_MAGIC); t++) {\n'
        '\t\t\tdelay(6000);',
        '\t\tfor (t = 0; t < 80 && !(idle = rd(CONN_MCU_COM_REG0) == CONN_IDLE_MAGIC); t++) {\n'
        '\t\t\tdelay(10000);',
    ),
    (
        '\tfor (uint32_t tries = 0; tries < 16; tries++) {',
        '\tfor (uint32_t tries = 0; tries < 64; tries++) {',
    ),
    (
        '\tstatic const uint8_t qstpFull[] = { 0x02, 0x04, 0x06, 0x00, 0x00, 0x04, 0xdb, 0x0e, 0x68, 0x01 };\n'
        '\tstatic const uint8_t sstp[] = { 0x01, 0x04, 0x05, 0x00, 0x03, 0xdb, 0x0e, 0x68, 0x01 };\n'
        '\tstatic const uint8_t sstpEv[] = { 0x02, 0x04, 0x02, 0x00, 0x00, 0x03 };\n'
        '\t(void)wmt_cmd("query stp", qstp, sizeof(qstp), qstpDef, sizeof(qstpDef), 1000, ev, sizeof(ev), out, len, &o);\n'
        '\tif (wmt_cmd("set stp full", sstp, sizeof(sstp), sstpEv, sizeof(sstpEv), 1000, ev, sizeof(ev), out, len, &o) < 0) {\n'
        '\t\treturn o;\n'
        '\t}\n'
        '\tst.full = true;                                 /* host side switch, 10 ms */\n'
        '\tst.txseq = 0;\n'
        '\tst.txack = 7;\n'
        '\tdelay(10000);\n'
        '\tif (wmt_cmd("query stp (full)", qstp, sizeof(qstp), qstpFull, sizeof(qstpFull), 1000, ev, sizeof(ev), out, len,\n'
        '\t    &o) < 0) {\n'
        '\t\treturn o;\n'
        '\t}\n'
        '\tstatic const uint8_t chipid[] = { 0x01, 0x02, 0x05, 0x00, 0x11, 0x81, 0x67, 0x00, 0x00 };\n'
        '\tstatic const uint8_t chipidEv[] = { 0x02, 0x02, 0x01, 0x00, 0x00 };\n'
        '\tif (wmt_cmd("set chip id 0x6781", chipid, sizeof(chipid), chipidEv, sizeof(chipidEv), 1000, ev, sizeof(ev), out,',
        '\tstatic const uint8_t qstpFull[] = { 0x02, 0x04, 0x06, 0x00, 0x00, 0x04, 0xdb, 0x0e, 0x68, 0x01 };\n'
        '\tstatic const uint8_t sstp[] = { 0x01, 0x04, 0x05, 0x00, 0x03, 0xdb, 0x0e, 0x68, 0x01 };\n'
        '\tstatic const uint8_t sstpEv[] = { 0x02, 0x04, 0x02, 0x00, 0x00, 0x03 };\n'
        '\t(void)wmt_cmd("query stp", qstp, sizeof(qstp), qstpDef, sizeof(qstpDef), 1000, ev, sizeof(ev), out, len, &o);\n'
        '\tif (wmt_cmd("set stp full", sstp, sizeof(sstp), sstpEv, sizeof(sstpEv), 1000, ev, sizeof(ev), out, len, &o) < 0) {\n'
        '\t\treturn o;\n'
        '\t}\n'
        '\tst.full = true;\n'
        '\tst.txseq = 0;\n'
        '\tst.txack = 7;\n'
        '\tdelay(10000);\n'
        '\tif (wmt_cmd("query stp (full)", qstp, sizeof(qstp), qstpFull, sizeof(qstpFull), 1000, ev, sizeof(ev), out, len,\n'
        '\t    &o) < 0) {\n'
        '\t\treturn o;\n'
        '\t}\n'
        '\tstatic const uint8_t dlm1[] = { 0x01,0x08,0x10,0x00, 0x01,0x01,0x00,0x01, 0x60,0x00,0x10,0x80, 0x00,0x00,0x00,0x00, 0x00,0x0f,0x00,0x00 };\n'
        '\tstatic const uint8_t dlm2[] = { 0x01,0x08,0x10,0x00, 0x01,0x01,0x00,0x01, 0x60,0x00,0x10,0x80, 0x00,0x00,0x00,0x00, 0xf0,0x00,0x00,0x00 };\n'
        '\tstatic const uint8_t dlm3[] = { 0x01,0x08,0x10,0x00, 0x01,0x01,0x00,0x01, 0x60,0x00,0x10,0x80, 0x00,0x00,0x00,0x00, 0x08,0x00,0x00,0x00 };\n'
        '\tstatic const uint8_t dlmEv[] = { 0x02,0x08,0x04,0x00, 0x00,0x00,0x00,0x01 };\n'
        '\t(void)wmt_cmd("dlm 1", dlm1, sizeof(dlm1), dlmEv, sizeof(dlmEv), 1000, ev, sizeof(ev), out, len, &o);\n'
        '\t(void)wmt_cmd("dlm 2", dlm2, sizeof(dlm2), dlmEv, sizeof(dlmEv), 1000, ev, sizeof(ev), out, len, &o);\n'
        '\t(void)wmt_cmd("dlm 3", dlm3, sizeof(dlm3), dlmEv, sizeof(dlmEv), 1000, ev, sizeof(ev), out, len, &o);\n'
        '\t{\n'
        '\t\tstruct fw_file pf;\n'
        '\t\tif (fw_open("soc1_0_patch_mcu_1_1_hdr.bin", &pf) == 0 && pf.size > 30) {\n'
        '\t\t\tuint8_t hdr[30];\n'
        '\t\t\tif (fw_read(&pf, hdr, 30, 0) == 0) {\n'
        '\t\t\t\tuint32_t body = pf.size - 30;\n'
        '\t\t\t\tuint32_t paddr = ((uint32_t)hdr[25] << 8) | ((uint32_t)hdr[26] << 16) | ((uint32_t)hdr[27] << 24);\n'
        '\t\t\t\t/* mtk_wcn_soc_normal_patch_dwn (wmt_drv.ko): STP-framed 01 01 chunks with per-chunk 02 01 01 00 00 ACK */\n'
        '\t\t\t\tuint8_t pAddrCmd[9] = {\n'
        '\t\t\t\t\t0x01, 0x01, 0x05, 0x00, 0x04,\n'
        '\t\t\t\t\t(uint8_t)paddr, (uint8_t)(paddr >> 8), (uint8_t)(paddr >> 16), (uint8_t)(paddr >> 24),\n'
        '\t\t\t\t};\n'
        '\t\t\t\tstatic const uint8_t pEv[] = { 0x02, 0x01, 0x01, 0x00, 0x00 };\n'
        '\t\t\t\tif (wmt_cmd("mcu patch addr", pAddrCmd, sizeof(pAddrCmd), pEv, sizeof(pEv), 1000, ev, sizeof(ev), out, len, &o) >= 0) {\n'
        '\t\t\t\t\tuint8_t pcmd[5 + 256];\n'
        '\t\t\t\t\tuint32_t frags = 0;\n'
        '\t\t\t\t\tbool pok = true;\n'
        '\t\t\t\t\tfor (uint32_t off = 0; off < body; ) {\n'
        '\t\t\t\t\t\tuint32_t chunk = MIN(256u, body - off);\n'
        '\t\t\t\t\t\tif (fw_read(&pf, pcmd + 5, chunk, 30u + off) != 0) {\n'
        '\t\t\t\t\t\t\tpok = false;\n'
        '\t\t\t\t\t\t\tbreak;\n'
        '\t\t\t\t\t\t}\n'
        '\t\t\t\t\t\tuint16_t plen = (uint16_t)(chunk + 1u);\n'
        '\t\t\t\t\t\tpcmd[0] = 0x01;\n'
        '\t\t\t\t\t\tpcmd[1] = 0x01;\n'
        '\t\t\t\t\t\tpcmd[2] = (uint8_t)plen;\n'
        '\t\t\t\t\t\tpcmd[3] = (uint8_t)(plen >> 8);\n'
        '\t\t\t\t\t\tpcmd[4] = (off + chunk >= body) ? 3u : (off == 0 ? 1u : 2u);\n'
        '\t\t\t\t\t\tif (!stp_send(STP_TYPE_WMT, pcmd, 5u + chunk)) {\n'
        '\t\t\t\t\t\t\tsay("wmt: patch frag %u: BTIF tx fail\\n", frags);\n'
        '\t\t\t\t\t\t\tpok = false;\n'
        '\t\t\t\t\t\t\tbreak;\n'
        '\t\t\t\t\t\t}\n'
        '\t\t\t\t\t\tuint8_t rtype = 0;\n'
        '\t\t\t\t\t\tint rn = stp_recv(ev, sizeof(ev), 1000, &rtype);\n'
        '\t\t\t\t\t\tif (rn < 5 || ev[0] != 0x02 || ev[1] != 0x01 || ev[4] != 0x00) {\n'
        '\t\t\t\t\t\t\tsay("wmt: patch frag %u: bad evt (%d, %02x %02x %02x %02x %02x)\\n", frags, rn,\n'
        '\t\t\t\t\t\t\t    rn > 0 ? ev[0] : 0, rn > 1 ? ev[1] : 0, rn > 2 ? ev[2] : 0,\n'
        '\t\t\t\t\t\t\t    rn > 3 ? ev[3] : 0, rn > 4 ? ev[4] : 0);\n'
        '\t\t\t\t\t\t\tpok = false;\n'
        '\t\t\t\t\t\t\tbreak;\n'
        '\t\t\t\t\t\t}\n'
        '\t\t\t\t\t\toff += chunk;\n'
        '\t\t\t\t\t\tfrags++;\n'
        '\t\t\t\t\t}\n'
        '\t\t\t\t\tsay("wmt: soc1_0_patch_mcu_1_1_hdr.bin %s (%u bytes, %u frags @ 0x%08x)\\n",\n'
        '\t\t\t\t\t    pok ? "downloaded" : "FAILED", body, frags, paddr);\n'
        '\t\t\t\t}\n'
        '\t\t\t}\n'
        '\t\t\tfw_close(&pf);\n'
        '\t\t}\n'
        '\t\tstatic const uint8_t wrst[] = { 0x01, 0x07, 0x01, 0x00, 0x04 };\n'
        '\t\tstatic const uint8_t wrstEv[] = { 0x02, 0x07, 0x01, 0x00, 0x00 };\n'
        '\t\t(void)wmt_cmd("wmt reset", wrst, sizeof(wrst), wrstEv, sizeof(wrstEv), 2000, ev, sizeof(ev), out, len, &o);\n'
        '\t\tdelay(5000);\n'
        '\t\t/* soc1_0 co_clock_flag=1 init script (wmt_drv .data): 0x8000010c = 0x00844d00, 0x80000334 = 0 */\n'
        '\t\tstatic const uint8_t cck1[] = { 0x01,0x08,0x10,0x00, 0x01,0x01,0x00,0x01, 0x0c,0x01,0x00,0x80, 0x00,0x4d,0x84,0x00, 0xff,0xff,0xff,0xff };\n'
        '\t\tstatic const uint8_t cck2[] = { 0x01,0x08,0x10,0x00, 0x01,0x01,0x00,0x01, 0x34,0x03,0x00,0x80, 0x00,0x00,0x00,0x00, 0xff,0xff,0xff,0xff };\n'
        '\t\tstatic const uint8_t cckEv[] = { 0x02,0x08,0x04,0x00, 0x00,0x00,0x00,0x01 };\n'
        '\t\t(void)wmt_cmd("co-clock 1", cck1, sizeof(cck1), cckEv, sizeof(cckEv), 1000, ev, sizeof(ev), out, len, &o);\n'
        '\t\t(void)wmt_cmd("co-clock 2", cck2, sizeof(cck2), cckEv, sizeof(cckEv), 1000, ev, sizeof(ev), out, len, &o);\n'
        '\t}\n'
        '\tstatic const uint8_t chipid[] = { 0x01, 0x02, 0x05, 0x00, 0x11, 0x65, 0x67, 0x00, 0x00 };\n'
        '\tstatic const uint8_t chipidEv[] = { 0x02, 0x02, 0x01, 0x00, 0x00 };\n'
        '\tif (wmt_cmd("set chip id 0x6765", chipid, sizeof(chipid), chipidEv, sizeof(chipidEv), 1000, ev, sizeof(ev), out,',
    ),
    (
        '\twr(WF_RST_PTR, 0xffffffff);',
        '\twr(WF_RST_PTR, 0xffffffff);\n'
        '\t/* soc1_0 halEnableSlpProt + halHifRst + halDisableSlpProt (wlan_drv_gen4m.ko) */\n'
        '\trmw(0x18004154, 1u, 1u);\n'
        '\t(void)poll(0x18004154, 1u << 16, 1u << 16, 20000);\n'
        '\twr(0x18004100, 0x20);\n'
        '\twr(0x18004100, 0x30);\n'
        '\trmw(0x18004154, 1u, 0);',
    ),
    (
        '\twr(WF_PAUSE_TX_Q, 0);\n\trmw(WF_APSRC_SLPPROT, 1u << 4, 1u << 4);\n\twr(WF_GLO_CFG, rd(WF_GLO_CFG) | GLO_ENABLE | GLO_FWDL_BYPASS);',
        '\twr(WF_PAUSE_TX_Q, 0);\n'
        '\twr(0x180041f4, 0x3c);                           /* soc1_0 asicPdmaConfig */\n'
        '\twr(0x18004260, 0x20002);\n'
        '\twr(0x18004264, 0x20002);\n'
        '\trmw(WF_APSRC_SLPPROT, 1u << 4, 1u << 4);\n'
        '\twr(0x180040a8, 0x13);                           /* soc1_0 asicSetDummyReg */\n'
        '\twr(WF_GLO_CFG, (rd(WF_GLO_CFG) & 0xfbfffbffu) | 0x44001875u | GLO_FWDL_BYPASS);',
    ),
    (
        '\tfor (int k = 0; k < 4; k++) {',
        '\tfor (int k = 0; k < 64; k++) {',
    ),
    (
        '\tint c = wmt_cmd("rf calibration", cal, sizeof(cal), calEv, sizeof(calEv), 5000, ev, sizeof(ev), out, len, &o);',
        '\tint c = wmt_cmd("rf calibration", cal, sizeof(cal), calEv, sizeof(calEv), 15000, ev, sizeof(ev), out, len, &o);',
    ),
    (
        '#define WIFI_RAM_CODE           "WIFI_RAM_CODE_soc2_2_2_1.bin"',
        '#define WIFI_RAM_CODE           "WIFI_RAM_CODE_soc1_0_1_1.bin"',
    ),
    (
        '\tif (n != NVRAM_SIZE) {\n'
        '\t\tsay("init: no NVRAM (%s%s or %s: %d); push one\\n", WIFI_FW_DIR, NVRAM_FILE, NVRAM_DEFAULT, n);\n'
        '\t\treturn o;\n'
        '\t}',
        '\tif (n != NVRAM_SIZE) {\n'
        '\t\tbzero(nv, sizeof(nv));\n'
        '\t\tnv[0] = 0x01; nv[1] = 0x02;\n'
        '\t\tnv[10] = \'U\'; nv[11] = \'S\';\n'
        '\t\tsrc = "fallback(zero)";\n'
        '\t}',
    ),
    # MT6765G soc1_0 (CONNAC 1.0 / MT6631) hardware prepends a 16-byte RXD (4 DW), not MT6781's 20-byte RXD (5 DW).
    # Live Boot #22 RX1 capture proved DOWNLOAD_CONFIG reply is 28 B: 16-byte RXD + 12-byte WIFI_EVENT (EID=0x01, seq=1, status=0).
    (
        '\t\tuint8_t *e = ev + 20;\n\t\tif (got >= 32 && e[4] == 1 && e[5] == seq) {',
        '\t\tuint8_t *e = ev + 16;\n\t\tif (got >= 28 && e[4] == 1 && e[5] == seq) {',
    ),
    (
        '\tif (n < 20) {\n\t\treturn 0;\n\t}\n\tuint16_t ptype = (uint16_t)(b[2] | b[3] << 8);\n\tif ((ptype & 0xe00f) == 0xe000) {\n\t\treturn n >= 32 ? PKT_EVENT : 0;\n\t}',
        '\tif (n < 16) {\n\t\treturn 0;\n\t}\n\tuint16_t ptype = (uint16_t)(b[2] | b[3] << 8);\n\tif ((ptype & 0xe00f) == 0xe000) {\n\t\treturn n >= 28 ? PKT_EVENT : 0;\n\t}',
    ),
    (
        '\tuint32_t off = 20 + ((ptype & (1u << 12)) ? 16 : 0) + ((ptype & (1u << 9)) ? 16 : 0) +',
        '\tuint32_t off = 16 + ((ptype & (1u << 12)) ? 16 : 0) + ((ptype & (1u << 9)) ? 16 : 0) +',
    ),
    (
        '\tuint32_t g3 = 20 + ((ptype & (1u << 12)) ? 16 : 0) + ((ptype & (1u << 9)) ? 16 : 0) + ((ptype & (1u << 10)) ? 8 : 0);',
        '\tuint32_t g3 = 16 + ((ptype & (1u << 12)) ? 16 : 0) + ((ptype & (1u << 9)) ? 16 : 0) + ((ptype & (1u << 10)) ? 8 : 0);',
    ),
    (
        '\t\tuint8_t *e = ev + 20;\n\t\tif (eid != 0 && e[4] == eid) {',
        '\t\tuint8_t *e = ev + 16;\n\t\tif (eid != 0 && e[4] == eid) {',
    ),
    (
        '\tif (n < 36) {\n\t\tsay("cap: no NIC_CAPABILITY_V2 event\\n");\n\t\treturn o;\n\t}\n\tuint8_t *b = ev + 20 + 12;\n\tuint32_t count = b[0] | b[1] << 8, off = 4, end = (uint32_t)MIN(n, (int)sizeof(ev)) - 32;',
        '\tif (n < 32) {\n\t\tsay("cap: no NIC_CAPABILITY_V2 event\\n");\n\t\treturn o;\n\t}\n\tuint8_t *b = ev + 16 + 12;\n\tuint32_t count = b[0] | b[1] << 8, off = 4, end = (uint32_t)MIN(n, (int)sizeof(ev)) - 28;',
    ),
    (
        '\tconst uint8_t *e = ev + 20, *d = ev + 32;\n\twl.events++;\n\tswitch (e[4]) {\n\tcase EID_SCAN_DONE:\n\t\tif (wl.scanBusy && got >= 38 && d[0] == wl.scanSeq) {',
        '\tconst uint8_t *e = ev + 16, *d = ev + 28;\n\twl.events++;\n\tswitch (e[4]) {\n\tcase EID_SCAN_DONE:\n\t\tif (wl.scanBusy && got >= 34 && d[0] == wl.scanSeq) {',
    ),
]

for old_s, new_s in wftxt_subs:
    assert old_s in wftxt, f"mt6631_wifi.c pattern not matched: {old_s!r}"
    wftxt = wftxt.replace(old_s, new_s)
wific.write_text(wftxt, encoding="utf-8")

bt = xnu / "bsd/dev/mtk_bt.c"
bttxt = bt.read_text(encoding="utf-8")
old_bt_nm = '.name = "mt6781 / spaced / mt6631",'
new_bt_nm = '.name = "mt6765 / g510 / mt6631",'
old_bt_boot = """\tfor (unsigned waited = 0; waited < 120 && p->ready != NULL && !p->ready(); waited++) {
\t\tdelay_for_interval(1000, NSEC_PER_MSEC);
\t}
\tmtk_bt_link("up", out, sizeof(out));"""
new_bt_boot = """\tfor (unsigned waited = 0; waited < 120 && p->ready != NULL && !p->ready(); waited++) {
\t\tdelay_for_interval(1000, NSEC_PER_MSEC);
\t}
\tif (p->ready != NULL && !p->ready()) {
\t\tprintf("BT: at boot: firmware not present after 120 s, skipping\\n");
\t\tthread_terminate(current_thread());
\t\treturn;
\t}
\tmtk_bt_link("up", out, sizeof(out));"""
assert old_bt_nm in bttxt, "mtk_bt.c name not matched"
assert old_bt_boot in bttxt, "mtk_bt.c skel_boot_thread not matched"
bt.write_text(bttxt.replace(old_bt_nm, new_bt_nm, 1).replace(old_bt_boot, new_bt_boot, 1), encoding="utf-8")
print("G510 XNU retargeting (Display scaling, 1:1 touch, CPU DVFS, CONNSYS Wi-Fi/BT) complete.")
PY
