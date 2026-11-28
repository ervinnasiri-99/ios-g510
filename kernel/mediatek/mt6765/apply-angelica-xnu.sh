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

# 1. makedefs/MakeInc.def: Cortex-A53 is ARMv8.0-A + CRC + Crypto (NO armv8.2 LSE atomics!)
makeinc = xnu / "makedefs/MakeInc.def"
txt = makeinc.read_text(encoding="utf-8")
assert "-march=armv8.2-a+crypto" in txt, "MakeInc.def missing MT6781 march line"
txt = txt.replace(
    "-DARM64_BOARD_CONFIG_MT6781                -march=armv8.2-a+crypto",
    "-DARM64_BOARD_CONFIG_MT6781 -DMT6765_ANGELICA=1 -DVIVA_EARLY_CONSOLE=1 -march=armv8-a+crc+crypto",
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

print("Successfully applied MT6765G / angelica patches to XNU tree.")
PY
