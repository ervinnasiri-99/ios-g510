#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Applies Xiaomi Redmi 9C (`angelica` / `MT6765G`, 8x ARM Cortex-A53 ARMv8.0-A) architectural
# and early-framebuffer adaptations onto an extracted `open-mapple/xnu_kernel_mediatek_common` tree.
set -euo pipefail

XNU_DIR="${1:?usage: apply-angelica-xnu.sh <path-to-xnu-tree>}"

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
    "-DARM64_BOARD_CONFIG_MT6781 -DMT6765_ANGELICA=1 -march=armv8-a+crc+crypto",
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
#    Point early bootstrap framebuffer console at angelica's 0x7ec50000 (720x1600, stride 2944B)
ech = xnu / "osfmk/arm64/early_console.h"
ectxt = ech.read_text(encoding="utf-8")
ectxt = re.sub(r"#define EARLY_CONSOLE_FB_PHYS\s+0x[0-9a-fA-F]+ULL", "#define EARLY_CONSOLE_FB_PHYS     0x7ec50000ULL", ectxt)
ectxt = re.sub(r"#define EARLY_CONSOLE_FB_BLOCK\s+0x[0-9a-fA-F]+ULL", "#define EARLY_CONSOLE_FB_BLOCK    0x7e000000ULL", ectxt)
ectxt = re.sub(r"#define EARLY_CONSOLE_FB_ROWBYTES\s+[0-9]+u",       "#define EARLY_CONSOLE_FB_ROWBYTES 2944u", ectxt)
ectxt = re.sub(r"#define EARLY_CONSOLE_FB_ROWS\s+[0-9]+u",           "#define EARLY_CONSOLE_FB_ROWS     1600u", ectxt)
ech.write_text(ectxt, encoding="utf-8")

ecc = xnu / "osfmk/arm64/early_console.c"
cctxt = ecc.read_text(encoding="utf-8")
cctxt = cctxt.replace("#define EARLY_WIDTH 1080u", "#define EARLY_WIDTH 720u")
cctxt = cctxt.replace('early_console_string("MT6781 EARLY ");', 'early_console_string("ANGELICA EARLY ");')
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

# 7. iokit/Kernel/arm/MappleCPU.cpp: recognize ARM Cortex-A53 (part 0xd03) in SMP startup log
mcpu = xnu / "iokit/Kernel/arm/MappleCPU.cpp"
mcputxt = mcpu.read_text(encoding="utf-8")
mcputxt = mcputxt.replace(
    '((cpu->midr >> 4) & 0xfff) == 0xd05 ? "A55" : "?"',
    '((cpu->midr >> 4) & 0xfff) == 0xd05 ? "A55" : ((cpu->midr >> 4) & 0xfff) == 0xd03 ? "A53" : "?"',
)
mcpu.write_text(mcputxt, encoding="utf-8")

# 8. osfmk/arm64/start.s: draw an 8px visual indicator on 0x7ec50000 (GREEN on start_first_cpu entry,
#    RED if LowExceptionVectorBase ever catches a pre-console early exception so it is never silent!)
starts = xnu / "osfmk/arm64/start.s"
stxt = starts.read_text(encoding="utf-8")
old_lowvec = """LEXT(LowExceptionVectorBase)
\t/* EL1 SP 0 */
\tb\t\t."""
new_lowvec = """LEXT(LowExceptionVectorBase)
\t/* EL1 SP 0: paint top rows RED on 0x7ec50000 if MMU is off, else spin */
\tmrs\t\tx9, SCTLR_EL1
\ttbnz\tx9, #0, 9f
\tmovz\tx10, #0x0000
\tmovk\tx10, #0x7ec5, lsl #16
\tmovz\tw11, #0x0000
\tmovk\tw11, #0xffff, lsl #16
\tmov\t\tx12, #(736 * 12)
8:\tstr\t\tw11, [x10], #4
\tsubs\tx12, x12, #1
\tb.ne\t8b
\tdsb\t\tsy
9:\tb\t\t9b"""
assert old_lowvec in stxt, "LowExceptionVectorBase pattern not matched in start.s"
stxt = stxt.replace(old_lowvec, new_lowvec, 1)

old_sfc = """LEXT(start_first_cpu)

\t// Unlock the core for debugging"""
new_sfc = """LEXT(start_first_cpu)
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
starts.write_text(stxt, encoding="utf-8")

print("Successfully applied MT6765G / angelica patches to XNU tree.")
PY
