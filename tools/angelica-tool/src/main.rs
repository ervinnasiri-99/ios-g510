// SPDX-License-Identifier: MIT
//! `angelica-tool`: Unified Rust host & boot toolkit for Xiaomi Redmi 9C (`angelica` / `MT6765G`).
//! Subcommand architecture modeled after `akshaynexus/iOSPlus10` (`op10tool`, MIT) and
//! `akshaynexus/OneiOS` (`oneios-tool`, MIT), implemented with zero C/FFI dependencies so it
//! builds cleanly on Windows, Linux, and macOS out of the box.

use flate2::read::GzDecoder;
use flate2::write::DeflateEncoder;
use flate2::{Compression, Crc};
use std::env;
use std::fs::{self, File};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::process::Command;

const SPARSE_HEADER_MAGIC: u32 = 0xED26_FF3A;
const CHUNK_TYPE_RAW: u16 = 0xCAC1;
const CHUNK_TYPE_FILL: u16 = 0xCAC2;
const CHUNK_TYPE_DONT_CARE: u16 = 0xCAC3;
const CHUNK_TYPE_CRC32: u16 = 0xCAC4;

const BOOT_MAGIC: &[u8; 8] = b"ANDROID!";
const ADT_MAGIC: &[u8; 8] = b"ANGADT01";
const MAPPLEPL_MAGIC: &[u8; 8] = b"MAPPLEPL";
const XNUP_MAGIC: u32 = 0x5055_4E58; // "XNUP"
const MH_MAGIC_64: u32 = 0xFEED_FACF;
const LC_SYMTAB: u32 = 0x2;
const BOOT_LINE_LENGTH: usize = 608;
const MAPPLEPL_CMDLINE_OFF: usize = 0x48;
const MAPPLEPL_SEGS_OFF: usize = 0x2A8;
const CHAIN_OFFSET: usize = 0x40000;
const ANGELICA_BOOT_PART_MAX_BYTES: u64 = 64 * 1024 * 1024; // mmcblk0p33 = 131072 * 512B
const DEFAULT_ANGELICA_CMDLINE: &str = "debug=0xc serial=3 keepsyms=1 -enable_kprintf_spam -noprogress -v vm_compressor=2 wdt=-1 amfi_get_out_of_my_way=1 launchd_unsecure_cache=1 ignition_level=1 -no_slto_panic cpus=8 rd=ufsroot0 mp_ufsroot=userdata mp_ufsrw=0 mp_bootrec=0 mp_mem4g=0 mp_fb_native=1 mp_fb_flip=0 mp_fb_bloff=0 mp_cpufreq=0 mp_gpu=0";

#[derive(Debug, Clone)]
struct ReservedRegion {
    name: String,
    base: u64,
    size: u64,
}

#[derive(Debug, Clone)]
struct PartitionSpec {
    name: String,
    first_lba: u64,
    sectors: u64,
}

#[derive(Debug, Default, Clone)]
struct HardwareMap {
    codename: String,
    model: String,
    soc: String,
    dram_base: u64,
    dram_size: u64,
    fb_base: u64,
    fb_size: u64,
    fb_width: u32,
    fb_height: u32,
    fb_stride: u32,
    emmc_mmio: u64,
    total_sectors: u64,
    emmc_log_lba: u64,
    emmc_log_sectors: u64,
    toprgu_base: u64,
    spi3_base: u64,
    wifi_base: u64,
    audio_base: u64,
    fts_ic_id: u32,
    fts_reset_gpio: u32,
    fts_int_gpio: u32,
    fts_irq: u32,
    reserved: Vec<ReservedRegion>,
    partitions: Vec<PartitionSpec>,
}

fn parse_u64_val(raw: &str) -> Result<u64, String> {
    let clean = raw.trim().trim_matches('"').replace('_', "");
    if let Some(hex) = clean.strip_prefix("0x").or_else(|| clean.strip_prefix("0X")) {
        u64::from_str_radix(hex, 16).map_err(|e| format!("bad hex '{raw}': {e}"))
    } else {
        clean
            .parse::<u64>()
            .map_err(|e| format!("bad int '{raw}': {e}"))
    }
}

fn parse_hardware_toml(content: &str) -> Result<HardwareMap, String> {
    let mut hw = HardwareMap::default();
    let mut section = String::new();
    let mut cur_res: Option<ReservedRegion> = None;
    let mut cur_part: Option<PartitionSpec> = None;

    let flush_items = |hw: &mut HardwareMap,
                       cur_res: &mut Option<ReservedRegion>,
                       cur_part: &mut Option<PartitionSpec>| {
        if let Some(r) = cur_res.take() {
            hw.reserved.push(r);
        }
        if let Some(p) = cur_part.take() {
            hw.partitions.push(p);
        }
    };

    for (lineno, raw_line) in content.lines().enumerate() {
        let line = raw_line.split('#').next().unwrap_or("").trim();
        if line.is_empty() {
            continue;
        }
        if line == "[[memory.reserved]]" {
            flush_items(&mut hw, &mut cur_res, &mut cur_part);
            section = "memory.reserved".to_string();
            cur_res = Some(ReservedRegion {
                name: String::new(),
                base: 0,
                size: 0,
            });
            continue;
        }
        if line.starts_with('[') && line.ends_with(']') {
            flush_items(&mut hw, &mut cur_res, &mut cur_part);
            section = line[1..line.len() - 1].trim().to_string();
            if let Some(part_name) = section.strip_prefix("storage.partitions.") {
                cur_part = Some(PartitionSpec {
                    name: part_name.to_string(),
                    first_lba: 0,
                    sectors: 0,
                });
            }
            continue;
        }
        let Some((k_raw, v_raw)) = line.split_once('=') else {
            return Err(format!("line {}: expected key = value", lineno + 1));
        };
        let k = k_raw.trim();
        let v = v_raw.trim();
        let v_str = v.trim_matches('"').to_string();

        match section.as_str() {
            "device" => match k {
                "codename" => hw.codename = v_str,
                "model" => hw.model = v_str,
                "soc" => hw.soc = v_str,
                _ => {}
            },
            "memory" => match k {
                "dram_base" => hw.dram_base = parse_u64_val(v)?,
                "dram_size" => hw.dram_size = parse_u64_val(v)?,
                _ => {}
            },
            "memory.reserved" => {
                if let Some(ref mut r) = cur_res {
                    match k {
                        "name" => r.name = v_str,
                        "base" => r.base = parse_u64_val(v)?,
                        "size" => r.size = parse_u64_val(v)?,
                        _ => {}
                    }
                }
            }
            "display" => match k {
                "fb_base" => hw.fb_base = parse_u64_val(v)?,
                "fb_size" => hw.fb_size = parse_u64_val(v)?,
                "width" => hw.fb_width = parse_u64_val(v)? as u32,
                "height" => hw.fb_height = parse_u64_val(v)? as u32,
                "stride_bytes" => hw.fb_stride = parse_u64_val(v)? as u32,
                _ => {}
            },
            "storage" => match k {
                "mmio_base" => hw.emmc_mmio = parse_u64_val(v)?,
                "total_sectors" => hw.total_sectors = parse_u64_val(v)?,
                _ => {}
            },
            s if s.starts_with("storage.partitions.") => {
                if let Some(ref mut p) = cur_part {
                    match k {
                        "first_lba" => p.first_lba = parse_u64_val(v)?,
                        "sectors" => p.sectors = parse_u64_val(v)?,
                        "emmc_log_sectors" if p.name == "flashinfo" => {
                            hw.emmc_log_sectors = parse_u64_val(v)?;
                            hw.emmc_log_lba = p.first_lba;
                        }
                        _ => {}
                    }
                }
            }
            "input.touch" => match k {
                "spi_mmio_base" => hw.spi3_base = parse_u64_val(v)?,
                "ic_id" => hw.fts_ic_id = parse_u64_val(v)? as u32,
                "reset_gpio" => hw.fts_reset_gpio = parse_u64_val(v)? as u32,
                "int_gpio" => hw.fts_int_gpio = parse_u64_val(v)? as u32,
                "irq" => hw.fts_irq = parse_u64_val(v)? as u32,
                _ => {}
            },
            "peripherals" => match k {
                "toprgu_wdt_base" => hw.toprgu_base = parse_u64_val(v)?,
                "wifi_connsys_base" => hw.wifi_base = parse_u64_val(v)?,
                "audio_afe_base" => hw.audio_base = parse_u64_val(v)?,
                _ => {}
            },
            _ => {}
        }
    }
    flush_items(&mut hw, &mut cur_res, &mut cur_part);
    Ok(hw)
}

fn validate_hardware(hw: &HardwareMap) -> Result<(), String> {
    if hw.codename != "angelica" {
        return Err(format!("expected codename 'angelica', got '{}'", hw.codename));
    }
    let dram_end = hw
        .dram_base
        .checked_add(hw.dram_size)
        .ok_or("DRAM base + size overflow")?;
    if hw.fb_stride < hw.fb_width * 4 {
        return Err(format!(
            "framebuffer stride ({}) smaller than width*4 ({})",
            hw.fb_stride,
            hw.fb_width * 4
        ));
    }
    // Check reserved memory bounds & pairwise overlaps
    for (i, a) in hw.reserved.iter().enumerate() {
        let a_end = a.base.saturating_add(a.size);
        if a.base < hw.dram_base || a_end > dram_end {
            return Err(format!(
                "reserved region '{}' ({:#x}..{:#x}) outside DRAM ({:#x}..{:#x})",
                a.name, a.base, a_end, hw.dram_base, dram_end
            ));
        }
        for b in &hw.reserved[i + 1..] {
            let b_end = b.base.saturating_add(b.size);
            if a.base < b_end && b.base < a_end {
                return Err(format!(
                    "reserved regions '{}' and '{}' overlap",
                    a.name, b.name
                ));
            }
        }
    }
    // Check partition LBA bounds against 32 GB eMMC total_sectors
    for p in &hw.partitions {
        let end_lba = p.first_lba.saturating_add(p.sectors);
        if end_lba > hw.total_sectors {
            return Err(format!(
                "partition '{}' end LBA {} exceeds eMMC total_sectors {} (32 GB guard triggered!)",
                p.name, end_lba, hw.total_sectors
            ));
        }
    }
    Ok(())
}

fn cmd_hw_check(toml_path: &Path) -> Result<(), String> {
    let text = fs::read_to_string(toml_path)
        .map_err(|e| format!("failed to read {}: {e}", toml_path.display()))?;
    let hw = parse_hardware_toml(&text)?;
    validate_hardware(&hw)?;
    println!(
        "OK: {} ({} / {}) verified:",
        hw.codename, hw.model, hw.soc
    );
    println!(
        "  DRAM      : {:#010x} .. {:#010x} ({} MiB, {} reserved carveouts non-overlapping)",
        hw.dram_base,
        hw.dram_base + hw.dram_size,
        hw.dram_size / (1024 * 1024),
        hw.reserved.len()
    );
    println!(
        "  Display   : {}x{} @ {:#010x}, stride={} B",
        hw.fb_width, hw.fb_height, hw.fb_base, hw.fb_stride
    );
    println!(
        "  eMMC      : {} sectors ({:.2} GiB), log LBA={:#x} ({} sectors)",
        hw.total_sectors,
        (hw.total_sectors as f64 * 512.0) / (1024.0 * 1024.0 * 1024.0),
        hw.emmc_log_lba,
        hw.emmc_log_sectors
    );
    println!(
        "  Touch     : FT{:04x} @ {:#010x} (rst={}, int={}, irq={})",
        hw.fts_ic_id, hw.spi3_base, hw.fts_reset_gpio, hw.fts_int_gpio, hw.fts_irq
    );
    Ok(())
}

fn cmd_adt(toml_path: &Path, out_path: &Path) -> Result<(), String> {
    let text = fs::read_to_string(toml_path)
        .map_err(|e| format!("failed to read {}: {e}", toml_path.display()))?;
    let hw = parse_hardware_toml(&text)?;
    validate_hardware(&hw)?;

    // Deterministic little-endian binary descriptor consumed by `mtkloader` & `MT6765` XNU PE
    let mut buf = Vec::with_capacity(512);
    buf.extend_from_slice(ADT_MAGIC);
    buf.extend_from_slice(&1u32.to_le_bytes()); // version 1
    buf.extend_from_slice(&(hw.reserved.len() as u32).to_le_bytes());
    buf.extend_from_slice(&hw.dram_base.to_le_bytes());
    buf.extend_from_slice(&hw.dram_size.to_le_bytes());
    buf.extend_from_slice(&hw.fb_base.to_le_bytes());
    buf.extend_from_slice(&hw.fb_size.to_le_bytes());
    buf.extend_from_slice(&hw.fb_width.to_le_bytes());
    buf.extend_from_slice(&hw.fb_height.to_le_bytes());
    buf.extend_from_slice(&hw.fb_stride.to_le_bytes());
    buf.extend_from_slice(&32u32.to_le_bytes()); // bpp
    buf.extend_from_slice(&hw.emmc_mmio.to_le_bytes());
    buf.extend_from_slice(&hw.total_sectors.to_le_bytes());
    buf.extend_from_slice(&hw.emmc_log_lba.to_le_bytes());
    buf.extend_from_slice(&hw.emmc_log_sectors.to_le_bytes());
    buf.extend_from_slice(&hw.toprgu_base.to_le_bytes());
    buf.extend_from_slice(&hw.spi3_base.to_le_bytes());
    buf.extend_from_slice(&hw.wifi_base.to_le_bytes());
    buf.extend_from_slice(&hw.audio_base.to_le_bytes());
    buf.extend_from_slice(&hw.fts_ic_id.to_le_bytes());
    buf.extend_from_slice(&hw.fts_reset_gpio.to_le_bytes());
    buf.extend_from_slice(&hw.fts_int_gpio.to_le_bytes());
    buf.extend_from_slice(&hw.fts_irq.to_le_bytes());

    for r in &hw.reserved {
        let mut name_fixed = [0u8; 24];
        let bytes = r.name.as_bytes();
        let copy_len = bytes.len().min(23);
        name_fixed[..copy_len].copy_from_slice(&bytes[..copy_len]);
        buf.extend_from_slice(&name_fixed);
        buf.extend_from_slice(&r.base.to_le_bytes());
        buf.extend_from_slice(&r.size.to_le_bytes());
    }

    if let Some(parent) = out_path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| e.to_string())?;
        }
    }
    fs::write(out_path, &buf)
        .map_err(|e| format!("failed to write {}: {e}", out_path.display()))?;
    let digest = sha256_hex(&buf);
    println!(
        "Wrote {} ({} bytes, sha256={})",
        out_path.display(),
        buf.len(),
        digest
    );
    Ok(())
}

fn cmd_emmc_log(dump_path: &Path) -> Result<(), String> {
    let data =
        fs::read(dump_path).map_err(|e| format!("failed to read {}: {e}", dump_path.display()))?;
    // Trim trailing 0x00 or unprogrammed 0xFF flash bytes
    let end = data
        .iter()
        .rposition(|&b| b != 0x00 && b != 0xFF)
        .map(|idx| idx + 1)
        .unwrap_or(0);
    if end == 0 {
        println!("(log buffer in {} is empty / all 0x00 or 0xFF)", dump_path.display());
        return Ok(());
    }
    let text = String::from_utf8_lossy(&data[..end]);
    println!("=== Decoded {} bytes from {} ===", end, dump_path.display());
    print!("{text}");
    if !text.ends_with('\n') {
        println!();
    }
    Ok(())
}

fn cmd_boot_info(img_path: &Path) -> Result<(), String> {
    let mut f =
        File::open(img_path).map_err(|e| format!("failed to open {}: {e}", img_path.display()))?;
    let total_len = f.metadata().map_err(|e| e.to_string())?.len();
    let mut hdr = [0u8; 1660];
    let n = f.read(&mut hdr).map_err(|e| e.to_string())?;
    if n < 64 || &hdr[..8] != BOOT_MAGIC {
        return Err(format!("{} does not start with ANDROID! magic", img_path.display()));
    }
    let kernel_size = u32::from_le_bytes(hdr[8..12].try_into().unwrap());
    let kernel_addr = u32::from_le_bytes(hdr[12..16].try_into().unwrap());
    let ramdisk_size = u32::from_le_bytes(hdr[16..20].try_into().unwrap());
    let ramdisk_addr = u32::from_le_bytes(hdr[20..24].try_into().unwrap());
    let page_size = u32::from_le_bytes(hdr[36..40].try_into().unwrap());
    let header_version = u32::from_le_bytes(hdr[40..44].try_into().unwrap());
    let cmdline_end = hdr[64..576]
        .iter()
        .position(|&b| b == 0)
        .unwrap_or(512);
    let cmdline = String::from_utf8_lossy(&hdr[64..64 + cmdline_end]);

    println!("Boot image      : {} ({} bytes)", img_path.display(), total_len);
    println!("Header version  : v{header_version}, page_size={page_size}");
    println!("Kernel          : {kernel_size} bytes @ {kernel_addr:#010x}");
    println!("Ramdisk         : {ramdisk_size} bytes @ {ramdisk_addr:#010x}");
    if header_version >= 2 && n >= 1660 {
        let dtb_size = u32::from_le_bytes(hdr[1648..1652].try_into().unwrap());
        let dtb_addr = u64::from_le_bytes(hdr[1652..1660].try_into().unwrap());
        println!("DTB             : {dtb_size} bytes @ {dtb_addr:#012x}");
    }
    println!("Cmdline         : {cmdline}");
    if total_len > ANGELICA_BOOT_PART_MAX_BYTES {
        return Err(format!(
            "WARNING: image ({total_len} B) exceeds angelica boot partition limit ({ANGELICA_BOOT_PART_MAX_BYTES} B)!"
        ));
    }
    println!("Partition check : OK (fits inside 64 MiB mmcblk0p33)");
    Ok(())
}

fn cmd_simg2img(sparse_path: &Path, raw_path: &Path) -> Result<(), String> {
    let mut inp = File::open(sparse_path)
        .map_err(|e| format!("failed to open {}: {e}", sparse_path.display()))?;
    let mut shdr = [0u8; 28];
    inp.read_exact(&mut shdr).map_err(|e| e.to_string())?;
    let magic = u32::from_le_bytes(shdr[0..4].try_into().unwrap());
    if magic != SPARSE_HEADER_MAGIC {
        return Err(format!("invalid sparse magic {magic:#010x} (expected {SPARSE_HEADER_MAGIC:#010x})"));
    }
    let file_hdr_sz = u16::from_le_bytes(shdr[8..10].try_into().unwrap()) as usize;
    let chunk_hdr_sz = u16::from_le_bytes(shdr[10..12].try_into().unwrap()) as usize;
    let blk_sz = u32::from_le_bytes(shdr[12..16].try_into().unwrap()) as u64;
    let total_blks = u32::from_le_bytes(shdr[16..20].try_into().unwrap()) as u64;
    let total_chunks = u32::from_le_bytes(shdr[20..24].try_into().unwrap());

    if file_hdr_sz > 28 {
        inp.seek(SeekFrom::Current((file_hdr_sz - 28) as i64))
            .map_err(|e| e.to_string())?;
    }

    let mut out = File::create(raw_path)
        .map_err(|e| format!("failed to create {}: {e}", raw_path.display()))?;
    out.set_len(blk_sz * total_blks).map_err(|e| e.to_string())?;

    let mut chdr = vec![0u8; chunk_hdr_sz.max(12)];
    for _ in 0..total_chunks {
        inp.read_exact(&mut chdr[..chunk_hdr_sz])
            .map_err(|e| e.to_string())?;
        let chunk_type = u16::from_le_bytes(chdr[0..2].try_into().unwrap());
        let chunk_sz_blks = u32::from_le_bytes(chdr[4..8].try_into().unwrap()) as u64;
        let total_sz = u32::from_le_bytes(chdr[8..12].try_into().unwrap()) as u64;
        let data_bytes = total_sz.saturating_sub(chunk_hdr_sz as u64);
        let out_bytes = chunk_sz_blks * blk_sz;

        match chunk_type {
            CHUNK_TYPE_RAW => {
                let mut rem = out_bytes;
                let mut buf = vec![0u8; 64 * 1024];
                while rem > 0 {
                    let step = (rem as usize).min(buf.len());
                    inp.read_exact(&mut buf[..step]).map_err(|e| e.to_string())?;
                    out.write_all(&buf[..step]).map_err(|e| e.to_string())?;
                    rem -= step as u64;
                }
            }
            CHUNK_TYPE_FILL => {
                let mut fill = [0u8; 4];
                inp.read_exact(&mut fill).map_err(|e| e.to_string())?;
                let block: Vec<u8> = fill.iter().copied().cycle().take(blk_sz as usize).collect();
                for _ in 0..chunk_sz_blks {
                    out.write_all(&block).map_err(|e| e.to_string())?;
                }
            }
            CHUNK_TYPE_DONT_CARE => {
                out.seek(SeekFrom::Current(out_bytes as i64))
                    .map_err(|e| e.to_string())?;
            }
            CHUNK_TYPE_CRC32 => {
                inp.seek(SeekFrom::Current(data_bytes as i64))
                    .map_err(|e| e.to_string())?;
            }
            other => return Err(format!("unknown sparse chunk type {other:#06x}")),
        }
    }
    println!(
        "Unpacked sparse image -> {} ({} blocks x {} B)",
        raw_path.display(),
        total_blks,
        blk_sz
    );
    Ok(())
}

fn read_der_tlv(data: &[u8], pos: usize) -> Result<(u8, usize, usize), String> {
    if pos + 2 > data.len() {
        return Err("truncated ASN.1 DER header".into());
    }
    let tag = data[pos];
    let b1 = data[pos + 1];
    if (b1 & 0x80) == 0 {
        let len = b1 as usize;
        Ok((tag, pos + 2, len))
    } else {
        let nbytes = (b1 & 0x7F) as usize;
        if nbytes == 0 || nbytes > 4 || pos + 2 + nbytes > data.len() {
            return Err("unsupported DER length encoding".into());
        }
        let mut len = 0usize;
        for &b in &data[pos + 2..pos + 2 + nbytes] {
            len = (len << 8) | (b as usize);
        }
        Ok((tag, pos + 2 + nbytes, len))
    }
}

fn cmd_im4p_info(path: &Path) -> Result<(), String> {
    let data = fs::read(path).map_err(|e| format!("failed to read {}: {e}", path.display()))?;
    let (seq_tag, mut pos, seq_len) = read_der_tlv(&data, 0)?;
    if seq_tag != 0x30 || pos + seq_len > data.len() {
        return Err("not a valid DER SEQUENCE (IM4P)".into());
    }
    let (_, magic_off, magic_len) = read_der_tlv(&data, pos)?;
    let magic = String::from_utf8_lossy(&data[magic_off..magic_off + magic_len]);
    pos = magic_off + magic_len;
    let (_, type_off, type_len) = read_der_tlv(&data, pos)?;
    let fourcc = String::from_utf8_lossy(&data[type_off..type_off + type_len]);
    pos = type_off + type_len;
    let (_, desc_off, desc_len) = read_der_tlv(&data, pos)?;
    let desc = String::from_utf8_lossy(&data[desc_off..desc_off + desc_len]);
    pos = desc_off + desc_len;
    let (_, pay_off, pay_len) = read_der_tlv(&data, pos)?;

    println!("Container : {magic}");
    println!("FourCC    : {fourcc}");
    println!("Desc      : {desc}");
    println!("Payload   : {pay_len} bytes @ offset {pay_off:#x}");
    Ok(())
}

fn cmd_fw_extract(list_path: &Path, out_dir: &Path) -> Result<(), String> {
    let list_txt = fs::read_to_string(list_path)
        .map_err(|e| format!("failed to read {}: {e}", list_path.display()))?;
    fs::create_dir_all(out_dir).map_err(|e| e.to_string())?;

    for raw in list_txt.lines() {
        let remote = raw.split('#').next().unwrap_or("").trim();
        if remote.is_empty() {
            continue;
        }
        let fname = Path::new(remote)
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or_else(|| format!("bad path '{remote}'"))?;
        let dest = out_dir.join(fname);
        let status = Command::new("adb")
            .args(["pull", remote, dest.to_str().unwrap_or(fname)])
            .output()
            .map_err(|e| format!("failed to run adb: {e}"))?;
        if status.status.success() && dest.exists() {
            let bytes = fs::read(&dest).map_err(|e| e.to_string())?;
            println!("PULLED  {} -> {} (sha256={})", remote, dest.display(), sha256_hex(&bytes));
        } else {
            println!("MISSING {} (not present on current ROM)", remote);
        }
    }
    Ok(())
}

// Pure-Rust FIPS 180-4 SHA-1 for Android Boot Image v2 20-byte header ID (`outbuf[576..596]`)
fn sha1_bytes(data: &[u8]) -> [u8; 20] {
    let mut h0: u32 = 0x6745_2301;
    let mut h1: u32 = 0xEFCD_AB89;
    let mut h2: u32 = 0x98BA_DCFE;
    let mut h3: u32 = 0x1032_5476;
    let mut h4: u32 = 0xC3D2_E1F0;

    let bit_len = (data.len() as u64) * 8;
    let mut padded = data.to_vec();
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0x00);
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

fn align_up(n: usize, align: usize) -> usize {
    (n + align - 1) / align * align
}

fn gunzip_bytes(input: &[u8]) -> Result<Vec<u8>, String> {
    let mut dec = GzDecoder::new(input);
    let mut out = Vec::new();
    dec.read_to_end(&mut out)
        .map_err(|e| format!("gunzip failed: {e}"))?;
    Ok(out)
}

/// RFC 1952 gzip level-9 with fixed Unix OS byte `3` (`1f 8b 08 00 00 00 00 00 02 03`),
/// matching Open Mapple's `mapple-install.c` `gzip9()` deterministic header.
fn gzip9_unix(input: &[u8]) -> Result<Vec<u8>, String> {
    let mut out = Vec::with_capacity(input.len() / 2 + 64);
    out.extend_from_slice(&[0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 2, 3]);
    {
        let mut enc = DeflateEncoder::new(&mut out, Compression::best());
        enc.write_all(input)
            .map_err(|e| format!("deflate write failed: {e}"))?;
        enc.finish()
            .map_err(|e| format!("deflate finish failed: {e}"))?;
    }
    let mut crc = Crc::new();
    crc.update(input);
    out.extend_from_slice(&crc.sum().to_le_bytes());
    out.extend_from_slice(&(input.len() as u32).to_le_bytes());
    Ok(out)
}

struct ParsedBootV2 {
    header_page: Vec<u8>,
    page_size: usize,
    kernel_addr: u32,
    ramdisk_addr: u32,
    dtb_addr: u64,
    parts: [Vec<u8>; 5], // 0=kernel, 1=ramdisk, 2=second, 3=recovery_dtbo, 4=dtb
}

fn parse_boot_v2(raw: &[u8]) -> Result<ParsedBootV2, String> {
    if raw.len() < 2048 || &raw[..8] != BOOT_MAGIC {
        return Err("not an ANDROID! boot image".into());
    }
    let header_version = u32::from_le_bytes(raw[40..44].try_into().unwrap());
    if header_version != 2 {
        return Err(format!("expected Android boot image header v2, got v{header_version}"));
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
    let kernel_addr = u32::from_le_bytes(raw[12..16].try_into().unwrap());
    let ramdisk_addr = u32::from_le_bytes(raw[20..24].try_into().unwrap());
    let dtb_addr = u64::from_le_bytes(raw[1652..1660].try_into().unwrap());

    let mut off = page_size;
    let mut parts: [Vec<u8>; 5] = Default::default();
    for i in 0..5 {
        let sz = sizes[i];
        if off + sz > raw.len() {
            return Err(format!("boot image part {i} ({sz} B @ {off}) exceeds file length {}", raw.len()));
        }
        parts[i] = raw[off..off + sz].to_vec();
        off += align_up(sz, page_size);
    }
    Ok(ParsedBootV2 {
        header_page: raw[..page_size].to_vec(),
        page_size,
        kernel_addr,
        ramdisk_addr,
        dtb_addr,
        parts,
    })
}

fn assemble_boot_v2(b: &ParsedBootV2) -> Result<Vec<u8>, String> {
    let mut total = b.page_size;
    for p in &b.parts {
        total += align_up(p.len(), b.page_size);
    }
    if total as u64 > ANGELICA_BOOT_PART_MAX_BYTES {
        return Err(format!(
            "assembled boot.img ({total} B) exceeds 64 MiB mmcblk0p33 limit ({ANGELICA_BOOT_PART_MAX_BYTES} B)"
        ));
    }
    let mut out = vec![0u8; total];
    out[..b.page_size].copy_from_slice(&b.header_page);
    out[8..12].copy_from_slice(&(b.parts[0].len() as u32).to_le_bytes());
    out[16..20].copy_from_slice(&(b.parts[1].len() as u32).to_le_bytes());
    out[24..28].copy_from_slice(&(b.parts[2].len() as u32).to_le_bytes());
    out[1632..1636].copy_from_slice(&(b.parts[3].len() as u32).to_le_bytes());
    out[1648..1652].copy_from_slice(&(b.parts[4].len() as u32).to_le_bytes());

    let mut sha1_in = Vec::new();
    let mut off = b.page_size;
    for p in &b.parts {
        sha1_in.extend_from_slice(p);
        sha1_in.extend_from_slice(&(p.len() as u32).to_le_bytes());
        out[off..off + p.len()].copy_from_slice(p);
        off += align_up(p.len(), b.page_size);
    }
    out[576..608].fill(0);
    let id = sha1_bytes(&sha1_in);
    out[576..596].copy_from_slice(&id);
    Ok(out)
}

fn find_macho_sym_va(macho: &[u8], want: &str) -> Result<Option<u64>, String> {
    if macho.len() < 32 || u32::from_le_bytes(macho[0..4].try_into().unwrap()) != MH_MAGIC_64 {
        return Err("kernel file is not a 64-bit Mach-O (MH_MAGIC_64)".into());
    }
    let ncmds = u32::from_le_bytes(macho[16..20].try_into().unwrap()) as usize;
    let mut lc_off = 32usize;
    for _ in 0..ncmds {
        if lc_off + 8 > macho.len() {
            break;
        }
        let cmd = u32::from_le_bytes(macho[lc_off..lc_off + 4].try_into().unwrap());
        let cmdsize = u32::from_le_bytes(macho[lc_off + 4..lc_off + 8].try_into().unwrap()) as usize;
        if cmd == LC_SYMTAB && lc_off + 24 <= macho.len() {
            let symoff = u32::from_le_bytes(macho[lc_off + 8..lc_off + 12].try_into().unwrap()) as usize;
            let nsyms = u32::from_le_bytes(macho[lc_off + 12..lc_off + 16].try_into().unwrap()) as usize;
            let stroff = u32::from_le_bytes(macho[lc_off + 16..lc_off + 20].try_into().unwrap()) as usize;
            let strsize = u32::from_le_bytes(macho[lc_off + 20..lc_off + 24].try_into().unwrap()) as usize;
            if stroff + strsize > macho.len() || symoff + nsyms * 16 > macho.len() {
                return Err("truncated Mach-O LC_SYMTAB".into());
            }
            let strs = &macho[stroff..stroff + strsize];
            let want_bytes = want.as_bytes();
            for i in 0..nsyms {
                let ent = &macho[symoff + i * 16..symoff + (i + 1) * 16];
                let strx = u32::from_le_bytes(ent[0..4].try_into().unwrap()) as usize;
                if strx + want_bytes.len() < strs.len()
                    && &strs[strx..strx + want_bytes.len()] == want_bytes
                    && strs[strx + want_bytes.len()] == 0
                {
                    let val = u64::from_le_bytes(ent[8..16].try_into().unwrap());
                    return Ok(Some(val));
                }
            }
        }
        if cmdsize < 8 {
            break;
        }
        lc_off += cmdsize;
    }
    Ok(None)
}

fn pack_xnup(items: &[(&str, &[u8])]) -> Vec<u8> {
    let mut body = Vec::new();
    for &(name, data) in items {
        let mut ent = [0u8; 24];
        let nb = name.as_bytes();
        let copy_len = nb.len().min(15);
        ent[..copy_len].copy_from_slice(&nb[..copy_len]);
        ent[16..20].copy_from_slice(&(data.len() as u32).to_le_bytes());
        body.extend_from_slice(&ent);
        body.extend_from_slice(data);
        let pad = align_up(data.len(), 16) - data.len();
        body.extend(std::iter::repeat_n(0u8, pad));
    }
    let mut out = Vec::with_capacity(8 + body.len());
    out.extend_from_slice(&XNUP_MAGIC.to_le_bytes());
    out.extend_from_slice(&(body.len() as u32).to_le_bytes());
    out.extend_from_slice(&body);
    out
}

/// Patches `xnu.bin` (`MAPPLEPL`) with `angelica`-safe boot-args (`mp_bootrec=0 mp_mem4g=0 mp_fb_flip=0 ...`)
/// AND sets `0xff000000` alpha on `_vc_colors` (32-bpp column) so XNU `-v` console text is opaque on
/// MediaTek `DISP_OVL0`, then emits `<out-xnu.bin>` and `<out-xnup.bin>`.
fn cmd_payload_prep(
    kernel_path: &Path,
    in_xnu_path: &Path,
    shim_path: &Path,
    out_xnu_path: &Path,
    out_xnup_path: &Path,
    cmdline: &str,
) -> Result<(), String> {
    let kernel = fs::read(kernel_path)
        .map_err(|e| format!("failed to read {}: {e}", kernel_path.display()))?;
    let mut xnu = fs::read(in_xnu_path)
        .map_err(|e| format!("failed to read {}: {e}", in_xnu_path.display()))?;
    let shim = fs::read(shim_path)
        .map_err(|e| format!("failed to read {}: {e}", shim_path.display()))?;

    if xnu.len() < MAPPLEPL_SEGS_OFF || &xnu[..8] != MAPPLEPL_MAGIC {
        return Err(format!("{} is not a valid MAPPLEPL payload", in_xnu_path.display()));
    }
    if cmdline.len() >= BOOT_LINE_LENGTH {
        return Err(format!(
            "cmdline length {} >= BOOT_LINE_LENGTH ({BOOT_LINE_LENGTH})",
            cmdline.len()
        ));
    }
    let version = u32::from_le_bytes(xnu[8..12].try_into().unwrap());
    let nsegs = u32::from_le_bytes(xnu[12..16].try_into().unwrap()) as usize;
    let phys_base = u64::from_le_bytes(xnu[0x38..0x40].try_into().unwrap());
    let mem_size = u64::from_le_bytes(xnu[0x40..0x48].try_into().unwrap());
    if version != 1 || xnu.len() < MAPPLEPL_SEGS_OFF + nsegs * 32 {
        return Err("corrupt MAPPLEPL header or segment table".into());
    }

    // 1. Update 608-byte NUL-terminated cmdline at 0x48
    xnu[MAPPLEPL_CMDLINE_OFF..MAPPLEPL_CMDLINE_OFF + BOOT_LINE_LENGTH].fill(0);
    xnu[MAPPLEPL_CMDLINE_OFF..MAPPLEPL_CMDLINE_OFF + cmdline.len()]
        .copy_from_slice(cmdline.as_bytes());

    // 2. Patch `_vc_colors` 32-bpp column (`c[i * 4 + 2] |= 0xff000000`) inside MAPPLEPL segment data
    let mut vc_patched = false;
    if let Some(vc_va) = find_macho_sym_va(&kernel, "_vc_colors")? {
        for s_idx in 0..nsegs {
            let base = MAPPLEPL_SEGS_OFF + s_idx * 32;
            let vmaddr = u64::from_le_bytes(xnu[base..base + 8].try_into().unwrap());
            let file_off = u64::from_le_bytes(xnu[base + 16..base + 24].try_into().unwrap());
            let file_size = u64::from_le_bytes(xnu[base + 24..base + 32].try_into().unwrap());
            if vc_va >= vmaddr && vc_va + 128 <= vmaddr + file_size {
                let off = (file_off + (vc_va - vmaddr)) as usize;
                if off + 128 <= xnu.len() {
                    for i in 0..8 {
                        let cell = off + (i * 4 + 2) * 4;
                        let cur = u32::from_le_bytes(xnu[cell..cell + 4].try_into().unwrap());
                        xnu[cell..cell + 4].copy_from_slice(&(cur | 0xFF00_0000).to_le_bytes());
                    }
                    vc_patched = true;
                }
                break;
            }
        }
    }

    for p in [out_xnu_path, out_xnup_path] {
        if let Some(parent) = p.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent).map_err(|e| e.to_string())?;
            }
        }
    }
    fs::write(out_xnu_path, &xnu)
        .map_err(|e| format!("failed to write {}: {e}", out_xnu_path.display()))?;

    let kver = b"mapple-mt6765-angelica\0";
    let xnup = pack_xnup(&[
        ("kernel.ver", kver),
        ("shim", &shim),
        ("xnu", &xnu),
    ]);
    fs::write(out_xnup_path, &xnup)
        .map_err(|e| format!("failed to write {}: {e}", out_xnup_path.display()))?;

    println!(
        "Prepared MAPPLEPL -> {} ({} B, phys={:#x}+{:#x}, _vc_colors alpha patched={}, sha256={})",
        out_xnu_path.display(),
        xnu.len(),
        phys_base,
        mem_size,
        vc_patched,
        sha256_hex(&xnu)
    );
    println!("  cmdline : {cmdline}");
    println!(
        "Prepared XNUP     -> {} ({} B, sha256={})",
        out_xnup_path.display(),
        xnup.len(),
        sha256_hex(&xnup)
    );
    Ok(())
}

/// Builds a standalone XNU Android Boot Image v2 (`angelica-shim.Image.gz` + `xnu.bin` + stock `dtb`)
/// suitable for `fastboot boot` or single-image test flashing.
fn cmd_boot_pack(
    stock_boot_path: &Path,
    shim_gz_path: &Path,
    xnu_bin_path: &Path,
    out_boot_path: &Path,
) -> Result<(), String> {
    let raw_boot = fs::read(stock_boot_path)
        .map_err(|e| format!("failed to read {}: {e}", stock_boot_path.display()))?;
    let shim_gz = fs::read(shim_gz_path)
        .map_err(|e| format!("failed to read {}: {e}", shim_gz_path.display()))?;
    let xnu_bin = fs::read(xnu_bin_path)
        .map_err(|e| format!("failed to read {}: {e}", xnu_bin_path.display()))?;

    if xnu_bin.len() < MAPPLEPL_SEGS_OFF || &xnu_bin[..8] != MAPPLEPL_MAGIC {
        return Err(format!("{} is not a MAPPLEPL payload", xnu_bin_path.display()));
    }
    let phys_base = u64::from_le_bytes(xnu_bin[0x38..0x40].try_into().unwrap());

    let mut b = parse_boot_v2(&raw_boot)?;
    let rd_start = b.ramdisk_addr as u64;
    let rd_end = rd_start + xnu_bin.len() as u64;
    let dtb_end = b.dtb_addr + b.parts[4].len() as u64;

    if rd_end > phys_base {
        return Err(format!(
            "ramdisk ({rd_start:#x}..{rd_end:#x}) overlaps XNU phys_base ({phys_base:#x})"
        ));
    }
    if rd_start < dtb_end && b.dtb_addr < rd_end {
        return Err(format!(
            "ramdisk ({rd_start:#x}..{rd_end:#x}) overlaps DTB ({:#x}..{dtb_end:#x})",
            b.dtb_addr
        ));
    }
    if rd_end > 0x7EC5_0000 {
        return Err(format!(
            "ramdisk end ({rd_end:#x}) encroaches on LK framebuffer (0x7ec50000)"
        ));
    }

    b.parts[0] = shim_gz;
    b.parts[1] = xnu_bin;
    let out = assemble_boot_v2(&b)?;

    if let Some(parent) = out_boot_path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| e.to_string())?;
        }
    }
    fs::write(out_boot_path, &out)
        .map_err(|e| format!("failed to write {}: {e}", out_boot_path.display()))?;

    println!(
        "Packed XNU boot image -> {} ({} bytes / {:.2} MiB, sha256={})",
        out_boot_path.display(),
        out.len(),
        out.len() as f64 / (1024.0 * 1024.0),
        sha256_hex(&out)
    );
    println!(
        "  Layout verified : shim @ {:#010x} | DTB @ {:#010x}..{dtb_end:#010x} | XNU payload @ {rd_start:#010x}..{rd_end:#010x} | FB @ 0x7ec50000 | XNU RAM @ {phys_base:#010x}",
        b.kernel_addr, b.dtb_addr
    );
    Ok(())
}

/// Implements Open Mapple's `mapple-install.c` `chain()` in pure Rust:
/// `mtkloader.bin` @ `0x0` + stock Android `Image` @ `0x40000` + `xnup.bin` @ `0x40000 + align16(android_n)`,
/// gzip9-compressed with OS byte `3` into a dual-boot Android Boot Image v2.
fn cmd_boot_chain(
    stock_boot_path: &Path,
    loader_path: &Path,
    xnup_path: &Path,
    out_boot_path: &Path,
) -> Result<(), String> {
    let raw_boot = fs::read(stock_boot_path)
        .map_err(|e| format!("failed to read {}: {e}", stock_boot_path.display()))?;
    let loader = fs::read(loader_path)
        .map_err(|e| format!("failed to read {}: {e}", loader_path.display()))?;
    let xnup = fs::read(xnup_path)
        .map_err(|e| format!("failed to read {}: {e}", xnup_path.display()))?;

    if loader.len() < 0x40 || &loader[0x38..0x3C] != b"ARM\x64" || loader.len() > CHAIN_OFFSET {
        return Err(format!(
            "{} is not an ARM64 Image <= {CHAIN_OFFSET} bytes (got {} B)",
            loader_path.display(),
            loader.len()
        ));
    }
    if xnup.len() < 8 || u32::from_le_bytes(xnup[0..4].try_into().unwrap()) != XNUP_MAGIC {
        return Err(format!("{} does not start with XNUP magic", xnup_path.display()));
    }

    let mut b = parse_boot_v2(&raw_boot)?;
    let img = if b.parts[0].starts_with(&[0x1f, 0x8b]) {
        gunzip_bytes(&b.parts[0])?
    } else {
        b.parts[0].clone()
    };
    if img.len() < 0x40 || &img[0x38..0x3C] != b"ARM\x64" {
        return Err("boot.img kernel is not an ARM64 Image".into());
    }

    let res2 = u64::from_le_bytes(img[0x28..0x30].try_into().unwrap()) as usize;
    let android: &[u8] = if res2 != 0 {
        if img.len() < CHAIN_OFFSET + res2
            || &img[CHAIN_OFFSET + 0x38..CHAIN_OFFSET + 0x3C] != b"ARM\x64"
        {
            return Err("chained kernel missing inner Android ARM64 Image".into());
        }
        println!("Note: input boot.img already chained; re-chaining inner Android Image ({res2} B)");
        &img[CHAIN_OFFSET..CHAIN_OFFSET + res2]
    } else {
        &img
    };

    let android_n = android.len();
    let linux_size = u64::from_le_bytes(android[0x10..0x18].try_into().unwrap()) as usize;
    let payload_off = CHAIN_OFFSET + align_up(android_n, 16);
    let blob_n = payload_off + xnup.len();
    let total = (CHAIN_OFFSET + linux_size).max(blob_n);
    let image_span = (total + 0xFFFFF) & !0xFFFFFusize;

    let mut blob = vec![0u8; blob_n];
    blob[..loader.len()].copy_from_slice(&loader);
    blob[0x10..0x18].copy_from_slice(&(image_span as u64).to_le_bytes());
    blob[0x28..0x30].copy_from_slice(&(android_n as u64).to_le_bytes());
    blob[0x30..0x38].copy_from_slice(&(payload_off as u64).to_le_bytes());
    blob[CHAIN_OFFSET..CHAIN_OFFSET + android_n].copy_from_slice(android);
    blob[payload_off..payload_off + xnup.len()].copy_from_slice(&xnup);

    let gz = gzip9_unix(&blob)?;
    b.parts[0] = gz;
    let out = assemble_boot_v2(&b)?;

    if let Some(parent) = out_boot_path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| e.to_string())?;
        }
    }
    fs::write(out_boot_path, &out)
        .map_err(|e| format!("failed to write {}: {e}", out_boot_path.display()))?;

    println!(
        "Chained dual-boot image -> {} ({} bytes / {:.2} MiB, sha256={})",
        out_boot_path.display(),
        out.len(),
        out.len() as f64 / (1024.0 * 1024.0),
        sha256_hex(&out)
    );
    println!(
        "  Chain layout    : loader={} B @ +0x0 | Android Image={} B @ +0x40000 | XNUP={} B @ +{payload_off:#x} | gzip9={} B",
        loader.len(),
        android_n,
        xnup.len(),
        b.parts[0].len()
    );
    Ok(())
}

// Pure-Rust FIPS 180-4 SHA-256 so `angelica-tool` requires zero C/OpenSSL crates
fn sha256_hex(data: &[u8]) -> String {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];

    let bit_len = (data.len() as u64) * 8;
    let mut padded = data.to_vec();
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0x00);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in padded.chunks_exact(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes(chunk[i * 4..i * 4 + 4].try_into().unwrap());
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }
        for (dst, add) in h.iter_mut().zip([a, b, c, d, e, f, g, hh]) {
            *dst = dst.wrapping_add(add);
        }
    }
    let mut out = String::with_capacity(64);
    for word in h {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{word:08x}");
    }
    out
}

fn print_usage() {
    eprintln!(
        "angelica-tool 0.2.0 — Rust toolkit for ios-angelica (Xiaomi Redmi 9C / MT6765G)

Usage:
  angelica-tool hw-check [device/xiaomi/angelica/hardware.toml]
  angelica-tool adt <hardware.toml> <out.adt.bin>
  angelica-tool emmc-log <raw-log.bin>
  angelica-tool fw-extract [device/xiaomi/angelica/proprietary-files.txt] [firmware-extracted]
  angelica-tool boot-info <boot.img>
  angelica-tool payload-prep <kernel> <in-xnu.bin> <shim.Image> <out-xnu.bin> <out-xnup.bin> [--cmdline <str>]
  angelica-tool boot-pack <stock-boot.img> <shim.Image.gz> <xnu.bin> <out-boot.img>
  angelica-tool boot-chain <stock-boot.img> <mtkloader.bin> <xnup.bin> <out-dual-boot.img>
  angelica-tool simg2img <sparse.img> <raw.img>
  angelica-tool im4p-info <payload.im4p>"
    );
}

fn run() -> Result<(), String> {
    let args: Vec<String> = env::args().collect();
    let Some(cmd) = args.get(1).map(|s| s.as_str()) else {
        print_usage();
        return Ok(());
    };
    match cmd {
        "hw-check" => {
            let p = args
                .get(2)
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from("device/xiaomi/angelica/hardware.toml"));
            cmd_hw_check(&p)
        }
        "adt" => {
            if args.len() < 4 {
                return Err("usage: angelica-tool adt <hardware.toml> <out.adt.bin>".into());
            }
            cmd_adt(Path::new(&args[2]), Path::new(&args[3]))
        }
        "emmc-log" => {
            let Some(p) = args.get(2) else {
                return Err("usage: angelica-tool emmc-log <raw-log.bin>".into());
            };
            cmd_emmc_log(Path::new(p))
        }
        "fw-extract" => {
            let list = args
                .get(2)
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from("device/xiaomi/angelica/proprietary-files.txt"));
            let out = args
                .get(3)
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from("firmware-extracted"));
            cmd_fw_extract(&list, &out)
        }
        "boot-info" => {
            let Some(p) = args.get(2) else {
                return Err("usage: angelica-tool boot-info <boot.img>".into());
            };
            cmd_boot_info(Path::new(p))
        }
        "payload-prep" => {
            if args.len() < 7 {
                return Err(
                    "usage: angelica-tool payload-prep <kernel> <in-xnu.bin> <shim.Image> <out-xnu.bin> <out-xnup.bin> [--cmdline <str>]".into(),
                );
            }
            let cmdline = if args.len() >= 9 && args[7] == "--cmdline" {
                args[8].as_str()
            } else {
                DEFAULT_ANGELICA_CMDLINE
            };
            cmd_payload_prep(
                Path::new(&args[2]),
                Path::new(&args[3]),
                Path::new(&args[4]),
                Path::new(&args[5]),
                Path::new(&args[6]),
                cmdline,
            )
        }
        "boot-pack" => {
            if args.len() < 6 {
                return Err(
                    "usage: angelica-tool boot-pack <stock-boot.img> <shim.Image.gz> <xnu.bin> <out-boot.img>".into(),
                );
            }
            cmd_boot_pack(
                Path::new(&args[2]),
                Path::new(&args[3]),
                Path::new(&args[4]),
                Path::new(&args[5]),
            )
        }
        "boot-chain" => {
            if args.len() < 6 {
                return Err(
                    "usage: angelica-tool boot-chain <stock-boot.img> <mtkloader.bin> <xnup.bin> <out-dual-boot.img>".into(),
                );
            }
            cmd_boot_chain(
                Path::new(&args[2]),
                Path::new(&args[3]),
                Path::new(&args[4]),
                Path::new(&args[5]),
            )
        }
        "simg2img" => {
            if args.len() < 4 {
                return Err("usage: angelica-tool simg2img <sparse.img> <raw.img>".into());
            }
            cmd_simg2img(Path::new(&args[2]), Path::new(&args[3]))
        }
        "im4p-info" => {
            let Some(p) = args.get(2) else {
                return Err("usage: angelica-tool im4p-info <payload.im4p>".into());
            };
            cmd_im4p_info(Path::new(p))
        }
        "-h" | "--help" | "help" => {
            print_usage();
            Ok(())
        }
        other => {
            let _ = writeln!(io::stderr(), "unknown subcommand '{other}'");
            print_usage();
            Err(format!("unknown subcommand '{other}'"))
        }
    }
}

fn main() {
    if let Err(e) = run() {
        eprintln!("error: {e}");
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sha256_nist_abc() {
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }

    #[test]
    fn sha1_nist_abc() {
        assert_eq!(
            sha1_bytes(b"abc"),
            [
                0xa9, 0x99, 0x3e, 0x36, 0x47, 0x06, 0x81, 0x6a, 0xba, 0x3e, 0x25, 0x71, 0x78,
                0x50, 0xc2, 0x6c, 0x9c, 0xd0, 0xd8, 0x9d
            ]
        );
    }

    #[test]
    fn gzip9_unix_os_byte_and_roundtrip() {
        let sample = b"ios-angelica MT6765G boot-chain roundtrip payload test";
        let gz = gzip9_unix(sample).expect("gzip9_unix");
        assert_eq!(&gz[..10], &[0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 2, 3]);
        let un = gunzip_bytes(&gz).expect("gunzip");
        assert_eq!(un, sample);
    }

    #[test]
    fn catches_64gb_dandelion_lba_overflow_on_32gb_angelica() {
        let mut hw = HardwareMap::default();
        hw.codename = "angelica".into();
        hw.dram_base = 0x4000_0000;
        hw.dram_size = 0xc000_0000;
        hw.fb_width = 720;
        hw.fb_stride = 2944;
        hw.total_sectors = 61_071_360;
        hw.partitions.push(PartitionSpec {
            name: "flashinfo_wrong_64gb".into(),
            first_lba: 0x0747_3fdf, // dandelion 64 GB LBA = 122,109,919 > 61,071,360
            sectors: 0x7000,
        });
        assert!(validate_hardware(&hw).is_err());
    }
}
