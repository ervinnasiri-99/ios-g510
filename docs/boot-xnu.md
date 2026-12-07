# XNU Native Boot on General Mobile GM 21 Plus (`G510`)

## Boot #3 (`2026-12-07`, `DEVELOPMENT` CI `#47691627205`)

Flashed dual-boot chained image `g510-chained-boot_a.img` (`30,423,040 B` / `29.01 MiB`, `sha256=166f8f9b062a8c31222c296e56fc21e1fed7553396a81cb842e3d8e4840b670c`) to `boot_a` on real hardware (`General Mobile GM 21 Plus` / `G510`, `MT6765G`) and selected XNU with `VOL-` at the `mtkloader` 5s prompt.

### Verified in `console-ramoops-0` (`16,482 B` at `0x47d1f000`)

- **Loader & Handoff:** `mtkloader` detected `LK dtb 0x47880000`, unpacked `g510-shim` (`86,016 B`) + `MAPPLEPL` (`17,725,712 B`), disabled unused `OVL0` alpha layer (`CON 0x21ff -> 0x20ff, SRC_CON 0x3 -> 0x1`), and jumped cleanly to `g510-shim` -> XNU.
- **Kernel & MMU:** `Darwin Kernel Version 22.6.0: Sat Sep  5 21:59:54 UTC 2026; openmapple:6639065`, 4K hardware granule (`16K` logical VM page), 4 GiB DRAM (`0xa0000000-0x126f00000`, 7 EMI-MPU holes = 24 MiB, 2,135 MiB for VM), stages `G510 EARLY 1` through `G510 EARLY 71` completed cleanly.
- **CPU bring-up (SMP):** `8/8` ARM Cortex-A53 (`midr=0x410fd034 A53 r0p4`, MPIDRs `0x0..0x3`, `0x100..0x103`) brought online via `PSCI CPU_ON`, `SGI1` verified.
- **Display & HID:** `FB: AppleCLCD 720x1600 stride 2944 at 0x7e250000`, `HID: buttons registered`, `HID: touch registered`.
- **Interrupts & PMIC:** `GIC` (`672 INTIDs`), `EINT` (`151 lines`), `PWRAP` (`PMIC hwcid 0x5721 swcid 0x5721 (MT6357)`).
- **USB & Panic Path:** `MUSB` (`hwvers 0xe503`, `FIFO RAM 8192 bytes`) enumerated `1209:0002` (`Mapple link`, `power 0x70 devctl 0x99`); `TopRGU` software watchdog reset returned the device cleanly to Android 12 after the 30s panic hold while preserving `console-ramoops-0`.
- **eMMC Storage (`MSDC0`):** `MSDC0: CMD13 (RCA=1) err=0 resp=0x00000900 state=4`, scanned GPT on eMMC and reached root mount (`IOFindBSDRoot`), stopping only because `iosroot` had not been carved yet:

```text
UFS: no GPT partition named "iosroot"
MSDC0: GPT lookup "iosroot" -> err=2 first=0 count=0
EARLY PANIC: IOFindBSDRoot: MT6781 UFS root ufsroot0 unavailable: 2 @IOKitBSDInit.cpp:778
```
