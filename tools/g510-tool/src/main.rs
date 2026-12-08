// SPDX-License-Identifier: MIT
//! `g510-tool`: central host build, phone staging, and boot-debug CLI for
//! General Mobile GM 21 Plus (`G510`, MediaTek MT6765G).
//!
//! Follows the crate-reuse rules in `AGENTS.md`:
//! - Uses `crates.io` libraries (`clap`, `anyhow`, `flate2`, `crc32fast`, `sha1`, `sha2`,
//!   `object`, `addr2line`, `plist`, `android-sparse`, `lzfse_rust`, `ureq`).
//! - Imports `akshaynexus/OneiOS` MIT crates (`oneios-json` everywhere, plus `oneios-common`,
//!   `oneios-ksym`, `oneios-sym`, `oneios-log`, `oneios-ioslog`, `oneios-a64`, `oneios-image`,
//!   `oneios-ios`, `oneios-tweaks`, `oneios-phone` on Unix).
//! - Delegates to installed `op10tool` (`akshaynexus/iOSPlus10`) and `oneios-tool`
//!   (`akshaynexus/OneiOS`) rather than reimplementing their protocols.

use anyhow::{bail, Context, Result};
use clap::{Parser, Subcommand, ValueEnum};
use flate2::read::GzDecoder;
use flate2::write::DeflateEncoder;
use flate2::Compression;
use object::{Object, ObjectSymbol};
use sha1::Sha1;
use sha2::{Digest, Sha256};
use std::fs;
use std::io::{Read as IoRead, Write as IoWrite};
use std::net::UdpSocket;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

mod winusb;

// Link Unix OneiOS crates when building on Linux/macOS so Cargo verifies & exposes them.
#[cfg(unix)]
use oneios_common as _;
#[cfg(unix)]
use oneios_ksym as _;
#[cfg(unix)]
use oneios_sym as _;
#[cfg(unix)]
use oneios_log as _;
#[cfg(unix)]
use oneios_ioslog as _;
#[cfg(unix)]
use oneios_a64 as _;
#[cfg(unix)]
use oneios_image as _;
#[cfg(unix)]
use oneios_ios as _;
#[cfg(unix)]
use oneios_tweaks as _;
#[cfg(unix)]
use oneios_phone as _;

const BOOT_MAGIC: &[u8; 8] = b"ANDROID!";
const BOOT_PART_MAX: usize = 32 * 1024 * 1024;
const FB_VERIFIED_BASE: u64 = g510_hw::FB_BASE;
const CHAIN_OFFSET: usize = 0x4_0000;
const XNUP_MAGIC: u32 = 0x5055_4E58;
const ADT_MAGIC: &[u8; 8] = b"G510ADT1";
const BOOT_XNU_FLAG: &str = "OPENMAPPLE:BOOT-XNU";

fn sh_single_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

fn adb_su_command(remote_cmd: &str) -> String {
    let q = sh_single_quote(remote_cmd);
    format!("if [ -x /debug_ramdisk/su ]; then exec /debug_ramdisk/su -c {q}; else exec su -c {q}; fi")
}

const CRITICAL_PARTITIONS: &[(&str, u64)] = &[
    ("lk_a", 2048 * 512),
    ("lk_b", 2048 * 512),
    ("boot_a", 65536 * 512),
    ("boot_b", 65536 * 512),
    ("dtbo_a", 16384 * 512),
    ("dtbo_b", 16384 * 512),
    ("vbmeta_a", 16384 * 512),
    ("vbmeta_b", 16384 * 512),
    ("flashinfo", 32768 * 512),
];

#[derive(Parser)]
#[command(name = "g510-tool", version, about = "Central build, phone & boot-debug CLI for GM 21 Plus (G510)")]
struct Cli {
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(Clone, Copy, Debug, ValueEnum)]
enum LogMode {
    Usb,
    Adb,
}

#[derive(Subcommand)]
enum Cmd {
    /// Capture and decode persistent 8-slot NEGRBLOG boot logs (ADB flashinfo/pstore, live USB 5141, or dump file)
    BootLog {
        /// Pull flashinfo (mmcblk0p46) + pstore read-only over ADB before decoding
        #[arg(long)]
        adb: bool,
        /// Query live XNU USB command server (UDP 5141) via op10tool
        #[arg(long)]
        usb: bool,
        /// Decode an existing flashinfo/userdata dump file
        #[arg(long)]
        file: Option<PathBuf>,
        /// Output directory for decoded per-boot logs
        #[arg(long, default_value = "backups/logs/decoded")]
        out: PathBuf,
        /// Number of recent boots to decode
        #[arg(long)]
        count: Option<usize>,
        /// Phone USB IP address for --usb mode
        #[arg(long, default_value = "192.168.7.2")]
        host: String,
        /// Write a fresh 4096-byte NEGRBLOG superblock to a file
        #[arg(long)]
        mkarea: Option<PathBuf>,
    },
    /// Extract the latest panic report from logs/dumps and symbolize against a Mach-O kernel
    Panic {
        /// Path to console/panic text log (defaults to newest file in backups/logs)
        #[arg(long)]
        file: Option<PathBuf>,
        /// Unstripped Mach-O XNU kernel or .dSYM binary for symbol + DWARF line resolution
        #[arg(long)]
        kernel: Option<PathBuf>,
    },
    /// Stream live console logs (UDP 5140 over USB on native boot, or ADB pstore/dmesg/hosted log)
    Log {
        /// Keep streaming continuously
        #[arg(short, long)]
        follow: bool,
        /// Transport channel: `usb` (UDP 5140 native gadget) or `adb` (Android/OneiOS)
        #[arg(long, value_enum, default_value_t = LogMode::Usb)]
        mode: LogMode,
        /// Phone USB IP address (sent `settime` wake packet on UDP 5141)
        #[arg(long, default_value = "192.168.7.2")]
        host: String,
        /// Local UDP port receiving XNU console datagrams
        #[arg(long, default_value_t = 5140)]
        port: u16,
    },
    /// Send commands to the XNU USB command server on UDP 5141 (wraps `op10tool ctl`)
    #[command(trailing_var_arg = true)]
    Ctl {
        #[arg(allow_hyphen_values = true, required = true)]
        args: Vec<String>,
    },
    /// Check connected G510 over ADB, pull/verify read-only partition backups, or run `oneios-tool phone`
    #[command(subcommand)]
    Phone(PhoneCmd),
    /// Verify `hardware.toml` matches the connected G510 over ADB
    HwCheck {
        /// Path to hardware.toml (supports positional or `--hardware`)
        #[arg(long = "hardware")]
        hardware_flag: Option<PathBuf>,
        pos_hardware: Option<PathBuf>,
    },
    /// Pack a ramdisk-based boot.img v2
    BootPack {
        stock_boot: PathBuf,
        shim_gz: PathBuf,
        xnu_bin: PathBuf,
        out_boot: PathBuf,
    },
    /// Build Open Mapple `lk-chain` boot.img (mtkloader + stock Android Image + XNUP)
    BootChain {
        stock_boot: PathBuf,
        android_image: PathBuf,
        mtkloader_image: PathBuf,
        xnup_bin: PathBuf,
        out_boot: PathBuf,
        /// Optional host `~/.android/adbkey.pub` to inject Magisk `overlay.d` zero-touch ADB, root (`uid 2000`), and Setup Wizard skip into Android ramdisk
        #[arg(long = "dev-adb-key")]
        dev_adb_key: Option<PathBuf>,
    },
    /// Inspect an Android boot.img v2 header and sizes
    BootInfo {
        boot_img: PathBuf,
    },
    /// Print raw ASCII text from a linear eMMC sector log dump
    EmmcLog {
        dump_bin: PathBuf,
    },
    /// Compile `hardware.toml` into deterministic `G510ADT1` binary board descriptor
    Adt {
        hardware_toml: PathBuf,
        out_bin: PathBuf,
    },
    /// Validate and print a compiled `G510ADT1` binary board descriptor
    AdtCheck {
        adt_bin: PathBuf,
    },
    /// Arm one-shot `OPENMAPPLE:BOOT-XNU` flag in ramoops over root ADB and reboot Android straight into Darwin/XNU (hands-free VOL- equivalent)
    #[command(visible_alias = "boot-xnu")]
    RebootXnu,
    /// Send a command to live XNU over native Windows WinUSB (`1209:0002` Mapple link)
    #[command(trailing_var_arg = true)]
    UsbCmd {
        /// Command timeout in seconds
        #[arg(long, default_value_t = 5)]
        timeout: u64,
        /// Allow commands guarded against older unpatched MT6781 MMIO paths
        #[arg(long)]
        force: bool,
        #[arg(allow_hyphen_values = true, required = true)]
        args: Vec<String>,
    },
    /// Stream live XNU kernel logs over native Windows WinUSB (`1209:0002` Mapple link)
    UsbLog {
        /// Stream continuously until interrupted
        #[arg(short, long)]
        follow: bool,
        /// Capture duration in seconds when `--follow` is not set
        #[arg(long, default_value_t = 5)]
        duration: u64,
        /// Optional log file path to append output
        #[arg(long)]
        out: Option<PathBuf>,
    },
    /// Push a local file onto live XNU `iosroot` over native Windows WinUSB (`1209:0002`)
    UsbPush {
        /// Octal file mode (e.g. `0644` or `0755`)
        #[arg(long, default_value = "0644")]
        mode: String,
        local_file: PathBuf,
        remote_path: String,
    },
    /// Pull a file from live XNU `iosroot` over native Windows WinUSB (`1209:0002`)
    UsbPull {
        remote_path: String,
        local_file: PathBuf,
    },
}

#[derive(Subcommand)]
enum PhoneCmd {
    /// Print non-personal G510 hardware, slot, and bootloader state as JSON
    Status,
    /// Pull read-only partition backups (`boot_a`, `boot_b`, `lk_a`, `lk_b`, `dtbo_*`, `vbmeta_*`, `flashinfo`) via root ADB
    BackupPull {
        #[arg(long, default_value = "backups/partitions")]
        dir: PathBuf,
    },
    /// Verify SHA-256 digests and exact byte sizes of partition backups before any boot test
    BackupCheck {
        #[arg(long, default_value = "backups/partitions")]
        dir: PathBuf,
    },
    /// Delegate hosted-mode phone commands directly to `oneios-tool phone`
    #[command(trailing_var_arg = true)]
    Oneios {
        #[arg(allow_hyphen_values = true)]
        args: Vec<String>,
    },
}

fn find_tool(bin: &str) -> PathBuf {
    if let Ok(home) = std::env::var("USERPROFILE").or_else(|_| std::env::var("HOME")) {
        let ext = if cfg!(windows) { ".exe" } else { "" };
        let candidate = PathBuf::from(home).join(".cargo").join("bin").join(format!("{bin}{ext}"));
        if candidate.is_file() {
            return candidate;
        }
    }
    PathBuf::from(bin)
}

fn sha1_bytes(data: &[u8]) -> [u8; 20] {
    let mut h = Sha1::new();
    h.update(data);
    h.finalize().into()
}

fn sha256_hex(data: &[u8]) -> String {
    let mut h = Sha256::new();
    h.update(data);
    hex_bytes(&h.finalize())
}

fn hex_bytes(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut s = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        s.push(DIGITS[(b >> 4) as usize] as char);
        s.push(DIGITS[(b & 0x0F) as usize] as char);
    }
    s
}

fn parse_physical_adb_devices(adb_devices_stdout: &str) -> Vec<String> {
    let mut devs = Vec::new();
    for line in adb_devices_stdout.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with("List of devices") {
            continue;
        }
        let mut parts = trimmed.split_whitespace();
        let Some(serial) = parts.next() else {
            continue;
        };
        let Some(state) = parts.next() else {
            continue;
        };
        if state != "device" {
            continue;
        }
        if serial.starts_with("emulator-")
            || serial.starts_with("127.0.0.1:")
            || serial.starts_with("localhost:")
        {
            continue;
        }
        devs.push(serial.to_string());
    }
    devs
}

fn adb_device_args() -> Result<Vec<String>> {
    let out = Command::new("adb")
        .arg("devices")
        .output()
        .context("failed to run `adb devices`")?;
    if !out.status.success() {
        bail!(
            "`adb devices` exited with {}: {}",
            out.status,
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }
    let devs = parse_physical_adb_devices(&String::from_utf8_lossy(&out.stdout));
    if devs.is_empty() {
        bail!("no physical ADB device connected (check USB cable / Android boot state)");
    }
    Ok(vec!["-s".into(), devs[0].clone()])
}

fn adb_prop(name: &str) -> Option<String> {
    let dev_args = adb_device_args().ok()?;
    let out = Command::new("adb")
        .args(&dev_args)
        .args(["shell", "getprop", name])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let v = String::from_utf8_lossy(&out.stdout).trim().to_string();
    (!v.is_empty()).then_some(v)
}

fn adb_root_bytes(remote_cmd: &str) -> Result<Vec<u8>> {
    let dev_args = adb_device_args()?;
    let su_cmd = adb_su_command(remote_cmd);
    let out = Command::new("adb")
        .args(&dev_args)
        .args(["exec-out", &su_cmd])
        .output()
        .context("failed to run root `adb exec-out`")?;
    if !out.status.success() {
        bail!(
            "adb root command `{remote_cmd}` exited with {}: {}",
            out.status,
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }
    Ok(out.stdout)
}

fn build_reboot_xnu_remote_cmd() -> String {
    format!(
        "echo 1 > /proc/mtprintk 2>/dev/null || true; \
TMPF=/data/local/tmp/.g510_boot_xnu; \
printf '<0>{flag} {flag}\\n' > \"$TMPF\" 2>/dev/null || {{ TMPF=/dev/.g510_boot_xnu; printf '<0>{flag} {flag}\\n' > \"$TMPF\"; }}; \
if [ -e /dev/pmsg0 ]; then dd if=\"$TMPF\" of=/dev/pmsg0 bs=256 2>/dev/null || true; fi; \
dd if=\"$TMPF\" of=/dev/kmsg bs=256 2>/dev/null; \
dd if=\"$TMPF\" of=/dev/kmsg bs=256 2>/dev/null; \
rm -f \"$TMPF\" 2>/dev/null || true; \
sync; \
(sleep 0.2; reboot) >/dev/null 2>&1 &",
        flag = BOOT_XNU_FLAG
    )
}

fn cmd_reboot_xnu() -> Result<()> {
    let dev_args = adb_device_args()?;
    let model = adb_prop("ro.product.model").unwrap_or_else(|| "G510".into());
    let remote_cmd = build_reboot_xnu_remote_cmd();
    let su_cmd = adb_su_command(&remote_cmd);
    let out = Command::new("adb")
        .args(&dev_args)
        .args(["shell", &su_cmd])
        .output()
        .context("failed to arm OPENMAPPLE:BOOT-XNU over root ADB")?;
    if !out.status.success() {
        bail!(
            "reboot-xnu adb shell exited with {}: {}",
            out.status,
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }
    println!(
        "Armed one-shot {BOOT_XNU_FLAG} in ramoops ({model}); rebooting G510 directly into Darwin/XNU..."
    );
    Ok(())
}

// --- Central debug commands (`boot-log`, `panic`, `log`, `ctl`, `phone`) ---

fn cmd_boot_log(
    adb: bool,
    usb: bool,
    file: Option<PathBuf>,
    out_dir: PathBuf,
    count: Option<usize>,
    host: String,
    mkarea: Option<PathBuf>,
) -> Result<()> {
    let op10 = find_tool("op10tool");
    if let Some(target) = mkarea {
        if let Some(parent) = target.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)?;
            }
        }
        let status = Command::new(&op10)
            .arg("bootlog")
            .arg("--mkarea")
            .arg(&target)
            .status();
        match status {
            Ok(s) if s.success() => return Ok(()),
            _ => {
                let mut sb = [0u8; g510_hw::NBL_BLOCK];
                g510_hw::build_negrblog_superblock(&mut sb);
                fs::write(&target, sb)?;
                println!(
                    "{}: wrote NEGRBLOG superblock ({} B, g510-hw)",
                    target.display(),
                    g510_hw::NBL_BLOCK
                );
                return Ok(());
            }
        }
    }

    let dump_path = if usb {
        None
    } else if let Some(f) = file {
        Some(f)
    } else {
        // Default or `--adb`: pull `flashinfo` (`mmcblk0p46`) + pstore read-only via ADB.
        let logs_dir = Path::new("backups/logs");
        fs::create_dir_all(logs_dir)?;
        let flash_dump = logs_dir.join("flashinfo-latest.bin");
        println!("Pulling flashinfo (/dev/block/by-name/flashinfo) read-only via ADB...");
        let bytes = adb_root_bytes("cat /dev/block/by-name/flashinfo")?;
        fs::write(&flash_dump, &bytes)?;
        println!(
            "Saved {} ({} B, sha256={})",
            flash_dump.display(),
            bytes.len(),
            sha256_hex(&bytes)
        );
        if let Ok(pstore) = adb_root_bytes("cat /sys/fs/pstore/* 2>/dev/null || true") {
            if !pstore.is_empty() {
                let pstore_path = logs_dir.join("pstore-latest.txt");
                fs::write(&pstore_path, &pstore)?;
                println!("Saved ramoops/pstore -> {} ({} B)", pstore_path.display(), pstore.len());
            }
        }
        let _ = adb;
        Some(flash_dump)
    };

    let mut cmd = Command::new(&op10);
    cmd.arg("bootlog").arg("--out").arg(&out_dir);
    if let Some(ref f) = dump_path {
        cmd.arg("--file").arg(f);
    } else {
        cmd.arg("--host").arg(&host);
    }
    if let Some(n) = count {
        cmd.arg(n.to_string());
    }
    let st = cmd.status().with_context(|| {
        format!(
            "failed to invoke `{}`; install with: cargo install --path refs/iOSPlus10/tools/op10tool",
            op10.display()
        )
    })?;
    if !st.success() {
        if let Some(ref f) = dump_path {
            println!("note: flashinfo has no NEGRBLOG superblock yet (no XNU boot has written to it); checking raw ASCII log:");
            cmd_emmc_log(f)?;
            return Ok(());
        }
        bail!("op10tool bootlog exited with {st}");
    }
    Ok(())
}

fn parse_hex_addrs_in_line(line: &str) -> Vec<u64> {
    let mut out = Vec::new();
    let mut rest = line;
    while let Some(idx) = rest.find("0x") {
        let after = &rest[idx + 2..];
        let hex_len = after
            .chars()
            .take_while(|c| c.is_ascii_hexdigit())
            .count();
        if (8..=16).contains(&hex_len) {
            if let Ok(addr) = u64::from_str_radix(&after[..hex_len], 16) {
                if addr >= 0xffff_fff0_0000_0000 {
                    out.push(addr);
                }
            }
        }
        rest = &after[hex_len..];
    }
    out
}

fn symbolize_kernel_addrs(kernel_path: &Path, addrs: &[u64]) -> Result<()> {
    // Delegate to `oneios-tool sym kernel` first when available on PATH.
    let oneios = find_tool("oneios-tool");
    if Command::new(&oneios).arg("--version").output().is_ok() {
        let mut c = Command::new(&oneios);
        c.args(["sym", "kernel"]).arg(kernel_path);
        for a in addrs {
            c.arg(format!("{a:#x}"));
        }
        if let Ok(st) = c.status() {
            if st.success() {
                return Ok(());
            }
        }
    }

    // Direct Mach-O symbol table + DWARF (`object` + `addr2line`) symbolizer.
    let raw = fs::read(kernel_path).with_context(|| format!("read {}", kernel_path.display()))?;
    let obj = object::File::parse(&*raw).context("parse Mach-O / ELF kernel image")?;
    let mut syms: Vec<(u64, String)> = obj
        .symbols()
        .filter(|s| s.is_definition() && s.address() != 0)
        .filter_map(|s| Some((s.address(), s.name().ok()?.to_string())))
        .collect();
    syms.sort_by_key(|(a, _)| *a);

    let dwarf = addr2line::Loader::new(kernel_path).ok();

    println!("\n=== Symbolized Kernel Frames ({}) ===", kernel_path.display());
    for &addr in addrs {
        let sym_hit = match syms.binary_search_by_key(&addr, |(a, _)| *a) {
            Ok(i) => Some((syms[i].1.as_str(), 0u64)),
            Err(0) => None,
            Err(i) => Some((syms[i - 1].1.as_str(), addr - syms[i - 1].0)),
        };
        let loc = dwarf
            .as_ref()
            .and_then(|l| l.find_location(addr).ok().flatten())
            .map(|l| {
                format!(
                    " ({}:{})",
                    l.file.unwrap_or("?"),
                    l.line.unwrap_or(0)
                )
            })
            .unwrap_or_default();
        match sym_hit {
            Some((name, off)) => println!("  {addr:#018x} -> {name}+{off:#x}{loc}"),
            None => println!("  {addr:#018x} -> <unknown>{loc}"),
        }
    }
    Ok(())
}

fn find_latest_log_file() -> Option<PathBuf> {
    let candidates = [
        Path::new("backups/logs/decoded"),
        Path::new("backups/logs"),
    ];
    let mut newest: Option<(SystemTime, PathBuf)> = None;
    for dir in candidates {
        let Ok(entries) = fs::read_dir(dir) else { continue };
        for e in entries.flatten() {
            let p = e.path();
            if p.extension().and_then(|s| s.to_str()) == Some("bin") {
                continue;
            }
            if let Ok(meta) = p.metadata() {
                if meta.is_file() {
                    let mtime = meta.modified().unwrap_or(UNIX_EPOCH);
                    if newest.as_ref().map_or(true, |(t, _)| mtime > *t) {
                        newest = Some((mtime, p));
                    }
                }
            }
        }
    }
    newest.map(|(_, p)| p)
}

fn cmd_panic(file: Option<PathBuf>, kernel: Option<PathBuf>) -> Result<()> {
    let path = match file.or_else(find_latest_log_file) {
        Some(p) => p,
        None => bail!("no log file given and none found in backups/logs; run `g510-tool boot-log` first"),
    };
    let text = fs::read_to_string(&path).with_context(|| format!("read {}", path.display()))?;
    println!("Scanning {} ({} B) for kernel panic...", path.display(), text.len());

    let mut in_panic = false;
    let mut panic_lines = Vec::new();
    let mut addrs = Vec::new();
    for line in text.lines() {
        if line.contains("panic(cpu ") || line.contains("NEGRONI LOG: panic log follows") {
            in_panic = true;
        }
        if in_panic {
            panic_lines.push(line);
            for a in parse_hex_addrs_in_line(line) {
                if !addrs.contains(&a) {
                    addrs.push(a);
                }
            }
            if line.contains("NEGRONI LOG: end of panic log") || panic_lines.len() >= 120 {
                break;
            }
        }
    }

    if panic_lines.is_empty() {
        println!("No `panic(cpu ...)` marker found in {}.", path.display());
        return Ok(());
    }
    for l in &panic_lines {
        println!("{l}");
    }
    if let Some(kpath) = kernel {
        if !addrs.is_empty() {
            symbolize_kernel_addrs(&kpath, &addrs)?;
        }
    } else if !addrs.is_empty() {
        println!(
            "\nFound {} kernel address(es); pass `--kernel <path/to/kernel.unstripped>` to symbolize.",
            addrs.len()
        );
    }
    Ok(())
}

fn cmd_log(follow: bool, mode: LogMode, host: String, port: u16) -> Result<()> {
    match mode {
        LogMode::Usb => {
            fs::create_dir_all("backups/logs")?;
            let log_path = Path::new("backups/logs/usblog-live.txt");
            let mut out_file = fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(log_path)?;
            let sock = UdpSocket::bind(("0.0.0.0", port))
                .with_context(|| format!("bind UDP 0.0.0.0:{port}"))?;
            sock.set_read_timeout(Some(Duration::from_secs(2)))?;

            // Send initial `settime <epoch>` to UDP 5141 so XNU's USB logger unlocks ring TX.
            let epoch = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_secs();
            let _ = sock.send_to(format!("settime {epoch}").as_bytes(), (host.as_str(), 5141));
            println!(
                "Listening for native XNU USB console on UDP 0.0.0.0:{port} (phone {host}:5141, tee -> {})...",
                log_path.display()
            );

            let mut buf = [0u8; 2048];
            loop {
                match sock.recv_from(&mut buf) {
                    Ok((n, _src)) => {
                        let chunk = &buf[..n];
                        std::io::stdout().write_all(chunk)?;
                        std::io::stdout().flush()?;
                        out_file.write_all(chunk)?;
                        out_file.flush()?;
                    }
                    Err(e)
                        if matches!(
                            e.kind(),
                            std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                        ) =>
                    {
                        if !follow {
                            break;
                        }
                    }
                    Err(e) => return Err(e.into()),
                }
            }
            Ok(())
        }
        LogMode::Adb => {
            let oneios = find_tool("oneios-tool");
            if Command::new(&oneios).arg("--version").output().is_ok() {
                let mut c = Command::new(&oneios);
                c.args(["phone", "log"]);
                if follow {
                    c.arg("--follow");
                }
                let st = c.status()?;
                if st.success() {
                    return Ok(());
                }
            }
            let remote = if follow {
                "cat /sys/fs/pstore/* 2>/dev/null; dmesg -w"
            } else {
                "cat /sys/fs/pstore/* 2>/dev/null; dmesg | tail -n 120"
            };
            let dev_args = adb_device_args()?;
            let su_cmd = adb_su_command(remote);
            let st = Command::new("adb")
                .args(&dev_args)
                .args(["shell", &su_cmd])
                .status()
                .context("run root adb dmesg")?;
            if !st.success() {
                bail!("adb log exited with {st}");
            }
            Ok(())
        }
    }
}

fn cmd_ctl(args: Vec<String>) -> Result<()> {
    let op10 = find_tool("op10tool");
    let st = Command::new(&op10)
        .arg("ctl")
        .args(&args)
        .status()
        .with_context(|| format!("failed to invoke `{}`", op10.display()))?;
    if !st.success() {
        bail!("op10tool ctl exited with {st}");
    }
    Ok(())
}

fn cmd_phone(sub: PhoneCmd) -> Result<()> {
    match sub {
        PhoneCmd::Status => {
            let model = adb_prop("ro.product.model").unwrap_or_else(|| "disconnected".into());
            let soc = adb_prop("ro.soc.model").unwrap_or_default();
            let slot = adb_prop("ro.boot.slot_suffix").unwrap_or_default();
            let locked = adb_prop("ro.boot.flash.locked").unwrap_or_default();
            let vbstate = adb_prop("ro.boot.verifiedbootstate").unwrap_or_default();
            let android = adb_prop("ro.build.version.release").unwrap_or_default();

            let mut obj = oneios_json::Map::new();
            obj.insert("model".into(), oneios_json::Value::String(model));
            obj.insert("soc".into(), oneios_json::Value::String(soc));
            obj.insert("active_slot".into(), oneios_json::Value::String(slot));
            obj.insert("flash_locked".into(), oneios_json::Value::String(locked));
            obj.insert("verified_boot_state".into(), oneios_json::Value::String(vbstate));
            obj.insert("android_release".into(), oneios_json::Value::String(android));
            println!("{}", serde_json::to_string_pretty(&oneios_json::Value::Object(obj))?);
            Ok(())
        }
        PhoneCmd::BackupPull { dir } => {
            fs::create_dir_all(&dir)?;
            let mut sums = String::new();
            for &(part, expected_bytes) in CRITICAL_PARTITIONS {
                let out_path = dir.join(format!("{part}.img"));
                print!("Backing up {part} ({expected_bytes} B) -> {} ... ", out_path.display());
                std::io::stdout().flush()?;
                let cmd = format!("cat /dev/block/by-name/{part}");
                let data = adb_root_bytes(&cmd)?;
                if data.len() as u64 != expected_bytes {
                    bail!(
                        "size mismatch for {part}: expected {expected_bytes} B, got {} B",
                        data.len()
                    );
                }
                let digest = sha256_hex(&data);
                fs::write(&out_path, &data)?;
                println!("OK (sha256={})", &digest[..16]);
                sums.push_str(&format!("{digest}  {part}.img\n"));
            }
            let sums_path = dir.join("SHA256SUMS.txt");
            fs::write(&sums_path, sums)?;
            println!("Verified all {} read-only partition backups in {}", CRITICAL_PARTITIONS.len(), sums_path.display());
            Ok(())
        }
        PhoneCmd::BackupCheck { dir } => {
            let sums_path = dir.join("SHA256SUMS.txt");
            let text = fs::read_to_string(&sums_path)
                .with_context(|| format!("missing backup manifest {}; run `g510-tool phone backup-pull` first", sums_path.display()))?;
            let mut count = 0usize;
            for line in text.lines() {
                let line = line.trim();
                if line.is_empty() {
                    continue;
                }
                let mut parts = line.split_whitespace();
                let want = parts.next().context("missing hash")?;
                let name = parts.next().context("missing filename")?;
                let p = dir.join(name);
                let data = fs::read(&p).with_context(|| format!("missing backup file {}", p.display()))?;
                let got = sha256_hex(&data);
                if got != want {
                    bail!("SHA-256 mismatch for {}: expected {want}, got {got}", p.display());
                }
                println!("ok   {name} ({} B, sha256={}...)", data.len(), &got[..16]);
                count += 1;
            }
            if count < CRITICAL_PARTITIONS.len() {
                bail!("expected at least {} backups, found {count}", CRITICAL_PARTITIONS.len());
            }
            println!("All {count} critical partition backups verified.");
            Ok(())
        }
        PhoneCmd::Oneios { args } => {
            let oneios = find_tool("oneios-tool");
            let st = Command::new(&oneios)
                .arg("phone")
                .args(&args)
                .stdin(Stdio::inherit())
                .stdout(Stdio::inherit())
                .stderr(Stdio::inherit())
                .status()
                .with_context(|| format!("failed to run `{}`", oneios.display()))?;
            if !st.success() {
                bail!("oneios-tool phone exited with {st}");
            }
            Ok(())
        }
    }
}

// --- Board & boot.img v2 commands (preserved & upgraded onto crates.io digests) ---

fn parse_value(text: &str, key: &str) -> Option<String> {
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') || line.starts_with('[') {
            continue;
        }
        let Some((k, v)) = line.split_once('=') else { continue };
        if k.trim() != key {
            continue;
        }
        let v = v.split('#').next().unwrap_or("").trim();
        if !v.is_empty() {
            return Some(v.trim_matches('"').to_string());
        }
    }
    None
}

fn check_prop(label: &str, expected: &str, actual: Option<&str>) -> bool {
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

fn cmd_hw_check(path: &Path) -> Result<()> {
    let text = fs::read_to_string(path).with_context(|| format!("cannot read {}", path.display()))?;
    let mut failed = 0usize;
    let checks: [(&str, &str, &str); 5] = [
        ("model", "model", "ro.product.model"),
        ("codename/board", "codename", "ro.product.board"),
        ("soc", "soc", "ro.soc.model"),
        ("android release", "android", "ro.build.version.release"),
        ("bootloader", "bootloader", "ro.boot.flash.locked"),
    ];
    for (label, key, property) in checks {
        let Some(raw_expected) = parse_value(&text, key) else {
            println!("FAIL {label}: no {key} in {}", path.display());
            failed += 1;
            continue;
        };
        let expected = if key == "android" {
            raw_expected
                .split_whitespace()
                .next()
                .unwrap_or(&raw_expected)
                .to_string()
        } else if key == "bootloader" {
            "0".to_string()
        } else {
            raw_expected
        };
        if !check_prop(label, &expected, adb_prop(property).as_deref()) {
            failed += 1;
        }
    }

    let log_first = parse_value(&text, "early_log_first_lba")
        .and_then(|v| parse_u64_val(&v).ok())
        .unwrap_or(0);
    let log_sectors = parse_value(&text, "early_log_sectors")
        .and_then(|v| parse_u64_val(&v).ok())
        .unwrap_or(0);
    if log_first != g510_hw::FLASHINFO_FIRST_LBA || log_sectors != g510_hw::FLASHINFO_SECTORS {
        bail!(
            "early_log_first_lba ({log_first:#x}) / sectors ({log_sectors:#x}) does not match verified G510 flashinfo ({:#x} + {:#x})",
            g510_hw::FLASHINFO_FIRST_LBA,
            g510_hw::FLASHINFO_SECTORS
        );
    }
    println!("ok   flashinfo fence: LBA {log_first:#x} + {log_sectors:#x} sectors (mmcblk0p46)");

    if failed == 0 {
        println!("g510 hw-check: board map matches the connected phone");
        Ok(())
    } else {
        bail!("{failed} mismatch(es)")
    }
}

fn align_up(n: usize, align: usize) -> usize {
    (n + align - 1) / align * align
}

fn gzip_deflate(input: &[u8]) -> Result<Vec<u8>> {
    let mut out = Vec::with_capacity(input.len() / 2 + 64);
    out.extend_from_slice(&[0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 2, 3]);
    {
        let mut enc = DeflateEncoder::new(&mut out, Compression::best());
        enc.write_all(input)?;
        enc.finish()?;
    }
    let crc = crc32fast::hash(input);
    out.extend_from_slice(&crc.to_le_bytes());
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

fn parse_boot_v2(raw: &[u8]) -> Result<BootV2> {
    if raw.len() < 2048 || &raw[..8] != BOOT_MAGIC {
        bail!("not an ANDROID! boot image");
    }
    let version = u32::from_le_bytes(raw[40..44].try_into().unwrap());
    if version != 2 {
        bail!("expected boot header v2, got v{version}");
    }
    let page_size = u32::from_le_bytes(raw[36..40].try_into().unwrap()) as usize;
    if page_size < 2048 || !page_size.is_power_of_two() || raw.len() < page_size {
        bail!("invalid page_size {page_size}");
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
            bail!("part {i} ({size} B @ {off}) exceeds file length");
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

fn assemble_boot_v2(b: &BootV2) -> Result<Vec<u8>> {
    let mut total = b.page_size;
    for part in &b.parts {
        total += align_up(part.len(), b.page_size);
    }
    if total > BOOT_PART_MAX {
        bail!("assembled boot.img ({total} B) exceeds G510's 32 MiB boot partition");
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

fn cmd_boot_info(path: &Path) -> Result<()> {
    let raw = fs::read(path).with_context(|| format!("read {}", path.display()))?;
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
        bail!("image exceeds G510's {BOOT_PART_MAX} B boot partition");
    }
    println!("partition    : OK (fits 32 MiB boot_a / boot_b)");
    Ok(())
}

fn cmd_emmc_log(path: &Path) -> Result<()> {
    let data = fs::read(path).with_context(|| format!("read {}", path.display()))?;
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
    if data[end - 1] != b'\n' {
        println!();
    }
    Ok(())
}

fn cmd_boot_pack(stock: &Path, shim: &Path, xnu: &Path, out_path: &Path) -> Result<()> {
    let raw = fs::read(stock)?;
    let shim_bytes = fs::read(shim)?;
    let xnu_bytes = fs::read(xnu)?;
    let mut b = parse_boot_v2(&raw)?;

    let rd_start = b.ramdisk_addr as u64;
    let rd_end = rd_start + xnu_bytes.len() as u64;
    let dtb_end = b.dtb_addr + b.parts[4].len() as u64;
    if rd_end > FB_VERIFIED_BASE {
        bail!(
            "XNU ramdisk end {rd_end:#x} crosses verified LK framebuffer {FB_VERIFIED_BASE:#x}"
        );
    }
    if rd_start < dtb_end && b.dtb_addr < rd_end {
        bail!(
            "XNU ramdisk {rd_start:#x}..{rd_end:#x} overlaps DTB {:#x}..{dtb_end:#x}",
            b.dtb_addr
        );
    }

    b.parts[0] = shim_bytes;
    b.parts[1] = xnu_bytes;
    let out = assemble_boot_v2(&b)?;
    if let Some(parent) = out_path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)?;
        }
    }
    fs::write(out_path, &out)?;
    println!(
        "Packed {} ({} B, {:.2} MiB, sha256={})",
        out_path.display(),
        out.len(),
        out.len() as f64 / 1048576.0,
        sha256_hex(&out)
    );
    Ok(())
}

fn gzip_inflate(input: &[u8]) -> Result<Vec<u8>> {
    let mut dec = GzDecoder::new(input);
    let mut out = Vec::new();
    dec.read_to_end(&mut out)
        .context("decompress gzip ramdisk")?;
    Ok(out)
}

fn append_cpio_newc(out: &mut Vec<u8>, ino: u32, mode: u32, nlink: u32, name: &str, data: &[u8]) {
    let namesize = name.len() + 1;
    let header = format!(
        "070701{:08X}{:08X}{:08X}{:08X}{:08X}{:08X}{:08X}{:08X}{:08X}{:08X}{:08X}{:08X}{:08X}",
        ino,
        mode,
        0u32,
        0u32,
        nlink,
        0u32,
        data.len() as u32,
        0u32,
        0u32,
        0u32,
        0u32,
        namesize as u32,
        0u32
    );
    out.extend_from_slice(header.as_bytes());
    out.extend_from_slice(name.as_bytes());
    out.push(0);
    while out.len() % 4 != 0 {
        out.push(0);
    }
    out.extend_from_slice(data);
    while out.len() % 4 != 0 {
        out.push(0);
    }
}

fn sanitize_adb_pub_key(raw: &str) -> Result<String> {
    let cleaned = raw.replace('\r', "");
    let trimmed = cleaned.trim();
    if trimmed.is_empty() {
        bail!("dev ADB public key is empty");
    }
    for &b in trimmed.as_bytes() {
        if b == 0 || b == b'\'' || b == b'`' || (b < 0x20 && b != b'\n' && b != b'\t') || b > 0x7e {
            bail!("dev ADB public key contains unsupported control/quote/non-ASCII byte {b:#04x}");
        }
    }
    Ok(trimmed.to_string())
}

fn inject_magisk_dev_adb_overlay(ramdisk_gz: &[u8], adb_pub_raw: &str) -> Result<Vec<u8>> {
    let adb_pub = sanitize_adb_pub_key(adb_pub_raw)?;
    let cpio = gzip_inflate(ramdisk_gz)?;
    if cpio.len() < 110 || (&cpio[..6] != b"070701" && &cpio[..6] != b"070702") {
        bail!("ramdisk is not a newc cpio archive");
    }

    let mut out_cpio = Vec::with_capacity(cpio.len() + 4096);
    let mut off = 0usize;
    let mut found_trailer = false;
    let mut has_overlay_d = false;
    let mut has_overlay_sbin = false;
    let mut max_ino = 1u32;

    while off + 110 <= cpio.len() {
        let magic = &cpio[off..off + 6];
        if magic != b"070701" && magic != b"070702" {
            bail!("corrupt newc cpio header at offset {off:#x}");
        }
        let ino = u32::from_str_radix(
            std::str::from_utf8(&cpio[off + 6..off + 14]).context("cpio ino utf8")?,
            16,
        )
        .context("parse cpio ino")?;
        let filesize = u32::from_str_radix(
            std::str::from_utf8(&cpio[off + 54..off + 62]).context("cpio filesize utf8")?,
            16,
        )
        .context("parse cpio filesize")? as usize;
        let namesize = u32::from_str_radix(
            std::str::from_utf8(&cpio[off + 94..off + 102]).context("cpio namesize utf8")?,
            16,
        )
        .context("parse cpio namesize")? as usize;

        if namesize == 0 || off + 110 + namesize > cpio.len() {
            bail!("invalid cpio namesize {namesize} at {off:#x}");
        }
        let name = &cpio[off + 110..off + 110 + namesize - 1];
        let data_off = align_up(off + 110 + namesize, 4);
        let next_off = align_up(
            data_off
                .checked_add(filesize)
                .ok_or_else(|| anyhow::anyhow!("cpio size overflow at {off:#x}"))?,
            4,
        );
        if next_off > cpio.len() && data_off + filesize > cpio.len() {
            bail!("truncated cpio entry '{}' at {off:#x}", String::from_utf8_lossy(name));
        }

        if name == b"TRAILER!!!" {
            found_trailer = true;
            break;
        }
        max_ino = max_ino.max(ino);
        if name == b"overlay.d" {
            has_overlay_d = true;
        } else if name == b"overlay.d/sbin" {
            has_overlay_sbin = true;
        }

        if name != b"overlay.d/g510dev.rc" && name != b"overlay.d/sbin/g510dev.sh" {
            let copy_end = next_off.min(cpio.len());
            out_cpio.extend_from_slice(&cpio[off..copy_end]);
            while out_cpio.len() % 4 != 0 {
                out_cpio.push(0);
            }
        }
        off = next_off;
    }

    if !found_trailer {
        bail!("cpio ramdisk missing TRAILER!!!");
    }

    let mut next_ino = max_ino.saturating_add(1).max(0x4751_0001);
    if !has_overlay_d {
        append_cpio_newc(&mut out_cpio, next_ino, 0o040750, 2, "overlay.d", &[]);
        next_ino = next_ino.saturating_add(1);
    }
    if !has_overlay_sbin {
        append_cpio_newc(&mut out_cpio, next_ino, 0o040750, 2, "overlay.d/sbin", &[]);
        next_ino = next_ino.saturating_add(1);
    }

    let rc_script = concat!(
        "\non init\n",
        "    start g510_init\n\n",
        "on nonencrypted\n",
        "    start g510_early\n\n",
        "on property:vold.decrypt=trigger_restart_framework\n",
        "    start g510_early\n\n",
        "on property:sys.boot_completed=1\n",
        "    start g510_boot\n\n",
        "service g510_init /system/bin/sh ${MAGISKTMP}/g510dev.sh init ${MAGISKTMP}\n",
        "    user root\n",
        "    group root\n",
        "    seclabel u:r:magisk:s0\n",
        "    oneshot\n",
        "    disabled\n\n",
        "service g510_early /system/bin/sh ${MAGISKTMP}/g510dev.sh early ${MAGISKTMP}\n",
        "    user root\n",
        "    group root\n",
        "    seclabel u:r:magisk:s0\n",
        "    oneshot\n",
        "    disabled\n\n",
        "service g510_boot /system/bin/sh ${MAGISKTMP}/g510dev.sh boot ${MAGISKTMP}\n",
        "    user root\n",
        "    group root\n",
        "    seclabel u:r:magisk:s0\n",
        "    oneshot\n",
        "    disabled\n"
    );

    let sh_script = format!(
        "#!/system/bin/sh\n\
STAGE=\"$1\"\n\
MTMP=\"$2\"\n\
\n\
apply_keys_and_su() {{\n\
    mkdir -p /data/misc/adb\n\
    chmod 2750 /data/misc/adb\n\
    chown 1000:2000 /data/misc/adb\n\
    cat << 'EOF_G510_ADBKEY' > /data/misc/adb/adb_keys\n\
{adb_pub}\n\
EOF_G510_ADBKEY\n\
    chmod 0640 /data/misc/adb/adb_keys\n\
    chown 1000:2000 /data/misc/adb/adb_keys\n\
    restorecon -R /data/misc/adb 2>/dev/null || chcon u:object_r:adb_keys_file:s0 /data/misc/adb/adb_keys 2>/dev/null\n\
\n\
    mkdir -p /data/adb\n\
    chmod 0700 /data/adb\n\
    if [ -x \"$MTMP/magisk\" ]; then\n\
        \"$MTMP/magisk\" --sqlite \"CREATE TABLE IF NOT EXISTS policies (uid INT, policy INT, until INT, logging INT, notification INT, PRIMARY KEY(uid)); REPLACE INTO policies (uid, policy, until, logging, notification) VALUES (2000, 2, 0, 1, 0);\" 2>/dev/null\n\
    fi\n\
}}\n\
\n\
if [ \"$STAGE\" = \"init\" ]; then\n\
    if [ -x \"$MTMP/magisk\" ]; then\n\
        \"$MTMP/magisk\" resetprop ro.debuggable 1 2>/dev/null\n\
        \"$MTMP/magisk\" resetprop ro.adb.secure 0 2>/dev/null\n\
    fi\n\
    exit 0\n\
fi\n\
\n\
if [ \"$STAGE\" = \"early\" ]; then\n\
    apply_keys_and_su\n\
    if [ -x \"$MTMP/magisk\" ]; then\n\
        \"$MTMP/magisk\" resetprop ro.debuggable 1 2>/dev/null\n\
        \"$MTMP/magisk\" resetprop ro.adb.secure 0 2>/dev/null\n\
        \"$MTMP/magisk\" resetprop persist.sys.usb.config mtp,adb 2>/dev/null\n\
    fi\n\
    setprop persist.sys.usb.config mtp,adb\n\
    setprop sys.usb.config mtp,adb\n\
    start adbd\n\
    exit 0\n\
fi\n\
\n\
if [ \"$STAGE\" = \"boot\" ]; then\n\
    apply_keys_and_su\n\
    i=0\n\
    while [ \"$i\" -lt 25 ]; do\n\
        if settings get global adb_enabled >/dev/null 2>&1; then\n\
            break\n\
        fi\n\
        sleep 1\n\
        i=$((i + 1))\n\
    done\n\
    settings put global adb_enabled 1\n\
    settings put global development_settings_enabled 1\n\
    settings put global stay_on_while_plugged_in 7\n\
    if [ \"$(settings get secure user_setup_complete 2>/dev/null)\" != \"1\" ]; then\n\
        settings put global device_provisioned 1\n\
        settings put secure user_setup_complete 1\n\
        pm disable-user --user 0 com.google.android.setupwizard 2>/dev/null\n\
        pm disable com.google.android.setupwizard 2>/dev/null\n\
        pm disable-user --user 0 com.android.provision 2>/dev/null\n\
        pm disable com.android.provision 2>/dev/null\n\
        am start -a android.intent.action.MAIN -c android.intent.category.HOME 2>/dev/null\n\
    fi\n\
    setprop persist.sys.usb.config mtp,adb\n\
    setprop sys.usb.config mtp,adb\n\
    start adbd\n\
fi\n"
    );

    append_cpio_newc(&mut out_cpio, next_ino, 0o100644, 1, "overlay.d/g510dev.rc", rc_script.as_bytes());
    next_ino = next_ino.saturating_add(1);
    append_cpio_newc(
        &mut out_cpio,
        next_ino,
        0o100750,
        1,
        "overlay.d/sbin/g510dev.sh",
        sh_script.as_bytes(),
    );
    append_cpio_newc(&mut out_cpio, 0, 0, 1, "TRAILER!!!", &[]);

    gzip_deflate(&out_cpio)
}

fn cmd_boot_chain(
    stock: &Path,
    android_image: &Path,
    loader: &Path,
    xnup_path: &Path,
    out_path: &Path,
    dev_adb_key: Option<&Path>,
) -> Result<()> {
    let raw = fs::read(stock)?;
    let android = fs::read(android_image)?;
    let loader_bytes = fs::read(loader)?;
    let xnup = fs::read(xnup_path)?;

    if loader_bytes.len() < 0x40
        || &loader_bytes[0x38..0x3C] != b"ARM\x64"
        || loader_bytes.len() > CHAIN_OFFSET
    {
        bail!("{} is not an ARM64 Image <= {CHAIN_OFFSET:#x} bytes", loader.display());
    }
    if android.len() < 0x40 || &android[0x38..0x3C] != b"ARM\x64" {
        bail!("{} is not an uncompressed ARM64 Image", android_image.display());
    }
    if xnup.len() < 8 || u32::from_le_bytes(xnup[..4].try_into().unwrap()) != XNUP_MAGIC {
        bail!("{} has no XNUP magic", xnup_path.display());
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
    if let Some(key_path) = dev_adb_key {
        let key_text = fs::read_to_string(key_path)
            .with_context(|| format!("read dev ADB public key {}", key_path.display()))?;
        b.parts[1] = inject_magisk_dev_adb_overlay(&b.parts[1], &key_text)?;
    }
    let out = assemble_boot_v2(&b)?;
    if let Some(parent) = out_path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)?;
        }
    }
    fs::write(out_path, &out)?;
    println!(
        "Chained boot image -> {} ({} B, {:.2} MiB, sha256={})",
        out_path.display(),
        out.len(),
        out.len() as f64 / 1048576.0,
        sha256_hex(&out)
    );
    println!(
        "  loader={} B @ +0x0 | Android={} B @ +{CHAIN_OFFSET:#x} | XNUP={} B @ +{payload_off:#x} | gzip={} B | span={image_span:#x}",
        loader_bytes.len(),
        android_n,
        xnup.len(),
        b.parts[0].len()
    );
    if dev_adb_key.is_some() {
        println!(
            "  dev-adb overlay : injected overlay.d/g510dev.rc + overlay.d/sbin/g510dev.sh (ramdisk_gz={} B)",
            b.parts[1].len()
        );
    }
    Ok(())
}

fn parse_u64_val(raw: &str) -> Result<u64> {
    let clean = raw.trim().trim_matches('"').replace('_', "");
    if let Some(hex) = clean.strip_prefix("0x").or_else(|| clean.strip_prefix("0X")) {
        u64::from_str_radix(hex, 16).with_context(|| format!("bad hex '{raw}'"))
    } else {
        clean.parse::<u64>().with_context(|| format!("bad integer '{raw}'"))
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

fn parse_hardware_map(text: &str) -> Result<HardwareMap> {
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
            .with_context(|| format!("line {}: expected key = value", i + 1))?;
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
    let mut buf = Vec::with_capacity(16 + 15 * 8 + hw.reserved.len() * 40);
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

fn decode_adt(buf: &[u8]) -> Result<HardwareMap> {
    let need = 16 + 15 * 8;
    if buf.len() < need || &buf[..8] != ADT_MAGIC {
        bail!("not a G510 board descriptor");
    }
    if u32::from_le_bytes(buf[8..12].try_into().unwrap()) != 1 {
        bail!("unsupported descriptor version");
    }
    let count = u32::from_le_bytes(buf[12..16].try_into().unwrap()) as usize;
    if buf.len() != need + count * 40 {
        bail!("descriptor length does not match region count");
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

fn cmd_adt(path: &Path, out: &Path) -> Result<()> {
    let text = fs::read_to_string(path)?;
    let hw = parse_hardware_map(&text)?;
    if hw.fb_stride < hw.fb_width * 4 {
        bail!("framebuffer stride smaller than width * 4");
    }
    let buf = encode_adt(&hw);
    if let Some(parent) = out.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)?;
        }
    }
    fs::write(out, &buf)?;
    println!(
        "Wrote {} ({} B, sha256={}, {} reserved regions)",
        out.display(),
        buf.len(),
        sha256_hex(&buf),
        hw.reserved.len()
    );
    Ok(())
}

fn cmd_adt_check(path: &Path) -> Result<()> {
    let buf = fs::read(path)?;
    let hw = decode_adt(&buf)?;
    println!(
        "G510 descriptor: RAM {:#x}+size {:#x} | FB {:#x} {}x{} stride {} | MSDC {:#x} | log LBA {:#x} + {:#x} sectors | {} regions",
        hw.dram_base,
        hw.dram_size,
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

fn main() {
    let cli = Cli::parse();
    let res = match cli.cmd {
        Cmd::BootLog { adb, usb, file, out, count, host, mkarea } => {
            cmd_boot_log(adb, usb, file, out, count, host, mkarea)
        }
        Cmd::Panic { file, kernel } => cmd_panic(file, kernel),
        Cmd::Log { follow, mode, host, port } => cmd_log(follow, mode, host, port),
        Cmd::Ctl { args } => cmd_ctl(args),
        Cmd::Phone(p) => cmd_phone(p),
        Cmd::HwCheck { hardware_flag, pos_hardware } => {
            let p = hardware_flag
                .or(pos_hardware)
                .unwrap_or_else(|| PathBuf::from("device/general/g510/hardware.toml"));
            cmd_hw_check(&p)
        }
        Cmd::BootPack { stock_boot, shim_gz, xnu_bin, out_boot } => {
            cmd_boot_pack(&stock_boot, &shim_gz, &xnu_bin, &out_boot)
        }
        Cmd::BootChain {
            stock_boot,
            android_image,
            mtkloader_image,
            xnup_bin,
            out_boot,
            dev_adb_key,
        } => {
            cmd_boot_chain(
                &stock_boot,
                &android_image,
                &mtkloader_image,
                &xnup_bin,
                &out_boot,
                dev_adb_key.as_deref(),
            )
        }
        Cmd::BootInfo { boot_img } => cmd_boot_info(&boot_img),
        Cmd::EmmcLog { dump_bin } => cmd_emmc_log(&dump_bin),
        Cmd::Adt { hardware_toml, out_bin } => cmd_adt(&hardware_toml, &out_bin),
        Cmd::AdtCheck { adt_bin } => cmd_adt_check(&adt_bin),
        Cmd::RebootXnu => cmd_reboot_xnu(),
        Cmd::UsbCmd { timeout, force, args } => winusb::cmd_usb_cmd(args, timeout, force),
        Cmd::UsbLog { follow, duration, out } => winusb::cmd_usb_log(follow, duration, out.as_deref()),
        Cmd::UsbPush { mode, local_file, remote_path } => winusb::cmd_usb_push(&local_file, &remote_path, &mode),
        Cmd::UsbPull { remote_path, local_file } => winusb::cmd_usb_pull(&remote_path, &local_file),
    };
    if let Err(e) = res {
        eprintln!("error: {e:#}");
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sha1_and_crc32_vectors() {
        assert_eq!(
            hex_bytes(&sha1_bytes(b"abc")),
            "a9993e364706816aba3e25717850c26c9cd0d89d"
        );
        assert_eq!(crc32fast::hash(b"123456789"), 0xCBF4_3926);
    }

    #[test]
    fn hardware_toml_roundtrips_through_adt() {
        let path = Path::new("../../device/general/g510/hardware.toml");
        let text = fs::read_to_string(path).expect("read G510 hardware.toml");
        let hw = parse_hardware_map(&text).expect("parse G510 hardware.toml");
        assert_eq!(hw.dram_size, 0x1_0000_0000);
        assert_eq!(hw.fb_base, 0x7e25_0000);
        assert_eq!(hw.fb_stride, 2944);
        assert_eq!(hw.log_lba, 0x0733_4000);
        assert_eq!(hw.log_sectors, 0x8000);
        assert!(hw.reserved.len() >= 10);

        let bin = encode_adt(&hw);
        let decoded = decode_adt(&bin).expect("decode G510 ADT");
        assert_eq!(hw, decoded);
    }

    #[test]
    fn panic_address_extractor_finds_xnu_frames() {
        let line = "      lr: 0xfffffff007a1b2c4  fp: 0xffffffe000123450";
        let hits = parse_hex_addrs_in_line(line);
        assert_eq!(hits, vec![0xffff_fff0_07a1_b2c4]);
    }

    #[test]
    fn magisk_dev_adb_overlay_roundtrips_cpio() {
        let mut base = Vec::new();
        append_cpio_newc(&mut base, 1, 0o040755, 2, "overlay.d", &[]);
        append_cpio_newc(&mut base, 2, 0o100755, 1, "init", b"magiskinit");
        append_cpio_newc(&mut base, 0, 0, 1, "TRAILER!!!", &[]);
        let gz0 = gzip_deflate(&base).expect("gzip base cpio");

        let pub_key = "QAAAAMockTestKeyData== user@host\r\n";
        let gz1 = inject_magisk_dev_adb_overlay(&gz0, pub_key).expect("first inject");
        let gz2 = inject_magisk_dev_adb_overlay(&gz1, pub_key).expect("idempotent second inject");
        let raw = gzip_inflate(&gz2).expect("inflate final cpio");

        let mut off = 0usize;
        let mut names = Vec::new();
        let mut sh_body = String::new();
        while off + 110 <= raw.len() {
            let ns = u32::from_str_radix(std::str::from_utf8(&raw[off + 94..off + 102]).unwrap(), 16).unwrap() as usize;
            let fs = u32::from_str_radix(std::str::from_utf8(&raw[off + 54..off + 62]).unwrap(), 16).unwrap() as usize;
            let name = std::str::from_utf8(&raw[off + 110..off + 110 + ns - 1]).unwrap().to_string();
            let doff = align_up(off + 110 + ns, 4);
            if name == "overlay.d/sbin/g510dev.sh" {
                sh_body = String::from_utf8(raw[doff..doff + fs].to_vec()).unwrap();
            }
            names.push(name.clone());
            off = align_up(doff + fs, 4);
            if name == "TRAILER!!!" {
                break;
            }
        }

        assert_eq!(names.iter().filter(|n| n.as_str() == "overlay.d").count(), 1);
        assert_eq!(names.iter().filter(|n| n.as_str() == "overlay.d/sbin").count(), 1);
        assert_eq!(names.iter().filter(|n| n.as_str() == "overlay.d/g510dev.rc").count(), 1);
        assert_eq!(names.iter().filter(|n| n.as_str() == "overlay.d/sbin/g510dev.sh").count(), 1);
        assert_eq!(names.last().map(String::as_str), Some("TRAILER!!!"));
        assert!(!sh_body.contains('\r'));
        assert!(sh_body.contains("QAAAAMockTestKeyData== user@host"));
        assert!(sh_body.contains("VALUES (2000, 2, 0, 1, 0)"));
    }

    #[test]
    fn physical_adb_filter_skips_emulators() {
        let sample = "\
List of devices attached\n\
emulator-5554\tdevice\n\
127.0.0.1:5555\tdevice\n\
localhost:5556\tdevice\n\
OFFLINE01\toffline\n\
UNAUTH01\tunauthorized\n\
PHYSDEV1234\tdevice\n";
        assert_eq!(parse_physical_adb_devices(sample), vec!["PHYSDEV1234"]);
    }

    #[test]
    fn reboot_xnu_script_arms_flag_twice() {
        let script = build_reboot_xnu_remote_cmd();
        assert!(script.contains("/proc/mtprintk"));
        assert!(script.contains("of=/dev/kmsg bs=256"));
        assert!(script.contains("<0>OPENMAPPLE:BOOT-XNU OPENMAPPLE:BOOT-XNU"));
        assert!(script.contains("reboot"));
    }
}
