/* SPDX-License-Identifier: MIT */
#ifndef G510_HW_H
#define G510_HW_H

#include <stddef.h>
#include <stdint.h>

#define G510_MSDC0_BASE          0x11230000u
#define G510_TOPRGU_BASE         0x10007000u
#define G510_SPI1_BASE           0x1100A000u
#define G510_MUSB_BASE           0x11200000u
#define G510_FB_BASE             0x7E250000ull
#define G510_FB_SIZE             0x00FB0000ull
#define G510_RAMOOPS_BASE        0x47C90000ull
#define G510_RAMOOPS_SIZE        0x000E0000ull
#define G510_XNU_PHYS_BASE       0xC0000000ull
#define G510_XNU_PHYS_SIZE       0x67000000ull
#define G510_FLASHINFO_FIRST_LBA 0x07334000ull
#define G510_FLASHINFO_SECTORS   0x00008000ull

#define G510_SECTOR_SIZE         512u
#define G510_BOOTLOG_BLOCK       4096u
#define G510_BOOTLOG_SLOTS       3u
#define G510_BOOTLOG_SLOT_BLOCKS 1025u
#define G510_MAX_CHUNK_SECTORS   64u
#define G510_MAX_TOUCHES         10u
#define G510_PANEL_W             720u
#define G510_PANEL_H             1600u

/* Touch events: 1 = down, 2 = move/contact, 3 = up/release */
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

/* CellWise CW2015 I2C0 (0x62) decoded battery telemetry */
typedef struct {
    uint16_t voltage_mv;
    uint8_t soc_percent;
    uint8_t soc_frac_256;
    uint8_t asleep;
} g510_battery_reading;

/* MMIO pointers must already map the physical addresses above. */
#ifdef __cplusplus
extern "C" {
#endif

void g510_toprgu_arm_fastboot_watchdog(volatile uint8_t *toprgu_virt, uint32_t seconds);
void g510_toprgu_reboot(volatile uint8_t *toprgu_virt, int to_fastboot);

/* Novatek NT36525 (NVT-ts on spi1.0 @ 0x1100a000) & legacy FocalTech parsers */
int g510_nvt_parse_frame(const uint8_t *raw, size_t len, g510_touch_frame *out);
int g510_fts_parse_frame(const uint8_t *raw, size_t len, g510_touch_frame *out);

/* CellWise CW2015 register block [reg 0x02..0x0A] decoder */
int g510_cw2015_decode(const uint8_t *regs_02_to_0a, size_t len, g510_battery_reading *out);

/* MSDC0 PIO command builder & strict write-fence */
uint32_t g510_msdc_read_command(uint32_t count);
uint32_t g510_msdc_write_command(uint32_t count);
int g510_in_range(uint64_t lba, uint32_t count, uint64_t first, uint64_t sectors);

/* NEGRBLOG / NEGRBOOT (0367-negroni-bootlog compatible) 4 KiB block builders */
uint32_t g510_crc32(const uint8_t *buf, size_t len);
void g510_bootlog_build_superblock(uint8_t *out_4096);
uint64_t g510_bootlog_slot_lba(uint64_t area_first_lba, uint32_t slot_index);
int g510_bootlog_build_slot_header(
    uint8_t *out_4096,
    uint64_t boot_counter,
    uint32_t state,
    uint32_t flags,
    uint64_t total_bytes,
    uint64_t flush_seq,
    uint64_t last_up_ms,
    const char *kversion,
    const char *bootargs,
    const char *pon_summary,
    const char *end_reason
);

/* Thin C MSDC0 PIO shim (kernel/mediatek/mt6765/g510_msdc.c). */
int g510_msdc_bring_up(volatile uint8_t *msdc0_virt);
int g510_msdc_read(volatile uint8_t *msdc0_virt, uint64_t lba, uint32_t count, uint32_t *dst);
int g510_msdc_write(volatile uint8_t *msdc0_virt, uint64_t lba, uint32_t count,
                    const uint32_t *src, uint64_t log_first, uint64_t log_sectors);

/* Persistent bootlog and polled USB/TopRGU panic hooks (g510_bootlog.c / g510_usb_panic.c). */
int g510_bootlog_init(volatile uint8_t *msdc0_virt, const char *kversion, const char *bootargs);
void g510_bootlog_putc(
    volatile uint8_t *msdc0_virt,
    volatile uint8_t *ramoops_virt,
    char c,
    uint64_t uptime_ms,
    const char *kversion,
    const char *bootargs
);
void g510_bootlog_finish(
    volatile uint8_t *msdc0_virt,
    uint32_t state,
    uint64_t uptime_ms,
    const char *kversion,
    const char *bootargs,
    const char *end_reason
);
void g510_panic_hold_and_restart(
    volatile uint8_t *msdc0_virt,
    volatile uint8_t *toprgu_virt,
    uint32_t panic_timeout_sec,
    int default_to_fastboot,
    uint64_t uptime_ms,
    const char *kversion,
    const char *bootargs,
    const char *first_panic_line
);
void g510_xnu_bootlog_start(void);
void g510_xnu_bootlog_sync(void);
void g510_xnu_panic_hook(unsigned int type);

#ifdef __cplusplus
}
#endif

#endif
