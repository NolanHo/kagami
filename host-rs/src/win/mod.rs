// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Native Windows Host Backend (Rust + C++17 `csrc/kagami_win_host.cpp`):
//! - Hardware video encoding (AMD AMF -> NVIDIA NVENC -> Intel QSV -> MediaFoundation -> CPU)
//! - DXGI Desktop Duplication (`IDXGIOutputDuplication`) + 0 ms cursor shape + GDI fallback
//! - Win32 `SendInput` absolute/FPS mouse, wheel, and AT Set-1 scancode keyboard injection
//! - WASAPI System Loopback -> 48 kHz stereo `libopus`
//! - Native Win32 UTF-16 <-> UTF-8 Clipboard bridge

pub mod apps;
pub mod pipeline;

use std::ffi::{c_char, c_void, CStr};
use std::process::Child;
use std::sync::Mutex;

use anyhow::{anyhow, Result};
use bytes::Bytes;
use tokio::sync::broadcast;

use crate::protocol::{AudioPacket, InputEvent};
use crate::va_enc::VaRoiBox;

/// Maximum clipboard text payload synced across the control stream (256 KiB).
pub const MAX_CLIPBOARD_BYTES: usize = 256 * 1024;

#[repr(C)]
pub struct KagamiWinEncoder {
    _private: [u8; 0],
}

#[repr(C)]
pub struct KagamiWinCapturer {
    _private: [u8; 0],
}

#[repr(C)]
pub struct KagamiWinAudio {
    _private: [u8; 0],
}

type OpusPacketCb = extern "C" fn(*mut c_void, u64, *const u8, i32);

extern "C" {
    fn kagami_win_free_buf(p: *mut u8);
    fn kagami_win_enc_probe(codec_id: i32, out_name: *mut c_char, out_cap: i32) -> i32;
    fn kagami_win_enc_create(
        width: i32,
        height: i32,
        fps: i32,
        codec_id: i32,
        bitrate_kbps: i32,
        out_name: *mut c_char,
        out_cap: i32,
    ) -> *mut KagamiWinEncoder;
    fn kagami_win_enc_set_bitrate(enc: *mut KagamiWinEncoder, bitrate_kbps: i32);
    fn kagami_win_enc_encode(
        enc: *mut KagamiWinEncoder,
        bgra: *const u8,
        stride: i32,
        rois: *const VaRoiBox,
        num_rois: i32,
        force_idr: i32,
        out_data: *mut *mut u8,
        out_len: *mut i32,
        out_is_keyframe: *mut i32,
    ) -> i32;
    fn kagami_win_enc_destroy(enc: *mut KagamiWinEncoder);

    fn kagami_win_cap_create(out_w: *mut i32, out_h: *mut i32) -> *mut KagamiWinCapturer;
    fn kagami_win_cap_grab(
        cap: *mut KagamiWinCapturer,
        out_bgra: *mut u8,
        buf_bytes: i32,
        timeout_ms: i32,
        out_w: *mut i32,
        out_h: *mut i32,
        out_changed: *mut i32,
        out_cursor_visible: *mut i32,
        out_cursor_name: *mut c_char,
        cursor_name_cap: i32,
    ) -> i32;
    fn kagami_win_cap_destroy(cap: *mut KagamiWinCapturer);

    fn kagami_win_mouse_move(x_norm: f32, y_norm: f32);
    fn kagami_win_mouse_move_rel(dx: f32, dy: f32);
    fn kagami_win_mouse_button(button: u8, pressed: i32, x_norm: f32, y_norm: f32);
    fn kagami_win_mouse_scroll(dx: f32, dy: f32);
    fn kagami_win_key(evdev_code: u16, pressed: i32);

    fn kagami_win_audio_start(cb: OpusPacketCb, user_data: *mut c_void) -> *mut KagamiWinAudio;
    fn kagami_win_audio_stop(aud: *mut KagamiWinAudio);

    fn kagami_win_clipboard_read(out_utf8: *mut c_char, cap: i32) -> i32;
    fn kagami_win_clipboard_write(utf8: *const c_char, len: i32) -> i32;
}

pub fn probe_best_encoder(codec_id: i32) -> String {
    let mut buf = [0u8; 64];
    unsafe {
        let rc = kagami_win_enc_probe(codec_id, buf.as_mut_ptr() as *mut c_char, buf.len() as i32);
        let name = CStr::from_ptr(buf.as_ptr() as *const c_char)
            .to_string_lossy()
            .into_owned();
        if rc == 0 && !name.is_empty() {
            name
        } else {
            format!("unavailable ({name})")
        }
    }
}

pub struct WinEncoder {
    raw: *mut KagamiWinEncoder,
    pub encoder_name: String,
    pub width: u32,
    pub height: u32,
}

unsafe impl Send for WinEncoder {}

impl WinEncoder {
    pub fn new(
        width: u32,
        height: u32,
        fps: u32,
        codec_id: i32,
        bitrate_kbps: u32,
    ) -> Result<Self> {
        let mut name_buf = [0u8; 64];
        let raw = unsafe {
            kagami_win_enc_create(
                width as i32,
                height as i32,
                fps as i32,
                codec_id,
                bitrate_kbps as i32,
                name_buf.as_mut_ptr() as *mut c_char,
                name_buf.len() as i32,
            )
        };
        if raw.is_null() {
            return Err(anyhow!(
                "Failed to open Windows video encoder (ensure FFmpeg 7.x avcodec-61.dll is installed)"
            ));
        }
        let encoder_name = unsafe {
            CStr::from_ptr(name_buf.as_ptr() as *const c_char)
                .to_string_lossy()
                .into_owned()
        };
        Ok(Self {
            raw,
            encoder_name,
            width: width & !1,
            height: height & !1,
        })
    }

    pub fn set_bitrate_kbps(&mut self, bitrate_kbps: u32) {
        unsafe { kagami_win_enc_set_bitrate(self.raw, bitrate_kbps as i32) };
    }

    pub fn encode_bgra(
        &mut self,
        bgra: &[u8],
        stride: usize,
        rois: &[VaRoiBox],
        force_idr: bool,
    ) -> Result<Option<(Bytes, bool)>> {
        let mut out_ptr: *mut u8 = std::ptr::null_mut();
        let mut out_len: i32 = 0;
        let mut out_kf: i32 = 0;
        let rc = unsafe {
            kagami_win_enc_encode(
                self.raw,
                bgra.as_ptr(),
                stride as i32,
                if rois.is_empty() {
                    std::ptr::null()
                } else {
                    rois.as_ptr()
                },
                rois.len() as i32,
                if force_idr { 1 } else { 0 },
                &mut out_ptr,
                &mut out_len,
                &mut out_kf,
            )
        };
        if rc == 1 {
            return Ok(None); // warmup EAGAIN
        }
        if rc != 0 || out_ptr.is_null() || out_len <= 0 {
            if !out_ptr.is_null() {
                unsafe { kagami_win_free_buf(out_ptr) };
            }
            return Err(anyhow!("kagami_win_enc_encode failed (rc={rc})"));
        }
        let data = unsafe {
            let slice = std::slice::from_raw_parts(out_ptr, out_len as usize);
            let b = Bytes::copy_from_slice(slice);
            kagami_win_free_buf(out_ptr);
            b
        };
        Ok(Some((data, out_kf != 0)))
    }
}

impl Drop for WinEncoder {
    fn drop(&mut self) {
        unsafe { kagami_win_enc_destroy(self.raw) };
    }
}

pub struct GrabbedDesktop {
    pub width: u32,
    pub height: u32,
    pub changed: bool,
    pub cursor_visible: bool,
    pub cursor_name: String,
}

pub struct WinCapturer {
    raw: *mut KagamiWinCapturer,
    pub width: u32,
    pub height: u32,
}

unsafe impl Send for WinCapturer {}

impl WinCapturer {
    pub fn new() -> Result<Self> {
        let mut w = 0i32;
        let mut h = 0i32;
        let raw = unsafe { kagami_win_cap_create(&mut w, &mut h) };
        if raw.is_null() {
            return Err(anyhow!(
                "Failed initializing Windows DXGI Desktop Duplication & GDI fallback"
            ));
        }
        Ok(Self {
            raw,
            width: w.max(64) as u32,
            height: h.max(64) as u32,
        })
    }

    pub fn grab(&mut self, buf: &mut Vec<u8>, timeout_ms: u32) -> Result<GrabbedDesktop> {
        let needed = (self.width as usize) * (self.height as usize) * 4;
        if buf.len() < needed {
            buf.resize(needed, 0);
        }
        let mut out_w = self.width as i32;
        let mut out_h = self.height as i32;
        let mut changed = 0i32;
        let mut cur_vis = 1i32;
        let mut cur_name = [0u8; 32];
        let rc = unsafe {
            kagami_win_cap_grab(
                self.raw,
                buf.as_mut_ptr(),
                buf.len() as i32,
                timeout_ms as i32,
                &mut out_w,
                &mut out_h,
                &mut changed,
                &mut cur_vis,
                cur_name.as_mut_ptr() as *mut c_char,
                cur_name.len() as i32,
            )
        };
        if rc != 0 {
            return Err(anyhow!("kagami_win_cap_grab failed (rc={rc})"));
        }
        self.width = out_w.max(64) as u32;
        self.height = out_h.max(64) as u32;
        let cname = unsafe {
            CStr::from_ptr(cur_name.as_ptr() as *const c_char)
                .to_string_lossy()
                .into_owned()
        };
        Ok(GrabbedDesktop {
            width: self.width,
            height: self.height,
            changed: changed != 0,
            cursor_visible: cur_vis != 0,
            cursor_name: if cname.is_empty() {
                "default".to_string()
            } else {
                cname
            },
        })
    }
}

impl Drop for WinCapturer {
    fn drop(&mut self) {
        unsafe { kagami_win_cap_destroy(self.raw) };
    }
}

/// Zero-overhead Win32 `SendInput` dispatcher for remote desktop & Cloud App sessions.
#[derive(Clone, Default)]
pub struct WinInputHandle;

impl WinInputHandle {
    pub fn inject(&self, ev: InputEvent) {
        unsafe {
            match ev {
                InputEvent::MouseMove { x_norm, y_norm } => kagami_win_mouse_move(x_norm, y_norm),
                InputEvent::MouseMoveRelative { dx, dy } => kagami_win_mouse_move_rel(dx, dy),
                InputEvent::MouseButton {
                    button,
                    pressed,
                    x_norm,
                    y_norm,
                } => kagami_win_mouse_button(button, if pressed { 1 } else { 0 }, x_norm, y_norm),
                InputEvent::MouseScroll { dx, dy } => kagami_win_mouse_scroll(dx, dy),
                InputEvent::KeyEvent {
                    evdev_code,
                    pressed,
                } => kagami_win_key(evdev_code, if pressed { 1 } else { 0 }),
            }
        }
    }
}

/// Tracks a launched Windows Cloud App process so exiting the app auto-closes the remote session.
pub struct WinAppProcess {
    child: Mutex<Option<Child>>,
}

impl WinAppProcess {
    pub fn spawn(
        command: &str,
        args: &[String],
        working_dir: Option<&std::path::Path>,
        env: &std::collections::HashMap<String, String>,
    ) -> Result<Self> {
        let mut cmd = std::process::Command::new(command);
        cmd.args(args);
        if let Some(wd) = working_dir {
            cmd.current_dir(wd);
        }
        for (k, v) in env {
            cmd.env(k, v);
        }
        let child = cmd.spawn()?;
        Ok(Self {
            child: Mutex::new(Some(child)),
        })
    }

    pub fn has_exited(&self) -> bool {
        if let Ok(mut guard) = self.child.lock() {
            if let Some(ch) = guard.as_mut() {
                if let Ok(Some(_)) = ch.try_wait() {
                    *guard = None;
                    return true;
                }
            } else {
                return true;
            }
        }
        false
    }
}

impl Drop for WinAppProcess {
    fn drop(&mut self) {
        if let Ok(mut guard) = self.child.lock() {
            if let Some(mut ch) = guard.take() {
                let _ = ch.kill();
                let _ = ch.wait();
            }
        }
    }
}

struct AudioCbState {
    tx: broadcast::Sender<AudioPacket>,
}

extern "C" fn on_win_opus_packet(user_data: *mut c_void, pts_us: u64, data: *const u8, len: i32) {
    if user_data.is_null() || data.is_null() || len <= 0 {
        return;
    }
    unsafe {
        let st = &*(user_data as *const AudioCbState);
        let slice = std::slice::from_raw_parts(data, len as usize);
        let _ = st.tx.send(AudioPacket {
            pts_us,
            opus: Bytes::copy_from_slice(slice),
        });
    }
}

/// Live WASAPI Loopback -> 48 kHz Stereo Opus audio session.
pub struct AudioSession {
    raw: *mut KagamiWinAudio,
    cb_box: *mut AudioCbState,
}

unsafe impl Send for AudioSession {}
unsafe impl Sync for AudioSession {}

impl AudioSession {
    pub fn start_system_monitor(tx: broadcast::Sender<AudioPacket>) -> Result<Self> {
        let cb_box = Box::into_raw(Box::new(AudioCbState { tx }));
        let raw = unsafe { kagami_win_audio_start(on_win_opus_packet, cb_box as *mut c_void) };
        if raw.is_null() {
            unsafe { drop(Box::from_raw(cb_box)) };
            return Err(anyhow!(
                "Failed to start Windows WASAPI loopback Opus capture"
            ));
        }
        Ok(Self { raw, cb_box })
    }
}

impl Drop for AudioSession {
    fn drop(&mut self) {
        unsafe {
            kagami_win_audio_stop(self.raw);
            drop(Box::from_raw(self.cb_box));
        }
    }
}

pub async fn read_host_clipboard() -> Option<String> {
    let mut buf = vec![0u8; MAX_CLIPBOARD_BYTES.min(65536)];
    let n = unsafe { kagami_win_clipboard_read(buf.as_mut_ptr() as *mut c_char, buf.len() as i32) };
    if n <= 0 {
        return None;
    }
    buf.truncate(n as usize);
    String::from_utf8(buf).ok()
}

pub async fn write_host_clipboard(text: &str) -> bool {
    if text.is_empty() || text.len() > MAX_CLIPBOARD_BYTES {
        return false;
    }
    let bytes = text.as_bytes();
    unsafe { kagami_win_clipboard_write(bytes.as_ptr() as *const c_char, bytes.len() as i32) != 0 }
}
