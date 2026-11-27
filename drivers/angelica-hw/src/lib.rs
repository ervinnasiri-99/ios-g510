// SPDX-License-Identifier: MIT
//! `#![cfg_attr(target_os = "none", no_std)]` Rust driver state machines and hardware helpers for Xiaomi Redmi 9C (`angelica`).
//! Exposed via thin C-ABI entry points (`include/angelica_hw.h`) for `mtkloader` and XNU/IOKit shims.

#![cfg_attr(target_os = "none", no_std)]

use core::ptr::{read_volatile, write_volatile};

// --- 1. MT6765 TopRGU Hardware Reset & Failsafe Bootloader Watchdog ---
// PSCI SYSTEM_RESET does not reset MT6765 cleanly; writing TopRGU (`0x10007000`)
// is verified on `blossom` boards (`licg89/UniXNU-dandelion`).

const WDT_MODE_OFFSET: usize = 0x00;
const WDT_LENGTH_OFFSET: usize = 0x04;
const WDT_RESTART_OFFSET: usize = 0x08;
const WDT_SWRST_OFFSET: usize = 0x14;
const WDT_NONRST2_OFFSET: usize = 0x24;

const WDT_MODE_KEY: u32 = 0x2200_0000;
const WDT_MODE_ENABLE: u32 = 0x0001;
const WDT_MODE_EXTEN: u32 = 0x0004;
const WDT_MODE_IRQ_DIS: u32 = 0x0000; // direct reset rather than IRQ
const WDT_LENGTH_KEY: u32 = 0x0008;
const WDT_RESTART_KEY: u32 = 0x1971;
const WDT_SWRST_KEY: u32 = 0x1209;
const BOOT_REASON_FASTBOOT: u32 = 0x03;

/// Arm MT6765 TopRGU hardware watchdog to automatically reboot into fastboot/bootloader
/// after `seconds` (clamped 5..=960) if XNU hangs during early bring-up.
///
/// # Safety
/// `toprgu_virt` must map physical `0x10007000` (`0x1000` bytes, Device-nGnRnE).
#[no_mangle]
pub unsafe extern "C" fn angelica_toprgu_arm_fastboot_watchdog(
    toprgu_virt: *mut u8,
    seconds: u32,
) {
    if toprgu_virt.is_null() {
        return;
    }
    let clamped = seconds.clamp(5, 960);
    // Mark boot target nibble = 0x3 (fastboot) in NONRST_REG2 so LK stops in fastboot on timeout
    let nonrst2 = toprgu_virt.add(WDT_NONRST2_OFFSET) as *mut u32;
    let cur = read_volatile(nonrst2);
    write_volatile(nonrst2, (cur & !0x0F) | BOOT_REASON_FASTBOOT);

    // Disable WDT before reprogramming timeout
    let mode_reg = toprgu_virt.add(WDT_MODE_OFFSET) as *mut u32;
    write_volatile(mode_reg, WDT_MODE_KEY);

    // 1 tick = ~15.6 ms (512 / 32768 Hz) => ticks = seconds * 64; field sits in bits [15:5]
    let ticks = (clamped.saturating_mul(64)).min(0x07FF);
    let len_reg = toprgu_virt.add(WDT_LENGTH_OFFSET) as *mut u32;
    write_volatile(len_reg, (ticks << 5) | WDT_LENGTH_KEY);

    // Kick counter & enable hardware reset mode
    let restart_reg = toprgu_virt.add(WDT_RESTART_OFFSET) as *mut u32;
    write_volatile(restart_reg, WDT_RESTART_KEY);
    write_volatile(
        mode_reg,
        WDT_MODE_KEY | WDT_MODE_ENABLE | WDT_MODE_EXTEN | WDT_MODE_IRQ_DIS,
    );
}

/// Immediately reset MT6765 via TopRGU (`to_fastboot != 0` enters fastboot; `0` normal reboot).
///
/// # Safety
/// `toprgu_virt` must map physical `0x10007000`.
#[no_mangle]
pub unsafe extern "C" fn angelica_toprgu_reboot(toprgu_virt: *mut u8, to_fastboot: i32) {
    if toprgu_virt.is_null() {
        return;
    }
    let nonrst2 = toprgu_virt.add(WDT_NONRST2_OFFSET) as *mut u32;
    let cur = read_volatile(nonrst2);
    let next = if to_fastboot != 0 {
        (cur & !0x0F) | BOOT_REASON_FASTBOOT
    } else {
        cur & !0x0F
    };
    write_volatile(nonrst2, next);

    let swrst = toprgu_virt.add(WDT_SWRST_OFFSET) as *mut u32;
    write_volatile(swrst, WDT_SWRST_KEY);
}

// --- 2. FocalTech FT8632 (`IC ID 0x8632`) SPI Multitouch Report Decoder ---
// Panel resolution verified on M2006C3MG: 720 x 1600, max 10 points.

pub const ANGELICA_MAX_TOUCHES: usize = 10;
pub const ANGELICA_PANEL_W: u16 = 720;
pub const ANGELICA_PANEL_H: u16 = 1600;

#[repr(C)]
#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
pub struct AngelicaTouchPoint {
    pub id: u8,
    pub event: u8, // 0 = down, 1 = up, 2 = contact/move
    pub x: u16,
    pub y: u16,
    pub area: u8,
    pub pressure: u8,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AngelicaTouchFrame {
    pub count: u8,
    pub points: [AngelicaTouchPoint; ANGELICA_MAX_TOUCHES],
}

impl Default for AngelicaTouchFrame {
    fn default() -> Self {
        Self {
            count: 0,
            points: [AngelicaTouchPoint::default(); ANGELICA_MAX_TOUCHES],
        }
    }
}

/// Parse a raw FocalTech FT8632 touch register readout starting at reg `0x01` (or `0x02` count byte).
/// Buffer layout (`reg 0x02..`): byte[0] = TD_STATUS (low nibble = touch count 0..=10),
/// followed by 6 bytes per touch point: `[XH, XL, YH, YL, WEIGHT, MISC]`.
/// Returns `0` on valid frame (`out` populated), `-1` on invalid/corrupt SPI readout.
///
/// # Safety
/// `raw` must point to at least `len` readable bytes; `out` must be a valid pointer.
#[no_mangle]
pub unsafe extern "C" fn angelica_ft8632_parse_frame(
    raw: *const u8,
    len: usize,
    out: *mut AngelicaTouchFrame,
) -> i32 {
    if raw.is_null() || out.is_null() || len < 1 {
        return -1;
    }
    let buf = core::slice::from_raw_parts(raw, len);
    let raw_count = buf[0] & 0x0F;
    if raw_count as usize > ANGELICA_MAX_TOUCHES {
        return -1; // 0x0F from floating SPI MISO during reset -> ignore cleanly
    }
    let count = raw_count as usize;
    if len < 1 + count * 6 {
        return -1;
    }

    let mut frame = AngelicaTouchFrame::default();
    let mut valid_out = 0usize;

    for i in 0..count {
        let p = &buf[1 + i * 6..1 + (i + 1) * 6];
        let event = (p[0] >> 6) & 0x03;
        if event == 0x03 {
            continue; // reserved / no-event slot
        }
        let id = (p[2] >> 4) & 0x0F;
        if id as usize >= ANGELICA_MAX_TOUCHES {
            continue;
        }
        let raw_x = (((p[0] & 0x0F) as u16) << 8) | (p[1] as u16);
        let raw_y = (((p[2] & 0x0F) as u16) << 8) | (p[3] as u16);
        let x = raw_x.min(ANGELICA_PANEL_W.saturating_sub(1));
        let y = raw_y.min(ANGELICA_PANEL_H.saturating_sub(1));

        frame.points[valid_out] = AngelicaTouchPoint {
            id,
            event,
            x,
            y,
            pressure: p[4],
            area: p[5] >> 4,
        };
        valid_out += 1;
    }

    frame.count = valid_out as u8;
    *out = frame;
    0
}

// --- 3. VideoToolbox Paravirtualization HEVC `hvcC` SPS Emulation-Prevention Helper ---
// Prevents `white-widgets` (`CMPhotoCompressionSessionAddImage` -12900) when building `hvcC`
// profile/tier/level bytes from hardware SPS NALUs containing `00 00 03` RBSP sequences
// (per `akshaynexus/OneiOS` `kernel/patches/oneios-hosted/codec/README.md`).

/// Extract 12 RBSP profile_tier_level bytes from an HEVC SPS NAL unit (starting after 2-byte NAL header + 1-byte sps_hdr),
/// stripping H.265 `0x00 0x00 0x03` emulation prevention bytes so `general_level_idc` is never shifted to 0.
#[no_mangle]
pub unsafe extern "C" fn angelica_hevc_extract_ptl12(
    sps_nalu: *const u8,
    sps_len: usize,
    out_ptl12: *mut u8,
) -> i32 {
    if sps_nalu.is_null() || out_ptl12.is_null() || sps_len < 15 {
        return -1;
    }
    let src = core::slice::from_raw_parts(sps_nalu, sps_len);
    let dst = core::slice::from_raw_parts_mut(out_ptl12, 12);

    // Skip 2-byte HEVC NAL header + 1-byte video_parameter_set_id/max_sub_layers_minus1
    let mut i = 3usize;
    let mut written = 0usize;
    let mut zeros = 0u8;

    while i < src.len() && written < 12 {
        let b = src[i];
        i += 1;
        if zeros >= 2 && b == 0x03 {
            zeros = 0;
            continue; // skip RBSP emulation-prevention byte
        }
        if b == 0x00 {
            zeros = zeros.saturating_add(1);
        } else {
            zeros = 0;
        }
        dst[written] = b;
        written += 1;
    }

    if written == 12 { 0 } else { -1 }
}

#[cfg(all(not(test), target_os = "none"))]
#[panic_handler]
fn panic(_info: &core::panic::PanicInfo) -> ! {
    loop {
        core::hint::spin_loop();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_ft8632_two_finger_touch() {
        // 2 touches: slot 0 down at (360, 800), slot 1 move at (719, 1599)
        let pkt: [u8; 13] = [
            0x02, // count = 2
            0x01, 0x68, 0x03, 0x20, 0x40, 0x20, // ev=0, x=0x168(360), id=0, y=0x320(800)
            0x82, 0xCF, 0x16, 0x3F, 0x55, 0x30, // ev=2, x=0x2CF(719), id=1, y=0x63F(1599)
        ];
        let mut frame = AngelicaTouchFrame::default();
        let rc = unsafe { angelica_ft8632_parse_frame(pkt.as_ptr(), pkt.len(), &mut frame) };
        assert_eq!(rc, 0);
        assert_eq!(frame.count, 2);
        assert_eq!(frame.points[0].x, 360);
        assert_eq!(frame.points[0].y, 800);
        assert_eq!(frame.points[1].id, 1);
        assert_eq!(frame.points[1].event, 2);
        assert_eq!(frame.points[1].x, 719);
        assert_eq!(frame.points[1].y, 1599);
    }

    #[test]
    fn strips_hevc_emulation_prevention_bytes() {
        // NAL header (42 01) + sps byte (01) + Main profile PTL with `00 00 03 00` sequences
        let sps: [u8; 18] = [
            0x42, 0x01, 0x01, // 3-byte prefix
            0x01, 0x60, 0x00, 0x00, 0x03, 0x00, 0x90, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03, 0x00, 0x78,
        ];
        let mut out = [0u8; 12];
        let rc = unsafe { angelica_hevc_extract_ptl12(sps.as_ptr(), sps.len(), out.as_mut_ptr()) };
        assert_eq!(rc, 0);
        assert_eq!(
            out,
            [0x01, 0x60, 0x00, 0x00, 0x00, 0x90, 0x00, 0x00, 0x00, 0x00, 0x00, 0x78]
        );
    }
}
