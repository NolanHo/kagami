// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Embedded `wlroots-0.20` zero-copy Wayland compositor + Rootless multi-window atlas manager.
//!
//! Eliminates external `labwc` + `zwlr_screencopy` `wl_shm` CPU copies by exporting GPU
//! `wlr_buffer` handles directly as Linux DMA-BUF FDs (`DRM_PRIME_2`) straight into
//! [`VaRoiEncoder::encode_dmabuf`], while intercepting `wp_cursor_shape_v1` (0 ms hardware
//! cursor sync) and `xdg_toplevel` lifecycle events (`WindowOpened` / `WindowUpdated` / `WindowClosed`).

#[cfg(has_embedded_compositor)]
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
#[cfg(has_embedded_compositor)]
use std::sync::{Arc, Mutex};
#[cfg(has_embedded_compositor)]
use std::time::{Duration, Instant};

use anyhow::{anyhow, Result};
#[cfg(has_embedded_compositor)]
use tracing::{debug, info, warn};

#[cfg(has_embedded_compositor)]
use crate::va_enc::{VaDmabufDesc, VaRoiEncoder};

/// Rootless window lifecycle event emitted by the embedded compositor.
#[derive(Debug, Clone)]
#[allow(dead_code)]
pub enum RootlessWindowEvent {
    Opened {
        window_id: u32,
        title: String,
        app_id: String,
        x: i32,
        y: i32,
        width: u16,
        height: u16,
    },
    Updated {
        window_id: u32,
        title: String,
        x: i32,
        y: i32,
        width: u16,
        height: u16,
    },
    Closed {
        window_id: u32,
    },
}

/// Zero-copy DMA-BUF frame descriptor delivered synchronously on GPU output commit.
#[derive(Debug, Clone, Copy)]
#[allow(dead_code)]
pub struct DmabufFrame {
    pub fd: i32,
    pub width: u32,
    pub height: u32,
    pub stride: u32,
    pub drm_fourcc: u32,
    pub modifier: u64,
}

#[cfg(has_embedded_compositor)]
mod ffi {
    use super::VaDmabufDesc;
    use std::ffi::{c_char, c_void};

    #[repr(C)]
    pub struct KagamiCompositor {
        _private: [u8; 0],
    }

    pub type DmabufFrameCb = extern "C" fn(*mut c_void, *const VaDmabufDesc, u32, u32);
    pub type CursorShapeCb = extern "C" fn(*mut c_void, *const c_char);
    pub type WindowEventCb =
        extern "C" fn(*mut c_void, i32, u32, *const c_char, *const c_char, i32, i32, u16, u16);

    extern "C" {
        pub fn kagami_comp_create(
            width: i32,
            height: i32,
            fps: i32,
            scale: f32,
            user_data: *mut c_void,
            on_dmabuf_frame: Option<DmabufFrameCb>,
            on_cursor_shape: Option<CursorShapeCb>,
            on_window_event: Option<WindowEventCb>,
        ) -> *mut KagamiCompositor;
        pub fn kagami_comp_socket_name(c: *const KagamiCompositor) -> *const c_char;
        pub fn kagami_comp_run(c: *mut KagamiCompositor);
        pub fn kagami_comp_stop(c: *mut KagamiCompositor);
        pub fn kagami_comp_request_frame(c: *mut KagamiCompositor);
        #[allow(dead_code)]
        pub fn kagami_comp_pointer_motion(c: *mut KagamiCompositor, x: f64, y: f64);
        #[allow(dead_code)]
        pub fn kagami_comp_pointer_button(c: *mut KagamiCompositor, button: u32, pressed: i32);
        #[allow(dead_code)]
        pub fn kagami_comp_pointer_axis(c: *mut KagamiCompositor, dx: f64, dy: f64);
        #[allow(dead_code)]
        pub fn kagami_comp_key(c: *mut KagamiCompositor, evdev_code: u32, pressed: i32);
        #[allow(dead_code)]
        pub fn kagami_comp_resize_output(
            c: *mut KagamiCompositor,
            width: u32,
            height: u32,
            scale: f32,
        );
        #[allow(dead_code)]
        pub fn kagami_comp_resize_window(c: *mut KagamiCompositor, window_id: u32, w: u32, h: u32);
        #[allow(dead_code)]
        pub fn kagami_comp_close_window(c: *mut KagamiCompositor, window_id: u32);
        #[allow(dead_code)]
        pub fn kagami_comp_focus_window(c: *mut KagamiCompositor, window_id: u32);
        pub fn kagami_comp_destroy(c: *mut KagamiCompositor);
    }
}

/// Returns `true` when compiled with the embedded `wlroots-0.20` zero-copy compositor.
#[allow(dead_code)]
pub const fn is_embedded_compositor_supported() -> bool {
    cfg!(has_embedded_compositor)
}

/// Silicon A/B benchmark (`kagami-host --bench-dmabuf`) directly comparing:
/// 1. Embedded `wlroots-0.20` GPU Zero-Copy `DMA-BUF -> VA-API DRM_PRIME_2 -> VCN 4.0`
/// 2. Legacy `wl_shm` CPU-Copy `memcpy -> vaPutImage -> VPP -> VCN 4.0`
///
/// Benchmarks real AMD Radeon 780M hardware at both `1920×1080` and `2560×1440`.
pub fn run_dmabuf_benchmark() -> Result<()> {
    #[cfg(not(all(has_embedded_compositor, has_va_roi_enc)))]
    {
        Err(anyhow!(
            "built without embedded wlroots-0.20 + libva DMA-BUF support"
        ))
    }

    #[cfg(all(has_embedded_compositor, has_va_roi_enc))]
    {
        struct BenchCtx {
            enc: Mutex<VaRoiEncoder>,
            frames_done: AtomicU64,
            target_frames: u64,
            encode_us_sum: AtomicU64,
            total_bytes: AtomicU64,
            dmabuf_ok: AtomicBool,
            comp_ptr: Mutex<usize>,
        }

        extern "C" fn on_frame(
            ud: *mut std::ffi::c_void,
            dma_ptr: *const VaDmabufDesc,
            width: u32,
            height: u32,
        ) {
            if dma_ptr.is_null() {
                return;
            }
            let dma = unsafe { *dma_ptr };
            let ctx = unsafe { &*(ud as *const BenchCtx) };
            let cur = ctx.frames_done.load(Ordering::Relaxed);
            if cur >= ctx.target_frames {
                return;
            }
            let t0 = Instant::now();
            if let Ok(mut enc) = ctx.enc.lock() {
                match enc.encode_dmabuf(&dma, &[], cur == 0) {
                    Ok(Some(pkt)) => {
                        let us = t0.elapsed().as_micros() as u64;
                        ctx.encode_us_sum.fetch_add(us, Ordering::Relaxed);
                        ctx.total_bytes
                            .fetch_add(pkt.data.len() as u64, Ordering::Relaxed);
                        ctx.dmabuf_ok.store(true, Ordering::Relaxed);
                        let done = ctx.frames_done.fetch_add(1, Ordering::AcqRel) + 1;
                        debug!(
                            done,
                            width,
                            height,
                            us,
                            bytes = pkt.data.len(),
                            "DMA-BUF frame"
                        );
                        if done >= ctx.target_frames {
                            let ptr = *ctx.comp_ptr.lock().unwrap();
                            if ptr != 0 {
                                unsafe {
                                    ffi::kagami_comp_stop(ptr as *mut ffi::KagamiCompositor);
                                }
                            }
                        }
                    }
                    Ok(None) => {}
                    Err(e) => {
                        warn!(
                            error = %e,
                            drm_fourcc = dma.drm_fourcc,
                            planes = dma.n_planes,
                            modifier = dma.modifier,
                            "DMA-BUF encode attempt warning"
                        );
                        let ptr = *ctx.comp_ptr.lock().unwrap();
                        if ptr != 0 {
                            unsafe {
                                ffi::kagami_comp_stop(ptr as *mut ffi::KagamiCompositor);
                            }
                        }
                    }
                }
            }
        }

        println!("=== Kagami Embedded wlroots-0.20 Zero-Copy DMA-BUF vs CPU-Copy Benchmark ===");
        println!(
            "{:<12} {:<12} {:>14} {:>14} {:>12}",
            "Resolution", "Codec", "CPU-Copy (ms)", "DMA-BUF (ms)", "Speedup"
        );

        for &(w, h) in &[(1920u32, 1080u32), (2560u32, 1440u32)] {
            let sample_cpu = vec![96u8; (w * h * 4) as usize];
            for &(cname, cid) in &[("hevc_vaapi", 1i32), ("av1_vaapi", 3i32)] {
                let target = 30u64;

                // 1. Measure CPU-Copy path (wl_shm memcpy + vaDerive/vaPutImage + VPP + VCN)
                let mut cpu_enc = VaRoiEncoder::new("/dev/dri/renderD128", w, h, 60, cid, 28_000)?;
                let mut cpu_us_sum = 0u64;
                let mut cpu_cnt = 0u64;
                for i in 0..target {
                    let t0 = Instant::now();
                    // Simulate wl_shm extract_frame_zero_swap memcpy into owned buffer + encode
                    let copied = sample_cpu.clone();
                    if cpu_enc
                        .encode_cpu(&copied, w * 4, true, &[], i == 0)?
                        .is_some()
                    {
                        cpu_us_sum += t0.elapsed().as_micros() as u64;
                        cpu_cnt += 1;
                    }
                }
                let cpu_ms = (cpu_us_sum as f64) / (cpu_cnt.max(1) as f64) / 1000.0;

                // 2. Measure True Zero-Copy Embedded wlroots-0.20 -> DMA-BUF -> VA-API DRM_PRIME_2
                let dma_enc = VaRoiEncoder::new("/dev/dri/renderD128", w, h, 60, cid, 28_000)?;
                let ctx = Arc::new(BenchCtx {
                    enc: Mutex::new(dma_enc),
                    frames_done: AtomicU64::new(0),
                    target_frames: target,
                    encode_us_sum: AtomicU64::new(0),
                    total_bytes: AtomicU64::new(0),
                    dmabuf_ok: AtomicBool::new(false),
                    comp_ptr: Mutex::new(0),
                });

                let ctx_ptr = Arc::as_ptr(&ctx) as *mut std::ffi::c_void;
                let comp = unsafe {
                    ffi::kagami_comp_create(
                        w as i32,
                        h as i32,
                        120,
                        1.0,
                        ctx_ptr,
                        Some(on_frame),
                        None,
                        None,
                    )
                };
                if comp.is_null() {
                    return Err(anyhow!(
                        "kagami_comp_create failed (check XDG_RUNTIME_DIR and DRM render node)"
                    ));
                }
                *ctx.comp_ptr.lock().unwrap() = comp as usize;
                let sock = unsafe {
                    std::ffi::CStr::from_ptr(ffi::kagami_comp_socket_name(comp))
                        .to_string_lossy()
                        .into_owned()
                };
                info!(%sock, w, h, cname, "Embedded wlroots-0.20 headless compositor started");

                // Safety watchdog thread in case headless output stalls
                let wd_ptr = comp as usize;
                let wd_done = ctx.clone();
                std::thread::spawn(move || {
                    for _ in 0..40 {
                        std::thread::sleep(Duration::from_millis(100));
                        if wd_done.frames_done.load(Ordering::Relaxed) >= target {
                            return;
                        }
                        unsafe {
                            ffi::kagami_comp_request_frame(wd_ptr as *mut ffi::KagamiCompositor);
                        }
                    }
                    unsafe {
                        ffi::kagami_comp_stop(wd_ptr as *mut ffi::KagamiCompositor);
                    }
                });

                unsafe {
                    ffi::kagami_comp_run(comp);
                    ffi::kagami_comp_destroy(comp);
                }

                let got = ctx.frames_done.load(Ordering::Relaxed);
                let dma_ms = if got > 0 {
                    (ctx.encode_us_sum.load(Ordering::Relaxed) as f64) / (got as f64) / 1000.0
                } else {
                    0.0
                };
                let speedup = if dma_ms > 0.01 { cpu_ms / dma_ms } else { 0.0 };
                println!(
                    "{:<12} {:<12} {:>14.2} {:>14.2} {:>11.2}x  (frames={got}, dmabuf={})",
                    format!("{w}x{h}"),
                    cname,
                    cpu_ms,
                    dma_ms,
                    speedup,
                    ctx.dmabuf_ok.load(Ordering::Relaxed)
                );
            }
        }
        Ok(())
    }
}
