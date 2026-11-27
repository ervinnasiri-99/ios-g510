/*
 * SPDX-License-Identifier: MIT
 * MediaTek MT6765G (Helio G35) & Xiaomi Redmi 9C (angelica) hardware register map.
 * Verified via live device-tree & sysfs inspection on M2006C3MG.
 */

#ifndef _MT6765_ANGELICA_REG_H_
#define _MT6765_ANGELICA_REG_H_

#include <stdint.h>

/* Physical DRAM (3 GiB LPDDR4X: 0x40000000 .. 0xFFFFFFFF) */
#define MT6765_DRAM_BASE            0x40000000ULL
#define ANGELICA_DRAM_SIZE          0xC0000000ULL

/* Critical reserved carveouts (must never be handed to XNU pmap free list) */
#define ANGELICA_RAM_CONSOLE_BASE   0x47C80000ULL
#define ANGELICA_RAM_CONSOLE_SIZE   0x00010000ULL
#define ANGELICA_RAMOOPS_BASE       0x47C90000ULL
#define ANGELICA_RAMOOPS_SIZE       0x000E0000ULL
#define ANGELICA_ATF_RESV_BASE      0x47D80000ULL
#define ANGELICA_ATF_RESV_SIZE      0x00050000ULL
#define ANGELICA_FB_BASE            0x7EC50000ULL
#define ANGELICA_FB_SIZE            0x00FB0000ULL
#define ANGELICA_TEE_SECMEM_BASE    0x7FC00000ULL
#define ANGELICA_TEE_SECMEM_SIZE    0x00200000ULL

/* LK-initialized DSI0 Framebuffer geometry (720x1600, 736px aligned row stride = 2944B) */
#define ANGELICA_FB_WIDTH           720U
#define ANGELICA_FB_HEIGHT          1600U
#define ANGELICA_FB_ALIGNED_WIDTH   736U
#define ANGELICA_FB_STRIDE_BYTES    2944U

/* MT6765 TopRGU Watchdog & Reset Controller (PSCI reset is non-functional on MT6765) */
#define MT6765_TOPRGU_BASE          0x10007000ULL
#define MT6765_WDT_MODE_OFFSET      0x00U
#define MT6765_WDT_LENGTH_OFFSET    0x04U
#define MT6765_WDT_RESTART_OFFSET   0x08U
#define MT6765_WDT_SWRST_OFFSET     0x14U
#define MT6765_WDT_NONRST_REG2      0x24U
#define MT6765_WDT_MODE_KEY         0x22000000U
#define MT6765_WDT_RESTART_KEY      0x1971U
#define MT6765_WDT_SWRST_KEY        0x1209U
#define MT6765_BOOT_FASTBOOT_NIBBLE 0x03U

/* Core SoC MMIO Peripherals */
#define MT6765_GICD_BASE            0x0C000000ULL /* GICv3 Distributor (size 0x40000) */
#define MT6765_GICR_BASE            0x0C100000ULL /* GICv3 Redistributor (size 0x200000, verified via DT!) */
#define MT6765_VTIMER_INTID         27U           /* PPI 11 -> INTID 27 */
#define MT6765_PWRAP_BASE           0x1000D000ULL /* MT6357 PMIC wrapper */
#define MT6765_KPD_BASE             0x10010000ULL /* Volume keypad */
#define MT6765_SPI3_BASE            0x11013000ULL /* FocalTech FT8632 touch (spi3.0) */
#define MT6765_AUDIO_AFE_BASE       0x11220000ULL /* Audio Front End */
#define MT6765_AUDIO_SRAM_BASE      0x11221000ULL
#define MT6765_MSDC0_BASE           0x11230000ULL /* eMMC 5.1 host */
#define MT6765_MFG_ROGUE_BASE       0x13000000ULL /* PowerVR Rogue GE8320 */
#define MT6765_DSI0_BASE            0x14014000ULL /* MIPI DSI0 */
#define MT6765_CONNSYS_WIFI_BASE    0x18000000ULL /* Gen4m + MT6631 Wi-Fi/BT */

/* 32 GB Samsung BJTD4R eMMC GPT sector constants (512-byte LBAs) */
#define ANGELICA_EMMC_SECTOR_SIZE   512U
#define ANGELICA_EMMC_TOTAL_LBAS    61071360ULL
#define ANGELICA_BOOT_FIRST_LBA     2855936ULL
#define ANGELICA_USERDATA_FIRST_LBA 13385728ULL
#define ANGELICA_USERDATA_LAST_LBA  60950494ULL
#define ANGELICA_EMMC_LOG_FIRST_LBA 0x03A35FDFULL /* flashinfo mmcblk0p43 = 61,038,559 */
#define ANGELICA_EMMC_LOG_SECTORS   0x00007000ULL

/* FocalTech FT8632 SPI Touch constants */
#define ANGELICA_FTS_IC_ID          0x8632U
#define ANGELICA_FTS_RESET_GPIO     503U
#define ANGELICA_FTS_INT_GPIO       329U
#define ANGELICA_FTS_IRQ            17U

#endif /* _MT6765_ANGELICA_REG_H_ */
