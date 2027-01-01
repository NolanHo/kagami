// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Hardware-accelerated GStreamer VA-API / software fallback video encoding pipeline.

use anyhow::{anyhow, Context, Result};
use bytes::Bytes;
use gstreamer as gst;
use gstreamer::prelude::*;
use gstreamer_app as gst_app;
use gstreamer_video as gst_video;
use std::collections::VecDeque;
use std::os::fd::RawFd;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::mpsc as std_mpsc;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::mpsc;
use tracing::{debug, info, warn};

use crate::algo::st444::{encode_st444_packet, ContentClassifier};
use crate::algo::tile_hybrid::{encode_tile_patch_png, TileHybridTracker, TileRect};
use crate::protocol::{
    VideoFramePacket, FLAG_FULL_FRAME, FLAG_KEYFRAME, FLAG_STILL_REFINEMENT, FRAME_KIND_AV1_OBU,
    FRAME_KIND_H264_ANNEXB, FRAME_KIND_HEVC_ANNEXB, FRAME_KIND_LOSSLESS_PNG,
    FRAME_KIND_ST444_CHROMA,
};
use crate::test_source::{InteractiveTestState, TestPatternGenerator};
use crate::va_enc::VaRoiEncoder;

/// Cap single lossless PNG refinement bursts on high-res streams so QUIC RTT stays flat.
const MAX_LOSSLESS_PATCH_BYTES: usize = 512 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VideoCodec {
    H264,
    Hevc,
    Av1,
}

impl VideoCodec {
    pub fn from_str_lossy(s: &str) -> Self {
        if s.eq_ignore_ascii_case("av1") {
            VideoCodec::Av1
        } else if s.eq_ignore_ascii_case("hevc") || s.eq_ignore_ascii_case("h265") {
            VideoCodec::Hevc
        } else {
            VideoCodec::H264
        }
    }

    pub fn as_str(&self) -> &'static str {
        match self {
            VideoCodec::H264 => "h264",
            VideoCodec::Hevc => "hevc",
            VideoCodec::Av1 => "av1",
        }
    }

    pub fn frame_kind(&self) -> u8 {
        match self {
            VideoCodec::H264 => FRAME_KIND_H264_ANNEXB,
            VideoCodec::Hevc => FRAME_KIND_HEVC_ANNEXB,
            VideoCodec::Av1 => FRAME_KIND_AV1_OBU,
        }
    }
}

pub enum CaptureConfig {
    TestPattern {
        width: u32,
        height: u32,
        interactive: Arc<Mutex<InteractiveTestState>>,
    },
    ExternalBgra {
        width: u32,
        height: u32,
        rx: std_mpsc::Receiver<(Bytes, u32, u32, &'static str)>,
    },
    PipeWire {
        fd: RawFd,
        node_id: u32,
        initial_width: u32,
        initial_height: u32,
    },
}

pub struct PipelineConfig {
    pub source: CaptureConfig,
    pub codec: VideoCodec,
    pub bitrate_kbps: u32,
    pub fps: u32,
    pub still_delay_ms: u64,
    pub lossless_enabled: Arc<AtomicBool>,
    pub roi_enabled: Arc<AtomicBool>,
    pub frame_counter: Arc<AtomicU64>,
}

pub struct StreamDimensions {
    pub width: AtomicU32,
    pub height: AtomicU32,
}

enum PipelineBackend {
    GStreamer {
        pipeline: gst::Pipeline,
        video_sink_pad: gst::Pad,
        encoder_element: Option<gst::Element>,
    },
    DirectVaRoi {
        target_bitrate_kbps: Arc<AtomicU32>,
        force_idr: Arc<AtomicBool>,
    },
}

pub struct MediaPipeline {
    backend: PipelineBackend,
    pub encoder_name: String,
    running: Arc<AtomicBool>,
}

impl MediaPipeline {
    pub fn start(cfg: PipelineConfig, frame_tx: mpsc::Sender<VideoFramePacket>) -> Result<Self> {
        // Fast path: Direct libva + libavcodec 32-Region Hardware ROI + ST-444 Selective 4:4:4
        // for ExternalBgra (Headless Wayland) & TestPattern when AMD/Intel VA-API is available.
        if VaRoiEncoder::is_supported() && !matches!(cfg.source, CaptureConfig::PipeWire { .. }) {
            let (init_w, init_h) = match &cfg.source {
                CaptureConfig::TestPattern { width, height, .. }
                | CaptureConfig::ExternalBgra { width, height, .. } => (*width, *height),
                CaptureConfig::PipeWire { .. } => unreachable!(),
            };
            let codec_id = i32::from(cfg.codec.frame_kind());
            if let Ok(enc) = VaRoiEncoder::new(
                "/dev/dri/renderD128",
                init_w,
                init_h,
                cfg.fps,
                codec_id,
                cfg.bitrate_kbps,
            ) {
                return Self::start_direct_va_roi(cfg, enc, frame_tx);
            }
            warn!("Direct VaRoiEncoder init failed; falling back to GStreamer VA-API pipeline");
        }

        gst::init().context("initialize GStreamer")?;

        let (init_w, init_h) = match &cfg.source {
            CaptureConfig::TestPattern { width, height, .. }
            | CaptureConfig::ExternalBgra { width, height, .. } => (*width, *height),
            CaptureConfig::PipeWire {
                initial_width,
                initial_height,
                ..
            } => (*initial_width, *initial_height),
        };

        let dims = Arc::new(StreamDimensions {
            width: AtomicU32::new(init_w),
            height: AtomicU32::new(init_h),
        });

        let (enc_desc, encoder_name) = select_encoder_chain(cfg.codec, cfg.bitrate_kbps, cfg.fps)?;
        info!(encoder = %encoder_name, codec = cfg.codec.as_str(), bitrate_kbps = cfg.bitrate_kbps, "Selected GStreamer video encoder");

        // Only TestPattern needs raw_sink in GStreamer; ExternalBgra drives hybrid tiles in
        // headless.rs, and PipeWire runs 100% pure GPU zero-copy DMA-BUF -> VAMemory -> VCN!
        let has_raw_sink = matches!(cfg.source, CaptureConfig::TestPattern { .. });
        let pipeline_str = match &cfg.source {
            CaptureConfig::TestPattern { width, height, .. } => format!(
                "appsrc name=app_src is-live=true format=time do-timestamp=true \
                 caps=video/x-raw,format=BGRA,width={width},height={height},framerate={fps}/1 \
                 ! tee name=t \
                 t. ! queue leaky=downstream max-size-buffers=1 ! {enc_desc} ! appsink name=video_sink sync=false drop=true max-buffers=1 \
                 t. ! queue leaky=downstream max-size-buffers=1 ! appsink name=raw_sink sync=false drop=true max-buffers=1",
                fps = cfg.fps
            ),
            CaptureConfig::ExternalBgra { width, height, .. } => format!(
                "appsrc name=app_src is-live=true format=time do-timestamp=true \
                 caps=video/x-raw,format=RGBx,width={width},height={height},framerate={fps}/1 \
                 ! queue leaky=downstream max-size-buffers=1 ! {enc_desc} \
                 ! appsink name=video_sink sync=false drop=true max-buffers=1",
                fps = cfg.fps
            ),
            CaptureConfig::PipeWire { fd, node_id, .. } => format!(
                "pipewiresrc name=pw_src fd={fd} path={node_id} do-timestamp=true keepalive-time=100 min-buffers=1 max-buffers=2 \
                 ! queue leaky=downstream max-size-buffers=1 \
                 ! {enc_desc} \
                 ! appsink name=video_sink sync=false drop=true max-buffers=1"
            ),
        };

        debug!(pipeline = %pipeline_str, "Constructing GStreamer pipeline");
        let element = gst::parse::launch(&pipeline_str)
            .with_context(|| format!("parse GStreamer pipeline: {pipeline_str}"))?;
        let pipeline = element
            .downcast::<gst::Pipeline>()
            .map_err(|_| anyhow!("parsed GStreamer element is not a Pipeline"))?;

        let video_sink = pipeline
            .by_name("video_sink")
            .ok_or_else(|| anyhow!("missing video_sink"))?
            .downcast::<gst_app::AppSink>()
            .map_err(|_| anyhow!("video_sink is not an AppSink"))?;

        let video_sink_pad = video_sink
            .static_pad("sink")
            .ok_or_else(|| anyhow!("video_sink has no sink pad"))?;

        let start_epoch = Instant::now();
        let frame_counter = cfg.frame_counter.clone();
        let push_times: Arc<Mutex<VecDeque<Instant>>> =
            Arc::new(Mutex::new(VecDeque::with_capacity(8)));
        let pw_src_opt = pipeline.by_name("pw_src");

        // Callback 1: Encoded H.264 / HEVC / AV1 hardware video stream
        {
            let tx = frame_tx.clone();
            let dims = dims.clone();
            let counter = frame_counter.clone();
            let codec = cfg.codec;
            let push_q = push_times.clone();
            let logged_caps = Arc::new(AtomicBool::new(false));

            video_sink.set_callbacks(
                gst_app::AppSinkCallbacks::builder()
                    .new_sample(move |sink| {
                        let sample = sink.pull_sample().map_err(|_| gst::FlowError::Eos)?;
                        let buffer = sample.buffer().ok_or(gst::FlowError::Error)?;

                        if !logged_caps.swap(true, Ordering::Relaxed) {
                            if let Some(pw) = &pw_src_opt {
                                if let Some(pad) = pw.static_pad("src") {
                                    if let Some(caps) = pad.current_caps() {
                                        info!(pw_caps = %caps, "Negotiated PipeWire source caps");
                                    }
                                }
                            }
                        }

                        if let Some(caps) = sample.caps() {
                            if let Some(s) = caps.structure(0) {
                                if let (Ok(w), Ok(h)) =
                                    (s.get::<i32>("width"), s.get::<i32>("height"))
                                {
                                    if w > 0 && h > 0 {
                                        dims.width.store(w as u32, Ordering::Relaxed);
                                        dims.height.store(h as u32, Ordering::Relaxed);
                                    }
                                }
                            }
                        }

                        let encode_us = push_q
                            .lock()
                            .ok()
                            .and_then(|mut q| q.pop_front())
                            .map(|t0| t0.elapsed().as_micros().min(250_000) as u32)
                            .unwrap_or(1800);

                        let is_keyframe = !buffer.flags().contains(gst::BufferFlags::DELTA_UNIT);
                        let map = buffer.map_readable().map_err(|_| gst::FlowError::Error)?;
                        let payload = Bytes::copy_from_slice(map.as_slice());
                        let w = dims.width.load(Ordering::Relaxed) as u16;
                        let h = dims.height.load(Ordering::Relaxed) as u16;

                        let pkt = VideoFramePacket {
                            frame_kind: codec.frame_kind(),
                            flags: (if is_keyframe { FLAG_KEYFRAME } else { 0 }) | FLAG_FULL_FRAME,
                            frame_id: counter.fetch_add(1, Ordering::Relaxed),
                            capture_ts_us: start_epoch.elapsed().as_micros() as u64,
                            encode_us,
                            width: w,
                            height: h,
                            rect_x: 0,
                            rect_y: 0,
                            rect_w: w,
                            rect_h: h,
                            payload,
                        };

                        let _ = tx.try_send(pkt);
                        Ok(gst::FlowSuccess::Ok)
                    })
                    .build(),
            );
        }

        // Callback 2: 64x64 dirty-tile hybrid lossless PNG refinement for TestPattern & PipeWire.
        // ExternalBgra / Headless handles damage-driven 64x64 hybrid tiles directly in headless.rs.
        if has_raw_sink {
            let raw_sink = pipeline
                .by_name("raw_sink")
                .ok_or_else(|| anyhow!("missing raw_sink"))?
                .downcast::<gst_app::AppSink>()
                .map_err(|_| anyhow!("raw_sink is not an AppSink"))?;

            let tx = frame_tx.clone();
            let counter = frame_counter.clone();
            let lossless_enabled = cfg.lossless_enabled.clone();
            let still_ms = cfg.still_delay_ms.max(220);
            let tracker = Arc::new(Mutex::new(TileHybridTracker::new(still_ms)));
            let last_sample_check = Arc::new(Mutex::new(Instant::now() - Duration::from_secs(1)));

            raw_sink.set_callbacks(
                gst_app::AppSinkCallbacks::builder()
                    .new_sample(move |sink| {
                        let sample = sink.pull_sample().map_err(|_| gst::FlowError::Eos)?;
                        {
                            let mut last = last_sample_check.lock().unwrap();
                            if last.elapsed() < Duration::from_millis(80) {
                                return Ok(gst::FlowSuccess::Ok);
                            }
                            *last = Instant::now();
                        }

                        if !lossless_enabled.load(Ordering::Relaxed) {
                            return Ok(gst::FlowSuccess::Ok);
                        }

                        let caps = match sample.caps() {
                            Some(c) => c,
                            None => return Ok(gst::FlowSuccess::Ok),
                        };
                        let info = match gst_video::VideoInfo::from_caps(caps) {
                            Ok(i) => i,
                            Err(_) => return Ok(gst::FlowSuccess::Ok),
                        };
                        let buffer = match sample.buffer() {
                            Some(b) => b,
                            None => return Ok(gst::FlowSuccess::Ok),
                        };
                        let map = match buffer.map_readable() {
                            Ok(m) => m,
                            Err(_) => return Ok(gst::FlowSuccess::Ok),
                        };

                        let w = info.width();
                        let h = info.height();
                        let stride = (w * 4) as usize;
                        if map.as_slice().len() < stride * (h as usize) {
                            return Ok(gst::FlowSuccess::Ok);
                        }

                        let rects: Vec<TileRect> = {
                            let mut tr = tracker.lock().unwrap();
                            tr.observe_frame(map.as_slice(), w, h, &[], Instant::now())
                        };

                        let total_area = u64::from(w) * u64::from(h);
                        for rect in rects {
                            let patch_area = u64::from(rect.w) * u64::from(rect.h);
                            // On >1080p live desktops, skip near-full-screen PNG bursts to avoid
                            // multi-megabyte QUIC congestion spikes; cropped UI/text tiles pass.
                            if total_area > 1920 * 1080 && patch_area * 100 > total_area * 40 {
                                continue;
                            }
                            let t0 = Instant::now();
                            match encode_tile_patch_png(map.as_slice(), w, h, "BGRA", rect) {
                                Ok(png_bytes) if png_bytes.len() <= MAX_LOSSLESS_PATCH_BYTES => {
                                    let enc_us = t0.elapsed().as_micros() as u32;
                                    let is_full =
                                        rect.x == 0 && rect.y == 0 && rect.w == w && rect.h == h;
                                    let flags = FLAG_KEYFRAME
                                        | FLAG_STILL_REFINEMENT
                                        | if is_full { FLAG_FULL_FRAME } else { 0 };
                                    let pkt = VideoFramePacket {
                                        frame_kind: FRAME_KIND_LOSSLESS_PNG,
                                        flags,
                                        frame_id: counter.fetch_add(1, Ordering::Relaxed),
                                        capture_ts_us: start_epoch.elapsed().as_micros() as u64,
                                        encode_us: enc_us,
                                        width: w as u16,
                                        height: h as u16,
                                        rect_x: rect.x as u16,
                                        rect_y: rect.y as u16,
                                        rect_w: rect.w as u16,
                                        rect_h: rect.h as u16,
                                        payload: png_bytes,
                                    };
                                    let _ = tx.try_send(pkt);
                                }
                                Ok(png_bytes) => {
                                    debug!(
                                        bytes = png_bytes.len(),
                                        rect_w = rect.w,
                                        rect_h = rect.h,
                                        "Skipped oversized lossless PNG patch to protect QUIC RTT"
                                    );
                                }
                                Err(e) => {
                                    warn!(error = %e, "lossless tile PNG refinement encode failed")
                                }
                            }
                        }

                        Ok(gst::FlowSuccess::Ok)
                    })
                    .build(),
            );
        }

        let running = Arc::new(AtomicBool::new(true));

        match cfg.source {
            CaptureConfig::TestPattern {
                width,
                height,
                interactive,
            } => {
                let appsrc = pipeline
                    .by_name("app_src")
                    .ok_or_else(|| anyhow!("missing app_src"))?
                    .downcast::<gst_app::AppSrc>()
                    .map_err(|_| anyhow!("app_src is not an AppSrc"))?;

                let run_flag = running.clone();
                let push_q = push_times.clone();
                let fps = cfg.fps.max(1);
                std::thread::Builder::new()
                    .name("kagami-test-gen".into())
                    .spawn(move || {
                        let mut gen = TestPatternGenerator::new(width, height, interactive);
                        let interval = Duration::from_nanos(1_000_000_000 / fps as u64);
                        let mut next_tick = Instant::now();
                        while run_flag.load(Ordering::Relaxed) {
                            let data = gen.next_frame();
                            let buf = gst::Buffer::from_slice(data);
                            if let Ok(mut q) = push_q.lock() {
                                if q.len() >= 6 {
                                    q.pop_front();
                                }
                                q.push_back(Instant::now());
                            }
                            if appsrc.push_buffer(buf).is_err() {
                                break;
                            }
                            next_tick += interval;
                            let now = Instant::now();
                            if next_tick > now {
                                std::thread::sleep(next_tick - now);
                            } else {
                                next_tick = now;
                            }
                        }
                    })?;
            }
            CaptureConfig::ExternalBgra { rx, .. } => {
                let appsrc = pipeline
                    .by_name("app_src")
                    .ok_or_else(|| anyhow!("missing app_src"))?
                    .downcast::<gst_app::AppSrc>()
                    .map_err(|_| anyhow!("app_src is not an AppSrc"))?;

                let run_flag = running.clone();
                let dims_c = dims.clone();
                let push_q = push_times.clone();
                let fps = cfg.fps.max(1);
                std::thread::Builder::new()
                    .name("kagami-bgra-feed".into())
                    .spawn(move || {
                        let mut cur_w = dims_c.width.load(Ordering::Relaxed);
                        let mut cur_h = dims_c.height.load(Ordering::Relaxed);
                        let mut cur_fmt: &'static str = "RGBx";
                        while run_flag.load(Ordering::Relaxed) {
                            match rx.recv_timeout(Duration::from_millis(200)) {
                                Ok((raw, w, h, fmt)) => {
                                    if w != cur_w || h != cur_h || fmt != cur_fmt {
                                        cur_w = w;
                                        cur_h = h;
                                        cur_fmt = fmt;
                                        dims_c.width.store(w, Ordering::Relaxed);
                                        dims_c.height.store(h, Ordering::Relaxed);
                                        if let Ok(caps) = gst::Caps::builder("video/x-raw")
                                            .field("format", fmt)
                                            .field("width", w as i32)
                                            .field("height", h as i32)
                                            .field("framerate", gst::Fraction::new(fps as i32, 1))
                                            .build()
                                            .pipe_ok()
                                        {
                                            appsrc.set_caps(Some(&caps));
                                        }
                                    }
                                    let buf = gst::Buffer::from_slice(raw);
                                    if let Ok(mut q) = push_q.lock() {
                                        if q.len() >= 6 {
                                            q.pop_front();
                                        }
                                        q.push_back(Instant::now());
                                    }
                                    if appsrc.push_buffer(buf).is_err() {
                                        break;
                                    }
                                }
                                Err(std_mpsc::RecvTimeoutError::Timeout) => {}
                                Err(std_mpsc::RecvTimeoutError::Disconnected) => break,
                            }
                        }
                    })?;
            }
            CaptureConfig::PipeWire { .. } => {}
        }

        if let Some(bus) = pipeline.bus() {
            let run_flag = running.clone();
            std::thread::Builder::new()
                .name("kagami-gst-bus".into())
                .spawn(move || {
                    while run_flag.load(Ordering::Relaxed) {
                        if let Some(msg) = bus.timed_pop(gst::ClockTime::from_mseconds(250)) {
                            match msg.view() {
                                gst::MessageView::Error(err) => {
                                    warn!(
                                        src = ?err.src().map(|s| s.path_string()),
                                        error = %err.error(),
                                        debug = ?err.debug(),
                                        "GStreamer pipeline error"
                                    );
                                }
                                gst::MessageView::Eos(_) => break,
                                _ => {}
                            }
                        }
                    }
                })?;
        }

        pipeline
            .set_state(gst::State::Playing)
            .context("set GStreamer pipeline to Playing")?;

        let encoder_element = pipeline.by_name("vid_enc");

        Ok(Self {
            backend: PipelineBackend::GStreamer {
                pipeline,
                video_sink_pad,
                encoder_element,
            },
            encoder_name,
            running,
        })
    }

    /// Direct VA-API hardware encoder thread combining GPU BT.709 VPP CSC,
    /// 32-region `VAEncMiscParameterTypeROI`, and real-time ST-444 Selective 4:4:4 Chroma.
    fn start_direct_va_roi(
        cfg: PipelineConfig,
        mut enc: VaRoiEncoder,
        frame_tx: mpsc::Sender<VideoFramePacket>,
    ) -> Result<Self> {
        let running = Arc::new(AtomicBool::new(true));
        let target_bitrate_kbps = Arc::new(AtomicU32::new(cfg.bitrate_kbps));
        let force_idr = Arc::new(AtomicBool::new(true));

        let encoder_name = format!("vaapi-roi-st444-{}", cfg.codec.as_str());
        info!(
            encoder = %encoder_name,
            bitrate_kbps = cfg.bitrate_kbps,
            fps = cfg.fps,
            "Started direct VA-API 32-region Hardware ROI + ST-444 pipeline"
        );

        let run_flag = running.clone();
        let bitrate_flag = target_bitrate_kbps.clone();
        let idr_flag = force_idr.clone();
        let lossless_flag = cfg.lossless_enabled.clone();
        let roi_flag = cfg.roi_enabled.clone();
        let frame_counter = cfg.frame_counter.clone();
        let codec = cfg.codec;
        let fps = cfg.fps.max(1);
        let source = cfg.source;

        std::thread::Builder::new()
            .name("kagami-va-roi".into())
            .spawn(move || {
                let epoch = Instant::now();
                let mut classifier = ContentClassifier::new();
                let mut last_bitrate = bitrate_flag.load(Ordering::Relaxed);
                let mut reset_st444_mask = true;
                let mut last_encoded_at = Instant::now() - Duration::from_secs(2);

                let mut encode_one = |raw: &[u8], w: u32, h: u32, is_rgbx: bool| {
                    if w != enc.width() || h != enc.height() {
                        let cur_br = bitrate_flag.load(Ordering::Relaxed);
                        match VaRoiEncoder::new(
                            "/dev/dri/renderD128",
                            w,
                            h,
                            fps,
                            enc.codec_id(),
                            cur_br,
                        ) {
                            Ok(new_enc) => {
                                enc = new_enc;
                                classifier.invalidate_all();
                                reset_st444_mask = true;
                                idr_flag.store(true, Ordering::Release);
                            }
                            Err(e) => {
                                warn!(error = %e, w, h, "VaRoiEncoder resize recreate failed");
                                return;
                            }
                        }
                    }

                    let desired_br = bitrate_flag.load(Ordering::Relaxed);
                    if desired_br != last_bitrate {
                        enc.set_bitrate_kbps(desired_br);
                        last_bitrate = desired_br;
                    }

                    let want_idr = idr_flag.swap(false, Ordering::AcqRel);
                    if want_idr {
                        classifier.invalidate_all();
                        reset_st444_mask = true;
                    }

                    let st444_on = lossless_flag.load(Ordering::Relaxed);
                    let roi_on = roi_flag.load(Ordering::Relaxed);

                    let t0 = Instant::now();
                    let analysis = if st444_on || roi_on {
                        Some(classifier.analyze(raw, w, h, is_rgbx, &[]))
                    } else {
                        None
                    };

                    // Amazon DCV / AnyDesk DeskRT-style Zero-Bandwidth Static Frame Skip:
                    // When zero pixels changed and no IDR is requested, skip hardware re-encoding
                    // (dropping idle bandwidth to ~0 Mbps) while preserving a 1 Hz keepalive frame.
                    if !want_idr
                        && analysis.as_ref().is_some_and(|a| a.is_frame_static)
                        && last_encoded_at.elapsed() < Duration::from_millis(950)
                    {
                        return;
                    }

                    let rois = if roi_on {
                        analysis
                            .as_ref()
                            .map(|a| a.roi_boxes.as_slice())
                            .unwrap_or(&[])
                    } else {
                        &[]
                    };

                    match enc.encode_cpu(raw, w * 4, is_rgbx, rois, want_idr) {
                        Ok(Some(encoded)) => {
                            last_encoded_at = Instant::now();
                            let enc_us = t0.elapsed().as_micros().min(250_000) as u32;
                            let flags = (if encoded.is_keyframe {
                                FLAG_KEYFRAME
                            } else {
                                0
                            }) | FLAG_FULL_FRAME;
                            let pkt = VideoFramePacket {
                                frame_kind: codec.frame_kind(),
                                flags,
                                frame_id: frame_counter.fetch_add(1, Ordering::Relaxed),
                                capture_ts_us: epoch.elapsed().as_micros() as u64,
                                encode_us: enc_us,
                                width: w as u16,
                                height: h as u16,
                                rect_x: 0,
                                rect_y: 0,
                                rect_w: w as u16,
                                rect_h: h as u16,
                                payload: encoded.data,
                            };
                            let _ = frame_tx.try_send(pkt);

                            // Emit compact Scroll-Aware ST-444 Selective 4:4:4 Chroma-Boost packet
                            // ONLY for newly exposed or mutated UI/text tiles (GPU blit shifts scrolled tiles).
                            if st444_on {
                                if let Some(a) = &analysis {
                                    if !a.text_tiles.is_empty() || a.scroll_dy != 0 {
                                        let t_st = Instant::now();
                                        if let Some((st_payload, _cnt)) = encode_st444_packet(
                                            raw,
                                            w,
                                            is_rgbx,
                                            &a.text_tiles,
                                            reset_st444_mask,
                                            a.scroll_dy,
                                        ) {
                                            reset_st444_mask = false;
                                            let st_pkt = VideoFramePacket {
                                                frame_kind: FRAME_KIND_ST444_CHROMA,
                                                flags: FLAG_STILL_REFINEMENT,
                                                frame_id: frame_counter
                                                    .fetch_add(1, Ordering::Relaxed),
                                                capture_ts_us: epoch.elapsed().as_micros() as u64,
                                                encode_us: t_st.elapsed().as_micros() as u32,
                                                width: w as u16,
                                                height: h as u16,
                                                rect_x: 0,
                                                rect_y: 0,
                                                rect_w: w as u16,
                                                rect_h: h as u16,
                                                payload: st_payload,
                                            };
                                            let _ = frame_tx.try_send(st_pkt);
                                        }
                                    }
                                }
                            }
                        }
                        Ok(None) => {}
                        Err(e) => warn!(error = %e, "VaRoiEncoder frame encode warning"),
                    }
                };

                match source {
                    CaptureConfig::TestPattern {
                        width,
                        height,
                        interactive,
                    } => {
                        let mut gen = TestPatternGenerator::new(width, height, interactive);
                        let interval = Duration::from_nanos(1_000_000_000 / u64::from(fps));
                        let mut next_tick = Instant::now();
                        while run_flag.load(Ordering::Relaxed) {
                            let data = gen.next_frame();
                            encode_one(&data, width, height, false);
                            next_tick += interval;
                            let now = Instant::now();
                            if next_tick > now {
                                std::thread::sleep(next_tick - now);
                            } else {
                                next_tick = now;
                            }
                        }
                    }
                    CaptureConfig::ExternalBgra { rx, .. } => {
                        while run_flag.load(Ordering::Relaxed) {
                            match rx.recv_timeout(Duration::from_millis(200)) {
                                Ok((raw, w, h, fmt)) => {
                                    let is_rgbx = fmt.eq_ignore_ascii_case("RGBx")
                                        || fmt.eq_ignore_ascii_case("RGBA");
                                    encode_one(&raw, w, h, is_rgbx);
                                }
                                Err(std_mpsc::RecvTimeoutError::Timeout) => {}
                                Err(std_mpsc::RecvTimeoutError::Disconnected) => break,
                            }
                        }
                    }
                    CaptureConfig::PipeWire { .. } => {}
                }
            })?;

        Ok(Self {
            backend: PipelineBackend::DirectVaRoi {
                target_bitrate_kbps,
                force_idr,
            },
            encoder_name,
            running,
        })
    }

    /// Dynamically adjusts the hardware encoder's target bitrate without restarting.
    pub fn set_bitrate_kbps(&self, bitrate_kbps: u32) -> bool {
        let clamped = bitrate_kbps.clamp(1_000, 100_000);
        match &self.backend {
            PipelineBackend::GStreamer {
                encoder_element, ..
            } => {
                let Some(enc) = encoder_element else {
                    return false;
                };
                enc.set_property("bitrate", clamped);
                debug!(bitrate_kbps = clamped, encoder = %self.encoder_name, "Live-updated GStreamer bitrate");
                true
            }
            PipelineBackend::DirectVaRoi {
                target_bitrate_kbps,
                ..
            } => {
                target_bitrate_kbps.store(clamped, Ordering::Relaxed);
                debug!(bitrate_kbps = clamped, encoder = %self.encoder_name, "Live-updated VaRoiEncoder bitrate");
                true
            }
        }
    }

    pub fn request_keyframe(&self) {
        match &self.backend {
            PipelineBackend::GStreamer { video_sink_pad, .. } => {
                let ev = gst_video::UpstreamForceKeyUnitEvent::builder()
                    .all_headers(true)
                    .build();
                let ok = video_sink_pad.push_event(ev);
                debug!(ok, "Pushed ForceKeyUnit (PLI) upstream");
            }
            PipelineBackend::DirectVaRoi { force_idr, .. } => {
                force_idr.store(true, Ordering::Release);
                debug!("Armed direct VaRoiEncoder IDR keyframe");
            }
        }
    }
}

impl Drop for MediaPipeline {
    fn drop(&mut self) {
        self.running.store(false, Ordering::Relaxed);
        if let PipelineBackend::GStreamer { pipeline, .. } = &self.backend {
            let _ = pipeline.set_state(gst::State::Null);
        }
    }
}

trait PipeOk: Sized {
    fn pipe_ok(self) -> Result<Self> {
        Ok(self)
    }
}
impl PipeOk for gst::Caps {}

pub fn detect_best_encoder_name(codec: VideoCodec) -> String {
    let _ = gst::init();
    select_encoder_chain(codec, 12000, 60)
        .map(|(_, name)| name)
        .unwrap_or_else(|_| "unknown".into())
}

fn select_encoder_chain(
    codec: VideoCodec,
    bitrate_kbps: u32,
    fps: u32,
) -> Result<(String, String)> {
    let key_int = (fps.max(1) * 4).min(480);
    let has = |name: &str| gst::ElementFactory::find(name).is_some();

    match codec {
        VideoCodec::H264 => {
            if has("vah264enc") && has("vapostproc") {
                Ok((
                    format!(
                        "vapostproc ! video/x-raw(memory:VAMemory),format=NV12 \
                         ! vah264enc name=vid_enc bitrate={bitrate_kbps} rate-control=vbr target-percentage=80 \
                         key-int-max={key_int} b-frames=0 ref-frames=1 target-usage=4 mbbrc=enabled min-qp=12 max-qp=36 \
                         ! h264parse config-interval=-1 \
                         ! video/x-h264,stream-format=byte-stream,alignment=au"
                    ),
                    "vaapi-h264".into(),
                ))
            } else if has("x264enc") {
                Ok((
                    format!(
                        "videoconvert ! video/x-raw,format=I420 \
                         ! x264enc name=vid_enc bitrate={bitrate_kbps} key-int-max={key_int} bframes=0 tune=zerolatency speed-preset=ultrafast \
                         ! h264parse config-interval=-1 \
                         ! video/x-h264,stream-format=byte-stream,alignment=au"
                    ),
                    "x264-sw".into(),
                ))
            } else {
                Err(anyhow!("No H.264 GStreamer encoder found"))
            }
        }
        VideoCodec::Hevc => {
            if has("vah265enc") && has("vapostproc") {
                Ok((
                    format!(
                        "vapostproc ! video/x-raw(memory:VAMemory),format=NV12 \
                         ! vah265enc name=vid_enc bitrate={bitrate_kbps} rate-control=vbr target-percentage=80 \
                         key-int-max={key_int} b-frames=0 ref-frames=1 target-usage=4 mbbrc=enabled min-qp=12 max-qp=36 \
                         ! h265parse config-interval=-1 \
                         ! video/x-h265,stream-format=byte-stream,alignment=au"
                    ),
                    "vaapi-hevc".into(),
                ))
            } else if has("x265enc") {
                Ok((
                    format!(
                        "videoconvert ! video/x-raw,format=I420 \
                         ! x265enc name=vid_enc bitrate={bitrate_kbps} key-int-max={key_int} tune=zerolatency speed-preset=ultrafast \
                         ! h265parse config-interval=-1 \
                         ! video/x-h265,stream-format=byte-stream,alignment=au"
                    ),
                    "x265-sw".into(),
                ))
            } else {
                Err(anyhow!("No HEVC GStreamer encoder found"))
            }
        }
        VideoCodec::Av1 => {
            if has("vaav1enc") && has("vapostproc") && has("av1parse") {
                // AMD VCN 4.0 AV1 hardware encoder with Screen Content Coding tools
                // (`palette-mode=true`, `allow-intrabc=true`, `hierarchical-level=1` zero-reordering).
                Ok((
                    format!(
                        "vapostproc ! video/x-raw(memory:VAMemory),format=NV12 \
                         ! vaav1enc name=vid_enc bitrate={bitrate_kbps} rate-control=vbr target-percentage=80 \
                         key-int-max={key_int} hierarchical-level=1 target-usage=4 mbbrc=enabled \
                         palette-mode=true allow-intrabc=true min-qp=36 max-qp=180 \
                         ! av1parse \
                         ! video/x-av1,stream-format=obu-stream,alignment=tu"
                    ),
                    "vaapi-av1-scc".into(),
                ))
            } else {
                // Graceful fallback to HEVC if host GPU lacks AV1 hardware encode
                select_encoder_chain(VideoCodec::Hevc, bitrate_kbps, fps)
            }
        }
    }
}
