// SPDX-License-Identifier: MIT
//! `g510-tool`: dependency-free Rust host toolkit for General Mobile GM 21 Plus.
//! Boot-image layout and digest routines adapted from the MIT `angelica-tool`
//! in this repository, with G510's 32 MiB boot partition and measured
//! framebuffer candidates. No Python and no external crates.

use flate2::write::DeflateEncoder;
use flate2::{Compression, Crc};
use std::env;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;

const BOOT_MAGIC: &[u8; 8] = b"ANDROID!";
const BOOT_PART_MAX: usize = 32 * 1024 * 1024;
// Lower of the two measured framebuffer candidates in hardware.toml.
const FB_LOWEST: u64 = 0x5e60_5000;
const CHAIN_OFFSET: usize = 0x4_0000;
const XNUP_MAGIC: u32 = 0x5055_4E58;
const ADT_MAGIC: &[u8; 8] = b"G510ADT1";

fn parse_value(text: &str, key: &str) -> Option<String> {
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') || line.starts_with('[') {
            continue;
        }
        let (k, v) = line.split_once('=')?;
        if k.trim() != key {
            continue;
        }
        let v = v.split('#').next().unwrap_or("").trim();
        if v.is_empty() {
            return None;
        }
        return Some(v.trim_matches('"').to_string());
    }
    None
}

fn prop(name: &str) -> Option<String> {
    let out = Command::new("adb")
        .args(["shell", "getprop", name])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let v = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if v.is_empty() {
        None
    } else {
        Some(v)
    }
}

fn check(label: &str, expected: &str, actual: Option<&str>) -> bool {
    match actual {
        Some(a) if a == expected => {
            println!("ok   {label}: {a}");
            true
        }
        Some(a) => {
            println!("FAIL {label}: expected {expected}, phone says {a}");
            false
        }
        None => {
            println!("FAIL {label}: expected {expected}, adb returned no value");
            false
        }
    }
}

fn cmd_hw_check(path: &Path) -> Result<(), String> {
    let text = fs::read_to_string(path)
        .map_err(|e| format!("cannot read {}: {e}", path.display()))?;
    let mut failed = 0usize;
    let checks: [(&str, &str, &str); 5] = [
        ("model", "model", "ro.product.model"),
        ("codename/board", "codename", "ro.product.board"),
        ("soc", "soc", "ro.soc.model"),
        ("android release", "android", "ro.build.version.release"),
        ("bootloader", "bootloader", "ro.boot.flash.locked"),
    ];
    for (label, key, property) in checks {
        let expected = match parse_value(&text, key) {
            Some(v) => v,
            None => {
                println!("FAIL {label}: no {key} in {}", path.display());
                failed += 1;
                continue;
            }
        };
        let expected = if key == "android" {
            expected
                .split_whitespace()
                .next()
                .unwrap_or(&expected)
                .to_string()
        } else if key == "bootloader" {
            "0".to_string()
        } else {
            expected
        };
        if !check(label, &expected, prop(property).as_deref()) {
            failed += 1;
        }
    }

    let log_first = parse_value(&text, "early_log_first_lba")
        .and_then(|v| parse_u64_val(&v).ok())
        .unwrap_or(0);
    let log_sectors = parse_value(&text, "early_log_sectors")
        .and_then(|v| parse_u64_val(&v).ok())
        .unwrap_or(0);
    if log_first == 0 || log_sectors == 0 {
        println!("note: flashinfo LBA/sectors are a FILL; early-log writes fail closed");
    }
    if failed == 0 {
        println!("g510 hw-check: board map matches the connected phone");
        Ok(())
    } else {
        Err(format!("{failed} mismatch(es)"))
    }
}

// --- Android Boot Image v2 (adapted from angelica-tool, MIT) ---

fn align_up(n: usize, align: usize) -> usize {
    (n + align - 1) / align * align
}

fn sha1_bytes(data: &[u8]) -> [u8; 20] {
    let mut h0: u32 = 0x6745_2301;
    let mut h1: u32 = 0xEFCD_AB89;
    let mut h2: u32 = 0x98BA_DCFE;
    let mut h3: u32 = 0x1032_5476;
    let mut h4: u32 = 0xC3D2_E1F0;
    let bit_len = (data.len() as u64) * 8;
    let mut padded = data.to_vec();
    padded.push(0x80);
    while padded.len() % 64 != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());
    for chunk in padded.chunks_exact(64) {
        let mut w = [0u32; 80];
        for i in 0..16 {
            w[i] = u32::from_be_bytes(chunk[i * 4..i * 4 + 4].try_into().unwrap());
        }
        for i in 16..80 {
            w[i] = (w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]).rotate_left(1);
        }
        let (mut a, mut b, mut c, mut d, mut e) = (h0, h1, h2, h3, h4);
        for (i, &wi) in w.iter().enumerate() {
            let (f, k) = match i {
                0..=19 => ((b & c) | ((!b) & d), 0x5A82_7999),
                20..=39 => (b ^ c ^ d, 0x6ED9_EBA1),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1B_BCDC),
                _ => (b ^ c ^ d, 0xCA62_C1D6),
            };
            let temp = a
                .rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(wi);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = temp;
        }
        h0 = h0.wrapping_add(a);
        h1 = h1.wrapping_add(b);
        h2 = h2.wrapping_add(c);
        h3 = h3.wrapping_add(d);
        h4 = h4.wrapping_add(e);
    }
    let mut out = [0u8; 20];
    for (idx, word) in [h0, h1, h2, h3, h4].into_iter().enumerate() {
        out[idx * 4..idx * 4 + 4].copy_from_slice(&word.to_be_bytes());
    }
    out
}

fn hex(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut s = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        s.push(DIGITS[(b >> 4) as usize] as char);
        s.push(DIGITS[(b & 0x0F) as usize] as char);
    }
    s
}

#[cfg(test)]
fn crc32_bytes(data: &[u8]) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for &b in data {
        crc ^= b as u32;
        for _ in 0..8 {
            crc = if crc & 1 != 0 {
                (crc >> 1) ^ 0xEDB8_8320
            } else {
                crc >> 1
            };
        }
    }
    !crc
}

/// Deterministic RFC 1952 gzip with stored (uncompressed) DEFLATE blocks.
/// Every bootloader gzip decompressor handles BTYPE=00; size costs more than
/// speed here, and the tool stays dependency-free.
#[cfg(test)]
fn gzip_stored(input: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(input.len() + input.len() / 65535 * 5 + 18);
    out.extend_from_slice(&[0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3]);
    let mut off = 0usize;
    while off < input.len() {
        let n = (input.len() - off).min(0xFFFF);
        let last = off + n == input.len();
        out.push(if last { 1 } else { 0 });
        out.extend_from_slice(&(n as u16).to_le_bytes());
        out.extend_from_slice(&(!(n as u16)).to_le_bytes());
        out.extend_from_slice(&input[off..off + n]);
        off += n;
    }
    if input.is_empty() {
        out.extend_from_slice(&[1, 0, 0, 0xFF, 0xFF]);
    }
    out.extend_from_slice(&crc32_bytes(input).to_le_bytes());
    out.extend_from_slice(&(input.len() as u32).to_le_bytes());
    out
}

/// Deterministic RFC 1952 gzip at level 9 with the Unix OS byte, matching
/// Open Mapple's gzip9() and fitting the G510's 32 MiB boot partition.
fn gzip_deflate(input: &[u8]) -> Result<Vec<u8>, String> {
    let mut out = Vec::with_capacity(input.len() / 2 + 64);
    out.extend_from_slice(&[0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 2, 3]);
    {
        let mut enc = DeflateEncoder::new(&mut out, Compression::best());
        enc.write_all(input)
            .map_err(|e| format!("deflate write: {e}"))?;
        enc.finish()
            .map_err(|e| format!("deflate finish: {e}"))?;
    }
    let mut crc = Crc::new();
    crc.update(input);
    out.extend_from_slice(&crc.sum().to_le_bytes());
    out.extend_from_slice(&(input.len() as u32).to_le_bytes());
    Ok(out)
}

struct BootV2 {
    header: Vec<u8>,
    page_size: usize,
    kernel_addr: u32,
    ramdisk_addr: u32,
    dtb_addr: u64,
    parts: [Vec<u8>; 5],
}

fn parse_boot_v2(raw: &[u8]) -> Result<BootV2, String> {
    if raw.len() < 2048 || &raw[..8] != BOOT_MAGIC {
        return Err("not an ANDROID! boot image".into());
    }
    let version = u32::from_le_bytes(raw[40..44].try_into().unwrap());
    if version != 2 {
        return Err(format!("expected boot header v2, got v{version}"));
    }
    let page_size = u32::from_le_bytes(raw[36..40].try_into().unwrap()) as usize;
    if page_size < 2048 || !page_size.is_power_of_two() || raw.len() < page_size {
        return Err(format!("invalid page_size {page_size}"));
    }
    let sizes = [
        u32::from_le_bytes(raw[8..12].try_into().unwrap()) as usize,
        u32::from_le_bytes(raw[16..20].try_into().unwrap()) as usize,
        u32::from_le_bytes(raw[24..28].try_into().unwrap()) as usize,
        u32::from_le_bytes(raw[1632..1636].try_into().unwrap()) as usize,
        u32::from_le_bytes(raw[1648..1652].try_into().unwrap()) as usize,
    ];
    let mut off = page_size;
    let mut parts: [Vec<u8>; 5] = Default::default();
    for (i, part) in parts.iter_mut().enumerate() {
        let size = sizes[i];
        if off + size > raw.len() {
            return Err(format!("part {i} ({size} B @ {off}) exceeds file length"));
        }
        *part = raw[off..off + size].to_vec();
        off += align_up(size, page_size);
    }
    Ok(BootV2 {
        header: raw[..page_size].to_vec(),
        page_size,
        kernel_addr: u32::from_le_bytes(raw[12..16].try_into().unwrap()),
        ramdisk_addr: u32::from_le_bytes(raw[20..24].try_into().unwrap()),
        dtb_addr: u64::from_le_bytes(raw[1652..1660].try_into().unwrap()),
        parts,
    })
}

fn assemble_boot_v2(b: &BootV2) -> Result<Vec<u8>, String> {
    let mut total = b.page_size;
    for part in &b.parts {
        total += align_up(part.len(), b.page_size);
    }
    if total > BOOT_PART_MAX {
        return Err(format!(
            "assembled boot.img ({total} B) exceeds G510's 32 MiB boot_a partition"
        ));
    }
    let mut out = vec![0u8; total];
    out[..b.page_size].copy_from_slice(&b.header);
    out[8..12].copy_from_slice(&(b.parts[0].len() as u32).to_le_bytes());
    out[16..20].copy_from_slice(&(b.parts[1].len() as u32).to_le_bytes());
    out[24..28].copy_from_slice(&(b.parts[2].len() as u32).to_le_bytes());
    out[1632..1636].copy_from_slice(&(b.parts[3].len() as u32).to_le_bytes());
    out[1648..1652].copy_from_slice(&(b.parts[4].len() as u32).to_le_bytes());

    let mut id_input = Vec::new();
    let mut off = b.page_size;
    for part in &b.parts {
        id_input.extend_from_slice(part);
        id_input.extend_from_slice(&(part.len() as u32).to_le_bytes());
        out[off..off + part.len()].copy_from_slice(part);
        off += align_up(part.len(), b.page_size);
    }
    out[576..608].fill(0);
    out[576..596].copy_from_slice(&sha1_bytes(&id_input));
    Ok(out)
}

fn cmd_boot_info(path: &Path) -> Result<(), String> {
    let raw = fs::read(path).map_err(|e| format!("{}: {e}", path.display()))?;
    let b = parse_boot_v2(&raw)?;
    let cmd_end = b.header[64..576]
        .iter()
        .position(|&c| c == 0)
        .unwrap_or(512);
    let cmdline = String::from_utf8_lossy(&b.header[64..64 + cmd_end]);
    println!("boot image   : {} ({} B, page={})", path.display(), raw.len(), b.page_size);
    println!("kernel       : {} B @ {:#010x}", b.parts[0].len(), b.kernel_addr);
    println!("ramdisk      : {} B @ {:#010x}", b.parts[1].len(), b.ramdisk_addr);
    println!("dtb          : {} B @ {:#010x}", b.parts[4].len(), b.dtb_addr);
    println!("cmdline      : {cmdline}");
    if raw.len() > BOOT_PART_MAX {
        return Err(format!("image exceeds G510's {BOOT_PART_MAX} B boot_a partition"));
    }
    println!("partition    : OK (fits 32 MiB boot_a)");
    Ok(())
}

fn cmd_emmc_log(path: &Path) -> Result<(), String> {
    let data = fs::read(path).map_err(|e| format!("{}: {e}", path.display()))?;
    let end = data
        .iter()
        .rposition(|&b| b != 0x00 && b != 0xFF)
        .map(|i| i + 1)
        .unwrap_or(0);
    if end == 0 {
        println!("(empty log: all 0x00 or 0xFF)");
        return Ok(());
    }
    print!("{}", String::from_utf8_lossy(&data[..end]));
    if end == 0 || data[end - 1] != b'\n' {
        println!();
    }
    Ok(())
}

fn cmd_boot_pack(stock: &Path, shim: &Path, xnu: &Path, out_path: &Path) -> Result<(), String> {
    let raw = fs::read(stock).map_err(|e| format!("{}: {e}", stock.display()))?;
    let shim_bytes = fs::read(shim).map_err(|e| format!("{}: {e}", shim.display()))?;
    let xnu_bytes = fs::read(xnu).map_err(|e| format!("{}: {e}", xnu.display()))?;
    let mut b = parse_boot_v2(&raw)?;

    let rd_start = b.ramdisk_addr as u64;
    let rd_end = rd_start + xnu_bytes.len() as u64;
    let dtb_end = b.dtb_addr + b.parts[4].len() as u64;
    if rd_end > FB_LOWEST {
        return Err(format!(
            "XNU ramdisk end {rd_end:#x} crosses the lowest measured framebuffer {FB_LOWEST:#x}"
        ));
    }
    if rd_start < dtb_end && b.dtb_addr < rd_end {
        return Err(format!(
            "XNU ramdisk {rd_start:#x}..{rd_end:#x} overlaps DTB {:#x}..{dtb_end:#x}",
            b.dtb_addr
        ));
    }

    b.parts[0] = shim_bytes;
    b.parts[1] = xnu_bytes;
    let out = assemble_boot_v2(&b)?;
    if let Some(parent) = out_path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| e.to_string())?;
        }
    }
    fs::write(out_path, &out).map_err(|e| format!("{}: {e}", out_path.display()))?;
    println!(
        "Packed {} ({} B, {:.2} MiB, sha1={})",
        out_path.display(),
        out.len(),
        out.len() as f64 / 1048576.0,
        hex(&sha1_bytes(&out))
    );
    println!(
        "  shim @ {:#010x} | DTB {:#010x}..{dtb_end:#010x} | XNU {rd_start:#010x}..{rd_end:#010x} | FB >= {FB_LOWEST:#010x}",
        b.kernel_addr, b.dtb_addr
    );
    Ok(())
}

/// Build Open Mapple's `lk-chain` layout:
/// mtkloader Image @ +0, stock Android Image @ +0x40000, XNUP @ +align16(android).
/// The chain blob is gzip-wrapped into the stock boot image's kernel slot.
/// The caller supplies an already-decompressed Android ARM64 Image; this
/// tool never decompresses vendor images.
fn cmd_boot_chain(
    stock: &Path,
    android_image: &Path,
    loader: &Path,
    xnup_path: &Path,
    out_path: &Path,
) -> Result<(), String> {
    let raw = fs::read(stock).map_err(|e| format!("{}: {e}", stock.display()))?;
    let android = fs::read(android_image)
        .map_err(|e| format!("{}: {e}", android_image.display()))?;
    let loader_bytes = fs::read(loader).map_err(|e| format!("{}: {e}", loader.display()))?;
    let xnup = fs::read(xnup_path).map_err(|e| format!("{}: {e}", xnup_path.display()))?;

    if loader_bytes.len() < 0x40
        || &loader_bytes[0x38..0x3C] != b"ARM\x64"
        || loader_bytes.len() > CHAIN_OFFSET
    {
        return Err(format!(
            "{} is not an ARM64 Image <= {CHAIN_OFFSET:#x} bytes",
            loader.display()
        ));
    }
    if android.len() < 0x40 || &android[0x38..0x3C] != b"ARM\x64" {
        return Err(format!(
            "{} is not an uncompressed ARM64 Image",
            android_image.display()
        ));
    }
    if xnup.len() < 8
        || u32::from_le_bytes(xnup[..4].try_into().unwrap()) != XNUP_MAGIC
    {
        return Err(format!("{} has no XNUP magic", xnup_path.display()));
    }

    let linux_size = u64::from_le_bytes(android[0x10..0x18].try_into().unwrap()) as usize;
    let android_n = android.len();
    let payload_off = CHAIN_OFFSET + align_up(android_n, 16);
    let blob_n = payload_off + xnup.len();
    let total = (CHAIN_OFFSET + linux_size).max(blob_n);
    let image_span = (total + 0xFFFFF) & !0xFFFFFusize;

    let mut blob = vec![0u8; blob_n];
    blob[..loader_bytes.len()].copy_from_slice(&loader_bytes);
    blob[0x10..0x18].copy_from_slice(&(image_span as u64).to_le_bytes());
    blob[0x28..0x30].copy_from_slice(&(android_n as u64).to_le_bytes());
    blob[0x30..0x38].copy_from_slice(&(payload_off as u64).to_le_bytes());
    blob[CHAIN_OFFSET..CHAIN_OFFSET + android_n].copy_from_slice(&android);
    blob[payload_off..].copy_from_slice(&xnup);

    let mut b = parse_boot_v2(&raw)?;
    b.parts[0] = gzip_deflate(&blob)?;
    let out = assemble_boot_v2(&b)?;
    if let Some(parent) = out_path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| e.to_string())?;
        }
    }
    fs::write(out_path, &out).map_err(|e| format!("{}: {e}", out_path.display()))?;
    println!(
        "Chained boot image -> {} ({} B, {:.2} MiB, sha1={})",
        out_path.display(),
        out.len(),
        out.len() as f64 / 1048576.0,
        hex(&sha1_bytes(&out))
    );
    println!(
        "  loader={} B @ +0x0 | Android={} B @ +{CHAIN_OFFSET:#x} | XNUP={} B @ +{payload_off:#x} | gzip={} B | span={image_span:#x}",
        loader_bytes.len(),
        android_n,
        xnup.len(),
        b.parts[0].len()
    );
    Ok(())
}

// --- Deterministic board descriptor for the G510 loader ---

fn parse_u64_val(raw: &str) -> Result<u64, String> {
    let clean = raw.trim().trim_matches('"').replace('_', "");
    if let Some(hex) = clean.strip_prefix("0x").or_else(|| clean.strip_prefix("0X")) {
        u64::from_str_radix(hex, 16).map_err(|e| format!("bad hex '{raw}': {e}"))
    } else {
        clean
            .parse::<u64>()
            .map_err(|e| format!("bad integer '{raw}': {e}"))
    }
}

#[derive(Debug, Default, Clone, PartialEq, Eq)]
struct HardwareMap {
    dram_base: u64,
    dram_size: u64,
    fb_base: u64,
    fb_size: u64,
    fb_width: u32,
    fb_height: u32,
    fb_stride: u32,
    emmc_mmio: u64,
    log_lba: u64,
    log_sectors: u64,
    toprgu: u64,
    wifi: u64,
    audio: u64,
    touch_reset: u32,
    touch_irq: u32,
    reserved: Vec<(String, u64, u64)>,
}

fn parse_hardware_map(text: &str) -> Result<HardwareMap, String> {
    let mut hw = HardwareMap::default();
    let mut section = String::new();
    let mut current: Option<(String, u64, u64)> = None;
    for (i, raw) in text.lines().enumerate() {
        let line = raw.split('#').next().unwrap_or("").trim();
        if line.is_empty() {
            continue;
        }
        if line == "[[memory.reserved]]" {
            if let Some(r) = current.take() {
                hw.reserved.push(r);
            }
            current = Some((String::new(), 0, 0));
            section.clear();
            continue;
        }
        if line.starts_with('[') && line.ends_with(']') {
            if let Some(r) = current.take() {
                hw.reserved.push(r);
            }
            section = line[1..line.len() - 1].trim().to_string();
            continue;
        }
        let (k, v) = line
            .split_once('=')
            .ok_or_else(|| format!("line {}: expected key = value", i + 1))?;
        let (k, v) = (k.trim(), v.trim().trim_matches('"').to_string());
        match (section.as_str(), k) {
            ("memory", "total_bytes") => hw.dram_size = parse_u64_val(&v)?,
            ("memory", "kernel_load_phys") => hw.dram_base = parse_u64_val(&v)?,
            ("display", "fb_base") => hw.fb_base = parse_u64_val(&v)?,
            ("display", "fb_size") => hw.fb_size = parse_u64_val(&v)?,
            ("display", "width") => hw.fb_width = parse_u64_val(&v)? as u32,
            ("display", "height") => hw.fb_height = parse_u64_val(&v)? as u32,
            ("display", "stride_bytes") => hw.fb_stride = parse_u64_val(&v)? as u32,
            ("storage", "mmio_base") => hw.emmc_mmio = parse_u64_val(&v)?,
            ("storage", "early_log_first_lba") => hw.log_lba = parse_u64_val(&v)?,
            ("storage", "early_log_sectors") => hw.log_sectors = parse_u64_val(&v)?,
            ("input.touch", "reset_gpio") => hw.touch_reset = parse_u64_val(&v)? as u32,
            ("input.touch", "irq_gpio_number") => hw.touch_irq = parse_u64_val(&v)? as u32,
            ("peripherals", "toprgu_base") => hw.toprgu = parse_u64_val(&v)?,
            ("peripherals", "connsys_base") => hw.wifi = parse_u64_val(&v)?,
            ("peripherals", "audio_afe_base") => hw.audio = parse_u64_val(&v)?,
            (_, "base") if current.is_some() => current.as_mut().unwrap().1 = parse_u64_val(&v)?,
            (_, "size") if current.is_some() => current.as_mut().unwrap().2 = parse_u64_val(&v)?,
            _ => {}
        }
        if let Some(r) = current.as_mut() {
            if k == "name" {
                r.0 = v;
            }
        }
    }
    if let Some(r) = current.take() {
        hw.reserved.push(r);
    }
    Ok(hw)
}

fn encode_adt(hw: &HardwareMap) -> Vec<u8> {
    let mut buf = Vec::with_capacity(8 + 4 + 4 + 17 * 8 + hw.reserved.len() * 40);
    buf.extend_from_slice(ADT_MAGIC);
    buf.extend_from_slice(&1u32.to_le_bytes());
    buf.extend_from_slice(&(hw.reserved.len() as u32).to_le_bytes());
    for v in [
        hw.dram_base,
        hw.dram_size,
        hw.fb_base,
        hw.fb_size,
        hw.fb_width as u64,
        hw.fb_height as u64,
        hw.fb_stride as u64,
        hw.emmc_mmio,
        hw.log_lba,
        hw.log_sectors,
        hw.toprgu,
        hw.wifi,
        hw.audio,
        hw.touch_reset as u64,
        hw.touch_irq as u64,
    ] {
        buf.extend_from_slice(&v.to_le_bytes());
    }
    for (name, base, size) in &hw.reserved {
        let mut fixed = [0u8; 24];
        let bytes = name.as_bytes();
        let n = bytes.len().min(23);
        fixed[..n].copy_from_slice(&bytes[..n]);
        buf.extend_from_slice(&fixed);
        buf.extend_from_slice(&base.to_le_bytes());
        buf.extend_from_slice(&size.to_le_bytes());
    }
    buf
}

fn decode_adt(buf: &[u8]) -> Result<HardwareMap, String> {
    let need = 16 + 15 * 8;
    if buf.len() < need || &buf[..8] != ADT_MAGIC {
        return Err("not a G510 board descriptor".into());
    }
    if u32::from_le_bytes(buf[8..12].try_into().unwrap()) != 1 {
        return Err("unsupported descriptor version".into());
    }
    let count = u32::from_le_bytes(buf[12..16].try_into().unwrap()) as usize;
    if buf.len() != need + count * 40 {
        return Err("descriptor length does not match region count".into());
    }
    let mut vals = [0u64; 15];
    for (i, v) in vals.iter_mut().enumerate() {
        *v = u64::from_le_bytes(buf[16 + i * 8..24 + i * 8].try_into().unwrap());
    }
    let mut hw = HardwareMap {
        dram_base: vals[0],
        dram_size: vals[1],
        fb_base: vals[2],
        fb_size: vals[3],
        fb_width: vals[4] as u32,
        fb_height: vals[5] as u32,
        fb_stride: vals[6] as u32,
        emmc_mmio: vals[7],
        log_lba: vals[8],
        log_sectors: vals[9],
        toprgu: vals[10],
        wifi: vals[11],
        audio: vals[12],
        touch_reset: vals[13] as u32,
        touch_irq: vals[14] as u32,
        reserved: Vec::with_capacity(count),
    };
    for i in 0..count {
        let off = need + i * 40;
        let end = buf[off..off + 24].iter().position(|&b| b == 0).unwrap_or(24);
        hw.reserved.push((
            String::from_utf8_lossy(&buf[off..off + end]).into_owned(),
            u64::from_le_bytes(buf[off + 24..off + 32].try_into().unwrap()),
            u64::from_le_bytes(buf[off + 32..off + 40].try_into().unwrap()),
        ));
    }
    Ok(hw)
}

fn cmd_adt(path: &Path, out: &Path) -> Result<(), String> {
    let text = fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))?;
    let hw = parse_hardware_map(&text)?;
    if hw.fb_stride < hw.fb_width * 4 {
        return Err("framebuffer stride smaller than width * 4".into());
    }
    let buf = encode_adt(&hw);
    if let Some(parent) = out.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| e.to_string())?;
        }
    }
    fs::write(out, &buf).map_err(|e| format!("{}: {e}", out.display()))?;
    println!(
        "Wrote {} ({} B, sha1={}, {} reserved regions)",
        out.display(),
        buf.len(),
        hex(&sha1_bytes(&buf)),
        hw.reserved.len()
    );
    Ok(())
}

fn cmd_adt_check(path: &Path) -> Result<(), String> {
    let buf = fs::read(path).map_err(|e| format!("{}: {e}", path.display()))?;
    let hw = decode_adt(&buf)?;
    println!(
        "G510 descriptor: RAM {:#x}..{:#x} | FB {:#x} {}x{} stride {} | MSDC {:#x} | log LBA {} + {} sectors | {} regions",
        hw.dram_base,
        hw.dram_base + hw.dram_size,
        hw.fb_base,
        hw.fb_width,
        hw.fb_height,
        hw.fb_stride,
        hw.emmc_mmio,
        hw.log_lba,
        hw.log_sectors,
        hw.reserved.len()
    );
    Ok(())
}

fn usage() -> ! {
    eprintln!("usage:");
    eprintln!("  g510-tool hw-check [--hardware PATH]");
    eprintln!("  g510-tool boot-pack <stock_boot.img> <shim.gz> <xnu.bin> <out_boot.img>");
    eprintln!("  g510-tool boot-chain <stock_boot.img> <android.Image> <mtkloader.Image> <xnup.bin> <out_boot.img>");
    eprintln!("  g510-tool boot-info <boot.img>");
    eprintln!("  g510-tool emmc-log <dump.bin>");
    eprintln!("  g510-tool adt <hardware.toml> <out.bin>");
    eprintln!("  g510-tool adt-check <out.bin>");
    std::process::exit(2);
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let result = match args.first().map(String::as_str) {
        Some("hw-check")
            if args.len() == 1 || (args.len() == 3 && args[1] == "--hardware") =>
        {
            cmd_hw_check(
                &args
                    .get(2)
                    .map(PathBuf::from)
                    .unwrap_or_else(|| Path::new("device/general/g510/hardware.toml").to_path_buf()),
            )
        }
        Some("boot-pack") if args.len() == 5 => cmd_boot_pack(
            Path::new(&args[1]),
            Path::new(&args[2]),
            Path::new(&args[3]),
            Path::new(&args[4]),
        ),
        Some("boot-chain") if args.len() == 6 => cmd_boot_chain(
            Path::new(&args[1]),
            Path::new(&args[2]),
            Path::new(&args[3]),
            Path::new(&args[4]),
            Path::new(&args[5]),
        ),
        Some("boot-info") if args.len() == 2 => cmd_boot_info(Path::new(&args[1])),
        Some("emmc-log") if args.len() == 2 => cmd_emmc_log(Path::new(&args[1])),
        Some("adt") if args.len() == 3 => cmd_adt(Path::new(&args[1]), Path::new(&args[2])),
        Some("adt-check") if args.len() == 2 => cmd_adt_check(Path::new(&args[1])),
        _ => usage(),
    };
    if let Err(e) = result {
        eprintln!("error: {e}");
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sha1_known_vector() {
        assert_eq!(
            hex(&sha1_bytes(b"abc")),
            "a9993e364706816aba3e25717850c26c9cd0d89d"
        );
    }

    #[test]
    fn crc32_known_vector() {
        assert_eq!(crc32_bytes(b"123456789"), 0xCBF4_3926);
    }

    #[test]
    fn gzip_stored_blocks_roundtrip() {
        let input = b"lk-chain payload for G510";
        let gz = gzip_stored(input);
        assert_eq!(&gz[..10], &[0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3]);
        let mut off = 10usize;
        let mut data = Vec::new();
        loop {
            let header = gz[off];
            let n = u16::from_le_bytes(gz[off + 1..off + 3].try_into().unwrap()) as usize;
            let inv = u16::from_le_bytes(gz[off + 3..off + 5].try_into().unwrap());
            assert_eq!(!n as u16, inv);
            data.extend_from_slice(&gz[off + 5..off + 5 + n]);
            off += 5 + n;
            if header & 1 != 0 {
                break;
            }
        }
        assert_eq!(data, input);
        assert_eq!(&gz[gz.len() - 8..gz.len() - 4], &crc32_bytes(input).to_le_bytes());
        assert_eq!(
            u32::from_le_bytes(gz[gz.len() - 4..].try_into().unwrap()),
            input.len() as u32
        );
    }

    #[test]
    fn board_values_survive_blank_lines_and_comments() {
        let text = "# header\n\n[device]\n\nmodel = \"G510\" # note\nsoc = \"MT6765G\"\n";
        assert_eq!(parse_value(text, "model").as_deref(), Some("G510"));
        assert_eq!(parse_value(text, "soc").as_deref(), Some("MT6765G"));
    }

    #[test]
    fn adt_roundtrip() {
        let hw = HardwareMap {
            dram_base: 0x4008_0000,
            dram_size: 0xC000_0000,
            fb_base: 0x7e25_0000,
            fb_size: 0x00fb_0000,
            fb_width: 720,
            fb_height: 1600,
            fb_stride: 2944,
            emmc_mmio: 0x1123_0000,
            log_lba: 0,
            log_sectors: 0,
            toprgu: 0x1000_7000,
            wifi: 0,
            audio: 0x1122_0000,
            touch_reset: 174,
            touch_irq: 0,
            reserved: vec![("lk_framebuffer".into(), 0x7e25_0000, 0x00fb_0000)],
        };
        let decoded = decode_adt(&encode_adt(&hw)).unwrap();
        assert_eq!(decoded, hw);
    }

    #[test]
    fn page_alignment() {
        assert_eq!(align_up(2049, 2048), 4096);
        assert_eq!(align_up(4096, 2048), 4096);
    }
}
