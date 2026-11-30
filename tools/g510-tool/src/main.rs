// SPDX-License-Identifier: MIT
//! `g510-tool`: dependency-free Rust host toolkit for General Mobile GM 21 Plus.
//! Boot-image layout and digest routines adapted from the MIT `angelica-tool`
//! in this repository, with G510's 32 MiB boot partition and measured
//! framebuffer candidates. No Python and no external crates.

use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

const BOOT_MAGIC: &[u8; 8] = b"ANDROID!";
const BOOT_PART_MAX: usize = 32 * 1024 * 1024;
// Lower of the two measured framebuffer candidates in hardware.toml.
const FB_LOWEST: u64 = 0x5e60_5000;

fn parse_value(text: &str, key: &str) -> Option<String> {
    for line in text.lines() {
        let line = line.trim();
        if line.starts_with('#') || line.starts_with('[') {
            continue;
        }
        let (k, v) = line.split_once('=')?;
        if k.trim() != key {
            continue;
        }
        let v = v.trim();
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
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(0);
    let log_sectors = parse_value(&text, "early_log_sectors")
        .and_then(|v| v.parse::<u64>().ok())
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

fn usage() -> ! {
    eprintln!("usage:");
    eprintln!("  g510-tool hw-check [--hardware PATH]");
    eprintln!("  g510-tool boot-pack <stock_boot.img> <shim.gz> <xnu.bin> <out_boot.img>");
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
    fn page_alignment() {
        assert_eq!(align_up(2049, 2048), 4096);
        assert_eq!(align_up(4096, 2048), 4096);
    }
}
