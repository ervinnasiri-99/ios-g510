#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Applies Xiaomi Redmi 9C (`angelica` / `MT6765G`, 8x ARM Cortex-A53 ARMv8.0-A) architectural
# and early-framebuffer adaptations onto an extracted `open-mapple/xnu_kernel_mediatek_common` tree.
set -euo pipefail

XNU_DIR="${1:?usage: apply-angelica-xnu.sh <path-to-xnu-tree>}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cp "$SCRIPT_DIR/mtk_msdc_patch.h" "$XNU_DIR/bsd/dev/mtk_msdc_patch.h"
cp "$SCRIPT_DIR/FT8632Touch.cpp" "$XNU_DIR/iokit/Kernel/arm/hid/FT8632Touch.cpp"
cp "$SCRIPT_DIR/angelica_lse_emu.h" "$XNU_DIR/osfmk/arm64/angelica_lse_emu.h"

echo "== Patching XNU tree at $XNU_DIR for MT6765G (8x Cortex-A53 ARMv8.0-A, 4K pages, 720x1600 FB) =="

python3 - "$XNU_DIR" <<'PY'
import pathlib, re, sys

xnu = pathlib.Path(sys.argv[1])

# 1. makedefs/MakeInc.def:
#    - Cortex-A53 is ARMv8.0-A + CRC + Crypto (NO armv8.2 LSE atomics!)
#    - Keep iOS 38-bit 4K kernel link VA (`0xfffffff007004000`, `-UARM_LARGE_MEMORY`) even when
#      compiling with `PLATFORM=MacOSX` on GitHub Actions! Otherwise `MakeInc.def` switches to
#      macOS's 41-bit `0xfffffe0007004000` (`ARM_LARGE_MEMORY=1`), which faults immediately under
#      4K-page `T1SZ_BOOT = 26` (`0xffffffc000000000..0xffffffffffffffff`)!
makeinc = xnu / "makedefs/MakeInc.def"
txt = makeinc.read_text(encoding="utf-8")
assert "-march=armv8.2-a+crypto" in txt, "MakeInc.def missing MT6781 march line"
txt = txt.replace(
    "-DARM64_BOARD_CONFIG_MT6781                -march=armv8.2-a+crypto",
    # NOTE: `-march` alone is NOT enough with Apple clang: the Darwin default CPU (`apple-m1`)
    # still adds its features (LSE `ldadd`/`cas`, which trapped as an undefined instruction at
    # `_lck_grp_reference+0x8` on hardware boot #4). `-mcpu=cortex-a53` replaces the default CPU.
    "-DARM64_BOARD_CONFIG_MT6781 -DMT6765_ANGELICA=1 -DVIVA_EARLY_CONSOLE=1 -mcpu=cortex-a53+crc+crypto",
)
assert "ifneq ($(filter $(PLATFORM),MacOSX),)\nLARGE_MEMORY_DEFINE=-DARM_LARGE_MEMORY=1" in txt
txt = txt.replace(
    "ifneq ($(filter $(PLATFORM),MacOSX),)\nLARGE_MEMORY_DEFINE=-DARM_LARGE_MEMORY=1",
    "ifneq ($(filter $(PLATFORM),MacOSX_16K_LARGE_ONLY),)\nLARGE_MEMORY_DEFINE=-DARM_LARGE_MEMORY=1",
    1,
)
makeinc.write_text(txt, encoding="utf-8")

# 2. pexpert/pexpert/arm64/MT6781.h:
#    - Remove ARMv8.1 __ARM_ENABLE_SWAP__ and __ARM_PAN_AVAILABLE__ (SIGILL on Cortex-A53)
#    - Keep 16K or 4K configurable via ANGELICA_4K_PAGES (default: 4K __ARM64_PMAP_SUBPAGE_L1__ for Cortex-A53 TGran16=0)
#    - Set standard ARM architected virtual timer PPI 11 => INTID 27
hdr = xnu / "pexpert/pexpert/arm64/MT6781.h"
htxt = hdr.read_text(encoding="utf-8")
htxt = htxt.replace("#define __ARM_ENABLE_SWAP__       1\n", "/* #undef __ARM_ENABLE_SWAP__ (Cortex-A53 is ARMv8.0-A) */\n")
htxt = htxt.replace("#define __ARM_PAN_AVAILABLE__     1\n", "/* #undef __ARM_PAN_AVAILABLE__ (Cortex-A53 has no PAN) */\n")
htxt = htxt.replace(
    "#define __ARM_16K_PG__            1",
    "#if defined(ANGELICA_FORCE_16K)\n#define __ARM_16K_PG__ 1\n#else\n#define __ARM64_PMAP_SUBPAGE_L1__ 1\n#endif"
)
htxt = htxt.replace("#define MAPPLE_VTIMER_INTID        19", "#define MAPPLE_VTIMER_INTID        27")
hdr.write_text(htxt, encoding="utf-8")

# 3. osfmk/arm64/early_console.h & early_console.c:
#    Point 4K-page early bootstrap console at angelica's 2MB L2 block 0x7ec00000 holding 0x7ec50000
#    (592 rows * 2944 B = 0x1aa000 <= 0x1b0000, fitting 100% inside one 2MB 4K-granule L2 block!)
ech = xnu / "osfmk/arm64/early_console.h"
ectxt = ech.read_text(encoding="utf-8")
ectxt = re.sub(r"#define EARLY_CONSOLE_FB_PHYS\s+0x[0-9a-fA-F]+ULL", "#define EARLY_CONSOLE_FB_PHYS     0x7ec50000ULL", ectxt)
ectxt = re.sub(r"#define EARLY_CONSOLE_FB_BLOCK\s+0x[0-9a-fA-F]+ULL", "#define EARLY_CONSOLE_FB_BLOCK    0x7ec00000ULL", ectxt)
ectxt = re.sub(r"#define EARLY_CONSOLE_FB_ROWBYTES\s+[0-9]+u",       "#define EARLY_CONSOLE_FB_ROWBYTES 2944u", ectxt)
ectxt = re.sub(r"#define EARLY_CONSOLE_FB_ROWS\s+[0-9]+u",           "#define EARLY_CONSOLE_FB_ROWS     592u", ectxt)
ectxt = ectxt.replace(
    "void early_console_disable(void);",
    "void early_console_disable(void);\nvoid early_console_sleh(uint32_t esr, uint64_t far, uint64_t elr);",
)
ech.write_text(ectxt, encoding="utf-8")

ecc = xnu / "osfmk/arm64/early_console.c"
cctxt = ecc.read_text(encoding="utf-8")
cctxt = cctxt.replace("#define EARLY_WIDTH 1080u", "#define EARLY_WIDTH 720u")
cctxt = cctxt.replace("#define EARLY_SCALE 2u", "#define EARLY_SCALE 1u")
cctxt = cctxt.replace("stage * 48", "stage * 8").replace("(stage + 1) * 48", "(stage + 1) * 8")
old_mark_limit = "if (early_disabled || stage > 20) {"
assert old_mark_limit in cctxt, "early_console.c stage limit not matched"
cctxt = cctxt.replace(old_mark_limit, "if (early_disabled || stage > 80) {", 1)
cctxt = cctxt.replace('early_console_string("MT6781 EARLY ");', 'early_console_string("ANGELICA EARLY ");')
sleh_helper = """
static void
early_console_hex64(uint64_t v)
{
\tstatic const char hex[] = "0123456789ABCDEF";
\tearly_console_string("0x");
\tfor (int sh = 60; sh >= 0; sh -= 4) {
\t\tearly_console_putc(hex[(v >> sh) & 0xf]);
\t}
}

void
early_console_sleh(uint32_t esr, uint64_t far, uint64_t elr)
{
\tif (early_disabled) {
\t\treturn;
\t}
\tearly_panicking = 1;
\tearly_console_string("\\nEARLY EXC: ESR=");
\tearly_console_hex64(esr);
\tearly_console_string(" FAR=");
\tearly_console_hex64(far);
\tearly_console_string(" ELR=");
\tearly_console_hex64(elr);
\tearly_console_putc('\\n');
\t__asm__ volatile("dsb sy" ::: "memory");
\tfor (;;) {
\t\t__asm__ volatile("wfe");
\t}
}
#endif /* MT6781 */"""
assert "#endif /* MT6781 */" in cctxt
cctxt = cctxt.replace("#endif /* MT6781 */", sleh_helper, 1)
ecc.write_text(cctxt, encoding="utf-8")

# 4. osfmk/mach/arm/vm_param.h:
#    When building with SDKROOT=macosx (`XNU_PLATFORM_MacOSX`), keep `MACH_VM_MAX_ADDRESS_RAW` at
#    iOS's 36-bit 4K limit (`0x0000000FC0000000ULL`) whenever `!defined(__ARM_16K_PG__)`, satisfying
#    `pmap.c:11002` `(_COMM_PAGE64_BASE_ADDRESS & ~ARM_TT_L1_OFFMASK) >= MACH_VM_MAX_ADDRESS`.
vmp = xnu / "osfmk/mach/arm/vm_param.h"
vmptxt = vmp.read_text(encoding="utf-8")
assert "#if defined(XNU_PLATFORM_MacOSX) || defined(XNU_PLATFORM_DriverKit)" in vmptxt
vmptxt = vmptxt.replace(
    "#if defined(XNU_PLATFORM_MacOSX) || defined(XNU_PLATFORM_DriverKit)",
    "#if (defined(XNU_PLATFORM_MacOSX) || defined(XNU_PLATFORM_DriverKit)) && defined(__ARM_16K_PG__)",
    1,
)
vmp.write_text(vmptxt, encoding="utf-8")

# 5. iokit/DriverKit/IORPC.h AND iokit/IOKit/IORPC.h:
#    Both headers share the `#ifndef _IORPC_H` guard (`IOKit/IORPC.h` is included first in kernel TUs!).
#    Xcode 16+/26's `iig` emits `.kernelContent` in `IORPC` designated initializers and dispatches.
#    Add `kernelContent` to BOTH headers so modern Xcode `iig` compiles `xnu-8796.141.3` cleanly.
target_iorpc = """struct IORPC {
\tIORPCMessageMach * message;
\tIORPCMessageMach * reply;
\tuint32_t           sendSize;
\tuint32_t           replySize;
};"""
replacement_iorpc = """struct IORPC {
\tIORPCMessageMach * message;
\tIORPCMessageMach * reply;
\tuint32_t           sendSize;
\tuint32_t           replySize;
\tIORPCMessage     * kernelContent;
};"""
for rel_iorpc in ("iokit/DriverKit/IORPC.h", "iokit/IOKit/IORPC.h"):
    iorpc = xnu / rel_iorpc
    iotxt = iorpc.read_text(encoding="utf-8")
    assert target_iorpc in iotxt, f"unexpected struct IORPC layout in {rel_iorpc}"
    iorpc.write_text(iotxt.replace(target_iorpc, replacement_iorpc, 1), encoding="utf-8")

# 6. iokit/Kernel/arm/MappleFramebuffer.cpp & osfmk/console/video_console.c:
#    - MT6765 disp_ovl0 is @ 0x1400b000 and disp_ovl0_2l is @ 0x1400c000 (not MT6781's 0x14005000/0x14006000)
#    - Make 32-bpp `vc_colors` entries opaque (`0xff000000` alpha) so `-v` console text is always visible
mfb = xnu / "iokit/Kernel/arm/MappleFramebuffer.cpp"
mfbtxt = mfb.read_text(encoding="utf-8")
mfbtxt = mfbtxt.replace("#define DISP_OVL0_PA            0x14005000ull", "#define DISP_OVL0_PA            0x1400b000ull")
mfbtxt = mfbtxt.replace("#define DISP_OVL0_2L_PA         0x14006000ull", "#define DISP_OVL0_2L_PA         0x1400c000ull")
mfb.write_text(mfbtxt, encoding="utf-8")

vc = xnu / "osfmk/console/video_console.c"
vctxt = vc.read_text(encoding="utf-8")
vctxt = vctxt.replace("{ 0xFFFFFFFF, 0x00000000, 0x00000000, 0x00000000 }", "{ 0xFFFFFFFF, 0x00000000, 0xFF000000, 0x00000000 }")
vctxt = vctxt.replace("{ 0x23232323, 0x7C007C00, 0x00FF0000, 0x3FF00000 }", "{ 0x23232323, 0x7C007C00, 0xFFFF0000, 0x3FF00000 }")
vctxt = vctxt.replace("{ 0xb9b9b9b9, 0x03e003e0, 0x0000FF00, 0x000FFC00 }", "{ 0xb9b9b9b9, 0x03e003e0, 0xFF00FF00, 0x000FFC00 }")
vctxt = vctxt.replace("{ 0x05050505, 0x7FE07FE0, 0x00FFFF00, 0x3FFFFC00 }", "{ 0x05050505, 0x7FE07FE0, 0xFFFFFF00, 0x3FFFFC00 }")
vctxt = vctxt.replace("{ 0xd2d2d2d2, 0x001f001f, 0x000000FF, 0x000003FF }", "{ 0xd2d2d2d2, 0x001f001f, 0xFF0000FF, 0x000003FF }")
vctxt = vctxt.replace("{ 0x18181818, 0x7C1F7C1F, 0x00FF00FF, 0x3FF003FF }", "{ 0x18181818, 0x7C1F7C1F, 0xFFFF00FF, 0x3FF003FF }")
vctxt = vctxt.replace("{ 0xb4b4b4b4, 0x03FF03FF, 0x0000FFFF, 0x000FFFFF }", "{ 0xb4b4b4b4, 0x03FF03FF, 0xFF00FFFF, 0x000FFFFF }")
vctxt = vctxt.replace("{ 0x00000000, 0x7FFF7FFF, 0x00FFFFFF, 0x3FFFFFFF }", "{ 0x00000000, 0x7FFF7FFF, 0xFFFFFFFF, 0x3FFFFFFF }")
vc.write_text(vctxt, encoding="utf-8")

# 7. iokit/Kernel/arm/MappleCPU.cpp:
#    - Recognize ARM Cortex-A53 (part 0xd03) in SMP startup log
#    - Accept MT6765G dual 4-core Cortex-A53 cluster MPIDRs (0x000..0x003, 0x100..0x103)
#      instead of MT6781 DynamIQ (core << 8)
mcpu = xnu / "iokit/Kernel/arm/MappleCPU.cpp"
mcputxt = mcpu.read_text(encoding="utf-8")
old_topo = """\t/* MPIDR Aff1 = core: 0x000-0x500 A55, 0x600/0x700 A76 */
\tif (cpu->phys_id > 0x700 || (cpu->phys_id & 0xff) != 0 ||
\t    topology->num_cpus > MAPPLE_SMP_MAX_CPUS) {"""
new_topo = """\t/* MT6765G dual 4-core Cortex-A53 clusters: MPIDR 0x000..0x003, 0x100..0x103 */
\tif ((cpu->phys_id & ~0x103U) != 0 ||
\t    topology->num_cpus > MAPPLE_SMP_MAX_CPUS) {"""
assert old_topo in mcputxt, "MappleCPU.cpp topology check not matched"
mcputxt = mcputxt.replace(old_topo, new_topo, 1)
mcputxt = mcputxt.replace('OSSymbol::withCStringNoCopy("Kryo 470")', 'OSSymbol::withCStringNoCopy("Cortex-A53")', 1)
mcputxt = mcputxt.replace(
    '((cpu->midr >> 4) & 0xfff) == 0xd05 ? "A55" : "?"',
    '((cpu->midr >> 4) & 0xfff) == 0xd05 ? "A55" : ((cpu->midr >> 4) & 0xfff) == 0xd03 ? "A53" : "?"',
)
mcpu.write_text(mcputxt, encoding="utf-8")

# 8. osfmk/arm64/start.s, osfmk/arm64/arm_vm_init.c & osfmk/arm64/sleh.c:
#    - Zero all 8 pages of `_bootstrap_pagetables` (`lsl x2, x2, #3`)
#    - Map 4K-page 2MB L2 block `0x7ec00000` in V=P L1 index 1 (`add x2, x2, PGBYTES` -> page 6 of 8)
#    - Relocate `EARLY_CONSOLE_FB_VA` to `0xfffffff000200000ULL` (inside `gVirtBase`'s 1GB L1 table!)
#    - Paint top rows GREEN on `start_first_cpu`, CYAN right after `MSR_SCTLR_EL1_X0`, and RED on any
#      `LowExceptionVectorBase` slot (turning off `SCTLR_EL1.M` first so `0x7ec50000` is always writable!)
#    - Hook `sleh_synchronous` (when `thread == NULL`), `sleh_synchronous_sp1`, and `sleh_serror`
starts = xnu / "osfmk/arm64/start.s"
stxt = starts.read_text(encoding="utf-8")

old_lowvec = """LEXT(LowExceptionVectorBase)
\t/* EL1 SP 0 */
\tb\t\t.
\t.align\t7
\tb\t\t.
\t.align\t7
\tb\t\t.
\t.align\t7
\tb\t\t.
\t/* EL1 SP1 */
\t.align\t7
\tb\t\t."""
new_lowvec = """LEXT(LowExceptionVectorBase)
\t/* EL1 SP 0 */
\tb\t\tLangelica_low_exc
\t.align\t7
\tb\t\tLangelica_low_exc
\t.align\t7
\tb\t\tLangelica_low_exc
\t.align\t7
\tb\t\tLangelica_low_exc
\t/* EL1 SP1 */
\t.align\t7
\tb\t\tLangelica_low_exc"""
assert old_lowvec in stxt, "LowExceptionVectorBase block not matched in start.s"
stxt = stxt.replace(old_lowvec, new_lowvec, 1)

old_sfc = """LEXT(start_first_cpu)

\t// Unlock the core for debugging"""
new_sfc = """Langelica_low_exc:
\tmrs\t\tx9, SCTLR_EL1
\tbic\t\tx9, x9, #0x1
\tmsr\t\tSCTLR_EL1, x9
\tisb
\tmovz\tx10, #0x0000
\tmovk\tx10, #0x7ec5, lsl #16
\tmovz\tw11, #0x0000
\tmovk\tw11, #0xffff, lsl #16
\tmov\t\tx12, #(736 * 16)
8:\tstr\t\tw11, [x10], #4
\tsubs\tx12, x12, #1
\tb.ne\t8b
\tdsb\t\tsy
9:\twfe
\tb\t\t9b

\t.align 2
LEXT(start_first_cpu)
\t/* Paint top 8 rows GREEN (0xFF00FF00) on 0x7ec50000 proving XNU start_first_cpu entry */
\tmovz\tx9, #0x0000
\tmovk\tx9, #0x7ec5, lsl #16
\tmovz\tw10, #0xff00
\tmovk\tw10, #0xff00, lsl #16
\tmov\t\tx11, #(736 * 8)
7:\tstr\t\tw10, [x9], #4
\tsubs\tx11, x11, #1
\tb.ne\t7b
\tdsb\t\tsy

\t// Unlock the core for debugging"""
assert old_sfc in stxt, "start_first_cpu pattern not matched in start.s"
stxt = stxt.replace(old_sfc, new_sfc, 1)

# Fix Stage 0 white band in start_first_cpu for angelica (0x7ec50000, pitch 2944)
stxt = stxt.replace(
    "MOV64\tx0, (0x7bc10000 + 2368 * 4352)",
    "MOV64\tx0, (0x7ec50000 + 540 * 2944)",
)
stxt = stxt.replace("mov\t\tx4, #4352", "mov\t\tx4, #2944")

# Invalidate all 8 4K pages of _bootstrap_pagetables
stxt = stxt.replace(
    "\tmov\t\tx2, #(TTE_PGENTRIES)\t\t\t\t// Load number of entries per page\n\tlsl\t\tx2, x2, #2",
    "\tmov\t\tx2, #(TTE_PGENTRIES)\t\t\t\t// Load number of entries per page\n\tlsl\t\tx2, x2, #3",
)

# Replace 16K-only VIVA_EARLY_CONSOLE bootstrap L2 write with proper 4K L1[1] -> L2[0x7ec00000] mapping
old_viva_pt = """\tMOV64\tx10, 0x7a000000\t/* 32MB block holding the viva framebuffer start */
\tMOV64\tx11, (ARM_TTE_TYPE_BLOCK | ARM_TTE_VALID | ARM_TTE_BLOCK_SH(SH_OUTER_MEMORY) | ARM_TTE_BLOCK_ATTRINDX(CACHE_ATTRINDX_DISABLE) | ARM_TTE_BLOCK_AF | ARM_TTE_BLOCK_PNX | ARM_TTE_BLOCK_NX)
\torr\t\tx11, x11, x10
\tand\t\tx12, x10, #(ARM_TT_L2_INDEX_MASK)
\tlsr\t\tx12, x12, #(ARM_TT_L2_SHIFT)
\tadd\t\tx13, x25, #(2 * PGBYTES)
\tstr\t\tx11, [x13, x12, lsl #TTE_SHIFT]"""

new_angelica_pt = """\tadd\t\tx2, x2, PGBYTES
\tMOV64\tx10, 0x7ec00000\t/* 2MB 4K-granule L2 block holding angelica 0x7ec50000 FB */
\tcreate_l1_table_entry\tx10, x1, x2, x11, x12, x13
\tMOV64\tx11, (ARM_TTE_TYPE_BLOCK | ARM_TTE_VALID | ARM_TTE_BLOCK_SH(SH_OUTER_MEMORY) | ARM_TTE_BLOCK_ATTRINDX(CACHE_ATTRINDX_DISABLE) | ARM_TTE_BLOCK_AF | ARM_TTE_BLOCK_PNX | ARM_TTE_BLOCK_NX)
\torr\t\tx11, x11, x10
\tand\t\tx12, x10, #(ARM_TT_L2_INDEX_MASK)
\tlsr\t\tx12, x12, #(ARM_TT_L2_SHIFT)
\tstr\t\tx11, [x2, x12, lsl #TTE_SHIFT]"""
assert old_viva_pt in stxt, "VIVA_EARLY_CONSOLE bootstrap L2 block not matched in start.s"
stxt = stxt.replace(old_viva_pt, new_angelica_pt, 1)

# Paint rows 8..15 CYAN (0xFF00FFFF) right after SCTLR_EL1 turns on MMU on the boot CPU (x21 == 0)
old_mmu_on = """\t// Enable caches, MMU, ROP and JOP
\tMOV64   x0, SCTLR_EL1_DEFAULT
\tMSR_SCTLR_EL1_X0
\tisb\t\tsy"""
new_mmu_on = """\t// Enable caches, MMU, ROP and JOP
\tMOV64   x0, SCTLR_EL1_DEFAULT
\tMSR_SCTLR_EL1_X0
\tisb\t\tsy
\tcbnz\tx21, Langelica_skip_cyan
\tMOV64\tx9, (0x7ec50000 + 8 * 2944)
\tmovz\tw10, #0xffff
\tmovk\tw10, #0xff00, lsl #16
\tmov\t\tx11, #(736 * 8)
6:\tstr\t\tw10, [x9], #4
\tsubs\tx11, x11, #1
\tb.ne\t6b
\tdsb\t\tsy
Langelica_skip_cyan:"""
assert old_mmu_on in stxt, "MSR_SCTLR_EL1_X0 block not matched in start.s"
stxt = stxt.replace(old_mmu_on, new_mmu_on, 1)
starts.write_text(stxt, encoding="utf-8")

avm = xnu / "osfmk/arm64/arm_vm_init.c"
avmtxt = avm.read_text(encoding="utf-8")
assert "#define EARLY_CONSOLE_FB_VA (VM_MIN_KERNEL_ADDRESS + ARM_TT_L2_SIZE)" in avmtxt
avmtxt = avmtxt.replace(
    "#define EARLY_CONSOLE_FB_VA (VM_MIN_KERNEL_ADDRESS + ARM_TT_L2_SIZE)",
    "#define EARLY_CONSOLE_FB_VA (0xfffffff000000000ULL + ARM_TT_L2_SIZE)",
    1,
)
old_mem4g = """\tif (!mapple_mem4g_asked || memcmp(h->magic, "MPHOLES1", 8) != 0) {
\t\tif (gPhysBase == MAPPLE_DRAM_BASE) {
\t\t\tpanic("mp_mem4g: all of DRAM and no hole list");
\t\t}
\t\treturn;
\t}"""
new_mem4g = """\tif (!mapple_mem4g_asked || memcmp(h->magic, "MPHOLES1", 8) != 0) {
#if defined(MT6765_ANGELICA)
\t\t/*
\t\t * Verified from live Redmi 9C (M2006C3MG) /proc/iomem: MediaTek LK mblock EMI-MPU
\t\t * carveouts inside 0x80000000..0xfb800000, rounded outward to 64 KiB EMI-MPU & 16 KiB
\t\t * VM PAGE_SIZE alignment. Populating mapple_holes[] excludes them simultaneously from:
\t\t *   1) vm_resident.c pmap_startup() free page queues (vmp_error = TRUE),
\t\t *   2) pmap.c pmap_next_page_hi() / pmap_steal_memory(),
\t\t *   3) pmap_data.h pa_valid() / pmap_valid_page(),
\t\t *   4) arm_vm_init.c mapple_physmap_map() (unmapped in kernel physmap, zero cacheable alias).
\t\t */
\t\tstatic const pmap_paddr_t angelica_holes[][2] = {
\t\t\t{ 0x8f000000ULL, 0x8f300000ULL }, /* 3,072 KiB mblock EMI-MPU */
\t\t\t{ 0x8fa00000ULL, 0x90000000ULL }, /* 6,144 KiB mblock EMI-MPU */
\t\t\t{ 0x9fee0000ULL, 0xa0000000ULL }, /* 1,152 KiB mblock EMI-MPU (64K aligned) */
\t\t\t{ 0xbe000000ULL, 0xbe400000ULL }, /* 4,096 KiB mblock EMI-MPU */
\t\t\t{ 0xbf000000ULL, 0xbf300000ULL }, /* 3,072 KiB mblock EMI-MPU */
\t\t\t{ 0xbfc00000ULL, 0xbfc20000ULL }, /*   128 KiB mblock EMI-MPU */
\t\t\t{ 0xbfe00000ULL, 0xbfe40000ULL }, /*   256 KiB mblock EMI-MPU */
\t\t\t{ 0xbff80000ULL, 0xc0000000ULL }, /*   512 KiB mblock EMI-MPU */
\t\t\t{ 0xcfff0000ULL, 0xd0000000ULL }, /*    64 KiB mblock EMI-MPU (64K aligned) */
\t\t};
\t\tconst pmap_paddr_t ram_end = gPhysBase + mem_size;
\t\tunsigned int idx = 0;
\t\tfor (unsigned int i = 0; i < sizeof(angelica_holes) / sizeof(angelica_holes[0]); i++) {
\t\t\tpmap_paddr_t b = MAX(angelica_holes[i][0], gPhysBase);
\t\t\tpmap_paddr_t e = MIN(angelica_holes[i][1], ram_end);
\t\t\tif (e <= b) {
\t\t\t\tcontinue;
\t\t\t}
\t\t\tif (b < prev || ((b | e) & PAGE_MASK)) {
\t\t\t\tpanic("angelica_holes: bad hole %u 0x%llx-0x%llx", i, b, e);
\t\t\t}
\t\t\tmapple_holes[idx][0] = b;
\t\t\tmapple_holes[idx][1] = e;
\t\t\tmapple_hole_bytes += e - b;
\t\t\tprev = e;
\t\t\tidx++;
\t\t}
\t\tmapple_hole_count = idx;
\t\treturn;
#else
\t\tif (gPhysBase == MAPPLE_DRAM_BASE) {
\t\t\tpanic("mp_mem4g: all of DRAM and no hole list");
\t\t}
\t\treturn;
#endif
\t}"""
assert old_mem4g in avmtxt, "mapple_mem4g_init block not matched in arm_vm_init.c"
avmtxt = avmtxt.replace(old_mem4g, new_mem4g, 1)
avmtxt = avmtxt.replace(
    "#if defined(MT6781)\n\tmapple_mem4g_init(args);\n",
    "#if defined(MT6781)\n\tmapple_mem4g_init(args);\n\tmapple_mem4g_report();\n",
    1,
)
avm.write_text(avmtxt, encoding="utf-8")

mrout = xnu / "osfmk/arm64/machine_routines.c"
mrtxt = mrout.read_text(encoding="utf-8")
old_mr_include = "#include <arm64/machine_machdep.h>"
assert old_mr_include in mrtxt, "machine_routines.c include anchor not matched"
mrtxt = mrtxt.replace(old_mr_include, "#include <arm64/early_console.h>\n" + old_mr_include, 1)
old_mfree = "\t\t\tpaddr_cur = ptoa(ppn);\n\n\n\t\t\tvm_page_create(ppn, (ppn + 1));"
new_mfree = """\t\t\tpaddr_cur = ptoa(ppn);
#if defined(MT6765_ANGELICA)
\t\t\tif (!pmap_valid_page(ppn)) {
\t\t\t\tcontinue;
\t\t\t}
#endif
\t\t\tvm_page_create(ppn, (ppn + 1));"""
assert old_mfree in mrtxt, "ml_static_mfree vm_page_create pattern not matched in machine_routines.c"
mrtxt = mrtxt.replace(old_mfree, new_mfree, 1)
old_machine_startup = """\tmachine_conf();


\t/*
\t * Kick off the kernel bootstrap.
\t */
\tkernel_bootstrap();"""
new_machine_startup = """\tearly_console_mark(28, "machine_conf starting");
\tmachine_conf();
\tearly_console_mark(29, "machine_conf complete");

\t/*
\t * Kick off the kernel bootstrap.
\t */
\tearly_console_mark(30, "entering kernel_bootstrap");
\tkernel_bootstrap();"""
assert old_machine_startup in mrtxt, "machine_startup initialization block not matched"
mrtxt = mrtxt.replace(old_machine_startup, new_machine_startup, 1)
mrout.write_text(mrtxt, encoding="utf-8")

sleh = xnu / "osfmk/arm64/sleh.c"
slehtxt = sleh.read_text(encoding="utf-8")
slehtxt = '#include <arm64/early_console.h>\n' + slehtxt
old_uncat = """\tCOPYIN(get_saved_state_pc(state), (char *)&instr, sizeof(instr));"""
new_uncat = """\tCOPYIN(get_saved_state_pc(state), (char *)&instr, sizeof(instr));
#if defined(MT6765_ANGELICA)
\tif (angelica_emulate_el0_insn(state, instr)) {
\t\treturn;
\t}
#endif"""
assert old_uncat in slehtxt, "handle_uncategorized COPYIN pattern not matched in sleh.c"
slehtxt = slehtxt.replace(
    "static void\nhandle_uncategorized(arm_saved_state_t *state)",
    "#include \"angelica_lse_emu.h\"\n\nstatic void\nhandle_uncategorized(arm_saved_state_t *state)",
    1,
)
slehtxt = slehtxt.replace(old_uncat, new_uncat, 1)
old_uabort = """\tcodes[1] = fault_addr;
#if __has_feature(ptrauth_calls)
\tbool is_data_abort = (ESR_EC(esr) == ESR_EC_DABORT_EL0);"""
new_uabort = """\tcodes[1] = fault_addr;
#if defined(MT6765_ANGELICA)
\tangelica_last_uabort_pc = get_saved_state_pc(state);
\tangelica_last_uabort_far = (uint64_t)fault_addr;
\tangelica_last_uabort_lr = is_saved_state64(state) ? saved_state64(state)->lr : 0;
\tangelica_last_uabort_task = (uint64_t)get_threadtask(current_thread());
\tangelica_last_uabort_esr = esr;
\tangelica_last_uabort_insn = 0;
\t(void)copyin((user_addr_t)angelica_last_uabort_pc, &angelica_last_uabort_insn, sizeof(angelica_last_uabort_insn));
#endif
#if __has_feature(ptrauth_calls)
\tbool is_data_abort = (ESR_EC(esr) == ESR_EC_DABORT_EL0);"""
assert old_uabort in slehtxt, "handle_user_abort codes[1] pattern not matched in sleh.c"
slehtxt = slehtxt.replace(old_uabort, new_uabort, 1)
old_sync = """\tASSERT_CONTEXT_SANITY(context);

\ttask_vtimer_check(thread);"""
new_sync = """#if defined(MT6765_ANGELICA) && defined(VIVA_EARLY_CONSOLE)
\tif (thread == NULL) {
\t\tearly_console_sleh(esr, (uint64_t)far, (uint64_t)get_saved_state_pc(state));
\t}
#endif
\tASSERT_CONTEXT_SANITY(context);

\ttask_vtimer_check(thread);"""
assert old_sync in slehtxt, "sleh_synchronous task_vtimer_check pattern not matched"
slehtxt = slehtxt.replace(old_sync, new_sync, 1)

old_sp1 = """sleh_synchronous_sp1(arm_context_t *context, uint32_t esr, vm_offset_t far __unused)
{"""
new_sp1 = """sleh_synchronous_sp1(arm_context_t *context, uint32_t esr, vm_offset_t far)
{
#if defined(MT6765_ANGELICA) && defined(VIVA_EARLY_CONSOLE)
\tearly_console_sleh(esr, (uint64_t)far, (uint64_t)get_saved_state_pc(&context->ss));
#endif"""
assert old_sp1 in slehtxt, "sleh_synchronous_sp1 pattern not matched"
slehtxt = slehtxt.replace(old_sp1, new_sp1, 1)
sleh.write_text(slehtxt, encoding="utf-8")

# Startup checkpoints in osfmk/arm/arm_init.c:
#    Keep the early framebuffer console available through the post-kprintf bootstrap and mark
#    the boundary between major initialization calls so a reset can be localized on-device.
arm_init = xnu / "osfmk/arm/arm_init.c"
armtxt = arm_init.read_text(encoding="utf-8")
old_arm_console = """\tearly_console_mark(20, "kprintf startup complete");
\tif (serial_exists) {
\t\tearly_console_disable();
\t}
"""
new_arm_console = """\tearly_console_mark(20, "kprintf startup complete");
"""
assert old_arm_console in armtxt, "arm_init.c kprintf/early console block not matched"
armtxt = armtxt.replace(old_arm_console, new_arm_console, 1)
for old, new in [
    ("\tPE_create_console();", '\tearly_console_mark(21, "creating console");\n\tPE_create_console();\n\tearly_console_mark(22, "console created");'),
    ("\tPE_init_printf(FALSE);", '\tPE_init_printf(FALSE);\n\tearly_console_mark(23, "printf console ready");'),
    ("\tcpu_machine_idle_init(TRUE);", '\tcpu_machine_idle_init(TRUE);\n\tearly_console_mark(24, "machine idle initialized");'),
    ("\tPE_init_platform(TRUE, &BootCpuData);", '\tPE_init_platform(TRUE, &BootCpuData);\n\tearly_console_mark(25, "late platform init complete");'),
    ("\tcpu_timebase_init(TRUE);", '\tcpu_timebase_init(TRUE);\n\tearly_console_mark(26, "CPU timebase initialized");'),
    ("\tmachine_startup(args);", '\tearly_console_mark(27, "entering machine_startup");\n\tmachine_startup(args);'),
]:
    assert old in armtxt, "arm_init.c checkpoint target not matched: " + old.strip()
    armtxt = armtxt.replace(old, new, 1)
arm_init.write_text(armtxt, encoding="utf-8")

# Bootstrap checkpoints in osfmk/kern/startup.c:
#    Keep the framebuffer trace through machine startup and the first kernel-bootstrap phases.
startup = xnu / "osfmk/kern/startup.c"
starttxt = startup.read_text(encoding="utf-8")
starttxt = starttxt.replace(
    "#include <kern/startup.h>",
    "#include <kern/startup.h>\n#include <arm64/early_console.h>",
    1,
)
for old, new in [
    ('\tkern_return_t   result;\n\tthread_t        thread;\n\tchar            namep[16];',
     '\tkern_return_t   result;\n\tthread_t        thread;\n\tchar            namep[16];\n\tearly_console_mark(31, "kernel_bootstrap entered");'),
    ('\tvm_mem_bootstrap();',
     '\tvm_mem_bootstrap();\n\tearly_console_mark(32, "vm_mem_bootstrap complete");'),
    ('\tkernel_startup_initialize_upto(STARTUP_SUB_OSLOG);',
     '\tkernel_startup_initialize_upto(STARTUP_SUB_OSLOG);\n\tearly_console_mark(33, "OSLOG startup complete");'),
    ('\tkernel_startup_initialize_upto(STARTUP_SUB_MACH_IPC);',
     '\tkernel_startup_initialize_upto(STARTUP_SUB_MACH_IPC);\n\tearly_console_mark(34, "MACH_IPC startup complete");'),
    ('\texception_init();',
     '\texception_init();\n\tearly_console_mark(35, "exception init complete");'),
    ('\tkernel_bootstrap_log("load_context - done");\n\tload_context(thread);',
     '\tkernel_bootstrap_log("load_context - done");\n\tearly_console_mark(36, "entering load_context");\n\tload_context(thread);'),
    ('\tprocessor_t processor = current_processor();',
     '\tprocessor_t processor = current_processor();\n\tearly_console_mark(37, "kernel bootstrap thread entered");'),
    ('\tidle_thread_create(processor);',
     '\tidle_thread_create(processor);\n\tearly_console_mark(38, "idle thread created");'),
    ('\tsched_startup();',
     '\tsched_startup();\n\tearly_console_mark(39, "scheduler startup complete");'),
    ('\tthread_daemon_init();',
     '\tthread_daemon_init();\n\tearly_console_mark(40, "thread daemon initialized");'),
    ('\tkernel_startup_initialize_upto(STARTUP_SUB_THREAD_CALL);',
     '\tkernel_startup_initialize_upto(STARTUP_SUB_THREAD_CALL);\n\tearly_console_mark(41, "thread-call startup complete");'),
    ('\tthread_bind(processor);',
     '\tthread_bind(processor);\n\tearly_console_mark(42, "bootstrap thread bound");'),
    ('\tmapping_adjust();',
     '\tearly_console_mark(43, "mapping adjustment starting");\n\tmapping_adjust();\n\tearly_console_mark(44, "mapping adjustment complete");'),
    ('\tclock_service_create();',
     '\tearly_console_mark(45, "clock service starting");\n\tclock_service_create();\n\tearly_console_mark(46, "clock service created");'),
    ('\tdevice_service_create();',
     '\tearly_console_mark(47, "device service starting");\n\tdevice_service_create();'),
    ('\tphys_carveout_init();',
     '\tphys_carveout_init();\n\tearly_console_mark(48, "physical carveouts initialized");'),
    ('\tkernel_startup_initialize_upto(STARTUP_SUB_SYSCTL);',
     '\tkernel_startup_initialize_upto(STARTUP_SUB_SYSCTL);\n\tearly_console_mark(49, "SYSCTL startup complete");'),
    ('\tPE_init_iokit();',
     '\tPE_init_iokit();\n\tearly_console_mark(50, "IOKit initialized");'),
    ('\tkernel_startup_initialize_upto(STARTUP_SUB_EARLY_BOOT);',
     '\tkernel_startup_initialize_upto(STARTUP_SUB_EARLY_BOOT);\n\tearly_console_mark(51, "early-boot startup complete");'),
    ('\t(void) spllo();         /* Allow interruptions */',
     '\t(void) spllo();         /* Allow interruptions */\n\tearly_console_mark(52, "interrupts enabled");'),
    ('\tinitialize_screen(NULL, kPEAcquireScreen);',
     '\tinitialize_screen(NULL, kPEAcquireScreen);\n\tearly_console_mark(53, "startup screen initialized");'),
    ('\tvm_commpage_text_init();',
     '\tvm_commpage_text_init();\n\tearly_console_mark(54, "commpage text initialized");'),
    ('\tkernel_startup_initialize_upto(STARTUP_SUB_LOCKDOWN);',
     '\tkernel_startup_initialize_upto(STARTUP_SUB_LOCKDOWN);\n\tearly_console_mark(55, "lockdown startup complete");'),
    ('\tmachine_lockdown();',
     '\tmachine_lockdown();\n\tearly_console_mark(56, "machine lockdown complete");'),
    ('\tbsd_init();',
     '\tearly_console_mark(57, "BSD init starting");\n\tbsd_init();\n\tearly_console_mark(80, "BSD init complete");\n\tearly_console_disable();'),
]:
    assert old in starttxt, "startup.c checkpoint target not matched: " + old.strip()
    starttxt = starttxt.replace(old, new, 1)
startup.write_text(starttxt, encoding="utf-8")

# BSD startup checkpoints:
bsdinit = xnu / "bsd/kern/bsd_init.c"
bsdtxt = bsdinit.read_text(encoding="utf-8")
old_bsd_include = "#include <machine/exec.h>"
assert old_bsd_include in bsdtxt, "bsd_init.c include anchor not matched"
bsdtxt = bsdtxt.replace(old_bsd_include, old_bsd_include + "\n#include <arm64/early_console.h>", 1)
for old, new in [
    ("\tthrottle_init();",
     '\tearly_console_mark(58, "bsd_init entered");\n\tthrottle_init();\n\tearly_console_mark(59, "throttle initialized");'),
    ("\tkauth_init();",
     '\tkauth_init();\n\tearly_console_mark(60, "kauth initialized");'),
    ("\tfdt_init(kernproc);",
     '\tfdt_init(kernproc);\n\tearly_console_mark(61, "kernel fd table initialized");'),
    ("\tproc_update_creds_onproc(kernproc);",
     '\tproc_update_creds_onproc(kernproc);\n\tearly_console_mark(62, "kernel credentials initialized");'),
    ("\tbsd_bufferinit();",
     '\tbsd_bufferinit();\n\tearly_console_mark(63, "BSD buffers initialized");'),
    ("\tIOKitInitializeTime();",
     '\tIOKitInitializeTime();\n\tearly_console_mark(64, "IOKit time initialized");'),
    ("\tvfsinit();",
     '\tvfsinit();\n\tearly_console_mark(65, "VFS initialized");'),
    ("\tknote_init();",
     '\tknote_init();\n\tearly_console_mark(66, "knote initialized");'),
    ("\taio_init();",
     '\taio_init();\n\tearly_console_mark(67, "async I/O initialized");'),
    ("\tsysctl_mib_init();",
     '\tsysctl_mib_init();\n\tearly_console_mark(68, "sysctl MIB initialized");'),
    ("\tbsd_autoconf();",
     '\tbsd_autoconf();\n\tearly_console_mark(69, "BSD autoconf complete");'),
    ("\tinittodr(0);",
     '\tinittodr(0);\n\tearly_console_mark(70, "system time initialized");'),
    ("\t\tbsd_init_kprintf(\"calling setconf\\n\");\n\t\tsetconf();",
     '\t\tbsd_init_kprintf("calling setconf\\n");\n\t\tearly_console_mark(71, "setconf starting");\n\t\tsetconf();\n\t\tearly_console_mark(72, "setconf complete");'),
    ("\t\tbsd_init_kprintf(\"vfs_mountroot\\n\");\n\t\tif (0 == (err = vfs_mountroot())) {",
     '\t\tbsd_init_kprintf("vfs_mountroot\\n");\n\t\tearly_console_mark(73, "root mount starting");\n\t\tif (0 == (err = vfs_mountroot())) {\n\t\t\tearly_console_mark(74, "root filesystem mounted");'),
    ("\tIOSecureBSDRoot(rootdevice);",
     '\tIOSecureBSDRoot(rootdevice);\n\tearly_console_mark(75, "secure root configured");'),
    ("\tinit_rootvnode = NULLVP;  /* use rootvnode after this point */",
     '\tinit_rootvnode = NULLVP;  /* use rootvnode after this point */\n\tearly_console_mark(76, "root vnode established");'),
    ("\n\n#if CONFIG_NETBOOT\n\tif (netboot) {\n\t\tint err;",
     '\n\tearly_console_mark(77, "root authorization complete");\n\n#if CONFIG_NETBOOT\n\tif (netboot) {\n\t\tint err;'),
    ("\tbsd_utaskbootstrap();",
     '\tearly_console_mark(78, "BSD user bootstrap starting");\n\tbsd_utaskbootstrap();\n\tearly_console_mark(79, "BSD user bootstrap returned");'),
]:
    assert old in bsdtxt, "bsd_init.c checkpoint target not matched: " + old.strip()
    bsdtxt = bsdtxt.replace(old, new, 1)
bsdinit.write_text(bsdtxt, encoding="utf-8")

# 9. osfmk/arm/commpage/commpage_asm.s:
#    Replace the two ARMv8.1 LSE `casa` trylock instructions in `_pfz_trylock_and_enqueue` and
#    `_pfz_trylock_and_dequeue` with ARMv8.0 LL/SC (`ldaxr`/`stxr`/`clrex`) for Cortex-A53.
cpasm = xnu / "osfmk/arm/commpage/commpage_asm.s"
cptxt = cpasm.read_text(encoding="utf-8")
old_enq = """\t// Try to grab the lock
\tcasa\tw10, w11, [x3]\t // Atomic CAS with acquire barrier
\tcbz\t\tw10, Ltrylock_enqueue_success"""
new_enq = """\t// Try to grab the lock (ARMv8.0 LL/SC for Cortex-A53)
1:\tldaxr\tw10, [x3]
\tcbnz\tw10, 2f
\tstxr\tw12, w11, [x3]
\tcbnz\tw12, 1b
\tb\t\tLtrylock_enqueue_success
2:\tclrex"""
assert old_enq in cptxt, "commpage_asm.s _pfz_trylock_and_enqueue casa not matched"
cptxt = cptxt.replace(old_enq, new_enq, 1)

old_deq = """\tcasa\tw10, w11, [x2]\t // Atomic CAS with acquire barrier
\tcbz\t\tw10, Ltrylock_dequeue_success"""
new_deq = """1:\tldaxr\tw10, [x2]
\tcbnz\tw10, 2f
\tstxr\tw12, w11, [x2]
\tcbnz\tw12, 1b
\tb\t\tLtrylock_dequeue_success
2:\tclrex"""
assert old_deq in cptxt, "commpage_asm.s _pfz_trylock_and_dequeue casa not matched"
cptxt = cptxt.replace(old_deq, new_deq, 1)
cpasm.write_text(cptxt, encoding="utf-8")

# 10. osfmk/kern/zalloc.c & osfmk/vm/vm_compressor.c:
#     Without ARM_LARGE_MEMORY (38-bit 4K KVA = ~46 GB free in kernel_map), macOS's 128 GB
#     ZONE_MAP_VA_SIZE and 16*max_mem (32 GB) compressor_pool_size underflow `largest_free_size`
#     in `kmem_add_extra_claims()` (`kmem_range_init: vm_map_locate_space failing for claim kmem_data_range`).
#     Gate both macOS-sized claims on `defined(ARM_LARGE_MEMORY)` so 38-bit 4K angelica uses iOS's
#     24 GB ZONE_MAP_VA_SIZE and `max_mem` (2 GB) compressor pool (~27 GB total in ~46 GB KVA).
zalloc = xnu / "osfmk/kern/zalloc.c"
ztxt = zalloc.read_text(encoding="utf-8")
old_zmap = "#if XNU_PLATFORM_MacOSX\n#define ZONE_MAP_MAX            (32ULL << 30)\n#define ZONE_MAP_VA_SIZE        (128ULL << 30)"
new_zmap = "#if XNU_PLATFORM_MacOSX && defined(ARM_LARGE_MEMORY)\n#define ZONE_MAP_MAX            (32ULL << 30)\n#define ZONE_MAP_VA_SIZE        (128ULL << 30)"
assert old_zmap in ztxt, "zalloc.c ZONE_MAP_VA_SIZE block not matched"
zalloc.write_text(ztxt.replace(old_zmap, new_zmap, 1), encoding="utf-8")

vmc = xnu / "osfmk/vm/vm_compressor.c"
vmctxt = vmc.read_text(encoding="utf-8")
old_comp = "#if XNU_TARGET_OS_OSX\n\n\tif (vm_compression_limit == 0) {\n\t\tif (max_mem <= (4ULL * 1024ULL * 1024ULL * 1024ULL)) {\n\t\t\tcompressor_pool_size = 16ULL * max_mem;"
new_comp = "#if XNU_TARGET_OS_OSX && defined(ARM_LARGE_MEMORY)\n\n\tif (vm_compression_limit == 0) {\n\t\tif (max_mem <= (4ULL * 1024ULL * 1024ULL * 1024ULL)) {\n\t\t\tcompressor_pool_size = 16ULL * max_mem;"
assert old_comp in vmctxt, "vm_compressor.c compressor_pool_size block not matched"
vmc.write_text(vmctxt.replace(old_comp, new_comp, 1), encoding="utf-8")

# 11. osfmk/arm/pmap/pmap.c:
#     On 4K hardware pages with 16K logical VM pages (`PAGE_RATIO == 4`), `write_pte_fast()`
#     requires 32-byte (`4 * sizeof(pt_entry_t)`) aligned `ptep` (i.e. 16K-aligned VA).
#     `pmap_create_commpages()` picked `text_leaf_index = random() % num_ptes` at 4K granularity
#     (75% chance of failing `((uintptr_t)ptep) & 0x1f`). Align `text_leaf_index` to `PAGE_RATIO`.
#     Note: `pmap_valid_page(pn)` delegates to `pa_valid(ptoa(pn))`, which automatically excludes
#     all 9 `mapple_holes[]` EMI-MPU carveouts populated in `mapple_mem4g_init()`.
pmapc = xnu / "osfmk/arm/pmap/pmap.c"
pmaptxt = pmapc.read_text(encoding="utf-8")
old_pfz = "\t\tint text_leaf_index = random() % num_ptes;"
new_pfz = "\t\tint text_leaf_index = (random() % num_ptes) & ~(int)(PAGE_RATIO - 1);"
assert old_pfz in pmaptxt, "pmap.c commpage text_leaf_index pattern not matched"
pmapc.write_text(pmaptxt.replace(old_pfz, new_pfz, 1), encoding="utf-8")

# 12. bsd/dev/mtk_ufs.c:
#     Plug in MediaTek MT6765G MSDC0 eMMC 5.1 polled-PIO transport (`mtk_msdc_patch.h`) under
#     `MT6765_ANGELICA` with 512-byte native eMMC sectors while keeping 100% of Open Mapple's
#     BSD `ufsroot0` disk/strategy/ioctl/GPT/read-only-by-default plumbing.
mtkufs = xnu / "bsd/dev/mtk_ufs.c"
utxt = mtkufs.read_text(encoding="utf-8")
assert "#define UFS_BLOCK       4096u" in utxt
utxt = utxt.replace(
    "#define UFS_BLOCK       4096u",
    "#if defined(MT6765_ANGELICA)\n#define UFS_BLOCK       512u\n#else\n#define UFS_BLOCK       4096u\n#endif",
    1,
)
old_dma_hdr = "static void\ndma_sync(uint32_t off, uint32_t len)"
new_dma_hdr = "#if defined(MT6765_ANGELICA)\n#include \"mtk_msdc_patch.h\"\n#else\nstatic void\ndma_sync(uint32_t off, uint32_t len)"
assert old_dma_hdr in utxt
utxt = utxt.replace(old_dma_hdr, new_dma_hdr, 1)

old_sync_end = "static int\nufs_sync_cache(void)\n{\n\tstatic const uint8_t cdb[10] = { 0x35 };       /* SYNCHRONIZE CACHE(10), whole LUN */\n\treturn ufs_scsi(cdb, sizeof(cdb), 0, false);\n}"
new_sync_end = old_sync_end + "\n#endif /* !MT6765_ANGELICA */"
assert old_sync_end in utxt
utxt = utxt.replace(old_sync_end, new_sync_end, 1)

old_takeover = "static int\nufs_take_over_host(void)\n{"
new_takeover = "#if !defined(MT6765_ANGELICA)\nstatic int\nufs_take_over_host(void)\n{"
assert old_takeover in utxt
utxt = utxt.replace(old_takeover, new_takeover, 1)

old_takeover_end = "\treturn 0;\n}\n\nstatic int\nmtk_ufs_open("
new_takeover_end = "\treturn 0;\n}\n#endif /* !MT6765_ANGELICA */\n\nstatic int\nmtk_ufs_open("
assert old_takeover_end in utxt
utxt = utxt.replace(old_takeover_end, new_takeover_end, 1)

old_init_probe = """\t/* A host without 64-bit addressing gets DMA memory below 4 GiB. */
\tppnum_t max_pnum = (ufs_rd(REG_CAP) & CAP_64AS) ? 0 : (ppnum_t)(atop_64(1ULL << 32) - 1);"""
new_init_probe = """#if defined(MT6765_ANGELICA)
\tppnum_t max_pnum = 0;
#else
\t/* A host without 64-bit addressing gets DMA memory below 4 GiB. */
\tppnum_t max_pnum = (ufs_rd(REG_CAP) & CAP_64AS) ? 0 : (ppnum_t)(atop_64(1ULL << 32) - 1);
#endif"""
assert old_init_probe in utxt
utxt = utxt.replace(old_init_probe, new_init_probe, 1)

old_lun_loop = """\tlck_mtx_lock(&mtk_ufs_lock);
\tprintf("UFS: host cap 0x%x, DMA at 0x%llx\\n", ufs_rd(REG_CAP), su.dma_pa);
\terror = ufs_take_over_host();
\tfor (uint32_t lun = lun_first; !error && lun <= lun_last; lun++) {
\t\tstatic const uint8_t tur[6] = { 0x00 };
\t\tsu.lun = (uint8_t)lun;
\t\t/* The first command after the bootloader may report a unit attention. */
\t\tint lun_error = 0;
\t\tfor (int i = 0; i < 3 && (lun_error = ufs_scsi(tur, sizeof(tur), 0, false)); i++) {
\t\t}
\t\tif (!lun_error) {
\t\t\tlun_error = ufs_find_partition(want);
\t\t}
\t\tprintf("UFS: LUN %u: %s (%d)\\n", lun, lun_error ? "no" : "found", lun_error);
\t\tif (!lun_error) {
\t\t\tbreak;
\t\t}
\t\tif (lun == lun_last) {
\t\t\terror = ENXIO;
\t\t}
\t}
\tlck_mtx_unlock(&mtk_ufs_lock);"""
new_lun_loop = """\tlck_mtx_lock(&mtk_ufs_lock);
#if defined(MT6765_ANGELICA)
\t(void)lun_first; (void)lun_last;
\tsu.lun = 0;
\terror = ufs_take_over_host();
\tif (!error) {
\t\terror = ufs_find_partition(want);
\t\tprintf("MSDC0: GPT lookup \\"%s\\" -> err=%d first=%llu count=%llu\\n",
\t\t    want, error, su.first_block, su.nblocks);
\t}
#else
\tprintf("UFS: host cap 0x%x, DMA at 0x%llx\\n", ufs_rd(REG_CAP), su.dma_pa);
\terror = ufs_take_over_host();
\tfor (uint32_t lun = lun_first; !error && lun <= lun_last; lun++) {
\t\tstatic const uint8_t tur[6] = { 0x00 };
\t\tsu.lun = (uint8_t)lun;
\t\t/* The first command after the bootloader may report a unit attention. */
\t\tint lun_error = 0;
\t\tfor (int i = 0; i < 3 && (lun_error = ufs_scsi(tur, sizeof(tur), 0, false)); i++) {
\t\t}
\t\tif (!lun_error) {
\t\t\tlun_error = ufs_find_partition(want);
\t\t}
\t\tprintf("UFS: LUN %u: %s (%d)\\n", lun, lun_error ? "no" : "found", lun_error);
\t\tif (!lun_error) {
\t\t\tbreak;
\t\t}
\t\tif (lun == lun_last) {
\t\t\terror = ENXIO;
\t\t}
\t}
#endif
\tlck_mtx_unlock(&mtk_ufs_lock);"""
assert old_lun_loop in utxt, "mtk_ufs.c LUN loop not matched"
utxt = utxt.replace(old_lun_loop, new_lun_loop, 1)
mtkufs.write_text(utxt, encoding="utf-8")

# 13. iokit/Kernel/arm/MT6358PMIC.h & MTKPwrap.cpp:
#     Adapt MT6358/MT6366 PMIC wrapper & PSC key interrupt register offsets for MT6765G + MT6357:
#       - PWRAP_INIT_DONE2 = 0x0a0 (MT6765)
#       - MT6357_TOPSTATUS = 0x024 (was 0x028)
#       - MT6357 PSC group: con0 = 0x090e, sta0 = 0x091a (was 0x0910 / 0x091c)
#       - Skip MT6781-only cpufreq/audio/scp/cam probes inside MTKPwrap::start on MT6765_ANGELICA.
pmich = xnu / "iokit/Kernel/arm/MT6358PMIC.h"
pmichtxt = pmich.read_text(encoding="utf-8")
assert "{ 0x0910, 0x091c, 1, \"PSC\" }" in pmichtxt
pmichtxt = pmichtxt.replace("{ 0x0910, 0x091c, 1, \"PSC\" }", "{ 0x090e, 0x091a, 1, \"PSC\" }", 1)
assert "#define MT6358_PMIC_TOPSTATUS     0x028" in pmichtxt
pmichtxt = pmichtxt.replace("#define MT6358_PMIC_TOPSTATUS     0x028", "#define MT6358_PMIC_TOPSTATUS     0x024", 1)
pmich.write_text(pmichtxt, encoding="utf-8")

pwrap = xnu / "iokit/Kernel/arm/MTKPwrap.cpp"
pwtxt = pwrap.read_text(encoding="utf-8")
assert "#define PWRAP_INIT_DONE0        0x090" in pwtxt
pwtxt = pwtxt.replace("#define PWRAP_INIT_DONE0        0x090", "#define PWRAP_INIT_DONE0        0x0a0", 1)
pwtxt = pwtxt.replace("#define MT6358_TOPSTATUS        0x028", "#define MT6358_TOPSTATUS        0x024", 1)
pwtxt = pwtxt.replace("#define MT6358_PSC_TOP_INT_CON0 0x910", "#define MT6358_PSC_TOP_INT_CON0 0x90e", 1)
pwtxt = pwtxt.replace("#define MT6358_PSC_TOP_INT_MASK_CON0 0x916", "#define MT6358_PSC_TOP_INT_MASK_CON0 0x914", 1)
pwtxt = pwtxt.replace("#define MT6358_PSC_TOP_INT_STATUS0 0x91c", "#define MT6358_PSC_TOP_INT_STATUS0 0x91a", 1)
pwtxt = pwtxt.replace("#define MT6358_PSC_TOP_INT_RAW_STATUS0 0x91e", "#define MT6358_PSC_TOP_INT_RAW_STATUS0 0x91c", 1)
pwtxt = pwtxt.replace('(hw & 0xff00) == 0x5800 ? "MT6358" : "unknown"', '(hw & 0xff00) == 0x5800 ? "MT6358" : (hw & 0xff00) == 0x5700 ? "MT6357" : "unknown"', 1)
old_pw_sub = """\tmt6781_cpufreq_start();
\tmtk_audio_start();
\tmtk_scp_start();
\tmtk_cam_start();"""
new_pw_sub = """#if !defined(MT6765_ANGELICA)
\tmt6781_cpufreq_start();
\tmtk_audio_start();
\tmtk_scp_start();
\tmtk_cam_start();
#endif"""
assert old_pw_sub in pwtxt, "MTKPwrap.cpp sub-driver start block not matched"
pwtxt = pwtxt.replace(old_pw_sub, new_pw_sub, 1)
pwrap.write_text(pwtxt, encoding="utf-8")

# 14. Register FT8632Touch (FocalTech FT8006S SPI3 flashless TDDI touch driver) and BSD rootfs
#     firmware file reader (`angelica_read_fw_file`) for MT6765_ANGELICA.
files_arm64 = xnu / "iokit/conf/files.arm64"
fatxt = files_arm64.read_text(encoding="utf-8")
m_ili = re.search(r"^iokit/Kernel/arm/hid/ILI7807S\.cpp\s+optional iokitcpp$", fatxt, re.M)
assert m_ili, "iokit/conf/files.arm64 missing ILI7807S.cpp line"
fatxt = fatxt[:m_ili.end()] + "\niokit/Kernel/arm/hid/FT8632Touch.cpp                       optional iokitcpp" + fatxt[m_ili.end():]
files_arm64.write_text(fatxt, encoding="utf-8")

kct = xnu / "iokit/KernelConfigTables.cpp"
kcttxt = kct.read_text(encoding="utf-8")
old_ili_kct = """    "   {"
    "     'IOClass'         = ILI7807S;"
    "     'IOProviderClass' = IOPlatformDevice;"
    "     'IONameMatch'     = 'ilitek,ili7807s';"
    "   },\""""
new_ili_kct = old_ili_kct + """
    "   {"
    "     'IOClass'         = FT8632Touch;"
    "     'IOProviderClass' = IOPlatformDevice;"
    "     'IONameMatch'     = 'focaltech,ft8006s';"
    "   },\""""
assert old_ili_kct in kcttxt, "iokit/KernelConfigTables.cpp missing ILI7807S personality"
kct.write_text(kcttxt.replace(old_ili_kct, new_ili_kct, 1), encoding="utf-8")

wifi = xnu / "bsd/dev/mt6631_wifi.c"
wftxt = wifi.read_text(encoding="utf-8")
old_wf_end = "#endif /* ARM64_BOARD_CONFIG_MT6781 */"
angelica_fw_fn = """
#if defined(MT6765_ANGELICA)
int angelica_read_fw_file(const char *path, void *buf, uint32_t max_len, uint32_t *out_len);

int
angelica_read_fw_file(const char *path, void *buf, uint32_t max_len, uint32_t *out_len)
{
\tif (path == NULL || buf == NULL || max_len == 0 || rootvnode == NULLVP) {
\t\treturn ENXIO;
\t}
\tvfs_context_t ctx = vfs_context_kernel();
\tvnode_t vp = NULLVP;
\tint err = vnode_open(path, FREAD, 0, 0, &vp, ctx);
\tif (err != 0) {
\t\treturn err;
\t}
\toff_t size = 0;
\t(void)vnode_size(vp, &size, ctx);
\tif (size <= 0 || (uint64_t)size > (uint64_t)max_len) {
\t\tvnode_close(vp, FREAD, ctx);
\t\treturn (size <= 0) ? ENOENT : EFBIG;
\t}
\tint resid = 0;
\terr = vn_rdwr(UIO_READ, vp, (caddr_t)buf, (int)size, 0, UIO_SYSSPACE,
\t    IO_NOAUTH | IO_UNIT, vfs_context_ucred(ctx), &resid, vfs_context_proc(ctx));
\tvnode_close(vp, FREAD, ctx);
\tif (err != 0) {
\t\treturn err;
\t}
\tif (resid != 0) {
\t\treturn EIO;
\t}
\tif (out_len != NULL) {
\t\t*out_len = (uint32_t)size;
\t}
\treturn 0;
}
#endif /* MT6765_ANGELICA */
#endif /* ARM64_BOARD_CONFIG_MT6781 */"""
assert old_wf_end in wftxt, "bsd/dev/mt6631_wifi.c missing closing #endif"
wifi.write_text(wftxt.replace(old_wf_end, angelica_fw_fn, 1), encoding="utf-8")

# 15. bsd/kern/kern_exit.c: append last EL0 abort PC/FAR/ESR/LR/INSN/LSE count to critical-proc exit panic
kexit = xnu / "bsd/kern/kern_exit.c"
ketxt = kexit.read_text(encoding="utf-8")
old_ke = """\tchar prefix_str_buf[128];

\tif (p == initproc) {"""
new_ke = """\tchar prefix_str_buf[256];
#if defined(MT6765_ANGELICA)
\textern uint64_t angelica_lse_count, angelica_last_uabort_pc, angelica_last_uabort_far, angelica_last_uabort_lr, angelica_last_uabort_task;
\textern uint32_t angelica_last_uabort_esr, angelica_last_uabort_insn;
\textern uint32_t angelica_last_postsig_pid, angelica_last_postsig_signum;
#endif

\tif (p == initproc) {"""
assert old_ke in ketxt, "kern_exit.c prefix_str_buf not matched"
ketxt = ketxt.replace(old_ke, new_ke, 1)
old_ke_fmt = '\t\tsnprintf(prefix_str_buf, sizeof(prefix_str_buf), "%s[%d] exited", p->p_name, proc_getpid(p));'
new_ke_fmt = """#if defined(MT6765_ANGELICA)
\t\tsnprintf(prefix_str_buf, sizeof(prefix_str_buf), "%s[%d] exited (pc=0x%llx far=0x%llx esr=0x%x lr=0x%llx insn=0x%08x lse=%llu uabort_task=0x%llx postsig=%u/%u)",
\t\t    p->p_name, proc_getpid(p), angelica_last_uabort_pc, angelica_last_uabort_far,
\t\t    angelica_last_uabort_esr, angelica_last_uabort_lr, angelica_last_uabort_insn, angelica_lse_count, angelica_last_uabort_task,
\t\t    angelica_last_postsig_pid, angelica_last_postsig_signum);
#else
\t\tsnprintf(prefix_str_buf, sizeof(prefix_str_buf), "%s[%d] exited", p->p_name, proc_getpid(p));
#endif"""
assert old_ke_fmt in ketxt, "kern_exit.c snprintf not matched"
kexit.write_text(ketxt.replace(old_ke_fmt, new_ke_fmt, 1), encoding="utf-8")

# 16. bsd/kern/kern_sig.c: report the process, signal, and latest user abort before fatal-signal exit
ksig = xnu / "bsd/kern/kern_sig.c"
ksigtxt = ksig.read_text(encoding="utf-8")
old_dispatch = "\tcatcher = SIGACTION(p, signum);\n\tif (catcher == SIG_DFL) {"
new_dispatch = """\tcatcher = SIGACTION(p, signum);
#if defined(MT6765_ANGELICA)
\tif (proc_getpid(p) <= 32) {
\t\textern uint64_t angelica_lse_count, angelica_last_uabort_pc, angelica_last_uabort_far, angelica_last_uabort_lr, angelica_last_uabort_task;
\t\textern uint32_t angelica_last_uabort_esr, angelica_last_uabort_insn;
\t\textern uint32_t angelica_last_postsig_pid, angelica_last_postsig_signum;
\t\tangelica_last_postsig_pid = (uint32_t)proc_getpid(p);
\t\tangelica_last_postsig_signum = (uint32_t)signum;
\t\tprintf("ANGELICA POSTSIG pid=%d name=%s sig=%d catcher=0x%llx code=%d task=0x%llx uabort_task=0x%llx pc=0x%llx far=0x%llx esr=0x%x lr=0x%llx insn=0x%08x lse=%llu\\n",
\t\t    proc_getpid(p), p->p_name, signum, (unsigned long long)catcher, (int)ut->uu_code,
\t\t    (unsigned long long)proc_task(p), (unsigned long long)angelica_last_uabort_task,
\t\t    (unsigned long long)angelica_last_uabort_pc, (unsigned long long)angelica_last_uabort_far,
\t\t    angelica_last_uabort_esr, (unsigned long long)angelica_last_uabort_lr,
\t\t    angelica_last_uabort_insn, (unsigned long long)angelica_lse_count);
\t}
#endif
\tif (catcher == SIG_DFL) {"""
assert old_dispatch in ksigtxt, "kern_sig.c signal dispatch not matched"
ksigtxt = ksigtxt.replace(old_dispatch, new_dispatch, 1)
old_sig = "\t\texit_with_reason(p, W_EXITCODE(0, signum), (int *)NULL, TRUE, TRUE, 0, ut_exit_reason);"
new_sig = """#if defined(MT6765_ANGELICA)
\t\textern uint64_t angelica_lse_count, angelica_last_uabort_pc, angelica_last_uabort_far, angelica_last_uabort_lr, angelica_last_uabort_task;
\t\textern uint32_t angelica_last_uabort_esr, angelica_last_uabort_insn;
\t\tprintf("ANGELICA SIGEXIT pid=%d name=%s sig=%d code=%d reason=%u/%llu task=0x%llx uabort_task=0x%llx pc=0x%llx far=0x%llx esr=0x%x lr=0x%llx insn=0x%08x lse=%llu\\n",
\t\t    proc_getpid(p), p->p_name, signum, (int)ut->uu_code,
\t\t    ut_exit_reason != OS_REASON_NULL ? ut_exit_reason->osr_namespace : 0,
\t\t    (unsigned long long)(ut_exit_reason != OS_REASON_NULL ? ut_exit_reason->osr_code : 0),
\t\t    (unsigned long long)proc_task(p), (unsigned long long)angelica_last_uabort_task,
\t\t    (unsigned long long)angelica_last_uabort_pc, (unsigned long long)angelica_last_uabort_far,
\t\t    angelica_last_uabort_esr, (unsigned long long)angelica_last_uabort_lr,
\t\t    angelica_last_uabort_insn, (unsigned long long)angelica_lse_count);
#endif
\t\texit_with_reason(p, W_EXITCODE(0, signum), (int *)NULL, TRUE, TRUE, 0, ut_exit_reason);"""
assert old_sig in ksigtxt, "kern_sig.c fatal default-signal exit not matched"
ksig.write_text(ksigtxt.replace(old_sig, new_sig, 1), encoding="utf-8")

print("Successfully applied MT6765G / angelica patches to XNU tree.")
PY
