/*
 * SPDX-License-Identifier: MIT
 * Thin XNU platform glue for Xiaomi Redmi 9C (angelica / MT6765G).
 * Bridges XNU's C/IOKit PE callbacks to `#![no_std]` Rust (`drivers/angelica-hw`).
 */

#include <stdint.h>
#include "mt6765_reg.h"
#include "../../../drivers/angelica-hw/include/angelica_hw.h"

typedef struct {
    uint64_t base_addr;
    uint32_t width;
    uint32_t height;
    uint32_t row_bytes;
    uint32_t depth_bits;
} AngelicaVideoBootInfo;

/* Populate XNU PE_state.video from LK's initialized DSI0 framebuffer on angelica.
 * Note: stride MUST be 2944 bytes (736 aligned pixels * 4), NOT 2880 (720 * 4). */
void angelica_pe_fill_framebuffer(AngelicaVideoBootInfo *out) {
    if (!out) {
        return;
    }
    out->base_addr  = ANGELICA_FB_BASE;
    out->width      = ANGELICA_FB_WIDTH;
    out->height     = ANGELICA_FB_HEIGHT;
    out->row_bytes  = ANGELICA_FB_STRIDE_BYTES;
    out->depth_bits = 32U;
}

/* Returns 1 if `[phys_addr, phys_addr + len)` intersects any EL3/TEE/FB carveout on angelica
 * that must be excluded from XNU's managed physical page list. */
int angelica_phys_range_is_reserved(uint64_t phys_addr, uint64_t len) {
    static const struct {
        uint64_t base;
        uint64_t size;
    } carveouts[] = {
        { ANGELICA_RAM_CONSOLE_BASE, ANGELICA_RAM_CONSOLE_SIZE },
        { ANGELICA_RAMOOPS_BASE,     ANGELICA_RAMOOPS_SIZE     },
        { ANGELICA_ATF_RESV_BASE,    ANGELICA_ATF_RESV_SIZE    },
        { ANGELICA_FB_BASE,          ANGELICA_FB_SIZE          },
        { ANGELICA_TEE_SECMEM_BASE,  ANGELICA_TEE_SECMEM_SIZE  },
    };

    uint64_t end = phys_addr + len;
    for (unsigned i = 0; i < sizeof(carveouts) / sizeof(carveouts[0]); i++) {
        uint64_t c_start = carveouts[i].base;
        uint64_t c_end   = c_start + carveouts[i].size;
        if (phys_addr < c_end && c_start < end) {
            return 1;
        }
    }
    return 0;
}

/* Hooked into XNU's `PE_halt_restart` for MT6765 (where PSCI SYSTEM_RESET is ignored). */
void angelica_pe_halt_restart(volatile uint8_t *toprgu_virt, int panic_to_fastboot) {
    angelica_toprgu_reboot(toprgu_virt, panic_to_fastboot ? 1 : 0);
}
