# SPDX-License-Identifier: MIT
# Safe, read-only partition & firmware backup helper for Xiaomi Redmi 9C (angelica / M2006C3MG).
# Writes strictly into git-ignored `backups/<timestamp>/` on the host PC; never modifies the phone.

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$outDir = Join-Path $repoRoot "backups\$stamp"
New-Item -ItemType Directory -Force -Path $outDir | Out-Null

Write-Host "=== Checking connected Xiaomi Redmi 9C (angelica) ==="
$dev = (adb shell getprop ro.product.device 2>$null).Trim()
if ($dev -ne "angelica") {
    throw "Expected connected device codename 'angelica', got '$dev'. Plug in Redmi 9C with USB debugging enabled."
}

# Save partition table geometry & chosen bootargs
adb shell 'for p in /dev/block/by-name/*; do name=$(basename $p); blk=$(basename $(readlink -f $p)); echo "$name=$blk start=$(cat /sys/class/block/$blk/start 2>/dev/null) size=$(cat /sys/class/block/$blk/size 2>/dev/null)"; done' | Set-Content (Join-Path $outDir "gpt-layout.txt")
adb shell "tr '\0' '\n' < /proc/device-tree/chosen/bootargs" | Set-Content (Join-Path $outDir "bootargs.txt")

# Check if root shell (`su -c`) is available on the custom Android 14 ROM to dump raw boot/dtbo/vbmeta
$ErrorActionPreference = "Continue"
$uid = (adb shell "su -c id -u" 2>$null | Out-String).Trim()
$ErrorActionPreference = "Stop"
if ($LASTEXITCODE -eq 0 -and $uid -eq "0") {
    Write-Host "Root access available via su; pulling read-only backups of boot (p33), dtbo (p35), vbmeta (p39), lk (p31)..."
    foreach ($part in @("boot", "dtbo", "vbmeta", "lk")) {
        $remoteTmp = "/sdcard/angelica_backup_$part.img"
        $localDst = Join-Path $outDir "$part.img"
        adb shell "su -c 'dd if=/dev/block/by-name/$part of=$remoteTmp bs=4096'"
        adb pull $remoteTmp $localDst
        adb shell "rm -f $remoteTmp"
        $hash = (Get-FileHash -Algorithm SHA256 $localDst).Hash.ToLower()
        Write-Host "Saved $part.img (sha256=$hash)"
    }
} else {
    Write-Host "Note: Unrooted ADB shell (`su` not active). Saved GPT geometry & bootargs to $outDir."
    Write-Host "To dump raw boot/dtbo/vbmeta without root, use TWRP/OrangeFox ADB pull or `mtkclient r boot,dtbo,vbmeta,lk` before flashing."
}

Write-Host "Backup directory ready: $outDir"
