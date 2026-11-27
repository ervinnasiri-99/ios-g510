/*
 * SPDX-License-Identifier: MIT
 * `mtkloader` board hook for Xiaomi Redmi 9C (`angelica` / `M2006C3MG`).
 * Runs in EL1 after MediaTek LK (`lk-chain` from `boot` mmcblk0p33) before jumping to XNU.
 */

#include <stdint.h>
#include "../kernel/mediatek/mt6765/mt6765_reg.h"
#include "../drivers/angelica-hw/include/angelica_hw.h"

#ifndef TOPRGU_AUTORESET_SEC
#define TOPRGU_AUTORESET_SEC 180U
#endif

/* Called by `mtkloader` right before jumping to XNU entry:
 * 1. Arms the 180-second TopRGU hardware watchdog to reboot into fastboot if XNU hangs,
 *    guaranteeing unattended recovery without needing volume-key timing.
 * 2. Draws a 4px top status bar in LK's 0x7ec50000 framebuffer proving loader handoff. */
void angelica_loader_pre_xnu_handoff(void) {
    volatile uint8_t *toprgu = (volatile uint8_t *)(uintptr_t)MT6765_TOPRGU_BASE;
    angelica_toprgu_arm_fastboot_watchdog(toprgu, TOPRGU_AUTORESET_SEC);

    volatile uint32_t *fb = (volatile uint32_t *)(uintptr_t)ANGELICA_FB_BASE;
    const uint32_t stride_px = ANGELICA_FB_STRIDE_BYTES / 4U;
    for (uint32_t y = 0; y < 4U; y++) {
        for (uint32_t x = 0; x < ANGELICA_FB_WIDTH; x++) {
            fb[y * stride_px + x] = 0xFF34C759U; /* Apple green status bar (BGRA8888) */
        }
    }
}
