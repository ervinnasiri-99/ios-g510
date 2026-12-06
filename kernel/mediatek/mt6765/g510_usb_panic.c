/*
 * SPDX-License-Identifier: MIT
 * Polled panic hold loop & USB control hooks (`0360-negroni-panic-usb` design adapted
 * for MediaTek MT6765G `musb-hdrc` @ `0x11200000` and `TopRGU` @ `0x10007000`).
 *
 * Entered at `kPEPanicDiagnosticsDone` (so `debug=0x4` `DB_NMI` never traps in
 * `panic_spin_forever()` before our disk flush and USB service run) as well as
 * `kPEPanicRestartCPU`. Uses ARMv8 physical counter (`CNTPCT_EL0` / `CNTFRQ_EL0`)
 * busy-waiting with zero WFE or timer IRQ dependencies.
 */

#include <stdint.h>
#include "../../../drivers/g510-hw/include/g510_hw.h"

/* Optional weak USB panic hooks supplied by Open Mapple `bsd/dev/usb_link.c` (`musb-hdrc`). */
__attribute__((weak)) int g510_musb_panic_begin(void) {
    return 0;
}

/* Returns -1 = idle, 0 = reboot to active slot (_a Android), 2 = reboot to fastboot. */
__attribute__((weak)) int g510_musb_panic_poll(void) {
    return -1;
}

extern void g510_bootlog_finish(
    volatile uint8_t *msdc0_virt,
    uint32_t state,
    uint64_t uptime_ms,
    const char *kversion,
    const char *bootargs,
    const char *end_reason
);

static inline uint64_t read_cntpct(void) {
#if defined(__aarch64__)
    uint64_t v = 0;
    __asm__ volatile("mrs %0, cntpct_el0" : "=r"(v));
    return v;
#else
    return 0;
#endif
}

static inline uint64_t read_cntfrq(void) {
#if defined(__aarch64__)
    uint64_t f = 0;
    __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(f));
    return f ? f : 13000000ull; /* MT6765 arch timer = 13 MHz */
#else
    return 13000000ull;
#endif
}

/* Never returns: flushes `flashinfo` panic slot, polls `musb-hdrc` UDP 5140/5141, then resets via TopRGU. */
void g510_panic_hold_and_restart(
    volatile uint8_t *msdc0_virt,
    volatile uint8_t *toprgu_virt,
    uint32_t panic_timeout_sec,
    int default_to_fastboot,
    uint64_t uptime_ms,
    const char *kversion,
    const char *bootargs,
    const char *first_panic_line
) {
    static int s_entries = 0;
    int first_entry = (s_entries++ == 0);

    if (first_entry) {
        g510_bootlog_finish(
            msdc0_virt,
            2u, /* panic */
            uptime_ms,
            kversion,
            bootargs,
            first_panic_line ? first_panic_line : "kernel panic"
        );
    }

    int usb_up = first_entry ? g510_musb_panic_begin() : 0;
    uint64_t freq = read_cntfrq();
    uint64_t start = read_cntpct();
    uint64_t deadline = (panic_timeout_sec > 0u)
        ? (start + (uint64_t)panic_timeout_sec * freq)
        : UINT64_MAX;
    uint64_t half_sec = freq / 2u;
    int pending_cmd = -1;
    uint64_t cmd_at = 0u;

    for (;;) {
        uint64_t now = read_cntpct();
        if (usb_up) {
            int cmd = g510_musb_panic_poll();
            if (cmd >= 0 && pending_cmd < 0) {
                pending_cmd = cmd;
                cmd_at = now + half_sec;
            }
        }
        if (pending_cmd >= 0 && now >= cmd_at) {
            int to_fb = (pending_cmd == 2) ? 1 : 0;
            pending_cmd = -1;
            g510_toprgu_reboot(toprgu_virt, to_fb);
        }
        if (now >= deadline) {
            deadline = UINT64_MAX;
            g510_toprgu_reboot(toprgu_virt, default_to_fastboot ? 1 : 0);
        }
    }
}
