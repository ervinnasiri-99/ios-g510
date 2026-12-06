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
PY
