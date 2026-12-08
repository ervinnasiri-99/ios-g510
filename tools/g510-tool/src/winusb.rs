// SPDX-License-Identifier: MIT
//! Native Windows WinUSB (`VID_1209&PID_0002`, `Mapple link`) host transport for `g510-tool`.
//!
//! Uses runtime `LoadLibraryA`/`GetProcAddress` against `cfgmgr32.dll` and `winusb.dll` so
//! `g510-tool` builds cleanly under both `x86_64-pc-windows-gnu` (MinGW) and `x86_64-pc-windows-msvc`
//! without extra link libraries, while keeping protocol framing/checksum tests cross-platform.

use anyhow::{bail, Context, Result};
use std::fs;
use std::io::Write;
use std::path::Path;

pub const MAPPLE_VID_PID_SUBSTR: &str = "vid_1209&pid_0002";

/// Compute 32-bit FNV-1a checksum matching XNU `bsd/dev/usb_link.c` `vl_push_*`.
pub fn fnv1a32(data: &[u8]) -> u32 {
    let mut h: u32 = 2_166_136_261;
    for &b in data {
        h ^= b as u32;
        h = h.wrapping_mul(16_777_619);
    }
    h
}

/// Format XNU `usb_link.c` `push` command line (leading `0` required for octal mode parsing).
pub fn format_push_cmd(size: usize, mode: u32, fnv: u32, remote_path: &str) -> String {
    format!("push {size} 0{mode:o} 0x{fnv:08x} {remote_path}\n")
}

/// Parse one or more `['V', type, len_lo, len_hi, payload...]` frames from a USB IN buffer.
pub fn parse_usb_frames(buf: &[u8]) -> Vec<(u8, Vec<u8>)> {
    let mut out = Vec::new();
    let mut i = 0usize;
    while i + 4 <= buf.len() {
        if buf[i] != b'V' {
            i += 1;
            continue;
        }
        let ftype = buf[i + 1];
        let flen = u16::from_le_bytes([buf[i + 2], buf[i + 3]]) as usize;
        if i + 4 + flen > buf.len() {
            break;
        }
        out.push((ftype, buf[i + 4..i + 4 + flen].to_vec()));
        i += 4 + flen;
    }
    out
}

/// Guard commands that poke unmapped MT6781 MMIO on earlier G510 kernels unless `--force` is passed.
pub fn is_unsafe_mt6781_cmd(cmd: &str) -> bool {
    let first = cmd.split_whitespace().next().unwrap_or("");
    matches!(first, "cpu" | "gpu" | "wifi" | "bt" | "cam" | "torch")
}

#[cfg(windows)]
mod imp {
    use super::*;
    use std::ffi::{c_void, CStr};
    use std::ptr;
    use std::time::{Duration, Instant};

    type Handle = *mut c_void;
    type HModule = *mut c_void;
    type WinUsbHandle = *mut c_void;

    const INVALID_HANDLE_VALUE: Handle = (-1isize) as Handle;
    const GENERIC_READ: u32 = 0x8000_0000;
    const GENERIC_WRITE: u32 = 0x4000_0000;
    const FILE_SHARE_READ: u32 = 1;
    const FILE_SHARE_WRITE: u32 = 2;
    const OPEN_EXISTING: u32 = 3;
    const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;
    const FILE_FLAG_OVERLAPPED: u32 = 0x4000_0000;
    const PIPE_TRANSFER_TIMEOUT: u32 = 0x03;
    const CM_GET_DEVICE_INTERFACE_LIST_PRESENT: u32 = 0;

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct Guid {
        data1: u32,
        data2: u16,
        data3: u16,
        data4: [u8; 8],
    }

    const GUID_DEVINTERFACE_USB_DEVICE: Guid = Guid {
        data1: 0xA5DC_BF10,
        data2: 0x6530,
        data3: 0x11D2,
        data4: [0x90, 0x1F, 0x00, 0xC0, 0x4F, 0xB9, 0x51, 0xED],
    };

    #[repr(C, packed)]
    #[derive(Clone, Copy)]
    struct WinUsbSetupPacket {
        request_type: u8,
        request: u8,
        value: u16,
        index: u16,
        length: u16,
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn LoadLibraryA(name: *const u8) -> HModule;
        fn GetProcAddress(module: HModule, name: *const u8) -> *const c_void;
        fn CreateFileW(
            name: *const u16,
            access: u32,
            share: u32,
            sa: *const c_void,
            disp: u32,
            flags: u32,
            template: Handle,
        ) -> Handle;
        fn CloseHandle(h: Handle) -> i32;
        fn GetLastError() -> u32;
    }

    type FnCmListSizeW = unsafe extern "system" fn(*mut u32, *const Guid, *const u16, u32) -> u32;
    type FnCmListW = unsafe extern "system" fn(*const Guid, *const u16, *mut u16, u32, u32) -> u32;
    type FnWinUsbInit = unsafe extern "system" fn(Handle, *mut WinUsbHandle) -> i32;
    type FnWinUsbFree = unsafe extern "system" fn(WinUsbHandle) -> i32;
    type FnWinUsbSetPipePolicy =
        unsafe extern "system" fn(WinUsbHandle, u8, u32, u32, *const c_void) -> i32;
    type FnWinUsbControlTransfer = unsafe extern "system" fn(
        WinUsbHandle,
        WinUsbSetupPacket,
        *mut u8,
        u32,
        *mut u32,
        *mut c_void,
    ) -> i32;
    type FnWinUsbWritePipe = unsafe extern "system" fn(
        WinUsbHandle,
        u8,
        *const u8,
        u32,
        *mut u32,
        *mut c_void,
    ) -> i32;
    type FnWinUsbReadPipe = unsafe extern "system" fn(
        WinUsbHandle,
        u8,
        *mut u8,
        u32,
        *mut u32,
        *mut c_void,
    ) -> i32;

    unsafe fn load_sym<T>(dll: HModule, name: &[u8]) -> Result<T> {
        let p = GetProcAddress(dll, name.as_ptr());
        if p.is_null() {
            let s = CStr::from_bytes_with_nul(name)
                .map(|c| c.to_string_lossy().into_owned())
                .unwrap_or_default();
            bail!("missing Win32 symbol `{s}`");
        }
        Ok(std::mem::transmute_copy(&p))
    }

    struct Api {
        cm_list_size: FnCmListSizeW,
        cm_list: FnCmListW,
        init: FnWinUsbInit,
        free: FnWinUsbFree,
        set_pipe_policy: FnWinUsbSetPipePolicy,
        control_xfer: FnWinUsbControlTransfer,
        write_pipe: FnWinUsbWritePipe,
        read_pipe: FnWinUsbReadPipe,
    }

    impl Api {
        fn load() -> Result<Self> {
            unsafe {
                let cfg = LoadLibraryA(b"cfgmgr32.dll\0".as_ptr());
                if cfg.is_null() {
                    bail!("failed to load cfgmgr32.dll (err={})", GetLastError());
                }
                let wusb = LoadLibraryA(b"winusb.dll\0".as_ptr());
                if wusb.is_null() {
                    bail!("failed to load winusb.dll (err={})", GetLastError());
                }
                Ok(Self {
                    cm_list_size: load_sym(cfg, b"CM_Get_Device_Interface_List_SizeW\0")?,
                    cm_list: load_sym(cfg, b"CM_Get_Device_Interface_ListW\0")?,
                    init: load_sym(wusb, b"WinUsb_Initialize\0")?,
                    free: load_sym(wusb, b"WinUsb_Free\0")?,
                    set_pipe_policy: load_sym(wusb, b"WinUsb_SetPipePolicy\0")?,
                    control_xfer: load_sym(wusb, b"WinUsb_ControlTransfer\0")?,
                    write_pipe: load_sym(wusb, b"WinUsb_WritePipe\0")?,
                    read_pipe: load_sym(wusb, b"WinUsb_ReadPipe\0")?,
                })
            }
        }
    }

    pub struct WinUsbLink {
        api: Api,
        file: Handle,
        usb: WinUsbHandle,
    }

    impl WinUsbLink {
        pub fn open() -> Result<Self> {
            let api = Api::load()?;
            let dev_path = Self::find_device_path(&api)?;
            let mut wide: Vec<u16> = dev_path.encode_utf16().collect();
            wide.push(0);
            unsafe {
                let file = CreateFileW(
                    wide.as_ptr(),
                    GENERIC_READ | GENERIC_WRITE,
                    FILE_SHARE_READ | FILE_SHARE_WRITE,
                    ptr::null(),
                    OPEN_EXISTING,
                    FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OVERLAPPED,
                    ptr::null_mut(),
                );
                if file == INVALID_HANDLE_VALUE || file.is_null() {
                    bail!("CreateFileW failed for Mapple link device (err={})", GetLastError());
                }
                let mut usb: WinUsbHandle = ptr::null_mut();
                if (api.init)(file, &mut usb) == 0 {
                    let err = GetLastError();
                    CloseHandle(file);
                    bail!("WinUsb_Initialize failed (err={err})");
                }
                let mut timeout_ms: u32 = 250;
                (api.set_pipe_policy)(
                    usb,
                    0x81,
                    PIPE_TRANSFER_TIMEOUT,
                    4,
                    &mut timeout_ms as *mut u32 as *const c_void,
                );
                let mut write_timeout_ms: u32 = 2000;
                (api.set_pipe_policy)(
                    usb,
                    0x01,
                    PIPE_TRANSFER_TIMEOUT,
                    4,
                    &mut write_timeout_ms as *mut u32 as *const c_void,
                );
                let link = Self { api, file, usb };
                link.heartbeat(true)?;
                Ok(link)
            }
        }

        fn find_device_path(api: &Api) -> Result<String> {
            unsafe {
                let mut len: u32 = 0;
                let cr = (api.cm_list_size)(
                    &mut len,
                    &GUID_DEVINTERFACE_USB_DEVICE,
                    ptr::null(),
                    CM_GET_DEVICE_INTERFACE_LIST_PRESENT,
                );
                if cr != 0 || len == 0 {
                    bail!("CM_Get_Device_Interface_List_SizeW failed (cr={cr})");
                }
                let mut buf = vec![0u16; len as usize];
                let cr = (api.cm_list)(
                    &GUID_DEVINTERFACE_USB_DEVICE,
                    ptr::null(),
                    buf.as_mut_ptr(),
                    len,
                    CM_GET_DEVICE_INTERFACE_LIST_PRESENT,
                );
                if cr != 0 {
                    bail!("CM_Get_Device_Interface_ListW failed (cr={cr})");
                }
                for slice in buf.split(|&c| c == 0) {
                    if slice.is_empty() {
                        continue;
                    }
                    let path = String::from_utf16_lossy(slice);
                    if path.to_ascii_lowercase().contains(MAPPLE_VID_PID_SUBSTR) {
                        return Ok(path);
                    }
                }
            }
            bail!("no Mapple link WinUSB device ({MAPPLE_VID_PID_SUBSTR}) found")
        }

        pub fn heartbeat(&self, active: bool) -> Result<()> {
            let pkt = WinUsbSetupPacket {
                request_type: 0x41,
                request: 0x56,
                value: if active { 1 } else { 0 },
                index: 0,
                length: 0,
            };
            let mut sent: u32 = 0;
            unsafe {
                let ok = (self.api.control_xfer)(
                    self.usb,
                    pkt,
                    ptr::null_mut(),
                    0,
                    &mut sent,
                    ptr::null_mut(),
                );
                if ok == 0 {
                    bail!("WinUsb heartbeat failed (err={})", GetLastError());
                }
            }
            Ok(())
        }

        pub fn write_out(&self, data: &[u8]) -> Result<()> {
            let mut off = 0usize;
            while off < data.len() {
                let mut written: u32 = 0;
                unsafe {
                    let ok = (self.api.write_pipe)(
                        self.usb,
                        0x01,
                        data[off..].as_ptr(),
                        (data.len() - off) as u32,
                        &mut written,
                        ptr::null_mut(),
                    );
                    if ok == 0 {
                        bail!("WinUsb_WritePipe failed (err={})", GetLastError());
                    }
                }
                off += written as usize;
            }
            Ok(())
        }

        pub fn read_in(&self, buf: &mut [u8]) -> Result<usize> {
            let mut got: u32 = 0;
            unsafe {
                let ok = (self.api.read_pipe)(
                    self.usb,
                    0x81,
                    buf.as_mut_ptr(),
                    buf.len() as u32,
                    &mut got,
                    ptr::null_mut(),
                );
                if ok == 0 {
                    let err = GetLastError();
                    if err == 121 {
                        // ERROR_SEM_TIMEOUT
                        return Ok(0);
                    }
                    bail!("WinUsb_ReadPipe failed (err={err})");
                }
            }
            Ok(got as usize)
        }

        pub fn send_cmd(&self, cmd: &str, timeout: Duration) -> Result<(String, Vec<u8>)> {
            let mut line = cmd.trim_end_matches(&['\r', '\n'][..]).to_string();
            line.push('\n');
            self.write_out(line.as_bytes())?;

            let start = Instant::now();
            let mut last_hb = Instant::now();
            let mut reply = String::new();
            let mut file_bytes = Vec::new();
            let mut buf = [0u8; 4096];

            while start.elapsed() < timeout {
                if last_hb.elapsed() >= Duration::from_millis(1200) {
                    let _ = self.heartbeat(true);
                    last_hb = Instant::now();
                }
                let n = self.read_in(&mut buf)?;
                if n == 0 {
                    continue;
                }
                for (ftype, payload) in parse_usb_frames(&buf[..n]) {
                    match ftype {
                        b'R' | b'O' => reply.push_str(&String::from_utf8_lossy(&payload)),
                        b'F' => file_bytes.extend_from_slice(&payload),
                        b'E' => return Ok((reply, file_bytes)),
                        _ => {}
                    }
                }
            }
            bail!("timeout waiting for Mapple link reply end ('E') for `{cmd}`")
        }

        pub fn stream_logs(&self, follow: bool, duration: Duration, out: Option<&Path>) -> Result<()> {
            let mut file = match out {
                Some(p) => {
                    if let Some(parent) = p.parent() {
                        fs::create_dir_all(parent)?;
                    }
                    Some(fs::OpenOptions::new().create(true).append(true).open(p)?)
                }
                None => None,
            };
            let start = Instant::now();
            let mut last_hb = Instant::now();
            let mut buf = [0u8; 4096];
            loop {
                if !follow && start.elapsed() >= duration {
                    break;
                }
                if last_hb.elapsed() >= Duration::from_millis(1200) {
                    let _ = self.heartbeat(true);
                    last_hb = Instant::now();
                }
                let n = self.read_in(&mut buf)?;
                if n == 0 {
                    continue;
                }
                for (ftype, payload) in parse_usb_frames(&buf[..n]) {
                    if matches!(ftype, b'L' | b'R' | b'O') {
                        std::io::stdout().write_all(&payload)?;
                        std::io::stdout().flush()?;
                        if let Some(f) = file.as_mut() {
                            f.write_all(&payload)?;
                            f.flush()?;
                        }
                    }
                }
            }
            Ok(())
        }

        pub fn push_file(&self, local: &Path, remote: &str, mode: u32) -> Result<()> {
            let data = fs::read(local).with_context(|| format!("read {}", local.display()))?;
            let fnv = fnv1a32(&data);
            let cmd = format_push_cmd(data.len(), mode, fnv, remote);
            let (ready, _) = self.send_cmd(&cmd, Duration::from_secs(10))?;
            if !ready.contains("ready for ") {
                bail!("device rejected push for {remote}: {}", ready.trim());
            }
            let mut off = 0usize;
            let mut last_hb = Instant::now();
            while off < data.len() {
                let end = (off + 16384).min(data.len());
                self.write_out(&data[off..end])?;
                off = end;
                if last_hb.elapsed() >= Duration::from_millis(1000) {
                    let _ = self.heartbeat(true);
                    last_hb = Instant::now();
                }
            }
            // Wait for completion reply + 'E'
            let start = Instant::now();
            let mut done = String::new();
            let mut buf = [0u8; 4096];
            while start.elapsed() < Duration::from_secs(15) {
                let n = self.read_in(&mut buf)?;
                if n == 0 {
                    continue;
                }
                for (ftype, payload) in parse_usb_frames(&buf[..n]) {
                    match ftype {
                        b'R' => done.push_str(&String::from_utf8_lossy(&payload)),
                        b'E' => {
                            if !done.contains(", ok") {
                                bail!("push failed for {remote}: {}", done.trim());
                            }
                            println!("pushed {} ({} B, fnv=0x{fnv:08x}) -> {remote}", local.display(), data.len());
                            return Ok(());
                        }
                        _ => {}
                    }
                }
            }
            bail!("timeout waiting for push completion of {remote}")
        }

        pub fn pull_file(&self, remote: &str, local: &Path) -> Result<()> {
            let (reply, bytes) = self.send_cmd(&format!("pull {remote}"), Duration::from_secs(20))?;
            if !reply.contains("ok") && bytes.is_empty() {
                bail!("pull failed for {remote}: {}", reply.trim());
            }
            if let Some(parent) = local.parent() {
                if !parent.as_os_str().is_empty() {
                    fs::create_dir_all(parent)?;
                }
            }
            fs::write(local, &bytes).with_context(|| format!("write {}", local.display()))?;
            println!(
                "pulled {remote} -> {} ({} B, fnv=0x{:08x})",
                local.display(),
                bytes.len(),
                fnv1a32(&bytes)
            );
            Ok(())
        }
    }

    impl Drop for WinUsbLink {
        fn drop(&mut self) {
            let _ = self.heartbeat(false);
            unsafe {
                (self.api.free)(self.usb);
                CloseHandle(self.file);
            }
        }
    }
}

pub fn cmd_usb_cmd(args: Vec<String>, timeout_secs: u64, force: bool) -> Result<()> {
    let cmd = args.join(" ");
    if !force && is_unsafe_mt6781_cmd(&cmd) {
        bail!(
            "refusing `{cmd}` without `--force` (may read unmapped MT6781 MMIO on older G510 kernels); pass `--force` if running a G510-guarded kernel"
        );
    }
    #[cfg(windows)]
    {
        let link = imp::WinUsbLink::open()?;
        let (reply, _) = link.send_cmd(&cmd, std::time::Duration::from_secs(timeout_secs))?;
        print!("{reply}");
        Ok(())
    }
    #[cfg(not(windows))]
    {
        let _ = timeout_secs;
        bail!("native WinUSB Mapple link transport is Windows-only; use `usb_link` libusb on Unix")
    }
}

pub fn cmd_usb_log(follow: bool, duration_secs: u64, out: Option<&Path>) -> Result<()> {
    #[cfg(windows)]
    {
        let link = imp::WinUsbLink::open()?;
        link.stream_logs(follow, std::time::Duration::from_secs(duration_secs), out)
    }
    #[cfg(not(windows))]
    {
        let _ = (follow, duration_secs, out);
        bail!("native WinUSB Mapple link transport is Windows-only")
    }
}

pub fn cmd_usb_push(local: &Path, remote: &str, mode_octal: &str) -> Result<()> {
    let mode = u32::from_str_radix(mode_octal.trim_start_matches('0'), 8)
        .with_context(|| format!("invalid octal mode `{mode_octal}`"))?;
    #[cfg(windows)]
    {
        let link = imp::WinUsbLink::open()?;
        link.push_file(local, remote, mode)
    }
    #[cfg(not(windows))]
    {
        let _ = (local, remote, mode);
        bail!("native WinUSB Mapple link transport is Windows-only")
    }
}

pub fn cmd_usb_pull(remote: &str, local: &Path) -> Result<()> {
    #[cfg(windows)]
    {
        let link = imp::WinUsbLink::open()?;
        link.pull_file(remote, local)
    }
    #[cfg(not(windows))]
    {
        let _ = (remote, local);
        bail!("native WinUSB Mapple link transport is Windows-only")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fnv1a32_matches_known_vectors() {
        assert_eq!(fnv1a32(b""), 0x811c_9dc5);
        assert_eq!(fnv1a32(b"hello"), 0x4f9f_2cab);
    }

    #[test]
    fn push_cmd_formats_leading_zero_octal_mode() {
        let cmd = format_push_cmd(118_784, 0o644, 0x1234_5678, "/usr/share/firmware/nvt.bin");
        assert_eq!(cmd, "push 118784 0644 0x12345678 /usr/share/firmware/nvt.bin\n");
    }

    #[test]
    fn frame_parser_decodes_reply_and_end_frames() {
        let mut buf = Vec::new();
        buf.extend_from_slice(&[b'V', b'R', 5, 0]);
        buf.extend_from_slice(b"pong\n");
        buf.extend_from_slice(&[b'V', b'E', 0, 0]);
        let frames = parse_usb_frames(&buf);
        assert_eq!(frames, vec![(b'R', b"pong\n".to_vec()), (b'E', vec![])]);
    }

    #[test]
    fn mt6781_safety_guard_catches_unsafe_cmds() {
        assert!(is_unsafe_mt6781_cmd("cpu status"));
        assert!(is_unsafe_mt6781_cmd("gpu"));
        assert!(!is_unsafe_mt6781_cmd("stat"));
        assert!(!is_unsafe_mt6781_cmd("touch"));
        assert!(!is_unsafe_mt6781_cmd("disp"));
    }
}
