/*
 * SPDX-License-Identifier: MIT
 * Persistent `NEGRBLOG` / `NEGRBOOT` (`0367-negroni-bootlog` compatible) disk bootlog
 * and `ramoops` (`0x47c90000`) mirror for General Mobile GM 21 Plus (`G510`).
 *
 * Writes strictly inside `flashinfo` (`mmcblk0p46`, LBA `0x07334000`, `32,768` sectors = 16 MiB)
 * through `g510_msdc_write` (fenced by Rust `g510_in_range`), storing 3 rotating 4 MiB slots
 * that unmodified `op10tool bootlog --file` (invoked by `g510-tool boot-log`) decodes directly.
 */

#include <stdint.h>
#include "g510_hw.h"

#define SECTORS_PER_4K 8u

static uint8_t  g_blk_buf[G510_BOOTLOG_BLOCK] __attribute__((aligned(8)));
static uint8_t  g_ring_blk[G510_BOOTLOG_BLOCK] __attribute__((aligned(8)));
static uint32_t g_active_slot = 0u;
static uint64_t g_boot_counter = 0u;
static uint64_t g_total_bytes = 0u;
static uint64_t g_flush_seq = 0u;
static int      g_bootlog_ready = 0;

static uint32_t le32_at(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint64_t le64_at(const uint8_t *p) {
    return (uint64_t)le32_at(p) | ((uint64_t)le32_at(p + 4) << 32);
}

static int write_4k_fenced(volatile uint8_t *msdc0_virt, uint64_t lba, const uint8_t *buf4096) {
    return g510_msdc_write(
        msdc0_virt,
        lba,
        SECTORS_PER_4K,
        (const uint32_t *)buf4096,
        G510_FLASHINFO_FIRST_LBA,
        G510_FLASHINFO_SECTORS
    );
}

static int read_4k(volatile uint8_t *msdc0_virt, uint64_t lba, uint8_t *buf4096) {
    return g510_msdc_read(msdc0_virt, lba, SECTORS_PER_4K, (uint32_t *)buf4096);
}

/* Initialize or rotate the 3-slot NEGRBLOG ring in `flashinfo` (`mmcblk0p46`). */
int g510_bootlog_init(volatile uint8_t *msdc0_virt, const char *kversion, const char *bootargs) {
    g_bootlog_ready = 0;
    if (!msdc0_virt || g510_msdc_bring_up(msdc0_virt) != 0) {
        return -1;
    }

    uint8_t expected_sb[G510_BOOTLOG_BLOCK];
    g510_bootlog_build_superblock(expected_sb);

    if (read_4k(msdc0_virt, G510_FLASHINFO_FIRST_LBA, g_blk_buf) != 0) {
        return -1;
    }

    int sb_match = 1;
    for (unsigned i = 0; i < 36u; i++) {
        if (g_blk_buf[i] != expected_sb[i]) {
            sb_match = 0;
            break;
        }
    }

    uint64_t best_boot = 0u;
    uint32_t best_slot = G510_BOOTLOG_SLOTS - 1u;

    if (!sb_match) {
        for (unsigned z = 0; z < G510_BOOTLOG_BLOCK; z++) {
            g_blk_buf[z] = 0u;
        }
        for (uint32_t s = 0; s < G510_BOOTLOG_SLOTS; s++) {
            uint64_t slba = g510_bootlog_slot_lba(G510_FLASHINFO_FIRST_LBA, s);
            if (write_4k_fenced(msdc0_virt, slba, g_blk_buf) != 0) {
                return -1;
            }
        }
        if (write_4k_fenced(msdc0_virt, G510_FLASHINFO_FIRST_LBA, expected_sb) != 0) {
            return -1;
        }
    } else {
        for (uint32_t s = 0; s < G510_BOOTLOG_SLOTS; s++) {
            uint64_t slba = g510_bootlog_slot_lba(G510_FLASHINFO_FIRST_LBA, s);
            if (read_4k(msdc0_virt, slba, g_blk_buf) != 0) {
                continue;
            }
            if (g_blk_buf[0] == 'N' && g_blk_buf[1] == 'E' && g_blk_buf[2] == 'G' && g_blk_buf[3] == 'R' &&
                g_blk_buf[4] == 'B' && g_blk_buf[5] == 'O' && g_blk_buf[6] == 'O' && g_blk_buf[7] == 'T') {
                uint32_t crc = g510_crc32(g_blk_buf, 1928u);
                if (crc == le32_at(g_blk_buf + 1928u)) {
                    uint64_t bc = le64_at(g_blk_buf + 16u);
                    if (bc > best_boot) {
                        best_boot = bc;
                        best_slot = s;
                    }
                }
            }
        }
    }

    g_active_slot = (best_slot + 1u) % G510_BOOTLOG_SLOTS;
    g_boot_counter = best_boot + 1u;
    g_total_bytes = 0u;
    g_flush_seq = 1u;
    for (unsigned z = 0; z < G510_BOOTLOG_BLOCK; z++) {
        g_ring_blk[z] = 0u;
    }

    g510_bootlog_build_slot_header(
        g_blk_buf,
        g_boot_counter,
        1u, /* running */
        0u,
        0u,
        g_flush_seq,
        0u,
        kversion,
        bootargs,
        "MT6765G TopRGU",
        ""
    );
    uint64_t slba = g510_bootlog_slot_lba(G510_FLASHINFO_FIRST_LBA, g_active_slot);
    if (write_4k_fenced(msdc0_virt, slba, g_blk_buf) != 0) {
        return -1;
    }
    g_bootlog_ready = 1;
    return 0;
}

/* Append console character and flush at newline or 4 KiB boundary; mirror into ramoops if mapped. */
void g510_bootlog_putc(
    volatile uint8_t *msdc0_virt,
    volatile uint8_t *ramoops_virt,
    char c,
    uint64_t uptime_ms,
    const char *kversion,
    const char *bootargs
) {
    if (ramoops_virt) {
        uint32_t roff = (uint32_t)(g_total_bytes % 0x40000u); /* 256 KiB console window in ramoops */
        ramoops_virt[roff] = (uint8_t)c;
    }
    if (!g_bootlog_ready || !msdc0_virt) {
        g_total_bytes++;
        return;
    }

    uint32_t ring_off = (uint32_t)(g_total_bytes % (4u << 20));
    uint32_t blk_idx  = ring_off / G510_BOOTLOG_BLOCK;
    uint32_t in_blk   = ring_off % G510_BOOTLOG_BLOCK;

    g_ring_blk[in_blk] = (uint8_t)c;
    g_total_bytes++;

    if (c == '\n' || in_blk + 1u == G510_BOOTLOG_BLOCK) {
        uint64_t slot_lba = g510_bootlog_slot_lba(G510_FLASHINFO_FIRST_LBA, g_active_slot);
        uint64_t data_lba = slot_lba + (uint64_t)(1u + blk_idx) * SECTORS_PER_4K;
        if (write_4k_fenced(msdc0_virt, data_lba, g_ring_blk) == 0) {
            g_flush_seq++;
            g510_bootlog_build_slot_header(
                g_blk_buf,
                g_boot_counter,
                1u,
                0u,
                g_total_bytes,
                g_flush_seq,
                uptime_ms,
                kversion,
                bootargs,
                "MT6765G TopRGU",
                ""
            );
            (void)write_4k_fenced(msdc0_virt, slot_lba, g_blk_buf);
        }
        if (in_blk + 1u == G510_BOOTLOG_BLOCK) {
            for (unsigned z = 0; z < G510_BOOTLOG_BLOCK; z++) {
                g_ring_blk[z] = 0u;
            }
        }
    }
}

/* Polled, lockless panic/halt end-mark flush (`state`: 2=panic, 3=halt, 4=restart). */
void g510_bootlog_finish(
    volatile uint8_t *msdc0_virt,
    uint32_t state,
    uint64_t uptime_ms,
    const char *kversion,
    const char *bootargs,
    const char *end_reason
) {
    if (!g_bootlog_ready || !msdc0_virt) {
        return;
    }
    uint64_t slot_lba = g510_bootlog_slot_lba(G510_FLASHINFO_FIRST_LBA, g_active_slot);
    uint32_t ring_off = (uint32_t)((g_total_bytes == 0u ? 0u : g_total_bytes - 1u) % (4u << 20));
    uint32_t blk_idx  = ring_off / G510_BOOTLOG_BLOCK;
    uint64_t data_lba = slot_lba + (uint64_t)(1u + blk_idx) * SECTORS_PER_4K;
    (void)write_4k_fenced(msdc0_virt, data_lba, g_ring_blk);
    g_flush_seq++;
    g510_bootlog_build_slot_header(
        g_blk_buf,
        g_boot_counter,
        state,
        (state == 2u) ? 2u : 0u,
        g_total_bytes,
        g_flush_seq,
        uptime_ms,
        kversion,
        bootargs,
        "MT6765G TopRGU",
        end_reason ? end_reason : ""
    );
    (void)write_4k_fenced(msdc0_virt, slot_lba, g_blk_buf);
}

#if defined(XNU_KERNEL_PRIVATE)
#include <sys/param.h>
#include <sys/systm.h>
#include <pexpert/pexpert.h>

extern vm_offset_t ml_io_map(vm_offset_t phys_addr, vm_size_t size);
extern uint32_t mapple_log_copy(uint64_t *pos, char *out, uint32_t max);

static volatile uint8_t *s_msdc0 = 0;
static volatile uint8_t *s_toprgu = 0;

#define G510_EARLY_TOPRGU_VA ((vm_offset_t)0xfffffff000607000ULL)
#define G510_EARLY_MSDC0_VA  ((vm_offset_t)0xfffffff000830000ULL)
static uint64_t s_copied_pos = 0u;
static uint32_t s_panic_sec = 30u;
static uint32_t s_panic_fb = 0u;
static char s_cur_line[256];
static uint32_t s_cur_len = 0u;
static char s_last_panic_line[256];

static uint64_t xnu_uptime_ms(void) {
#if defined(__aarch64__)
    uint64_t cnt = 0, freq = 0;
    __asm__ volatile("mrs %0, cntpct_el0" : "=r"(cnt));
    __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(freq));
    uint64_t f = freq ? freq : 13000000ull;
    return cnt / (f / 1000ull);
#else
    return 0ull;
#endif
}

static void record_line_char(char c) {
    if (c == '\r') {
        return;
    }
    if (c == '\n') {
        s_cur_line[s_cur_len] = '\0';
        for (uint32_t i = 0; i + 6u <= s_cur_len; i++) {
            if (s_cur_line[i] == 'p' && s_cur_line[i + 1] == 'a' && s_cur_line[i + 2] == 'n' &&
                s_cur_line[i + 3] == 'i' && s_cur_line[i + 4] == 'c' && s_cur_line[i + 5] == '(') {
                for (uint32_t j = 0; j < sizeof(s_last_panic_line) - 1u && s_cur_line[j]; j++) {
                    s_last_panic_line[j] = s_cur_line[j];
                    s_last_panic_line[j + 1u] = '\0';
                }
                break;
            }
        }
        s_cur_len = 0u;
        return;
    }
    if (s_cur_len + 1u < sizeof(s_cur_line)) {
        s_cur_line[s_cur_len++] = c;
    }
}

void g510_xnu_bootlog_sync(void) {
    char buf[512];
    const char *ba = PE_boot_args();
    uint64_t up = xnu_uptime_ms();

    for (;;) {
        uint32_t n = mapple_log_copy(&s_copied_pos, buf, (uint32_t)sizeof(buf));
        if (n == 0u) {
            break;
        }
        for (uint32_t i = 0; i < n; i++) {
            record_line_char(buf[i]);
            g510_bootlog_putc(s_msdc0, 0, buf[i], up, version, ba);
        }
    }
}

void g510_xnu_bootlog_start(void) {
    uint32_t log_lba = (uint32_t)G510_FLASHINFO_FIRST_LBA;
    (void)PE_parse_boot_argn("mp_emmc_log_lba", &log_lba, sizeof(log_lba));
    (void)PE_parse_boot_argn("g510panic", &s_panic_sec, sizeof(s_panic_sec));
    (void)PE_parse_boot_argn("g510panic_fb", &s_panic_fb, sizeof(s_panic_fb));

    s_toprgu = (volatile uint8_t *)ml_io_map((vm_offset_t)G510_TOPRGU_BASE, (vm_size_t)0x1000u);
    if (s_toprgu) {
        *(volatile uint32_t *)(s_toprgu + 0x08u) = 0x1971u;
        *(volatile uint32_t *)(s_toprgu + 0x00u) = 0x22000000u;
        *(volatile uint32_t *)(s_toprgu + 0x24u) &= ~0x0fu;
    }
    if (log_lba == (uint32_t)G510_FLASHINFO_FIRST_LBA) {
        s_msdc0 = (volatile uint8_t *)ml_io_map((vm_offset_t)G510_MSDC0_BASE, (vm_size_t)0x10000u);
        if (g510_bootlog_init(s_msdc0, version, PE_boot_args()) != 0) {
            s_msdc0 = 0;
        }
    }
    g510_xnu_bootlog_sync();
}

extern int early_console_is_relocated(void);

void g510_xnu_panic_hook(unsigned int type) {
    (void)type;
    if (!s_toprgu) {
        if (!early_console_is_relocated()) {
            return;
        }
        uint32_t log_lba = (uint32_t)G510_FLASHINFO_FIRST_LBA;
        (void)PE_parse_boot_argn("mp_emmc_log_lba", &log_lba, sizeof(log_lba));
        (void)PE_parse_boot_argn("g510panic", &s_panic_sec, sizeof(s_panic_sec));
        (void)PE_parse_boot_argn("g510panic_fb", &s_panic_fb, sizeof(s_panic_fb));
        s_toprgu = (volatile uint8_t *)G510_EARLY_TOPRGU_VA;
        if (!s_msdc0 && log_lba == (uint32_t)G510_FLASHINFO_FIRST_LBA) {
            volatile uint8_t *msdc0 = (volatile uint8_t *)G510_EARLY_MSDC0_VA;
            if (g510_bootlog_init(msdc0, version, PE_boot_args()) == 0) {
                s_msdc0 = msdc0;
            }
        }
    } else if (!s_msdc0) {
        uint32_t log_lba = (uint32_t)G510_FLASHINFO_FIRST_LBA;
        (void)PE_parse_boot_argn("mp_emmc_log_lba", &log_lba, sizeof(log_lba));
        if (log_lba == (uint32_t)G510_FLASHINFO_FIRST_LBA) {
            volatile uint8_t *msdc0 = (volatile uint8_t *)G510_EARLY_MSDC0_VA;
            if (g510_bootlog_init(msdc0, version, PE_boot_args()) == 0) {
                s_msdc0 = msdc0;
            }
        }
    }
    g510_xnu_bootlog_sync();
    const char *reason = s_last_panic_line[0] ? s_last_panic_line : "XNU panic";
    g510_panic_hold_and_restart(
        s_msdc0,
        s_toprgu,
        s_panic_sec,
        s_panic_fb ? 1 : 0,
        xnu_uptime_ms(),
        version,
        PE_boot_args(),
        reason
    );
}
#endif /* XNU_KERNEL_PRIVATE */
