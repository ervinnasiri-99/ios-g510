#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Packages `angelica.adt`, `xnu.bin`, and `xnup.bin` on the macOS CI runner using
# HTTP Range requests (`remotezip.py`) against Apple's official CDN IPSW (~40 KB fetch).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BM="$REPO_ROOT/work/open-mapple/build/mapple"
COMMON_CONF="$REPO_ROOT/work/open-mapple/vendor/mapple/config/common.conf"
OUT_K="$REPO_ROOT/out/kernel"
OUT_L="$REPO_ROOT/out/loader"

IPSW_URL=$(sed -n 's/^ipsw_url	//p' "$COMMON_CONF" | head -n 1)
echo "== Fetching iPhone X DeviceTree.d22ap.im4p via HTTP Range from Apple CDN =="

python3 - "$BM/tools" "$IPSW_URL" "$OUT_K/d22ap.mini.ipsw" <<'PY'
import sys, zipfile
sys.path.insert(0, sys.argv[1])
import remotezip

url, mini_ipsw = sys.argv[2], sys.argv[3]
with remotezip.RemoteZip(url) as zf:
    dt_names = [n for n in zf.namelist() if n.endswith("DeviceTree.d22ap.im4p")]
    if not dt_names:
        raise RuntimeError("DeviceTree.d22ap.im4p not found in IPSW central directory")
    raw = zf.read(dt_names[0])

with zipfile.ZipFile(mini_ipsw, "w") as mz:
    mz.writestr(dt_names[0], raw)
print(f"Fetched {dt_names[0]} ({len(raw)} bytes)")
PY

python3 "$BM/tools/extract-dt.py" "$OUT_K/d22ap.mini.ipsw" "$OUT_K/d22ap.adt"
rm -f "$OUT_K/d22ap.mini.ipsw"

echo "== Generating angelica.adt (MT6765G, GICR 0x0c100000, FB 0x7ec50000 720x1600 stride=2944) =="
D22AP_ADT="$OUT_K/d22ap.adt" python3 "$BM/tools/mkadt.py" "$OUT_K/angelica.adt" \
  --soc="$REPO_ROOT/device/xiaomi/angelica/soc_mt6765.py" \
  --device="$REPO_ROOT/device/xiaomi/angelica/adt.py"

CMDLINE="debug=0xc serial=3 keepsyms=1 -enable_kprintf_spam -noprogress -v vm_compressor=2 wdt=-1 amfi_get_out_of_my_way=1 launchd_unsecure_cache=1 ignition_level=1 -no_slto_panic cpus=8 mp_cpufreq=0 mp_gpu=0"

echo "== Packing xnu.bin and xnup.bin (angelica-shim.Image + xnu.bin) =="
python3 "$BM/tools/mkpayload.py" "$OUT_K/kernel" "$OUT_K/angelica.adt" \
  "$OUT_K/xnu.bin" --cmdline "$CMDLINE"

python3 "$BM/tools/mkxnup.py" -o "$OUT_K/xnup.bin" --kernel-version "mapple-mt6765-angelica" \
  shim="$OUT_L/angelica-shim.Image" xnu="$OUT_K/xnu.bin"

(cd "$OUT_K" && shasum -a 256 kernel angelica.adt xnu.bin xnup.bin | tee SHA256SUMS.kernel)
