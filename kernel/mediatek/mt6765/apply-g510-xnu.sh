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
new_usb_entries = old_usb_entry + "\nbsd/dev/g510_msdc.c\t\t\tstandard\nbsd/dev/g510_bootlog.c\t\tstandard\nbsd/dev/g510_usb_panic.c\t\tstandard"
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
PY
