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

## Milestone: iOS 16.7.16 (`20H392`) Live Lock Screen on `G510` (Boot #8 / Boot #9)

- **Rootfs:** Open Mapple `spaced-1.0` HFSX rootfs flashed onto GPT partition `iosroot` (`mmcblk0p47`, `MSDC0` `0x11230000`) with tail repair verified (`966` files / `20.7 MiB`, 5/5 FNV-1a pull matches).
- **Display & UI:** `AppleCLCD` video-mode framebuffer (`0x7e250000`, `720x1600`, stride `2944`, `BGRA8`, adaptive copy avg `3.3 ms`) renders `backboardd` -> `PosterBoard` / `CollectionsPoster` -> `SpringBoard` live iOS 16.7.16 Lock Screen with zero `SpringBoard` dyld crashes.
- **USB Telemetry (`Mapple link` `1209:0002` WinUSB):** Active high-speed WinUSB gadget (`g510-tool usb-cmd`, `usb-log`, `usb-push`, `usb-pull`); Boot #9 archived `458,214` bytes of live kernel/userspace logs and cleanly rebooted to Android 12 over `TopRGU`.
- **Peripheral Bring-Up (next kernel build):**
  - `NVT36525Touch` (`kernel/mediatek/mt6765/NVT36525Touch.cpp`): Novatek `NT36525B` (`NVT-ts`) over `SPI0` (`0x1100a000`, `EINT 0` falling, `GPIO 174` reset, panel FW v7 `NT36525B_BOE_06528_HDp_Koobee_K6511_0x07_TP_20220907.bin`).
  - `MT6358PMIC` / `MT6358Keys`: HWCID `0x57xx` (`MT6357` `0x5721`) enabled for Power + Volume Up alongside `MTKKeypad` (`0x10010000`, Volume Down).
  - `DISP_PWM0` (`0x1100e000`): hardware backlight control wired to `AppleCLCD` DCS `0x51`.
  - `g510_battery.c`: `CW2015` fuel gauge (`I2C0` `0x62`) + `MT6370` charger (`I2C5` `0x34`) + `MT6357` `RGS_CHRDET` wired to `MapplePowerSource` and `usb_link` `bat`.
