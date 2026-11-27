/*
 * SPDX-License-Identifier: MIT
 * Thin C/C++ shim header for `drivers/angelica-hw` (`libangelica_hw.a`).
 */

#ifndef _ANGELICA_HW_H_
#define _ANGELICA_HW_H_

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define ANGELICA_MAX_TOUCHES 10

typedef struct {
    uint8_t  id;
    uint8_t  event; /* 0 = down, 1 = up, 2 = move */
    uint16_t x;
    uint16_t y;
    uint8_t  area;
    uint8_t  pressure;
} AngelicaTouchPoint;

typedef struct {
    uint8_t            count;
    AngelicaTouchPoint points[ANGELICA_MAX_TOUCHES];
} AngelicaTouchFrame;

void angelica_toprgu_arm_fastboot_watchdog(volatile uint8_t *toprgu_virt, uint32_t seconds);
void angelica_toprgu_reboot(volatile uint8_t *toprgu_virt, int32_t to_fastboot);

int32_t angelica_ft8632_parse_frame(
    const uint8_t *raw,
    size_t len,
    AngelicaTouchFrame *out
);

int32_t angelica_hevc_extract_ptl12(
    const uint8_t *sps_nalu,
    size_t sps_len,
    uint8_t *out_ptl12
);

#ifdef __cplusplus
}
#endif

#endif /* _ANGELICA_HW_H_ */
