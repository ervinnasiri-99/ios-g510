// SPDX-License-Identifier: MIT
//! Rust driver state machines for General Mobile GM 21 Plus (`G510`, MT6765G).
//! Cargo builds this as a `#![no_std]` staticlib for the loader; the same code
//! runs in host tests. A thin C shim owns the MMIO reads and writes.

#![cfg_attr(target_os = "none", no_std)]

use core::ptr::{read_volatile, write_volatile};

pub const MSDC0_BASE: u64 = 0x1123_0000;
pub const TOPRGU_BASE: u64 = 0x1000_7000;
pub const UART_BASE: u64 = 0x1102_0000;
pub const SECTOR_SIZE: u32 = 512;
pub const MAX_CHUNK_SECTORS: u32 = 64;
pub const MAX_TOUCHES: usize = 10;
pub const PANEL_W: u16 = 720;
pub const PANEL_H: u16 = 1600;

// --- TopRGU: same register map as angelica/dandelion, verified on MT6765 ---

const WDT_MODE: usize = 0x00;
const WDT_LENGTH: usize = 0x04;
const WDT_RESTART: usize = 0x08;
const WDT_SWRST: usize = 0x14;
const WDT_NONRST2: usize = 0x24;
const WDT_MODE_KEY: u32 = 0x2200_0000;
const WDT_MODE_ENABLE: u32 = 0x0001;
const WDT_MODE_EXTEN: u32 = 0x0004;
const WDT_LENGTH_KEY: u32 = 0x0008;
const WDT_RESTART_KEY: u32 = 0x1971;
const WDT_SWRST_KEY: u32 = 0x1209;
const BOOT_REASON_FASTBOOT: u32 = 0x03;

/// Arm the watchdog to fall back to fastboot if XNU hangs in early bring-up.
///
/// # Safety
/// `toprgu_virt` must map physical `0x10007000` (0x1000 bytes, Device-nGnRnE).
#[no_mangle]
pub unsafe extern "C" fn g510_toprgu_arm_fastboot_watchdog(toprgu_virt: *mut u8, seconds: u32) {
    if toprgu_virt.is_null() {
        return;
    }
    let clamped = seconds.clamp(5, 960);
    let nonrst2 = toprgu_virt.add(WDT_NONRST2) as *mut u32;
    write_volatile(nonrst2, (read_volatile(nonrst2) & !0x0F) | BOOT_REASON_FASTBOOT);

    let mode = toprgu_virt.add(WDT_MODE) as *mut u32;
    write_volatile(mode, WDT_MODE_KEY);
    let ticks = clamped.saturating_mul(64).min(0x07FF);
    write_volatile(
        toprgu_virt.add(WDT_LENGTH) as *mut u32,
        (ticks << 5) | WDT_LENGTH_KEY,
    );
    write_volatile(toprgu_virt.add(WDT_RESTART) as *mut u32, WDT_RESTART_KEY);
    write_volatile(
        mode,
        WDT_MODE_KEY | WDT_MODE_ENABLE | WDT_MODE_EXTEN,
    );
}

/// Reset through TopRGU. Non-zero `to_fastboot` leaves LK in fastboot.
///
/// # Safety
/// `toprgu_virt` must map physical `0x10007000`.
#[no_mangle]
pub unsafe extern "C" fn g510_toprgu_reboot(toprgu_virt: *mut u8, to_fastboot: i32) {
    if toprgu_virt.is_null() {
        return;
    }
    let nonrst2 = toprgu_virt.add(WDT_NONRST2) as *mut u32;
    let next = if to_fastboot != 0 {
        (read_volatile(nonrst2) & !0x0F) | BOOT_REASON_FASTBOOT
    } else {
        read_volatile(nonrst2) & !0x0F
    };
    write_volatile(nonrst2, next);
    write_volatile(toprgu_virt.add(WDT_SWRST) as *mut u32, WDT_SWRST_KEY);
}

// --- MSDC0 polled PIO: pure command construction and strict bounds ---

const CMD_RSPTYP_R1: u32 = 1 << 7;
const CMD_DTYPE_SINGLE: u32 = 1 << 11;
const CMD_DTYPE_MULTI: u32 = 2 << 11;
const CMD_RW_WRITE: u32 = 1 << 13;
const CMD_AUTOCMD12: u32 = 1 << 28;

/// Build the SDC_CMD word for CMD17 (single) or CMD18 (multi) PIO read.
/// Returns `None` for zero or oversized chunks.
pub fn msdc_read_command(count: u32) -> Option<u32> {
    if count == 0 || count > MAX_CHUNK_SECTORS {
        return None;
    }
    let dtype = if count > 1 {
        CMD_DTYPE_MULTI | CMD_AUTOCMD12
    } else {
        CMD_DTYPE_SINGLE
    };
    Some(17 | CMD_RSPTYP_R1 | dtype | (SECTOR_SIZE << 16))
}

/// Build the SDC_CMD word for CMD24 (single) or CMD25 (multi) PIO write.
/// Returns `None` for zero or oversized chunks.
pub fn msdc_write_command(count: u32) -> Option<u32> {
    if count == 0 || count > MAX_CHUNK_SECTORS {
        return None;
    }
    let dtype = if count > 1 {
        CMD_DTYPE_MULTI | CMD_AUTOCMD12
    } else {
        CMD_DTYPE_SINGLE
    };
    Some(24 | CMD_RSPTYP_R1 | CMD_RW_WRITE | dtype | (SECTOR_SIZE << 16))
}

/// True only when `[lba, lba + count)` sits completely inside the region.
/// Overflow returns false. Used to fence all writes to the early-log slice.
pub fn in_range(lba: u64, count: u32, first: u64, sectors: u64) -> bool {
    let end = match lba.checked_add(count as u64) {
        Some(v) => v,
        None => return false,
    };
    lba >= first && end <= first.saturating_add(sectors)
}

/// C ABI wrapper: zero means an invalid chunk size.
#[no_mangle]
pub extern "C" fn g510_msdc_read_command(count: u32) -> u32 {
    msdc_read_command(count).unwrap_or(0)
}

/// C ABI wrapper: zero means an invalid chunk size.
#[no_mangle]
pub extern "C" fn g510_msdc_write_command(count: u32) -> u32 {
    msdc_write_command(count).unwrap_or(0)
}

/// C ABI wrapper: non-zero only when the full range fits.
#[no_mangle]
pub extern "C" fn g510_in_range(lba: u64, count: u32, first: u64, sectors: u64) -> i32 {
    i32::from(in_range(lba, count, first, sectors))
}

/// LK framebuffer handoff. Both base candidates come from the shipped trees;
/// neither is guessed. The caller supplies the address and pitch observed on
/// OVL0, and this returns a validated descriptor or `None`.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct VideoBootInfo {
    pub base: u64,
    pub size: u64,
    pub width: u32,
    pub height: u32,
    pub stride: u32,
    pub layer: u8,
}

/// Pick the framebuffer only when the observed address lies inside one of the
/// measured reserved regions and the pitch matches the 720x1600 panel.
pub fn select_framebuffer(
    observed_base: u64,
    observed_stride: u32,
    candidates: &[(u64, u64)],
) -> Option<VideoBootInfo> {
    if observed_stride < (PANEL_W as u32) * 4 || observed_stride > 4096 {
        return None;
    }
    let (_base, region_size) = candidates.iter().copied().find(|(base, size)| {
        *size != 0 && observed_base >= *base && observed_base < base.saturating_add(*size)
    })?;
    let size = (observed_stride as u64) * (PANEL_H as u64);
    if size > region_size {
        return None;
    }
    Some(VideoBootInfo {
        base: observed_base,
        size,
        width: PANEL_W as u32,
        height: PANEL_H as u32,
        stride: observed_stride,
        layer: 0,
    })
}

/// FocalTech FTS touch report, 6 bytes per point after the TD_STATUS byte.
#[repr(C)]
#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
pub struct TouchPoint {
    pub id: u8,
    pub event: u8,
    pub x: u16,
    pub y: u16,
    pub pressure: u8,
    pub area: u8,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TouchFrame {
    pub count: u8,
    pub points: [TouchPoint; MAX_TOUCHES],
}

impl Default for TouchFrame {
    fn default() -> Self {
        Self {
            count: 0,
            points: [TouchPoint::default(); MAX_TOUCHES],
        }
    }
}

/// Decode a raw FTS register block starting at TD_STATUS (reg 0x02).
/// Returns 0 on a valid frame, -1 on a corrupt or truncated readout.
///
/// # Safety
/// `raw` must point to `len` readable bytes and `out` to a `TouchFrame`.
#[no_mangle]
pub unsafe extern "C" fn g510_fts_parse_frame(
    raw: *const u8,
    len: usize,
    out: *mut TouchFrame,
) -> i32 {
    if raw.is_null() || out.is_null() || len < 1 {
        return -1;
    }
    let buf = core::slice::from_raw_parts(raw, len);
    let count = (buf[0] & 0x0F) as usize;
    if count > MAX_TOUCHES || len < 1 + count * 6 {
        return -1;
    }

    let mut frame = TouchFrame::default();
    let mut valid = 0usize;
    for point in buf[1..].chunks_exact(6).take(count) {
        let event = (point[0] >> 6) & 0x03;
        if event == 0x03 {
            continue;
        }
        let id = (point[2] >> 4) & 0x0F;
        if id as usize >= MAX_TOUCHES {
            continue;
        }
        let x = (((point[0] & 0x0F) as u16) << 8) | point[1] as u16;
        let y = (((point[2] & 0x0F) as u16) << 8) | point[3] as u16;
        frame.points[valid] = TouchPoint {
            id,
            event,
            x: x.min(PANEL_W - 1),
            y: y.min(PANEL_H - 1),
            pressure: point[4],
            area: point[5] >> 4,
        };
        valid += 1;
    }
    frame.count = valid as u8;
    *out = frame;
    0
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
    fn read_command_encoding() {
        assert_eq!(msdc_read_command(0), None);
        assert_eq!(msdc_read_command(65), None);
        assert_eq!(
            msdc_read_command(1),
            Some(17 | CMD_RSPTYP_R1 | CMD_DTYPE_SINGLE | (SECTOR_SIZE << 16))
        );
        assert!(msdc_read_command(64).unwrap() & CMD_AUTOCMD12 != 0);
    }

    #[test]
    fn write_command_encoding() {
        assert_eq!(
            msdc_write_command(1),
            Some(24 | CMD_RSPTYP_R1 | CMD_RW_WRITE | CMD_DTYPE_SINGLE | (SECTOR_SIZE << 16))
        );
        assert_eq!(msdc_write_command(0), None);
    }

    #[test]
    fn log_fence_rejects_out_of_range() {
        assert!(in_range(0x100, 8, 0x100, 64));
        assert!(in_range(0x13F, 1, 0x100, 64));
        assert!(!in_range(0x140, 1, 0x100, 64));
        assert!(!in_range(u64::MAX, 2, 0, u64::MAX));
    }

    #[test]
    fn framebuffer_candidates_are_validated() {
        let candidates = [(0x7e25_0000u64, 0x00fb_0000u64), (0x5e60_5000, 0x017b_b000)];
        let ok = select_framebuffer(0x7e25_0000, 2944, &candidates).unwrap();
        assert_eq!(ok.size, 2944 * 1600);
        assert_eq!(ok.width, 720);
        assert!(select_framebuffer(0x5e60_5000, 2944, &candidates).is_some());
        assert!(select_framebuffer(0x1234_0000, 2944, &candidates).is_none());
        assert!(select_framebuffer(0x7e25_0000, 1024, &candidates).is_none());
    }

    #[test]
    fn fts_frame_two_points() {
        let pkt: [u8; 13] = [
            0x02,
            0x01, 0x68, 0x03, 0x20, 0x40, 0x20,
            0x82, 0xCF, 0x16, 0x3F, 0x55, 0x30,
        ];
        let mut frame = TouchFrame::default();
        let rc = unsafe { g510_fts_parse_frame(pkt.as_ptr(), pkt.len(), &mut frame) };
        assert_eq!(rc, 0);
        assert_eq!(frame.count, 2);
        assert_eq!(frame.points[0].x, 360);
        assert_eq!(frame.points[0].y, 800);
        assert_eq!(frame.points[1].id, 1);
        assert_eq!(frame.points[1].x, 719);
        assert_eq!(frame.points[1].y, 1599);
    }
}
