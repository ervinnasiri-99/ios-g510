/* SPDX-License-Identifier: MIT */
#ifndef G510_HW_H
#define G510_HW_H

#include <stddef.h>
#include <stdint.h>

#define G510_MSDC0_BASE 0x11230000u
#define G510_TOPRGU_BASE 0x10007000u
#define G510_SECTOR_SIZE 512u
#define G510_MAX_CHUNK_SECTORS 64u
#define G510_MAX_TOUCHES 10u
#define G510_PANEL_W 720u
#define G510_PANEL_H 1600u

typedef struct {
    uint8_t id;
    uint8_t event;
    uint16_t x;
    uint16_t y;
    uint8_t pressure;
    uint8_t area;
} g510_touch_point;

typedef struct {
    uint8_t count;
    g510_touch_point points[G510_MAX_TOUCHES];
} g510_touch_frame;

/* MMIO pointers must already map the physical addresses above. */
void g510_toprgu_arm_fastboot_watchdog(volatile uint8_t *toprgu_virt, uint32_t seconds);
void g510_toprgu_reboot(volatile uint8_t *toprgu_virt, int to_fastboot);
int g510_fts_parse_frame(const uint8_t *raw, size_t len, g510_touch_frame *out);
uint32_t g510_msdc_read_command(uint32_t count);
uint32_t g510_msdc_write_command(uint32_t count);
int g510_in_range(uint64_t lba, uint32_t count, uint64_t first, uint64_t sectors);

/* Thin C MSDC0 PIO shim (kernel/mediatek/mt6765/g510_msdc.c). */
int g510_msdc_bring_up(volatile uint8_t *msdc0_virt);
int g510_msdc_read(volatile uint8_t *msdc0_virt, uint64_t lba, uint32_t count, uint32_t *dst);
int g510_msdc_write(volatile uint8_t *msdc0_virt, uint64_t lba, uint32_t count,
                    const uint32_t *src, uint64_t log_first, uint64_t log_sectors);

#endif
