use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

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

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let valid = args.first().map(String::as_str) == Some("hw-check")
        && (args.len() == 1 || (args.len() == 3 && args[1] == "--hardware"));
    if !valid {
        eprintln!("usage: g510-tool hw-check [--hardware PATH]");
        std::process::exit(2);
    }

    let path = args
        .get(2)
        .map(PathBuf::from)
        .unwrap_or_else(|| Path::new("device/general/g510/hardware.toml").to_path_buf());
    let text = match fs::read_to_string(&path) {
        Ok(t) => t,
        Err(e) => {
            eprintln!("cannot read {}: {e}", path.display());
            std::process::exit(1);
        }
    };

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
        let actual = prop(property);
        if !check(label, &expected, actual.as_deref()) {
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
    } else {
        eprintln!("g510 hw-check: {failed} mismatch(es)");
        std::process::exit(1);
    }
}
