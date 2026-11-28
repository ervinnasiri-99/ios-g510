/*
 * SPDX-License-Identifier: MIT
 * Xiaomi Redmi 9C (`angelica` / `M2006C3MG`, MediaTek Helio G35 `MT6765G`) EL1 boot shim.
 * Adapted from `open-mapple/mapple_loader/shim/mt6781.c` (MIT) and linked against our
 * `#![no_std]` Rust `libangelica_hw.a` (`angelica_toprgu_arm_fastboot_watchdog`).
 *
 * LK boots this as an arm64 Image at EL1, MMU off, x0 = DTB:
 *  1. Arms MT6765 TopRGU (`0x10007000`) 180-second hardware watchdog targeting fastboot
 *     (`NONRST_REG2` low nibble = `0x03`), so any early kernel hang recovers unattended.
 *  2. Verifies LK's `ft8006s_vdo_hdp_boe_helitai_drv` video-mode framebuffer (`0x7ec50000`,
 *     720x1600, stride 2944 bytes) from `/chosen/atag,videolfb`.
 *  3. Prints EL1, CPU, MMFR0 (4K granule check), TopRGU, and DTB diagnostics on screen
 *     before handing off the ramdisk payload to `loader_boot(dtb)`.
 */

#include <stdint.h>
#include "console.h"
#include "loader.h"

extern void angelica_toprgu_arm_fastboot_watchdog(volatile uint8_t *toprgu_virt, uint32_t seconds);
extern void angelica_toprgu_reboot(volatile uint8_t *toprgu_virt, int32_t to_fastboot);

#define TOPRGU_BASE_PHYS    0x10007000UL
#ifndef TOPRGU_AUTORESET_SEC
#define TOPRGU_AUTORESET_SEC 180U
#endif

/* MT6765 disp_ovl0@1400b000 + disp_mutex0@14001000: disable LK's overlay layers and per-pixel alpha
 * so XNU's `video_console` (which writes alpha 0x00 on 32-bpp unless patched) is never hidden. */
#define MT6765_DISP_MUTEX_EN  0x14001020UL
#define MT6765_DISP_MUTEX_RUN 0x14001024UL
#define MT6765_OVL0_BASE      0x1400b000UL
#define OVL_SRC_CON           0x02cUL
#define OVL_L_CON(n)          (0x030UL + 0x20UL * (n))
#define OVL_L_ADDR(n)         (0xf40UL + 0x20UL * (n))

#define FDT_BEGIN_NODE      1U
#define FDT_END_NODE        2U
#define FDT_PROP            3U
#define FDT_NOP             4U

#define rsr(r) ({ uint64_t _v; __asm__ volatile("mrs %0, " r : "=r"(_v)); _v; })

static inline uint32_t rd32(uintptr_t a) { return *(volatile uint32_t *)a; }
static inline void wr32(uintptr_t a, uint32_t v) { *(volatile uint32_t *)a = v; }

/* Clear per-pixel alpha (`aen` bit 8) on whichever OVL0 layer scans LK's `fb` and turn off LK's
 * secondary "Orange State" / "FASTBOOT" overlay layer so XNU owns the full 720x1600 screen. */
static uint32_t angelica_ovl0_opaque_single_layer(uint64_t fb)
{
    uint32_t src = rd32(MT6765_OVL0_BASE + OVL_SRC_CON);
    for (uint32_t l = 0; l < 4U; l++) {
        if (!(src & (1U << l)))
            continue;
        uint32_t addr = rd32(MT6765_OVL0_BASE + OVL_L_ADDR(l));
        if (addr >= (uint32_t)fb && addr < (uint32_t)(fb + 0x00fb0000UL)) {
            uint32_t con = rd32(MT6765_OVL0_BASE + OVL_L_CON(l));
            wr32(MT6765_OVL0_BASE + OVL_L_CON(l), con & ~(1U << 8));
            wr32(MT6765_OVL0_BASE + OVL_L_ADDR(l), (uint32_t)fb);
            wr32(MT6765_OVL0_BASE + OVL_SRC_CON, 1U << l);
            wr32(MT6765_DISP_MUTEX_EN, 1U);
            wr32(MT6765_DISP_MUTEX_RUN, 1U);
            return (l << 16) | (src & 0xfU);
        }
    }
    return src & 0xfU;
}

static const char *stage; /* set at runtime: zero absolute pointers in .data */

static void fail_screen(void)
{
#if defined(MAPPLE_RELEASE)
    con_clear(RED);
#endif
}

static void __attribute__((noreturn)) halt_or_fastboot_wait(void)
{
    /* TopRGU watchdog is already armed to reset into fastboot when timer expires */
    for (;;)
        __asm__ volatile("wfe");
}

void exc_handler(uint64_t slot, uint64_t *regs)
{
    uint32_t el = (uint32_t)(rsr("CurrentEL") >> 2);
    con_clear(BLUE);
    con_str("PANIC", "angelica shim exception (auto-fastboot armed)");
    con_hex2("SLOT/EL", "n=", (uint32_t)slot, "el=", el);
    con_hex("MPIDR", rsr("mpidr_el1"));
    con_str("STAGE", stage);
    con_hex("ESR", el == 2 ? rsr("esr_el2") : rsr("esr_el1"));
    con_hex("ELR", el == 2 ? rsr("elr_el2") : rsr("elr_el1"));
    con_hex("FAR", el == 2 ? rsr("far_el2") : rsr("far_el1"));
    con_hex("X30", regs[29]);
    halt_or_fastboot_wait();
}

void secondary_main(uint64_t idx)
{
    (void)idx;
    halt_or_fastboot_wait();
}

static uint32_t be32p(const uint8_t *p)
{
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}

static int streq(const char *a, const char *b)
{
    while (*a && *a == *b)
        a++, b++;
    return *a == *b;
}

/* Read `fb_base` (LE u64 at offset 0) from LK's `/chosen/atag,videolfb` property. */
static uint64_t videolfb_base(uintptr_t dtb)
{
    const uint8_t *fdt = (const uint8_t *)dtb;
    if (!dtb || be32p(fdt) != 0xd00dfeedU)
        return 0;
    const uint8_t *p = fdt + be32p(fdt + 8);
    const char *strings = (const char *)fdt + be32p(fdt + 12);
    const uint8_t *limit = fdt + be32p(fdt + 4);

    while (p < limit) {
        uint32_t tok = be32p(p);
        p += 4;
        if (tok == FDT_BEGIN_NODE) {
            while (*p)
                p++;
            p = (const uint8_t *)(((uintptr_t)p + 4) & ~3UL);
        } else if (tok == FDT_PROP) {
            uint32_t len = be32p(p);
            const uint8_t *val = p + 8;
            if (streq(strings + be32p(p + 4), "atag,videolfb") && len >= 8) {
                uint64_t v = 0;
                for (int i = 7; i >= 0; i--)
                    v = (v << 8) | val[i];
                return v;
            }
            p = (const uint8_t *)(((uintptr_t)val + len + 3) & ~3UL);
        } else if (tok != FDT_END_NODE && tok != FDT_NOP) {
            break;
        }
    }
    return 0;
}

void shim_main(uint64_t dtb)
{
    stage = "toprgu-watchdog";
    angelica_toprgu_arm_fastboot_watchdog(
        (volatile uint8_t *)TOPRGU_BASE_PHYS,
        TOPRGU_AUTORESET_SEC
    );

    stage = "framebuffer";
    uint64_t fb = videolfb_base(dtb);
    uint32_t ovl_info = 0;
    if (fb) {
        con_fb = (volatile uint32_t *)(uintptr_t)fb;
        ovl_info = angelica_ovl0_opaque_single_layer(fb);
    }

#if !defined(MAPPLE_RELEASE)
    con_clear(BLUE);
#endif
    con_str("SHIM", "ios-angelica (Redmi 9C / MT6765G)");
    con_hex2("EL/WDT", "el=", (uint32_t)(rsr("CurrentEL") >> 2), "wdt=", rd32(TOPRGU_BASE_PHYS));
    con_hex("MIDR", rsr("midr_el1"));
    con_hex("MMFR0", rsr("id_aa64mmfr0_el1"));
    con_hex("DTB", dtb);
    con_hex2("LK FB", "pa=", fb, "ovl=", ovl_info);

    if (fb != FB_BASE) {
        fail_screen();
        con_str("STOP", "LK framebuffer != 0x7ec50000; halting for TopRGU fastboot reset");
        halt_or_fastboot_wait();
    }
    con_skip();

    stage = "loader_boot";
    const char *why = loader_boot(dtb);
    fail_screen();
    con_str("LOADER", why);
    con_str("WAIT", "TopRGU will reboot to fastboot automatically");
    halt_or_fastboot_wait();
}
