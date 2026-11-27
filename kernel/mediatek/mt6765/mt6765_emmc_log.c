/*
 * SPDX-License-Identifier: MIT
 * Early XNU polled-PIO eMMC serial/panic ring logger for Xiaomi Redmi 9C (angelica).
 *
 * `angelica` has no exposed external UART pads without board rework, so early XNU boot
 * and panic lines are written into the `flashinfo` partition (`mmcblk0p43`, LBA 0x3a35fdf,
 * 28,672 sectors) via MSDC0 (`0x11230000`) CMD24 single-block PIO writes, and decoded on
 * the host with `angelica-tool emmc-log`.
 */

#include <stdint.h>
#include "mt6765_reg.h"

/* Minimal MT6765 MSDC0 register offsets for polled single-block CMD24 PIO */
#define MSDC_CFG            0x00U
#define MSDC_INT            0x10U
#define MSDC_FIFOCS         0x14U
#define MSDC_TXDATA         0x18U
#define SDC_CFG             0x30U
#define SDC_CMD             0x34U
#define SDC_ARG             0x38U
#define SDC_STS             0x3CU
#define SDC_BLK_NUM         0x50U

#define MSDC_CFG_PIO        (1U << 3)
#define SDC_STS_SDCBUSY     (1U << 0)
#define SDC_STS_CMDBUSY     (1U << 1)
#define MSDC_FIFOCS_TXCNT(v) (((v) >> 16) & 0xFFU)

/* CMD24: WRITE_BLOCK, R1 response (1 << 7), single 512-byte data write ((1 << 11) | (1 << 13)) */
#define SDC_CMD24_PIO_WRITE (24U | (1U << 7) | (1U << 11) | (1U << 13) | (512U << 16))

static uint64_t g_log_cur_lba = ANGELICA_EMMC_LOG_FIRST_LBA;
static uint8_t  g_sector_buf[ANGELICA_EMMC_SECTOR_SIZE];
static uint32_t g_sector_pos = 0;

static inline uint32_t mmio_read32(volatile uint8_t *base, uint32_t off) {
    return *(volatile uint32_t *)(base + off);
}

static inline void mmio_write32(volatile uint8_t *base, uint32_t off, uint32_t val) {
    *(volatile uint32_t *)(base + off) = val;
}

static int msdc0_write_sector_pio(volatile uint8_t *msdc0_virt, uint64_t lba, const uint8_t *buf512) {
    /* Strict 32 GB angelica partition fence: NEVER write outside flashinfo [0x3a35fdf, +0x7000) */
    if (lba < ANGELICA_EMMC_LOG_FIRST_LBA ||
        lba >= (ANGELICA_EMMC_LOG_FIRST_LBA + ANGELICA_EMMC_LOG_SECTORS) ||
        lba >= ANGELICA_EMMC_TOTAL_LBAS) {
        return -1;
    }

    uint32_t timeout = 500000U;
    while ((mmio_read32(msdc0_virt, SDC_STS) & (SDC_STS_SDCBUSY | SDC_STS_CMDBUSY)) != 0U) {
        if (--timeout == 0U) {
            return -1;
        }
    }

    /* Force PIO mode for crash-time reliability (DMA engine is unsafe in panic context) */
    uint32_t cfg = mmio_read32(msdc0_virt, MSDC_CFG);
    mmio_write32(msdc0_virt, MSDC_CFG, cfg | MSDC_CFG_PIO);
    mmio_write32(msdc0_virt, MSDC_INT, mmio_read32(msdc0_virt, MSDC_INT));
    mmio_write32(msdc0_virt, SDC_BLK_NUM, 1U);
    mmio_write32(msdc0_virt, SDC_ARG, (uint32_t)lba);
    mmio_write32(msdc0_virt, SDC_CMD, SDC_CMD24_PIO_WRITE);

    const uint32_t *words = (const uint32_t *)buf512;
    for (uint32_t i = 0; i < (ANGELICA_EMMC_SECTOR_SIZE / 4U); i++) {
        timeout = 200000U;
        while (MSDC_FIFOCS_TXCNT(mmio_read32(msdc0_virt, MSDC_FIFOCS)) > 120U) {
            if (--timeout == 0U) {
                return -1;
            }
        }
        mmio_write32(msdc0_virt, MSDC_TXDATA, words[i]);
    }

    timeout = 500000U;
    while ((mmio_read32(msdc0_virt, SDC_STS) & SDC_STS_SDCBUSY) != 0U) {
        if (--timeout == 0U) {
            return -1;
        }
    }
    return 0;
}

void angelica_emmc_log_putc(volatile uint8_t *msdc0_virt, char c) {
    if (!msdc0_virt) {
        return;
    }
    g_sector_buf[g_sector_pos++] = (uint8_t)c;
    if (c == '\n' || g_sector_pos == ANGELICA_EMMC_SECTOR_SIZE) {
        while (g_sector_pos < ANGELICA_EMMC_SECTOR_SIZE) {
            g_sector_buf[g_sector_pos++] = 0U;
        }
        if (msdc0_write_sector_pio(msdc0_virt, g_log_cur_lba, g_sector_buf) == 0) {
            g_log_cur_lba++;
            if (g_log_cur_lba >= (ANGELICA_EMMC_LOG_FIRST_LBA + ANGELICA_EMMC_LOG_SECTORS)) {
                g_log_cur_lba = ANGELICA_EMMC_LOG_FIRST_LBA;
            }
        }
        g_sector_pos = 0;
    }
}
