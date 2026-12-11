#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Packages `angelica.adt`, `xnu.bin`, and `xnup.bin` on the macOS CI runner using
# Open Mapple's `remotezip.py` CLI (`curl -r` HTTP Range request ~40 KB from Apple's CDN).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BM="$REPO_ROOT/work/open-mapple/build/mapple"
COMMON_CONF="$REPO_ROOT/work/open-mapple/vendor/mapple/config/common.conf"
OUT_K="$REPO_ROOT/out/kernel"
OUT_L="$REPO_ROOT/out/loader"
mkdir -p "$OUT_K/ipsw_dt"

IPSW_URL=$(sed -n 's/^ipsw_url	//p' "$COMMON_CONF" | head -n 1)
echo "== [1/4] Fetching iPhone X DeviceTree.d22ap.im4p via HTTP Range (remotezip.py CLI) =="
python3 "$BM/tools/remotezip.py" "$IPSW_URL" "DeviceTree.d22ap.im4p" "$OUT_K/ipsw_dt"

python3 - "$OUT_K/ipsw_dt" "$OUT_K/d22ap.mini.ipsw" <<'PY'
import os, sys, zipfile
root, out_zip = sys.argv[1], sys.argv[2]
target = os.path.join(root, "Firmware/all_flash/DeviceTree.d22ap.im4p")
assert os.path.isfile(target), f"missing extracted {target}"
with zipfile.ZipFile(out_zip, "w") as zf:
    zf.write(target, "Firmware/all_flash/DeviceTree.d22ap.im4p")
PY

echo "== [2/4] Decoding LZFSE DeviceTree.d22ap.im4p -> d22ap.adt =="
python3 "$BM/tools/extract-dt.py" "$OUT_K/d22ap.mini.ipsw" "$OUT_K/d22ap.adt"
rm -rf "$OUT_K/d22ap.mini.ipsw" "$OUT_K/ipsw_dt"

echo "== [3/4] Generating angelica.adt (MT6765G 2x4 Cortex-A53 MPIDRs 0x000..0x003,0x100..0x103, GICR 0x0c100000) =="
MKADT_WORK="$OUT_K/mkadt_angelica.py"
python3 - "$BM/tools/mkadt.py" "$MKADT_WORK" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
txt = open(src, "r", encoding="utf-8").read()
old_reg = "('reg', u32(core << 8)),"
new_reg = "('reg', u32((0x100 | (core - 4)) if core >= 4 else core)),"
assert old_reg in txt, "mkadt.py cpu reg pattern not found"
# Ensure mkadt.py finds its sibling `adt.py` module in $BM/tools
hdr = f"import sys as _s; _s.path.insert(0, {repr(src.rsplit('/', 1)[0])})\n"
open(dst, "w", encoding="utf-8").write(hdr + txt.replace(old_reg, new_reg, 1))
PY

D22AP_ADT="$OUT_K/d22ap.adt" python3 "$MKADT_WORK" "$OUT_K/g510.adt" \
  --soc="$REPO_ROOT/device/xiaomi/angelica/soc_mt6765.py" \
  --device="$REPO_ROOT/device/general/g510/adt.py" \
  --ufs --audio --haptics
rm -f "$MKADT_WORK"

CMDLINE="debug=0x8 keepsyms=1 -noprogress vm_compressor=2 wdt=-1 wdt_test=no_user_checkin amfi_get_out_of_my_way=1 unentitled_ios_sim_launch=1 launchd_unsecure_cache=1 ignition_level=1 -no_slto_panic cpus=8 rd=ufsroot0 mp_ufsroot=iosroot mp_ufsrw=1 mp_rootrw=1 mp_bootrec=1 mp_bootrec_nowrite=1 mp_mem4g=1 mp_fb_letterbox=9999 mp_fb_duty=100 mp_fb_flip=0 mp_fb_onelayer=1 mp_fb_bloff=1 mp_fb_blmin=80 mp_fb_noconsole=1 mp_touch=0 mp_cpufreq=1 mp_cpufreq_fast=0 mp_gpu=0 mp_scaler=1 mp_usblink_std=0 mp_wifi_emi=0xbe000000 mp_wifi_dma=0xbf000000 mp_wifi_steps=5 mp_bt_steps=2 mp_usblink=3 mp_emmc_log_lba=0x7334000 g510panic=30"

echo "== [4/4] Packing xnu.bin and xnup.bin (g510-shim.Image + xnu.bin) =="
python3 "$BM/tools/mkpayload.py" "$OUT_K/kernel" "$OUT_K/g510.adt" \
  "$OUT_K/xnu.bin" --cmdline "$CMDLINE"

python3 "$BM/tools/mkxnup.py" -o "$OUT_K/xnup.bin" --kernel-version "mapple-mt6765-g510" \
  shim="$OUT_L/g510-shim.Image" xnu="$OUT_K/xnu.bin"

rm -f "$OUT_K/d22ap.adt"
(cd "$OUT_K" && shasum -a 256 kernel g510.adt xnu.bin xnup.bin | tee SHA256SUMS.kernel)
ls -lh "$OUT_K"
