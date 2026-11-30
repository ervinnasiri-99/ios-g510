/*
 * SPDX-License-Identifier: MIT
 * GM21 Plus (G510) MSDC0 eMMC polled-PIO transport for XNU early boot.
 *
 * Reuses the LK-trained 8-bit eMMC on MSDC0 at 0x11230000. Command words and
 * the write fence come from drivers/g510-hw (Rust, MIT) over the C ABI.
 * Writes are refused unless the caller supplies the exact log slice bounds.
 */
#include <stdint.h>
#include "g510_hw.h"

#define MSDC_CFG       0x00u
#define MSDC_INT       0x0Cu
#define MSDC_INTEN     0x10u
#define MSDC_FIFOCS    0x14u
#define MSDC_TXDATA    0x18u
#define MSDC_RXDATA    0x1Cu
#define SDC_CFG        0x30u
#define SDC_CMD        0x34u
#define SDC_ARG        0x38u
#define SDC_STS        0x3Cu
#define SDC_RESP0      0x40u
#define SDC_BLK_NUM    0x50u

#define MSDC_CFG_CKPDN       (1u << 1)
#define MSDC_CFG_PIO         (1u << 3)
#define MSDC_CFG_CKSTB       (1u << 7)
#define MSDC_FIFOCS_CLR      (1u << 31)
#define MSDC_FIFOCS_RXCNT(v) ((v) & 0xFFu)
#define MSDC_FIFOCS_TXCNT(v) (((v) >> 16) & 0xFFu)

#define MSDC_INT_CMDRDY      (1u << 8)
#define MSDC_INT_CMDTMO      (1u << 9)
#define MSDC_INT_RSPCRCERR   (1u << 10)
#define MSDC_INT_XFER_COMPL  (1u << 12)
#define MSDC_INT_DATTMO      (1u << 14)
#define MSDC_INT_DATCRCERR   (1u << 15)
#define MSDC_INT_ERRORS (MSDC_INT_CMDTMO | MSDC_INT_RSPCRCERR | \
                         MSDC_INT_DATTMO | MSDC_INT_DATCRCERR)

#define SDC_STS_SDCBUSY      (1u << 0)
#define SDC_STS_CMDBUSY      (1u << 1)
#define MSDC_RCA             (1u << 16)
#define ERROR_SPIN           2000000u

static inline uint32_t rd32(volatile uint8_t *b, uint32_t o) {
    return *(volatile uint32_t *)(b + o);
}
static inline void wr32(volatile uint8_t *b, uint32_t o, uint32_t v) {
    *(volatile uint32_t *)(b + o) = v;
}

static int wait_idle(volatile uint8_t *b, uint32_t mask) {
    for (uint32_t i = 0; i < ERROR_SPIN; i++) {
        if ((rd32(b, SDC_STS) & mask) == 0u) return 0;
    }
    return -1;
}

static int fifo_clear(volatile uint8_t *b) {
    wr32(b, MSDC_FIFOCS, rd32(b, MSDC_FIFOCS) | MSDC_FIFOCS_CLR);
    for (uint32_t i = 0; i < ERROR_SPIN; i++) {
        if ((rd32(b, MSDC_FIFOCS) & MSDC_FIFOCS_CLR) == 0u) return 0;
    }
    return -1;
}

static int card_status(volatile uint8_t *b, uint32_t *resp) {
    if (wait_idle(b, SDC_STS_CMDBUSY) != 0) return -1;
    wr32(b, MSDC_INT, rd32(b, MSDC_INT));
    wr32(b, SDC_ARG, MSDC_RCA);
    wr32(b, SDC_CMD, 13u | (1u << 7));
    for (uint32_t i = 0; i < ERROR_SPIN; i++) {
        uint32_t st = rd32(b, MSDC_INT);
        if (st & MSDC_INT_ERRORS) { wr32(b, MSDC_INT, st); return -1; }
        if (st & MSDC_INT_CMDRDY) {
            wr32(b, MSDC_INT, MSDC_INT_CMDRDY);
            if (resp) *resp = rd32(b, SDC_RESP0);
            return 0;
        }
    }
    return -1;
}

int g510_msdc_bring_up(volatile uint8_t *b) {
    if (!b) return -1;
    wr32(b, MSDC_INTEN, 0u);
    wr32(b, MSDC_CFG, rd32(b, MSDC_CFG) | MSDC_CFG_CKPDN | MSDC_CFG_PIO);
    for (uint32_t i = 0; i < ERROR_SPIN; i++) {
        if (rd32(b, MSDC_CFG) & MSDC_CFG_CKSTB) break;
    }
    wr32(b, MSDC_INT, rd32(b, MSDC_INT));
    if (fifo_clear(b) != 0) return -1;
    return card_status(b, 0);
}

int g510_msdc_read(volatile uint8_t *b, uint64_t lba, uint32_t count, uint32_t *dst) {
    if (!b || !dst || count == 0u || count > G510_MAX_CHUNK_SECTORS) return -1;
    uint32_t cmd = g510_msdc_read_command(count);
    if (cmd == 0u) return -1;
    if (wait_idle(b, SDC_STS_SDCBUSY | SDC_STS_CMDBUSY) != 0) return -1;
    wr32(b, MSDC_CFG, rd32(b, MSDC_CFG) | MSDC_CFG_PIO);
    if (fifo_clear(b) != 0) return -1;
    wr32(b, MSDC_INT, rd32(b, MSDC_INT));
    wr32(b, SDC_BLK_NUM, count);
    wr32(b, SDC_ARG, (uint32_t)lba);
    wr32(b, SDC_CMD, cmd);

    int cmd_done = 0;
    for (uint32_t i = 0; i < ERROR_SPIN; i++) {
        uint32_t st = rd32(b, MSDC_INT);
        if (st & MSDC_INT_ERRORS) { wr32(b, MSDC_INT, st); return -1; }
        if (st & MSDC_INT_CMDRDY) { wr32(b, MSDC_INT, MSDC_INT_CMDRDY); cmd_done = 1; break; }
    }
    if (!cmd_done) return -1;

    uint32_t words = count * (G510_SECTOR_SIZE / 4u);
    for (uint32_t w = 0; w < words; w++) {
        uint32_t spin = 0;
        while (MSDC_FIFOCS_RXCNT(rd32(b, MSDC_FIFOCS)) < 4u) {
            if (rd32(b, MSDC_INT) & MSDC_INT_ERRORS) return -1;
            if (++spin > ERROR_SPIN) return -1;
        }
        dst[w] = rd32(b, MSDC_RXDATA);
    }
    for (uint32_t i = 0; i < ERROR_SPIN; i++) {
        uint32_t st = rd32(b, MSDC_INT);
        if (st & MSDC_INT_ERRORS) { wr32(b, MSDC_INT, st); return -1; }
        if (st & MSDC_INT_XFER_COMPL) { wr32(b, MSDC_INT, st); break; }
    }
    return wait_idle(b, SDC_STS_SDCBUSY);
}

int g510_msdc_write(volatile uint8_t *b, uint64_t lba, uint32_t count,
                    const uint32_t *src, uint64_t log_first, uint64_t log_sectors) {
    if (!b || !src || count == 0u || count > G510_MAX_CHUNK_SECTORS) return -1;
    if (g510_in_range(lba, count, log_first, log_sectors) == 0) return -1;
    uint32_t cmd = g510_msdc_write_command(count);
    if (cmd == 0u) return -1;
    if (wait_idle(b, SDC_STS_SDCBUSY | SDC_STS_CMDBUSY) != 0) return -1;
    wr32(b, MSDC_CFG, rd32(b, MSDC_CFG) | MSDC_CFG_PIO);
    if (fifo_clear(b) != 0) return -1;
    wr32(b, MSDC_INT, rd32(b, MSDC_INT));
    wr32(b, SDC_BLK_NUM, count);
    wr32(b, SDC_ARG, (uint32_t)lba);
    wr32(b, SDC_CMD, cmd);

    int cmd_done = 0;
    for (uint32_t i = 0; i < ERROR_SPIN; i++) {
        uint32_t st = rd32(b, MSDC_INT);
        if (st & MSDC_INT_ERRORS) { wr32(b, MSDC_INT, st); return -1; }
        if (st & MSDC_INT_CMDRDY) { wr32(b, MSDC_INT, MSDC_INT_CMDRDY); cmd_done = 1; break; }
    }
    if (!cmd_done) return -1;

    uint32_t words = count * (G510_SECTOR_SIZE / 4u);
    for (uint32_t w = 0; w < words; w++) {
        uint32_t spin = 0;
        while (MSDC_FIFOCS_TXCNT(rd32(b, MSDC_FIFOCS)) > 124u) {
            if (rd32(b, MSDC_INT) & MSDC_INT_ERRORS) return -1;
            if (++spin > ERROR_SPIN) return -1;
        }
        wr32(b, MSDC_TXDATA, src[w]);
    }
    for (uint32_t i = 0; i < ERROR_SPIN; i++) {
        uint32_t st = rd32(b, MSDC_INT);
        if (st & MSDC_INT_ERRORS) { wr32(b, MSDC_INT, st); return -1; }
        if (st & MSDC_INT_XFER_COMPL) { wr32(b, MSDC_INT, st); break; }
    }
    return wait_idle(b, SDC_STS_SDCBUSY);
}
