// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Windows hardware-accelerated video encoding pipeline (`MediaPipeline`) combining:
//! - DXGI Desktop Duplication / Built-in Visual Novel diagnostic capture
//! - Rust Scroll-Aware ST-444 4:4:4 semantic tile classifier & QOI-CbCr side-channel
//! - Zero-Bandwidth Static Frame Skip (`1 Hz` idle keepalive)
//! - C++ Hardware Encoder cascade (AMD AMF -> NVIDIA NVENC -> Intel QSV -> MediaFoundation -> CPU)
//! - 0 ms Windows hardware cursor shape event stream

use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use anyhow::Result;
use tokio::sync::mpsc;
use tracing::{info, warn};

use crate::algo::st444::{encode_st444_packet, ContentClassifier};
use crate::protocol::{
    VideoFramePacket, FLAG_FULL_FRAME, FLAG_KEYFRAME, FLAG_STILL_REFINEMENT, FRAME_KIND_AV1_OBU,
    FRAME_KIND_H264_ANNEXB, FRAME_KIND_HEVC_ANNEXB, FRAME_KIND_ST444_CHROMA,
};
use crate::test_source::{InteractiveTestState, TestPatternGenerator};
use crate::win::{probe_best_encoder, WinCapturer, WinEncoder};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VideoCodec {
    H264,
    Hevc,
    Av1,
}

impl VideoCodec {
    pub fn from_str_lossy(s: &str) -> Self {
        match s.to_ascii_lowercase().as_str() {
            "h264" | "avc" => Self::H264,
            "av1" => Self::Av1,
            _ => Self::Hevc,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::H264 => "h264",
            Self::Hevc => "hevc",
            Self::Av1 => "av1",
        }
    }

    pub fn frame_kind(self) -> u8 {
        match self {
            Self::H264 => FRAME_KIND_H264_ANNEXB,
            Self::Hevc => FRAME_KIND_HEVC_ANNEXB,
            Self::Av1 => FRAME_KIND_AV1_OBU,
        }
    }

    pub fn codec_id(self) -> i32 {
        match self {
            Self::H264 => 0,
            Self::Hevc => 1,
            Self::Av1 => 2,
        }
    }
}

pub enum CaptureConfig {
    TestPattern {
        width: u32,
        height: u32,
        interactive: Arc<Mutex<InteractiveTestState>>,
    },
    DxgiDesktop,
}

pub struct PipelineConfig {
    pub source: CaptureConfig,
    pub codec: VideoCodec,
    pub bitrate_kbps: u32,
    pub fps: u32,
    #[allow(dead_code)]
    pub still_delay_ms: u64,
    pub lossless_enabled: Arc<AtomicBool>,
    pub roi_enabled: Arc<AtomicBool>,
    pub frame_counter: Arc<AtomicU64>,
    pub cursor_tx: Option<tokio::sync::broadcast::Sender<(bool, String)>>,
}

pub struct MediaPipeline {
    pub encoder_name: String,
    pub width: u16,
    pub height: u16,
    stop: Arc<AtomicBool>,
    force_idr: Arc<AtomicBool>,
    target_bitrate_kbps: Arc<AtomicU32>,
    worker: Option<thread::JoinHandle<()>>,
}

pub fn detect_best_encoder_name(codec: VideoCodec) -> String {
    probe_best_encoder(codec.codec_id())
}

impl MediaPipeline {
    pub fn start(cfg: PipelineConfig, frame_tx: mpsc::Sender<VideoFramePacket>) -> Result<Self> {
        let stop = Arc::new(AtomicBool::new(false));
        let force_idr = Arc::new(AtomicBool::new(true));
        let target_bitrate_kbps = Arc::new(AtomicU32::new(cfg.bitrate_kbps));

        // Probe desktop dimensions upfront for DXGI mode & try Zero-Copy GPU D3D11VideoProcessor + AMF/NVENC
        let (init_w, init_h, mut pre_cap) = match cfg.source {
            CaptureConfig::TestPattern { width, height, .. } => (width, height, None),
            CaptureConfig::DxgiDesktop => {
                let cap = WinCapturer::new()?;
                (cap.width, cap.height, Some(cap))
            }
        };

        let gpu_zero_copy_ok = pre_cap.as_mut().is_some_and(|c| {
            c.try_init_gpu_encoder(cfg.fps, cfg.codec.codec_id(), cfg.bitrate_kbps)
        });

        let enc = WinEncoder::new(
            init_w,
            init_h,
            cfg.fps,
            cfg.codec.codec_id(),
            cfg.bitrate_kbps,
        )?;
        let encoder_name = if gpu_zero_copy_ok {
            pre_cap
                .as_ref()
                .map(|c| c.gpu_enc_name.clone())
                .unwrap_or_else(|| enc.encoder_name.clone())
        } else {
            enc.encoder_name.clone()
        };
        let out_w = enc.width as u16;
        let out_h = enc.height as u16;
        let fps = cfg.fps;
        let codec_str = cfg.codec.as_str();

        let stop_t = stop.clone();
        let idr_t = force_idr.clone();
        let br_t = target_bitrate_kbps.clone();

        let worker = thread::Builder::new()
            .name("kagami-win-pipeline".into())
            .spawn(move || {
                run_win_pipeline_loop(enc, pre_cap, cfg, frame_tx, stop_t, idr_t, br_t);
            })?;

        info!(
            encoder = %encoder_name,
            width = out_w,
            height = out_h,
            fps,
            codec = codec_str,
            "Started Windows hardware video + ST-444 pipeline"
        );

        Ok(Self {
            encoder_name,
            width: out_w,
            height: out_h,
            stop,
            force_idr,
            target_bitrate_kbps,
            worker: Some(worker),
        })
    }

    pub fn set_bitrate_kbps(&self, bitrate_kbps: u32) {
        self.target_bitrate_kbps
            .store(bitrate_kbps.clamp(1_000, 80_000), Ordering::Relaxed);
    }

    pub fn request_keyframe(&self) {
        self.force_idr.store(true, Ordering::Relaxed);
    }

    pub fn resize_display(
        &self,
        width: u32,
        height: u32,
        fps: u32,
        scale: f32,
    ) -> Option<(u32, u32)> {
        match crate::win::set_display_mode(width, height, fps, scale) {
            Ok((w, h)) => {
                info!(
                    req_width = width,
                    req_height = height,
                    actual_width = w,
                    actual_height = h,
                    scale,
                    "Switched Windows display mode & DPI dynamically"
                );
                self.force_idr.store(true, Ordering::Relaxed);
                Some((w, h))
            }
            Err(e) => {
                warn!(error = %e, width, height, scale, "Dynamic Windows display switch failed");
                None
            }
        }
    }
}

impl Drop for MediaPipeline {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(h) = self.worker.take() {
            let _ = h.join();
        }
        crate::win::restore_display_mode();
    }
}

fn run_win_pipeline_loop(
    mut enc: WinEncoder,
    mut cap: Option<WinCapturer>,
    cfg: PipelineConfig,
    frame_tx: mpsc::Sender<VideoFramePacket>,
    stop: Arc<AtomicBool>,
    force_idr: Arc<AtomicBool>,
    target_bitrate_kbps: Arc<AtomicU32>,
) {
    let mut test_gen = match cfg.source {
        CaptureConfig::TestPattern {
            width,
            height,
            interactive,
        } => Some(TestPatternGenerator::new(width, height, interactive)),
        CaptureConfig::DxgiDesktop => None,
    };

    let mut analyzer = ContentClassifier::new();
    let mut bgra_buf: Vec<u8> = Vec::new();
    let mut last_bitrate = cfg.bitrate_kbps;
    let mut last_encode_time = Instant::now() - Duration::from_secs(10);
    let mut last_cursor_state: Option<(bool, String)> = None;
    let frame_period = Duration::from_micros(1_000_000 / u64::from(cfg.fps.max(15)));
    let start_instant = Instant::now();

    while !stop.load(Ordering::Relaxed) {
        let tick_start = Instant::now();

        let desired_br = target_bitrate_kbps.load(Ordering::Relaxed);
        if desired_br != last_bitrate {
            enc.set_bitrate_kbps(desired_br);
            if let Some(c) = cap.as_mut() {
                c.set_gpu_bitrate_kbps(desired_br);
            }
            last_bitrate = desired_br;
        }

        let idr_now = force_idr.swap(false, Ordering::Relaxed);
        let st444_on = cfg.lossless_enabled.load(Ordering::Relaxed);
        let roi_on = cfg.roi_enabled.load(Ordering::Relaxed);
        let use_gpu_enc = cap.as_ref().is_some_and(|c| c.is_gpu_enc_alive());
        let need_cpu_copy = !use_gpu_enc || st444_on || roi_on;

        let (frame_w, _frame_h, got_new_frame, dirty_rects) = if let Some(gen) = test_gen.as_mut() {
            bgra_buf = gen.next_frame();
            (enc.width, enc.height, true, Vec::new())
        } else if let Some(c) = cap.as_mut() {
            match c.grab(
                &mut bgra_buf,
                need_cpu_copy,
                (frame_period.as_millis() as u32).clamp(4, 25),
            ) {
                Ok(g) => {
                    if let Some(ref ctx_tx) = cfg.cursor_tx {
                        let cur_pair = (g.cursor_visible, g.cursor_name.clone());
                        if last_cursor_state.as_ref() != Some(&cur_pair) {
                            last_cursor_state = Some(cur_pair.clone());
                            let _ = ctx_tx.send(cur_pair);
                        }
                    }
                    // Handle dynamic Windows resolution switch or DXGI device recreation seamlessly
                    let dims_changed = (g.width & !1) != enc.width || (g.height & !1) != enc.height;
                    let gpu_needs_reinit = c.gpu_enc_active && !c.is_gpu_enc_alive();
                    if dims_changed || gpu_needs_reinit {
                        let _ = c.try_init_gpu_encoder(cfg.fps, cfg.codec.codec_id(), last_bitrate);
                        if dims_changed {
                            if let Ok(new_enc) = WinEncoder::new(
                                g.width,
                                g.height,
                                cfg.fps,
                                cfg.codec.codec_id(),
                                last_bitrate,
                            ) {
                                enc = new_enc;
                                analyzer = ContentClassifier::new();
                                bgra_buf.clear();
                                info!(
                                    width = enc.width,
                                    height = enc.height,
                                    gpu_zero_copy = c.is_gpu_enc_alive(),
                                    "Rebuilt Windows hardware pipeline for new display resolution"
                                );
                            }
                        }
                        force_idr.store(true, Ordering::Relaxed);
                    }
                    (g.width, g.height, g.changed, g.dirty_rects)
                }
                Err(e) => {
                    warn!(error = %e, "DXGI grab failed; retrying");
                    thread::sleep(Duration::from_millis(20));
                    continue;
                }
            }
        } else {
            break;
        };

        if need_cpu_copy && bgra_buf.len() < (enc.width as usize) * (enc.height as usize) * 4 {
            thread::sleep(Duration::from_millis(5));
            continue;
        }

        let stride = (frame_w as usize) * 4;
        if idr_now {
            analyzer.invalidate_all();
        }
        let analysis = if need_cpu_copy && (got_new_frame || idr_now) {
            Some(analyzer.analyze(
                &bgra_buf,
                enc.width,
                enc.height,
                false,
                if idr_now { &[] } else { &dirty_rects },
            ))
        } else {
            None
        };

        // Zero-Bandwidth Static Skip: emit 1 Hz keepalive only when screen is pixel-identical
        let is_static = analysis
            .as_ref()
            .map(|a| a.is_frame_static)
            .unwrap_or(!got_new_frame);
        if is_static && !idr_now && last_encode_time.elapsed() < Duration::from_secs(1) {
            if let Some(rem) = frame_period.checked_sub(tick_start.elapsed()) {
                thread::sleep(rem);
            }
            continue;
        }

        let rois = if roi_on {
            analysis
                .as_ref()
                .map(|a| a.roi_boxes.as_slice())
                .unwrap_or(&[])
        } else {
            &[]
        };

        let use_gpu_now = cap.as_ref().is_some_and(|c| c.is_gpu_enc_alive());
        let enc_t0 = Instant::now();
        let enc_res = if use_gpu_now {
            if let Some(c) = cap.as_mut() {
                c.encode_last_gpu(rois, idr_now)
            } else {
                enc.encode_bgra(&bgra_buf, stride, rois, idr_now)
            }
        } else {
            enc.encode_bgra(&bgra_buf, stride, rois, idr_now)
        };
        match enc_res {
            Ok(Some((payload, is_kf))) => {
                last_encode_time = Instant::now();
                let encode_us = enc_t0.elapsed().as_micros() as u32;
                let capture_ts_us = start_instant.elapsed().as_micros() as u64;
                let fid = cfg.frame_counter.fetch_add(1, Ordering::Relaxed);
                let mut flags = FLAG_FULL_FRAME;
                if is_kf || idr_now {
                    flags |= FLAG_KEYFRAME;
                }

                let pkt = VideoFramePacket {
                    frame_kind: cfg.codec.frame_kind(),
                    flags,
                    frame_id: fid,
                    capture_ts_us,
                    encode_us,
                    width: enc.width as u16,
                    height: enc.height as u16,
                    rect_x: 0,
                    rect_y: 0,
                    rect_w: enc.width as u16,
                    rect_h: enc.height as u16,
                    payload,
                };
                if frame_tx.try_send(pkt).is_err() {
                    // Drop silently under backpressure to keep glass-to-glass latency bounded
                }

                // Emit Scroll-Aware ST-444 4:4:4 chroma refinement packet for crisp UI/text
                if st444_on {
                    if let Some(ref an) = analysis {
                        if let Some((st444_bytes, _tiles_emitted)) = encode_st444_packet(
                            &bgra_buf,
                            enc.width,
                            false,
                            &an.text_tiles,
                            is_kf || idr_now,
                            an.scroll_dy,
                        ) {
                            let st_fid = cfg.frame_counter.fetch_add(1, Ordering::Relaxed);
                            let st_pkt = VideoFramePacket {
                                frame_kind: FRAME_KIND_ST444_CHROMA,
                                flags: FLAG_STILL_REFINEMENT,
                                frame_id: st_fid,
                                capture_ts_us,
                                encode_us: 0,
                                width: enc.width as u16,
                                height: enc.height as u16,
                                rect_x: 0,
                                rect_y: 0,
                                rect_w: enc.width as u16,
                                rect_h: enc.height as u16,
                                payload: st444_bytes,
                            };
                            let _ = frame_tx.try_send(st_pkt);
                        }
                    }
                }
            }
            Ok(None) => {}
            Err(e) => {
                warn!(error = %e, "Windows video encode frame error");
            }
        }

        if let Some(rem) = frame_period.checked_sub(tick_start.elapsed()) {
            thread::sleep(rem);
        }
    }
}
