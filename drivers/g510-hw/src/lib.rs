// SPDX-License-Identifier: MIT
//! `#![no_std]` Rust driver state machines and bootlog wire format for
//! General Mobile GM 21 Plus (`G510`, MediaTek MT6765G).
//!
//! Built as a staticlib for the loader/kernel C shims and tested natively on the host:
//! - TopRGU (`0x10007000`) watchdog & reset
//! - MSDC0 (`0x11230000`) PIO command words & strict `flashinfo` LBA fence (`0x7334000 + 0x8000`)
//! - LK `atag,videolfb` (`0x7e250000`, `720x1600`, `stride = 2944` DSI video-mode) validation
//! - Novatek `NT36525` (`NVT-ts` on `spi1.0` @ `0x1100a000`) 10-finger packet decoder
//! - CellWise `CW2015` (`I2C0 0x62`) fuel-gauge register decoder
//! - `NEGRBLOG` / `NEGRBOOT` (`0367-negroni-bootlog` compatible) superblock & slot header builders
//!   so unmodified `op10tool bootlog --file` decodes G510 `flashinfo` dumps out of the box.

#![cfg_attr(target_os = "none", no_std)]

use core::ptr::{read_volatile, write_volatile};

pub const MSDC0_BASE: u64 = 0x1123_0000;
pub const TOPRGU_BASE: u64 = 0x1000_7000;
pub const SPI1_BASE: u64 = 0x1100_a000;
pub const MUSB_BASE: u64 = 0x1120_0000;
pub const UART_BASE: u64 = 0x1102_0000;
pub const FB_BASE: u64 = 0x7e25_0000;
pub const FB_SIZE: u64 = 0x00fb_0000;
pub const RAMOOPS_BASE: u64 = 0x47c9_0000;
pub const RAMOOPS_SIZE: u64 = 0x000e_0000;
pub const XNU_PHYS_BASE: u64 = 0xc000_0000;
pub const XNU_PHYS_SIZE: u64 = 0x6700_0000;
pub const FLASHINFO_FIRST_LBA: u64 = 0x0733_4000;
pub const FLASHINFO_SECTORS: u64 = 0x0000_8000;

pub const SECTOR_SIZE: u32 = 512;
pub const MAX_CHUNK_SECTORS: u32 = 64;
pub const MAX_TOUCHES: usize = 10;
pub const PANEL_W: u16 = 720;
pub const PANEL_H: u16 = 1600;

// --- TopRGU: same register map as angelica/dandelion, verified on MT6765G ---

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

/// Arm the watchdog to fall back cleanly if XNU hangs in early bring-up.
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

/// Reset through TopRGU. Non-zero `to_fastboot` leaves LK in fastboot; zero boots active slot (`_a`).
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

pub fn in_range(lba: u64, count: u32, first: u64, sectors: u64) -> bool {
    if count == 0 || sectors == 0 {
        return false;
    }
    let end = match lba.checked_add(count as u64) {
        Some(v) => v,
        None => return false,
    };
    lba >= first && end <= first.saturating_add(sectors)
}

#[no_mangle]
pub extern "C" fn g510_msdc_read_command(count: u32) -> u32 {
    msdc_read_command(count).unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn g510_msdc_write_command(count: u32) -> u32 {
    msdc_write_command(count).unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn g510_in_range(lba: u64, count: u32, first: u64, sectors: u64) -> i32 {
    i32::from(in_range(lba, count, first, sectors))
}

// --- LK DSI video-mode framebuffer descriptor ---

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

// --- Touch: Novatek NT36525 (NVT-ts on spi1.0 @ 0x1100a000) + legacy FTS ---

pub const TOUCH_EVENT_DOWN: u8 = 1;
pub const TOUCH_EVENT_MOVE: u8 = 2;
pub const TOUCH_EVENT_UP: u8 = 3;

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

/// Decode a Novatek NT36525 SPI point buffer (`60`+ bytes: 10 slots × 6 bytes).
/// Hardware packet layout per 6-byte slot `p`:
/// - `p[0] & 0x07`: status (`1` = enter/down, `2` = moving, `3` = leave/up; `0`/`7` = empty)
/// - `(p[0] >> 3) & 0x1F`: 1-based finger ID (`1..=MAX_TOUCHES`)
/// - `x = ((p[1] as u16) << 4) | ((p[3] >> 4) as u16)`
/// - `y = ((p[2] as u16) << 4) | ((p[3] & 0x0F) as u16)`
/// - `area = p[4]`, `pressure = p[5]`
pub fn nvt_parse_slice(buf: &[u8]) -> Option<TouchFrame> {
    let raw = buf.get(..MAX_TOUCHES * 6)?;
    // Reject an all-0xFF bus-floating SPI readout.
    if raw.iter().all(|&b| b == 0xFF) {
        return None;
    }
    let mut frame = TouchFrame::default();
    let mut valid = 0usize;
    for slot in raw.chunks_exact(6) {
        let (&b0, &b1, &b2, &b3, &b4, &b5) = (
            slot.first()?,
            slot.get(1)?,
            slot.get(2)?,
            slot.get(3)?,
            slot.get(4)?,
            slot.get(5)?,
        );
        let status = b0 & 0x07;
        if status != TOUCH_EVENT_DOWN && status != TOUCH_EVENT_MOVE && status != TOUCH_EVENT_UP {
            continue;
        }
        let raw_id = (b0 >> 3) & 0x1F;
        if raw_id == 0 || (raw_id as usize) > MAX_TOUCHES {
            continue;
        }
        let x = (((b1 as u16) << 4) | ((b3 >> 4) as u16)).min(PANEL_W - 1);
        let y = (((b2 as u16) << 4) | ((b3 & 0x0F) as u16)).min(PANEL_H - 1);
        let pressure = if status == TOUCH_EVENT_UP {
            0
        } else {
            b5.max(1)
        };
        if let Some(dst) = frame.points.get_mut(valid) {
            *dst = TouchPoint {
                id: raw_id - 1,
                event: status,
                x,
                y,
                pressure,
                area: b4,
            };
            valid += 1;
        }
    }
    frame.count = valid as u8;
    Some(frame)
}

/// C ABI wrapper for Novatek NT36525 SPI point report decoding.
///
/// # Safety
/// `raw` must point to `len` readable bytes (`>= 60`) and `out` to a writable `TouchFrame`.
#[no_mangle]
pub unsafe extern "C" fn g510_nvt_parse_frame(
    raw: *const u8,
    len: usize,
    out: *mut TouchFrame,
) -> i32 {
    if raw.is_null() || out.is_null() {
        return -1;
    }
    let buf = core::slice::from_raw_parts(raw, len);
    match nvt_parse_slice(buf) {
        Some(f) => {
            *out = f;
            0
        }
        None => -1,
    }
}

/// Legacy FocalTech FTS parser kept for unit-test/shim compatibility.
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
    let Some(&b0) = buf.first() else {
        return -1;
    };
    let count = (b0 & 0x0F) as usize;
    let Some(points_end) = count.checked_mul(6).and_then(|n| n.checked_add(1)) else {
        return -1;
    };
    if count > MAX_TOUCHES || len < points_end {
        return -1;
    }
    let Some(rest) = buf.get(1..) else {
        return -1;
    };
    let mut frame = TouchFrame::default();
    let mut valid = 0usize;
    for point in rest.chunks_exact(6).take(count) {
        let (Some(&p0), Some(&p1), Some(&p2), Some(&p3), Some(&p4), Some(&p5)) = (
            point.first(),
            point.get(1),
            point.get(2),
            point.get(3),
            point.get(4),
            point.get(5),
        ) else {
            continue;
        };
        let event = (p0 >> 6) & 0x03;
        if event == 0x03 {
            continue;
        }
        let id = (p2 >> 4) & 0x0F;
        if id as usize >= MAX_TOUCHES {
            continue;
        }
        let x = (((p0 & 0x0F) as u16) << 8) | p1 as u16;
        let y = (((p2 & 0x0F) as u16) << 8) | p3 as u16;
        if let Some(dst) = frame.points.get_mut(valid) {
            *dst = TouchPoint {
                id,
                event,
                x: x.min(PANEL_W - 1),
                y: y.min(PANEL_H - 1),
                pressure: p4,
                area: p5 >> 4,
            };
            valid += 1;
        }
    }
    frame.count = valid as u8;
    *out = frame;
    0
}

// --- CellWise CW2015 I2C0 (0x62) Fuel Gauge ---

#[repr(C)]
#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
pub struct BatteryReading {
    pub voltage_mv: u16,
    pub soc_percent: u8,
    pub soc_frac_256: u8,
    pub asleep: u8,
}

/// Decode CW2015 registers `0x02..=0x0A` (9 bytes: VCELL_H, VCELL_L, SOC_H, SOC_L, ..., MODE).
/// VCELL is a 14-bit big-endian value with `305 uV` LSB (`adc * 305 / 1000` mV).
pub fn cw2015_decode_regs(regs: &[u8]) -> Option<BatteryReading> {
    let r0 = *regs.first()?;
    let r1 = *regs.get(1)?;
    let r2 = *regs.get(2)?;
    let r3 = *regs.get(3)?;
    let r8 = *regs.get(8)?;
    let adc_14 = (((r0 & 0x3F) as u32) << 8) | (r1 as u32);
    if adc_14 == 0 {
        return None;
    }
    let voltage_mv = ((adc_14 * 305 + 500) / 1000) as u16;
    let soc_percent = r2.min(100);
    let soc_frac_256 = r3;
    let asleep = u8::from((r8 & 0xC0) == 0xC0);
    Some(BatteryReading {
        voltage_mv,
        soc_percent,
        soc_frac_256,
        asleep,
    })
}

/// # Safety
/// `regs_02_to_0a` must point to at least 9 bytes and `out` to `BatteryReading`.
#[no_mangle]
pub unsafe extern "C" fn g510_cw2015_decode(
    regs_02_to_0a: *const u8,
    len: usize,
    out: *mut BatteryReading,
) -> i32 {
    if regs_02_to_0a.is_null() || out.is_null() {
        return -1;
    }
    let regs = core::slice::from_raw_parts(regs_02_to_0a, len);
    match cw2015_decode_regs(regs) {
        Some(r) => {
            *out = r;
            0
        }
        None => -1,
    }
}

// --- NEGRBLOG / NEGRBOOT (0367-negroni-bootlog compatible) persistent disk log core ---

pub const NBL_BLOCK: usize = 4096;
pub const NBL_SUPER_SLOTS: u32 = 8;
pub const NBL_ACTIVE_FLASHINFO_SLOTS: u32 = 3; // 1 + 3*1025 = 3076 blocks (12.02 MiB <= 16 MiB flashinfo)
pub const NBL_SLOT_BLOCKS: u32 = 1025;
pub const NBL_AREA_BLOCKS: u32 = 9216;
pub const NBL_RING_BYTES: u32 = 4 << 20;
pub const NBL_FROM_END: u32 = 28673;
pub const NBL_SLOT_HEADER_LEN: usize = 1932;

/// IEEE 802.3 CRC-32 matching `nbl_core_crc32` and `crc32fast`.
pub fn nbl_crc32(buf: &[u8]) -> u32 {
    let mut c = 0xFFFF_FFFFu32;
    for &b in buf {
        c ^= b as u32;
        for _ in 0..8 {
            let mask = (c & 1).wrapping_neg();
            c = (c >> 1) ^ (0xEDB8_8320u32 & mask);
        }
    }
    !c
}

#[no_mangle]
pub unsafe extern "C" fn g510_crc32(buf: *const u8, len: usize) -> u32 {
    if buf.is_null() {
        return 0;
    }
    nbl_crc32(core::slice::from_raw_parts(buf, len))
}

fn write_bytes_at(dst: &mut [u8], off: usize, src: &[u8]) {
    if let Some(end) = off.checked_add(src.len()) {
        if let Some(slot) = dst.get_mut(off..end) {
            for (d, s) in slot.iter_mut().zip(src.iter()) {
                *d = *s;
            }
        }
    }
}

/// Fill a 4096-byte `NEGRBLOG` superblock identical to `op10tool::bootlog::superblock()`.
pub fn build_negrblog_superblock(out: &mut [u8; NBL_BLOCK]) {
    out.fill(0);
    write_bytes_at(out, 0, b"NEGRBLOG");
    let fields = [
        1u32,
        NBL_SUPER_SLOTS,
        NBL_SLOT_BLOCKS,
        NBL_AREA_BLOCKS,
        NBL_RING_BYTES,
        NBL_FROM_END,
    ];
    for (i, v) in fields.iter().enumerate() {
        write_bytes_at(out, 8 + 4 * i, &v.to_le_bytes());
    }
    let crc = out.get(..32).map(nbl_crc32).unwrap_or(0);
    write_bytes_at(out, 32, &crc.to_le_bytes());
}

#[no_mangle]
pub unsafe extern "C" fn g510_bootlog_build_superblock(out_4096: *mut u8) {
    if out_4096.is_null() {
        return;
    }
    let arr = &mut *(out_4096 as *mut [u8; NBL_BLOCK]);
    build_negrblog_superblock(arr);
}

/// Compute the 512-byte starting LBA of `slot_index` (`0..3` in 16 MiB `flashinfo`).
/// Block `0` (`8` sectors) is the superblock; slot `i` starts at 4K-block `1 + i * 1025`.
#[no_mangle]
pub extern "C" fn g510_bootlog_slot_lba(area_first_lba: u64, slot_index: u32) -> u64 {
    let idx = slot_index % NBL_ACTIVE_FLASHINFO_SLOTS;
    let block_4k = 1u64 + (idx as u64) * (NBL_SLOT_BLOCKS as u64);
    area_first_lba + block_4k * 8
}

fn copy_cstr_field(dst: &mut [u8], off: usize, max_field: usize, src: &[u8]) {
    let Some(end) = off.checked_add(max_field) else {
        return;
    };
    let Some(field) = dst.get_mut(off..end) else {
        return;
    };
    let Some(max_copy) = field.len().checked_sub(1) else {
        return;
    };
    let nul_pos = src.iter().position(|&c| c == 0).unwrap_or(src.len());
    let n = nul_pos.min(max_copy);
    if let (Some(df), Some(sf)) = (field.get_mut(..n), src.get(..n)) {
        for (d, s) in df.iter_mut().zip(sf.iter()) {
            *d = *s;
        }
    }
    if let Some(term) = field.get_mut(n) {
        *term = 0;
    }
}

/// Build a 4096-byte `NEGRBOOT` slot header (`SLOT_LEN = 1932`, CRC-32 at `1928..1932`)
/// matching `op10tool::bootlog::parse_slot`.
pub fn build_negrboot_slot_header(
    out: &mut [u8; NBL_BLOCK],
    boot_counter: u64,
    state: u32,
    flags: u32,
    total_bytes: u64,
    flush_seq: u64,
    last_up_ms: u64,
    kversion: &[u8],
    bootargs: &[u8],
    pon_summary: &[u8],
    end_reason: &[u8],
) {
    out.fill(0);
    write_bytes_at(out, 0, b"NEGRBOOT");
    write_bytes_at(out, 8, &1u32.to_le_bytes());
    write_bytes_at(out, 12, &(NBL_SLOT_HEADER_LEN as u32).to_le_bytes());
    write_bytes_at(out, 16, &boot_counter.to_le_bytes());
    write_bytes_at(out, 24, &state.to_le_bytes());
    write_bytes_at(out, 28, &flags.to_le_bytes());
    write_bytes_at(out, 32, &NBL_RING_BYTES.to_le_bytes());
    write_bytes_at(out, 36, &1u32.to_le_bytes());
    write_bytes_at(out, 40, &total_bytes.to_le_bytes());
    write_bytes_at(out, 48, &flush_seq.to_le_bytes());
    write_bytes_at(out, 72, &last_up_ms.to_le_bytes());
    if state >= 2 {
        write_bytes_at(out, 88, &last_up_ms.to_le_bytes());
    }
    copy_cstr_field(out, 96, 40, b"G510-MT6765G-OPENMAPPLE");
    copy_cstr_field(out, 136, 256, kversion);
    copy_cstr_field(out, 392, 1024, bootargs);
    copy_cstr_field(out, 1416, 256, pon_summary);
    copy_cstr_field(out, 1672, 256, end_reason);
    let crc = out.get(..NBL_SLOT_HEADER_LEN - 4).map(nbl_crc32).unwrap_or(0);
    write_bytes_at(out, NBL_SLOT_HEADER_LEN - 4, &crc.to_le_bytes());
}

unsafe fn cstr_bytes<'a>(p: *const i8, max: usize) -> &'a [u8] {
    if p.is_null() {
        return &[];
    }
    let raw = core::slice::from_raw_parts(p as *const u8, max);
    let n = raw.iter().position(|&b| b == 0).unwrap_or(max);
    raw.get(..n).unwrap_or(raw)
}

#[no_mangle]
pub unsafe extern "C" fn g510_bootlog_build_slot_header(
    out_4096: *mut u8,
    boot_counter: u64,
    state: u32,
    flags: u32,
    total_bytes: u64,
    flush_seq: u64,
    last_up_ms: u64,
    kversion: *const i8,
    bootargs: *const i8,
    pon_summary: *const i8,
    end_reason: *const i8,
) -> i32 {
    if out_4096.is_null() {
        return -1;
    }
    let arr = &mut *(out_4096 as *mut [u8; NBL_BLOCK]);
    build_negrboot_slot_header(
        arr,
        boot_counter,
        state,
        flags,
        total_bytes,
        flush_seq,
        last_up_ms,
        cstr_bytes(kversion, 255),
        cstr_bytes(bootargs, 1023),
        cstr_bytes(pon_summary, 255),
        cstr_bytes(end_reason, 255),
    );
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
    fn read_and_write_command_encoding() {
        assert_eq!(msdc_read_command(0), None);
        assert_eq!(msdc_read_command(65), None);
        assert_eq!(
            msdc_read_command(1),
            Some(17 | CMD_RSPTYP_R1 | CMD_DTYPE_SINGLE | (SECTOR_SIZE << 16))
        );
        assert!(msdc_read_command(64).unwrap() & CMD_AUTOCMD12 != 0);
        assert_eq!(
            msdc_write_command(1),
            Some(24 | CMD_RSPTYP_R1 | CMD_RW_WRITE | CMD_DTYPE_SINGLE | (SECTOR_SIZE << 16))
        );
    }

    #[test]
    fn flashinfo_fence_protects_super_and_userdata() {
        // Real flashinfo on G510: LBA 0x7334000, 0x8000 sectors.
        assert!(in_range(FLASHINFO_FIRST_LBA, 8, FLASHINFO_FIRST_LBA, FLASHINFO_SECTORS));
        // Old buggy scatter LBA 0x7fff80 (inside super!) MUST be rejected.
        assert!(!in_range(0x007f_ff80, 1, FLASHINFO_FIRST_LBA, FLASHINFO_SECTORS));
        // userdata LBA 10,125,312 MUST be rejected by flashinfo fence.
        assert!(!in_range(10_125_312, 1, FLASHINFO_FIRST_LBA, FLASHINFO_SECTORS));
    }

    #[test]
    fn live_g510_framebuffer_validated() {
        let candidates = [(FB_BASE, FB_SIZE)];
        let ok = select_framebuffer(0x7e25_0000, 2944, &candidates).unwrap();
        assert_eq!(ok.size, 2944 * 1600);
        assert_eq!(ok.width, 720);
        assert_eq!(ok.height, 1600);
    }

    #[test]
    fn novatek_nt36525_spi_two_touches_and_release() {
        let mut pkt = [0u8; 60];
        // Slot 0: id=1 ((1<<3)|1 = 0x09, down), x=360 (0x168), y=800 (0x320), area=6, pressure=80
        pkt[0] = (1 << 3) | TOUCH_EVENT_DOWN;
        pkt[1] = 0x16;
        pkt[2] = 0x32;
        pkt[3] = 0x80;
        pkt[4] = 6;
        pkt[5] = 80;
        // Slot 1: id=2 ((2<<3)|3 = 0x13, up), x=719 (0x2CF), y=1599 (0x63F)
        pkt[6] = (2 << 3) | TOUCH_EVENT_UP;
        pkt[7] = 0x2C;
        pkt[8] = 0x63;
        pkt[9] = 0xFF;
        pkt[10] = 4;
        pkt[11] = 50;

        let frame = nvt_parse_slice(&pkt).unwrap();
        assert_eq!(frame.count, 2);
        assert_eq!(frame.points[0].id, 0);
        assert_eq!(frame.points[0].event, TOUCH_EVENT_DOWN);
        assert_eq!(frame.points[0].x, 360);
        assert_eq!(frame.points[0].y, 800);
        assert_eq!(frame.points[0].pressure, 80);
        assert_eq!(frame.points[1].id, 1);
        assert_eq!(frame.points[1].event, TOUCH_EVENT_UP);
        assert_eq!(frame.points[1].x, 719);
        assert_eq!(frame.points[1].y, 1599);
        assert_eq!(frame.points[1].pressure, 0);

        // Floating 0xFF SPI line is rejected.
        assert!(nvt_parse_slice(&[0xFF; 60]).is_none());
    }

    #[test]
    fn cw2015_battery_register_decode() {
        // 13,000 * 305 uV = 3965 mV; 13000 = 0x32C8 -> regs[0]=0x32, regs[1]=0xC8; SOC = 78.5%
        let regs = [0x32, 0xC8, 78, 128, 0, 0, 0, 0, 0x00];
        let r = cw2015_decode_regs(&regs).unwrap();
        assert_eq!(r.voltage_mv, 3965);
        assert_eq!(r.soc_percent, 78);
        assert_eq!(r.soc_frac_256, 128);
        assert_eq!(r.asleep, 0);
    }

    #[test]
    fn negrblog_superblock_and_slot_crc_match_op10tool() {
        assert_eq!(nbl_crc32(b"123456789"), 0xCBF4_3926);
        let mut sb = [0u8; NBL_BLOCK];
        build_negrblog_superblock(&mut sb);
        assert_eq!(&sb[..8], b"NEGRBLOG");
        let crc = u32::from_le_bytes(sb[32..36].try_into().unwrap());
        assert_eq!(crc, nbl_crc32(&sb[..32]));

        let mut slot = [0u8; NBL_BLOCK];
        build_negrboot_slot_header(
            &mut slot,
            1,
            2, // panic
            0,
            4096,
            3,
            1250,
            b"Darwin Kernel Version 22.6.0",
            b"-v serial=3 g510panic=30",
            b"toprgu=0x0",
            b"panic(cpu 0 caller 0xfffffff007123456): test",
        );
        assert_eq!(&slot[..8], b"NEGRBOOT");
        let scrc = u32::from_le_bytes(
            slot[NBL_SLOT_HEADER_LEN - 4..NBL_SLOT_HEADER_LEN]
                .try_into()
                .unwrap(),
        );
        assert_eq!(scrc, nbl_crc32(&slot[..NBL_SLOT_HEADER_LEN - 4]));
    }
}
