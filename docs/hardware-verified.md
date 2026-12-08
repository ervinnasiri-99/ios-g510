# Live Hardware Verification — General Mobile GM 21 Plus (`G510`)

Date: `2026-12-06`
Device: General Mobile GM 21 Plus (`ro.product.model = G510`, `ro.product.device = G510`, `ro.product.board = k65v1_64_bsp`, `ro.soc.model = MT6765G`)

All measurements below were read directly from the connected `G510` over ADB (`Android 12`, `Linux 4.19.191`, Magisk root) without extracting or committing any proprietary vendor binaries or personal identifiers.

## 1. Fixes Over Earlier Static DTB / Scatter Assumptions

| Area | Earlier Static Assumption | Live Verified on Connected `G510` | Evidence Source on Device |
| :--- | :--- | :--- | :--- |
| **Display Panel & Mode** | `nt35695B_fhd_dsi_cmd_auo_rt5081_drv` (DSI command mode), uncertain FB (`0x7e250000` vs `0x5e605000`) | **`nt36525_hdp_dsi_vdo_boe_drip_incell`** (**DSI video mode**, `720x1600` @ `59.42 Hz`, `stride = 2944` B, **FB `0x7e250000`**, `vram = 0x00fb0000`) | `/proc/device-tree/chosen/atag,videolfb` (`7e250000 00000000 00000001 00001736 00fb0000`) & `/sys/class/graphics/fb0/{modes,stride}` |
| **Touch Controller & Bus** | FocalTech `FT8632` (`focaltech,fts`) on `spi3.0` (`0x11013000`) | **Novatek `NT36525` (`NVT-ts` / `NVTCapacitiveTouchScreen`)** in-cell TDDI (`fw_ver=7`, `18x32` channels) on **`spi1.0` (`0x1100a000`)**, host-download FW `novatek_ts_fw.bin` (`sha256:c47a8eba...`) | `/proc/bus/input/devices` (`event2`), `/sys/bus/spi/devices/spi1.0`, `/proc/nvt_fw_version` |
| **Early Disk Log (`flashinfo`)** | Scatter placeholder LBA `0x7fff80` (`8,388,480`) | **`mmcblk0p46` (`flashinfo`) at LBA `120,799,168` (`0x07334000`)**, `32,768` sectors (`16 MiB`) — note `0x7fff80` falls inside `super` (`1,687,552..10,076,160`)! | `/sys/class/block/mmcblk0p46/{start,size}` |
| **`userdata` Partition** | `mmcblk0p41`, `0x600000` sectors | **`mmcblk0p44` (`userdata`) at LBA `10,125,312` (`0x9a8000`)**, `110,585,792` sectors (`52.73 GiB`); `mmcblk0p41` is `vbmeta_b` | `/dev/block/by-name/userdata` & `/sys/class/block/mmcblk0p44/{start,size}` |
| **4 GiB DRAM & High Carveout** | `total_bytes = 0x40000000` (1 GiB), `xnu_size = 0x7ff00000` crossing `0x127000000` | **4 GiB span `0x40000000..0x13fffffff`** (`MemTotal = 3,882,816 kB`), high reserved carveout at **`0x127000000..0x13fffffff`**; safe XNU range capped below `0x127000000` | `/proc/meminfo` & `/proc/iomem` |

## 2. Storage, A/B Slots & Read-Only Backups

- **eMMC:** `SLD64G` (`120,832,000` 512-byte sectors = `57.62 GiB`) on 8-bit `msdc0` (`0x11230000`, IRQ `79`).
- **Active Slot:** `_a` (`ro.boot.slot_suffix = _a`, `ro.boot.flash.locked = 0`, `ro.boot.verifiedbootstate = orange`).
- **Key GPT Partitions (512-byte LBAs):**
  - `lk_a` (`mmcblk0p22`): `start = 931,840`, `size = 2,048` (`1 MiB`)
  - `boot_a` (`mmcblk0p23`): `start = 933,888`, `size = 65,536` (`32 MiB`)
  - `dtbo_a` (`mmcblk0p25`): `start = 1,130,496`, `size = 16,384` (`8 MiB`)
  - `vbmeta_a` (`mmcblk0p27`): `start = 1,157,120`, `size = 16,384` (`8 MiB`)
  - `lk_b` (`mmcblk0p35`): `start = 1,456,128`, `size = 2,048` (`1 MiB`)
  - `boot_b` (`mmcblk0p36`): `start = 1,458,176`, `size = 65,536` (`32 MiB`) — **non-destructive test target**
  - `dtbo_b` (`mmcblk0p38`): `start = 1,654,784`, `size = 16,384` (`8 MiB`)
  - `super` (`mmcblk0p40`): `start = 1,687,552`, `size = 8,388,608` (`4 GiB`)
  - `vbmeta_b` (`mmcblk0p41`): `start = 10,076,160`, `size = 16,384` (`8 MiB`)
  - `userdata` (`mmcblk0p44`): `start = 10,125,312`, `size = 110,585,792` (`52.73 GiB`)
  - `flashinfo` (`mmcblk0p46`): `start = 120,799,168` (`0x07334000`), `size = 32,768` (`16 MiB`)

## 3. Peripherals & Boot-Debugging Plumbing

- **GPU:** Imagination PowerVR Rogue GE8320 (`OpenGL ES 3.2 build 1.13@5776728`), FW `rgx.fw` (`114,688` B) + `rgx.sh` (`309,200` B).
- **Wi-Fi / BT / FM:** MediaTek CONNSYS `0x6765` (`gen4m`, `0x18000000`, IRQ `268`) + `MT6631` (`CERVINO_SOC1_0_E1_ASIC`), matched to `open-mapple/xnu_kernel_mediatek_common/bsd/dev/mt6631_wifi.c`.
- **Audio:** MediaTek AFE (`0x11220000`, SRAM `0x11221000`) + `MT6357` PMIC codec (`mt-snd-card` via `pwrap@1000d000`), matched to `open-mapple/xnu_kernel_mediatek_common/bsd/dev/mtk_audio.c`.
- **Battery & Sub-PMIC:** CellWise `CW2015` fuel gauge (`I2C0 0x62`), `MT6357` PMIC gauge, and `MT6370` sub-PMIC (`I2C5 0x34`, backlight `mt6370_pmu_bled` + display bias `mt6370_pmu_dsv` + charger).
- **Boot Debugging (`g510-tool`):**
  1. `kernel/mediatek/mt6765/g510_bootlog.c` + `drivers/g510-hw`: 3 rotating 4 MiB `NEGRBLOG`/`NEGRBOOT` (`0367-negroni-bootlog` compatible) slots fenced strictly inside `flashinfo` (`[0x07334000, 0x0733c000)`) + `ramoops` (`0x47c90000`) mirror, decoded directly by `g510-tool boot-log` -> `op10tool bootlog`.
  2. `kernel/mediatek/mt6765/g510_usb_panic.c`: `kPEPanicDiagnosticsDone` polled panic hold loop servicing `musb-hdrc` (`0x11200000`) UDP `5140`/`5141` (`g510-tool log --follow`, `g510-tool ctl`) + `TopRGU` (`0x10007000`) fallback reboot.
- **Verified Peripherals & Live Telemetry (`2026-12-08`):**
  - **Touch (`NT36525B` / `NVT-ts`):** `spi0@1100a000` (Linux `spi1.0`, `GPIO 29..32` func `1`, Mode 0), `reset = GPIO 174`, `int = GPIO 0` (`mt-eint 0`, `IRQ_EDGE_FALLING`), live `/proc/nvt_fw_version` = `fw_ver=7, x_num=18, y_num=32, button_num=0`, stock host-download firmware `NT36525B_BOE_06528_HDp_Koobee_K6511_0x07_TP_20220907.bin` (`118,784 B`, `0x1d000`, `"NVT"` end flag at `0x1affd`, `EVENT_BUF = 0x21c00`, `SWRST_N8 = 0x3f0fe`, `SPI_RD_FAST = 0x3f310`).
  - **PMIC & Buttons:** `MT6357` (`HWCID = 0x5721`, `EINT 144` level-high, `PSC` `con0 = 0x090e`, `sta0 = 0x091a`, `TOPSTATUS = 0x024`) for Power + Volume Up; `MTKKeypad` (`0x10010000`, `GIC SPI 180` edge-rising, `kpd-hw-init-map[0] = 0x72 KEY_VOLUMEDOWN`) for Volume Down.
  - **Battery & Charger:** `CW2015` fuel gauge on `i2c0@11007000` (`GIC SPI 84`, `addr 0x62`, `clock-div = 5`); `MT6370` sub-PMIC charger + BLED on `i2c5@11016000` (`GIC SPI 130`, `addr 0x34`, `clock-div = 5`, `CHG_STAT = 0xd0`).
  - **Backlight:** `led@6` `led_mode = 5` (`MT65XX_LED_MODE_CUST_BLS_PWM`) via `DISP_PWM0` (`0x1100e000`) driving `MT6370` BLED (`mt,use_pwm`, `mt,chan_en = 0xf`, `mt,max_bled_brightness = 0x2b2`).
  - **CPU / Audio:** `MT6765G` `policy0` (CPUs 0..3) `900..2301 MHz`, `policy4` (CPUs 4..7) `400..1800 MHz`; Audio path `MT6765 AFE` (`GIC SPI 153`) + `MT6357` codec + Awinic `AW8737SCSR` PA (`product:K6511-S`).
