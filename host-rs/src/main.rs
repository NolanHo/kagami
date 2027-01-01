// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Kagami v0.3 headless Cloud App projection daemon (`kagami-host`).
//!
//! Projects remote Linux apps, games, and desktops onto local clients with
//! IETF QUIC v1, headless Wayland compositing, GStreamer VA-API encoding,
//! 64×64 dirty-tile hybrid refinement, mini-GCC adaptive rate control,
//! optional RFC 9221 QUIC Datagram + RS-FEC transport, and isolated PipeWire Opus audio.

mod algo;
#[cfg(target_os = "linux")]
mod apps;
#[cfg(target_os = "linux")]
mod audio;
mod cert;
#[cfg(target_os = "linux")]
mod clipboard;
mod compositor;
#[cfg(target_os = "linux")]
mod headless;
#[cfg(target_os = "linux")]
mod pipeline;
#[cfg(target_os = "linux")]
mod portal;
mod protocol;
mod qa_suite;
mod test_source;
mod va_enc;
#[cfg(target_os = "windows")]
mod win;

use anyhow::{anyhow, Context, Result};
#[cfg(target_os = "linux")]
use bytes::Bytes;
use clap::{Parser, ValueEnum};
use std::net::{IpAddr, SocketAddr};
#[cfg(target_os = "linux")]
use std::os::fd::AsRawFd;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU64, AtomicU8, Ordering};
#[cfg(target_os = "linux")]
use std::sync::mpsc as std_mpsc;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::{broadcast, mpsc, Mutex as AsyncMutex};
use tracing::{debug, info, warn};

use crate::algo::fec::{encode_frame_fec, run_fec_benchmark, DEFAULT_MAX_SHARD_BYTES};
use crate::algo::gcc::{MiniGccController, NetworkFeedbackSample};
use crate::algo::scheduler::{run_transport_benchmark, CrossLayerScheduler, FrameSemanticTier};
use crate::algo::st444::run_st444_benchmark;
#[cfg(target_os = "linux")]
use crate::apps::{discover_apps, AppLaunchKind, AppSpec};
#[cfg(target_os = "linux")]
use crate::audio::AudioSession;
#[cfg(target_os = "linux")]
use crate::clipboard::{read_host_clipboard, write_host_clipboard, MAX_CLIPBOARD_BYTES};
use crate::compositor::run_dmabuf_benchmark;
#[cfg(target_os = "linux")]
use crate::headless::{HeadlessInputHandle, HeadlessLaunchSpec, HeadlessRunner};
#[cfg(target_os = "linux")]
use crate::pipeline::{
    detect_best_encoder_name, CaptureConfig, MediaPipeline, PipelineConfig, VideoCodec,
};
#[cfg(target_os = "linux")]
use crate::portal::{PortalInput, PortalSession};
use crate::protocol::{
    encode_audio_stream_header, read_control_msg, read_input_event, write_control_msg,
    ActiveSessionInfo, AudioPacket, ControlMessage, InputEvent, VideoFramePacket, ALPN_PROTOCOL,
    FLAG_KEYFRAME, FLAG_TEMPORAL_DISPOSABLE, FRAME_KIND_LOSSLESS_PNG, FRAME_KIND_ST444_CHROMA,
    PROTOCOL_VERSION, STREAM_CONTROL, STREAM_INPUT,
};
use crate::test_source::InteractiveTestState;
#[cfg(target_os = "windows")]
use crate::win::apps::{discover_apps, AppLaunchKind, AppSpec};
#[cfg(target_os = "windows")]
use crate::win::pipeline::{
    detect_best_encoder_name, CaptureConfig, MediaPipeline, PipelineConfig, VideoCodec,
};
#[cfg(target_os = "windows")]
use crate::win::{
    read_host_clipboard, write_host_clipboard, AudioSession, WinAppProcess, WinInputHandle,
    MAX_CLIPBOARD_BYTES,
};

#[derive(Debug, Clone, Copy, ValueEnum)]
enum CodecArg {
    H264,
    Hevc,
    Av1,
}

#[derive(Parser, Debug)]
#[command(
    name = "kagami-host",
    version,
    about = "Kagami Cloud App projection daemon (on-demand Linux/Wayland Cloud Apps + VA-API + Opus + QUIC)"
)]
struct Args {
    /// UDP bind address for QUIC server
    #[arg(long, default_value = "0.0.0.0:48910")]
    bind: SocketAddr,

    /// Default video codec (client can override per launch)
    #[arg(long, value_enum, default_value_t = CodecArg::Hevc)]
    codec: CodecArg,

    /// Default video bitrate in kbps
    #[arg(long, default_value_t = 24000)]
    bitrate: u32,

    /// Default target framerate
    #[arg(long, default_value_t = 60)]
    fps: u32,

    /// Stillness delay (ms) before emitting a lossless PNG text-sharpening refinement frame
    #[arg(long, default_value_t = 180)]
    still_ms: u64,

    /// Disable Progressive Lossless Text Sharpening by default
    #[arg(long, default_value_t = false)]
    no_lossless: bool,

    /// Optional extra IP SAN to embed when generating TLS cert
    #[arg(long)]
    san_ip: Vec<IpAddr>,

    /// Run built-in Reed-Solomon GF(2^8) FEC vs NACK Wi-Fi loss benchmark and exit
    #[arg(long, default_value_t = false)]
    bench_fec: bool,

    /// Run built-in ST-444 Selective 4:4:4 + VA-API 32-Region Hardware ROI benchmark and exit
    #[arg(long, default_value_t = false)]
    bench_st444: bool,

    /// Run built-in 4-way Cross-Layer QUIC vs TCP/RDP/Fixed-FEC Wi-Fi burst-loss ablation
    #[arg(long, default_value_t = false)]
    bench_transport: bool,

    /// Run built-in embedded wlroots-0.20 Zero-Copy DMA-BUF vs CPU-Copy VA-API benchmark
    #[arg(long, default_value_t = false)]
    bench_dmabuf: bool,

    /// Run built-in Windows D3D11 Zero-Copy VideoProcessor + AMF/NVENC vs CPU benchmark
    #[arg(long, default_value_t = false)]
    bench_win_gpu: bool,

    /// Run zero-human full-stack automated E2E QA suite against a live kagami-host daemon
    #[arg(long, default_value_t = false)]
    qa_suite: bool,

    /// Target address for --qa-suite (defaults to local kagami-host.service)
    #[arg(long, default_value = "127.0.0.1:48910")]
    qa_target: SocketAddr,
}

#[derive(Clone)]
enum SessionInputSink {
    #[cfg(target_os = "linux")]
    Headless(HeadlessInputHandle),
    #[cfg(target_os = "linux")]
    Portal(PortalInput),
    #[cfg(target_os = "windows")]
    WinDesktop(WinInputHandle),
    Test(Arc<Mutex<InteractiveTestState>>),
}

impl SessionInputSink {
    async fn handle(&self, ev: InputEvent) {
        match self {
            #[cfg(target_os = "linux")]
            SessionInputSink::Headless(h) => h.send(ev),
            #[cfg(target_os = "linux")]
            SessionInputSink::Portal(p) => {
                p.inject(ev).await;
            }
            #[cfg(target_os = "windows")]
            SessionInputSink::WinDesktop(w) => {
                w.inject(ev);
            }
            SessionInputSink::Test(state) => {
                let mut st = state.lock().unwrap();
                st.last_interaction = Some(Instant::now());
                match ev {
                    InputEvent::MouseMove { x_norm, y_norm } => {
                        st.cursor_x = x_norm;
                        st.cursor_y = y_norm;
                    }
                    InputEvent::MouseMoveRelative { dx, dy } => {
                        st.cursor_x = (st.cursor_x + dx / 1280.0).clamp(0.0, 1.0);
                        st.cursor_y = (st.cursor_y + dy / 720.0).clamp(0.0, 1.0);
                    }
                    InputEvent::MouseButton {
                        pressed,
                        x_norm,
                        y_norm,
                        ..
                    } => {
                        if x_norm >= 0.0 && y_norm >= 0.0 {
                            st.cursor_x = x_norm;
                            st.cursor_y = y_norm;
                        }
                        if pressed {
                            st.clicked_count = st.clicked_count.wrapping_add(1);
                        }
                    }
                    InputEvent::KeyEvent {
                        evdev_code,
                        pressed,
                    } => {
                        if pressed {
                            st.last_key = evdev_code;
                        }
                    }
                    InputEvent::MouseScroll { .. } => {}
                }
            }
        }
    }
}

struct RunningSession {
    info: ActiveSessionInfo,
    media: Arc<MediaPipeline>,
    #[cfg(target_os = "linux")]
    headless: Option<HeadlessRunner>,
    #[cfg(target_os = "linux")]
    _portal: Option<PortalSession>,
    #[cfg(target_os = "windows")]
    win_app: Option<WinAppProcess>,
    #[cfg(target_os = "windows")]
    cursor_bcast: broadcast::Sender<(bool, String)>,
    _audio: Option<AudioSession>,
    input: SessionInputSink,
    lossless_enabled: Arc<AtomicBool>,
    roi_enabled: Arc<AtomicBool>,
    cursor_overlay: Arc<AtomicBool>,
    vsync_phase_adjust_us: Arc<AtomicI64>,
    use_datagram_fec: Arc<AtomicBool>,
    fec_overhead_pct: Arc<AtomicU8>,
    gcc: Mutex<MiniGccController>,
    scheduler: Mutex<CrossLayerScheduler>,
    last_keyframe: Arc<Mutex<Option<Arc<VideoFramePacket>>>>,
    video_bcast: broadcast::Sender<Arc<VideoFramePacket>>,
    audio_bcast: broadcast::Sender<AudioPacket>,
    forward_task: tokio::task::JoinHandle<()>,
}

impl RunningSession {
    fn has_watched_app_exited(&self) -> bool {
        #[cfg(target_os = "linux")]
        {
            self.headless
                .as_ref()
                .is_some_and(HeadlessRunner::has_exited)
        }
        #[cfg(target_os = "windows")]
        {
            self.win_app.as_ref().is_some_and(WinAppProcess::has_exited)
        }
    }

    fn has_watched_app(&self) -> bool {
        #[cfg(target_os = "linux")]
        {
            self.headless.is_some()
        }
        #[cfg(target_os = "windows")]
        {
            self.win_app.is_some()
        }
    }

    fn request_keyframe_and_refresh(&self) {
        self.media.request_keyframe();
        #[cfg(target_os = "linux")]
        if let Some(h) = &self.headless {
            h.trigger_refresh();
        }
    }
}

impl Drop for RunningSession {
    fn drop(&mut self) {
        self.forward_task.abort();
        info!(session_id = %self.info.session_id, app = %self.info.app_id, "Stopped Kagami session");
    }
}

struct DaemonState {
    config_dir: PathBuf,
    host_name: String,
    default_bitrate: u32,
    still_ms: u64,
    default_lossless: bool,
    headless_capable: bool,
    session_seq: AtomicU64,
    active: AsyncMutex<Option<Arc<RunningSession>>>,
    session_events: broadcast::Sender<(String, String)>,
}

impl DaemonState {
    fn list_apps(&self) -> Vec<AppSpec> {
        discover_apps(&self.config_dir)
    }

    async fn active_info(&self) -> Option<ActiveSessionInfo> {
        let guard = self.active.lock().await;
        guard.as_ref().map(|s| s.info.clone())
    }

    #[allow(clippy::too_many_arguments)]
    async fn launch_or_attach(
        self: &Arc<Self>,
        app_id: &str,
        width: u16,
        height: u16,
        fps: u32,
        codec_str: &str,
        audio_requested: bool,
        scale: f32,
    ) -> Result<Arc<RunningSession>> {
        let mut guard = self.active.lock().await;

        // Re-attach instantly if the exact same app is already running in background!
        if let Some(existing) = guard.as_ref() {
            if existing.info.app_id == app_id {
                info!(app_id, "Re-attaching client to existing background session");
                existing.request_keyframe_and_refresh();
                return Ok(existing.clone());
            }
            // Different app requested -> cleanly tear down previous session first
            info!(old_app = %existing.info.app_id, new_app = app_id, "Stopping previous session before launching new app");
            *guard = None;
            tokio::time::sleep(Duration::from_millis(250)).await;
        }

        let specs = self.list_apps();
        let spec = specs
            .into_iter()
            .find(|s| s.entry.id == app_id)
            .ok_or_else(|| anyhow!("unknown app_id '{app_id}'"))?;

        let seq = self.session_seq.fetch_add(1, Ordering::Relaxed) + 1;
        let session_id = format!("sess-{seq}");
        let codec = VideoCodec::from_str_lossy(codec_str);
        let w = if width >= 320 {
            width
        } else {
            spec.entry.default_width
        };
        let h = if height >= 240 {
            height
        } else {
            spec.entry.default_height
        };
        let fps = fps.clamp(15, 120);

        let is_fps = spec.entry.category.eq_ignore_ascii_case("fps");
        #[cfg(target_os = "linux")]
        let is_live_desktop = matches!(spec.launch, AppLaunchKind::LiveDesktopPortal);
        #[cfg(target_os = "windows")]
        let is_live_desktop = matches!(spec.launch, AppLaunchKind::LiveDesktopWin);
        let pixels = u32::from(w) * u32::from(h);
        // Scale bitrate budgets with pixel density & framerate so Retina 3K/5K desktops
        // and 120fps games stay razor-sharp without starving on high-speed 5 GHz LANs.
        let (res_default_kbps, res_max_kbps) = if is_live_desktop || pixels > 1920 * 1200 {
            (40_000u32, 70_000u32)
        } else if pixels > 1280 * 800 || is_fps || fps > 60 {
            (26_000u32, 48_000u32)
        } else {
            (16_000u32, 30_000u32)
        };
        let effective_bitrate = self.default_bitrate.max(res_default_kbps);
        // Enable ST-444 4:4:4 crisp text by default on Desktop & UI apps to beat Windows RDP AVC444v2
        let initial_lossless = if is_fps { false } else { self.default_lossless };
        let lossless_enabled = Arc::new(AtomicBool::new(initial_lossless));
        let roi_enabled = Arc::new(AtomicBool::new(!is_fps));
        let cursor_overlay = Arc::new(AtomicBool::new(false));
        let vsync_phase_adjust_us = Arc::new(AtomicI64::new(0));
        let use_datagram_fec = Arc::new(AtomicBool::new(false));
        let fec_overhead_pct = Arc::new(AtomicU8::new(15));
        let min_bitrate = if is_fps { 6_000 } else { 4_000 };
        let max_bitrate = res_max_kbps;
        let gcc = Mutex::new(MiniGccController::new(
            effective_bitrate,
            min_bitrate,
            max_bitrate,
            Instant::now(),
        ));
        let scheduler = Mutex::new(CrossLayerScheduler::new(true));
        let frame_counter = Arc::new(AtomicU64::new(1));
        let (frame_tx, mut frame_rx) = mpsc::channel::<VideoFramePacket>(2);
        let (video_bcast, _) = broadcast::channel::<Arc<VideoFramePacket>>(4);
        let (audio_bcast, _) = broadcast::channel::<AudioPacket>(32);

        #[cfg(target_os = "linux")]
        let (
            capture_cfg,
            headless_guard,
            portal_guard,
            audio_guard,
            mut input_sink_opt,
            audio_enabled,
            eff_w,
            eff_h,
        ) = match spec.launch {
            AppLaunchKind::BuiltinTest => {
                let st = Arc::new(Mutex::new(InteractiveTestState::default()));
                (
                    CaptureConfig::TestPattern {
                        width: w as u32,
                        height: h as u32,
                        interactive: st.clone(),
                    },
                    None,
                    None,
                    None,
                    Some(SessionInputSink::Test(st)),
                    false,
                    w,
                    h,
                )
            }
            AppLaunchKind::LiveDesktopPortal => {
                let token_path = self.config_dir.join("portal-desktop.token");
                let portal = PortalSession::start_live_desktop(&token_path).await?;
                let fd = portal.pipewire_fd.as_raw_fd();
                let node_id = portal.stream_node_id;
                let pw = portal.width;
                let ph = portal.height;
                let audio_session = if audio_requested {
                    match AudioSession::start_system_monitor(audio_bcast.clone()) {
                        Ok(a) => Some(a),
                        Err(e) => {
                            warn!(error = %e, "Failed starting desktop system audio monitor");
                            None
                        }
                    }
                } else {
                    None
                };
                let audio_ok = audio_session.is_some();
                (
                    CaptureConfig::PipeWire {
                        fd,
                        node_id,
                        initial_width: pw,
                        initial_height: ph,
                    },
                    None,
                    Some(portal),
                    audio_session,
                    None,
                    audio_ok,
                    pw as u16,
                    ph as u16,
                )
            }
            AppLaunchKind::HeadlessDesktop => {
                let (audio_session, pulse_sink) = if audio_requested {
                    match AudioSession::start(&session_id, audio_bcast.clone()) {
                        Ok(a) => {
                            let s = a.sink_name.clone();
                            (Some(a), Some(s))
                        }
                        Err(e) => {
                            warn!(error = %e, "Failed starting isolated PipeWire Opus audio");
                            (None, None)
                        }
                    }
                } else {
                    (None, None)
                };

                let (raw_tx, raw_rx) = std_mpsc::sync_channel::<(Bytes, u32, u32, &'static str)>(1);
                let runner = HeadlessRunner::start(
                    HeadlessLaunchSpec {
                        session_tag: session_id.clone(),
                        command: "dolphin".to_string(),
                        args: vec![],
                        working_dir: std::env::var("HOME").ok().map(PathBuf::from),
                        env: std::collections::HashMap::new(),
                        width: w as u32,
                        height: h as u32,
                        scale,
                        fps,
                        pulse_sink,
                        still_delay_ms: self.still_ms,
                        lossless_enabled: lossless_enabled.clone(),
                        cursor_overlay: cursor_overlay.clone(),
                        vsync_phase_adjust_us: vsync_phase_adjust_us.clone(),
                        is_desktop: true,
                    },
                    raw_tx,
                    frame_tx.clone(),
                    frame_counter.clone(),
                )?;
                let inp = SessionInputSink::Headless(runner.input.clone());
                let audio_ok = audio_session.is_some();
                (
                    CaptureConfig::ExternalBgra {
                        width: w as u32,
                        height: h as u32,
                        rx: raw_rx,
                    },
                    Some(runner),
                    None,
                    audio_session,
                    Some(inp),
                    audio_ok,
                    w,
                    h,
                )
            }
            AppLaunchKind::HeadlessCommand {
                command,
                args,
                working_dir,
                env,
            } => {
                let (audio_session, pulse_sink) = if audio_requested {
                    match AudioSession::start(&session_id, audio_bcast.clone()) {
                        Ok(a) => {
                            let s = a.sink_name.clone();
                            (Some(a), Some(s))
                        }
                        Err(e) => {
                            warn!(error = %e, "Failed starting isolated PipeWire Opus audio; continuing video-only");
                            (None, None)
                        }
                    }
                } else {
                    (None, None)
                };

                let resolved_args: Vec<String> = args
                    .into_iter()
                    .map(|a| {
                        a.replace("{width}", &w.to_string())
                            .replace("{height}", &h.to_string())
                    })
                    .collect();

                let (raw_tx, raw_rx) = std_mpsc::sync_channel::<(Bytes, u32, u32, &'static str)>(1);
                let runner = HeadlessRunner::start(
                    HeadlessLaunchSpec {
                        session_tag: session_id.clone(),
                        command,
                        args: resolved_args,
                        working_dir,
                        env,
                        width: w as u32,
                        height: h as u32,
                        scale,
                        fps,
                        pulse_sink,
                        still_delay_ms: self.still_ms,
                        lossless_enabled: lossless_enabled.clone(),
                        cursor_overlay: cursor_overlay.clone(),
                        vsync_phase_adjust_us: vsync_phase_adjust_us.clone(),
                        is_desktop: false,
                    },
                    raw_tx,
                    frame_tx.clone(),
                    frame_counter.clone(),
                )?;
                let inp = SessionInputSink::Headless(runner.input.clone());
                let audio_ok = audio_session.is_some();
                (
                    CaptureConfig::ExternalBgra {
                        width: w as u32,
                        height: h as u32,
                        rx: raw_rx,
                    },
                    Some(runner),
                    None,
                    audio_session,
                    Some(inp),
                    audio_ok,
                    w,
                    h,
                )
            }
        };

        #[cfg(target_os = "linux")]
        let media = Arc::new(MediaPipeline::start(
            PipelineConfig {
                source: capture_cfg,
                codec,
                bitrate_kbps: effective_bitrate,
                fps,
                still_delay_ms: self.still_ms,
                lossless_enabled: lossless_enabled.clone(),
                roi_enabled: roi_enabled.clone(),
                frame_counter,
            },
            frame_tx,
        )?);

        #[cfg(target_os = "linux")]
        let input_sink = match input_sink_opt.take() {
            Some(s) => s,
            None => SessionInputSink::Portal(
                portal_guard
                    .as_ref()
                    .expect("portal_guard present")
                    .input_handle(),
            ),
        };

        #[cfg(target_os = "windows")]
        let (cursor_bcast, _) = broadcast::channel::<(bool, String)>(16);
        #[cfg(target_os = "windows")]
        let (capture_cfg, win_app_guard, audio_guard, input_sink, audio_enabled) = match spec.launch
        {
            AppLaunchKind::BuiltinTest => {
                let st = Arc::new(Mutex::new(InteractiveTestState::default()));
                (
                    CaptureConfig::TestPattern {
                        width: w as u32,
                        height: h as u32,
                        interactive: st.clone(),
                    },
                    None,
                    None,
                    SessionInputSink::Test(st),
                    false,
                )
            }
            AppLaunchKind::LiveDesktopWin => {
                if w >= 640 && h >= 480 {
                    let _ = tokio::task::spawn_blocking(move || {
                        let _ =
                            crate::win::set_display_mode(u32::from(w), u32::from(h), fps, scale);
                    })
                    .await;
                }
                let audio_session = if audio_requested {
                    match AudioSession::start_system_monitor(audio_bcast.clone()) {
                        Ok(a) => Some(a),
                        Err(e) => {
                            warn!(error = %e, "Failed starting WASAPI loopback Opus audio");
                            None
                        }
                    }
                } else {
                    None
                };
                let audio_ok = audio_session.is_some();
                (
                    CaptureConfig::DxgiDesktop,
                    None,
                    audio_session,
                    SessionInputSink::WinDesktop(WinInputHandle),
                    audio_ok,
                )
            }
            AppLaunchKind::WinCommand {
                command,
                args,
                working_dir,
                env,
            } => {
                let proc_guard =
                    WinAppProcess::spawn(&command, &args, working_dir.as_deref(), &env)?;
                let audio_session = if audio_requested {
                    match AudioSession::start_system_monitor(audio_bcast.clone()) {
                        Ok(a) => Some(a),
                        Err(e) => {
                            warn!(error = %e, "Failed starting WASAPI loopback Opus audio");
                            None
                        }
                    }
                } else {
                    None
                };
                let audio_ok = audio_session.is_some();
                (
                    CaptureConfig::DxgiDesktop,
                    Some(proc_guard),
                    audio_session,
                    SessionInputSink::WinDesktop(WinInputHandle),
                    audio_ok,
                )
            }
        };

        #[cfg(target_os = "windows")]
        let media = Arc::new(MediaPipeline::start(
            PipelineConfig {
                source: capture_cfg,
                codec,
                bitrate_kbps: effective_bitrate,
                fps,
                still_delay_ms: self.still_ms,
                lossless_enabled: lossless_enabled.clone(),
                roi_enabled: roi_enabled.clone(),
                frame_counter,
                cursor_tx: Some(cursor_bcast.clone()),
            },
            frame_tx,
        )?);
        #[cfg(target_os = "windows")]
        let (eff_w, eff_h) = (media.width, media.height);

        let last_keyframe: Arc<Mutex<Option<Arc<VideoFramePacket>>>> = Arc::new(Mutex::new(None));
        let vb = video_bcast.clone();
        let kf_cache = last_keyframe.clone();
        let forward_task = tokio::spawn(async move {
            while let Some(pkt) = frame_rx.recv().await {
                let arc_pkt = Arc::new(pkt);
                let is_video_kf = arc_pkt.frame_kind != FRAME_KIND_LOSSLESS_PNG
                    && arc_pkt.frame_kind != FRAME_KIND_ST444_CHROMA
                    && (arc_pkt.flags & FLAG_KEYFRAME) != 0;
                if is_video_kf {
                    if let Ok(mut guard) = kf_cache.lock() {
                        *guard = Some(arc_pkt.clone());
                    }
                }
                let _ = vb.send(arc_pkt);
            }
        });

        let info = ActiveSessionInfo {
            session_id: session_id.clone(),
            app_id: spec.entry.id,
            window_title: spec.entry.name,
            width: eff_w,
            height: eff_h,
            codec: codec.as_str().to_string(),
            fps,
            audio_enabled,
            lossless_refinement: initial_lossless,
            encoder_name: media.encoder_name.clone(),
        };

        info!(
            session_id = %info.session_id,
            app = %info.app_id,
            res = format_args!("{}x{}@{}", info.width, info.height, info.fps),
            encoder = %info.encoder_name,
            audio = info.audio_enabled,
            "Started on-demand Kagami session"
        );

        let running = Arc::new(RunningSession {
            info,
            media,
            #[cfg(target_os = "linux")]
            headless: headless_guard,
            #[cfg(target_os = "linux")]
            _portal: portal_guard,
            #[cfg(target_os = "windows")]
            win_app: win_app_guard,
            #[cfg(target_os = "windows")]
            cursor_bcast,
            _audio: audio_guard,
            input: input_sink,
            lossless_enabled,
            roi_enabled,
            cursor_overlay,
            vsync_phase_adjust_us,
            use_datagram_fec,
            fec_overhead_pct,
            gcc,
            scheduler,
            last_keyframe,
            video_bcast,
            audio_bcast,
            forward_task,
        });

        *guard = Some(running.clone());
        drop(guard);

        // Watch projected Cloud Apps so exiting from inside the app (e.g. "Quit Game")
        // immediately tears down the GPU/audio pipeline and closes the native client window!
        if running.has_watched_app() && running.info.app_id != "desktop" {
            let daemon_watch = Arc::clone(self);
            let watched = Arc::clone(&running);
            tokio::spawn(async move {
                let mut tick = tokio::time::interval(Duration::from_millis(250));
                loop {
                    tick.tick().await;
                    if watched.has_watched_app_exited() {
                        let mut active_guard = daemon_watch.active.lock().await;
                        let is_still_active = active_guard
                            .as_ref()
                            .is_some_and(|cur| Arc::ptr_eq(cur, &watched));
                        if is_still_active {
                            let sid = watched.info.session_id.clone();
                            let app = watched.info.app_id.clone();
                            info!(
                                session_id = %sid,
                                %app,
                                "Projected Cloud App exited natively -> closing session and notifying client"
                            );
                            let _ = daemon_watch
                                .session_events
                                .send((sid, "app_exited".to_string()));
                            *active_guard = None;
                        }
                        break;
                    }
                    let still_tracked = daemon_watch
                        .active
                        .lock()
                        .await
                        .as_ref()
                        .is_some_and(|cur| Arc::ptr_eq(cur, &watched));
                    if !still_tracked {
                        break;
                    }
                }
            });
        }

        Ok(running)
    }

    async fn stop_session(&self) -> bool {
        let mut guard = self.active.lock().await;
        guard.take().is_some()
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "kagami_host=info".into()),
        )
        .init();

    let args = Args::parse();
    if args.bench_fec {
        return run_fec_benchmark();
    }
    if args.bench_st444 {
        return run_st444_benchmark();
    }
    if args.bench_transport {
        return run_transport_benchmark();
    }
    if args.bench_dmabuf {
        return run_dmabuf_benchmark();
    }
    if args.bench_win_gpu {
        #[cfg(target_os = "windows")]
        return crate::win::run_win_gpu_benchmark();
        #[cfg(not(target_os = "windows"))]
        return Err(anyhow!(
            "--bench-win-gpu is only available on Windows hosts"
        ));
    }
    if args.qa_suite {
        return qa_suite::run_qa_suite(args.qa_target).await;
    }
    let config_dir = default_config_dir();
    let identity = cert::load_or_generate(&config_dir, &args.san_ip)?;

    let default_codec = match args.codec {
        CodecArg::H264 => VideoCodec::H264,
        CodecArg::Hevc => VideoCodec::Hevc,
        CodecArg::Av1 => VideoCodec::Av1,
    };
    let best_encoder = detect_best_encoder_name(default_codec);
    #[cfg(target_os = "linux")]
    let headless_capable = std::process::Command::new("which")
        .arg("labwc")
        .output()
        .map(|o| o.status.success())
        .unwrap_or(false);
    #[cfg(target_os = "windows")]
    let headless_capable = true;

    #[cfg(target_os = "linux")]
    let host_name = std::fs::read_to_string("/etc/hostname")
        .map(|s| s.trim().to_string())
        .unwrap_or_else(|_| "kagami-host".to_string());
    #[cfg(target_os = "windows")]
    let host_name = std::env::var("COMPUTERNAME")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "kagami-win-host".to_string());

    let (session_events, _) = broadcast::channel::<(String, String)>(16);
    let daemon = Arc::new(DaemonState {
        config_dir,
        host_name,
        default_bitrate: args.bitrate,
        still_ms: args.still_ms,
        default_lossless: !args.no_lossless,
        headless_capable,
        session_seq: AtomicU64::new(0),
        active: AsyncMutex::new(None),
        session_events,
    });

    // Configure QUIC server (IETF QUIC v1, ALPN = "kagami/1")
    #[allow(deprecated)]
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let mut tls_cfg = rustls::ServerConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()?
        .with_no_client_auth()
        .with_single_cert(vec![identity.cert_der], identity.key_der)
        .context("build rustls ServerConfig")?;
    tls_cfg.alpn_protocols = vec![ALPN_PROTOCOL.to_vec()];

    let quic_crypto = quinn::crypto::rustls::QuicServerConfig::try_from(tls_cfg)?;
    let mut server_cfg = quinn::ServerConfig::with_crypto(Arc::new(quic_crypto));
    let mut transport = quinn::TransportConfig::default();
    transport.max_idle_timeout(Some(Duration::from_secs(30).try_into()?));
    transport.keep_alive_interval(Some(Duration::from_secs(5)));
    transport.max_concurrent_uni_streams(512u32.into());
    transport.initial_rtt(Duration::from_millis(4));
    // Size send window for 3K/5K 120fps VBR bursts without bloating pacing latency
    transport.send_window(8 * 1024 * 1024);
    // Enable RFC 9221 QUIC Datagrams for optional Reed-Solomon FEC transport mode
    transport.datagram_receive_buffer_size(Some(4 * 1024 * 1024));
    transport.datagram_send_buffer_size(4 * 1024 * 1024);
    server_cfg.transport_config(Arc::new(transport));

    let endpoint = quinn::Endpoint::server(server_cfg, args.bind)
        .with_context(|| format!("bind QUIC endpoint on {}", args.bind))?;

    info!(
        listen = %args.bind,
        host = %daemon.host_name,
        encoder = %best_encoder,
        headless_capable = daemon.headless_capable,
        sha256 = %identity.sha256_fingerprint,
        "kagami-host daemon ready (idle, 0% GPU)"
    );
    println!(
        "KAGAMI_READY addr={} sha256={}",
        args.bind, identity.sha256_fingerprint
    );

    let host_start = Instant::now();

    while let Some(incoming) = endpoint.accept().await {
        let daemon = daemon.clone();
        let best_encoder = best_encoder.clone();
        tokio::spawn(async move {
            match incoming.await {
                Ok(conn) => {
                    let remote = conn.remote_address();
                    info!(%remote, "Client connected via QUIC");
                    handle_client(conn, daemon, best_encoder, host_start).await;
                    info!(%remote, "Client disconnected");
                }
                Err(e) => warn!(error = %e, "QUIC handshake failed"),
            }
        });
    }

    Ok(())
}

struct ClientStreams {
    session: Option<Arc<RunningSession>>,
    video_task: Option<tokio::task::JoinHandle<()>>,
    audio_task: Option<tokio::task::JoinHandle<()>>,
}

impl ClientStreams {
    fn detach(&mut self) {
        if let Some(t) = self.video_task.take() {
            t.abort();
        }
        if let Some(t) = self.audio_task.take() {
            t.abort();
        }
        self.session = None;
    }

    fn attach(&mut self, conn: quinn::Connection, session: Arc<RunningSession>) {
        self.detach();

        // Spawn persistent QUIC uni-stream for video + inline lossless PNG frames.
        // Keeping ONE stream per session (only rotating on real `Lagged` congestion or write error)
        // avoids exhausting Apple Network.framework's uni-stream credits after ~20 min of gameplay,
        // while still guaranteeing 100% strict decode order and instant recovery on congestion!
        let mut v_rx = session.video_bcast.subscribe();
        let v_conn = conn.clone();
        let v_sess = session.clone();
        let v_task = tokio::spawn(async move {
            let mut video_stream: Option<quinn::SendStream> = None;
            // After replaying a cached IDR keyframe on attach, skip stale P-frames from the
            // prior GOP until the fresh keyframe triggered by request_keyframe_and_refresh arrives.
            let mut await_fresh_idr = false;

            // Replay the latest cached IDR keyframe immediately (<1ms) so newly attached or
            // reconnected clients paint immediately even on a static desktop or after a missed
            // startup IDR frame.
            let cached_kf = v_sess.last_keyframe.lock().ok().and_then(|g| g.clone());
            if let Some(kf) = cached_kf {
                if let Ok(Ok(mut uni)) =
                    tokio::time::timeout(Duration::from_secs(3), v_conn.open_uni()).await
                {
                    let _ = uni.set_priority(0);
                    let hdr = kf.encode_header();
                    if uni.write_all(&hdr).await.is_ok() && uni.write_all(&kf.payload).await.is_ok()
                    {
                        debug!(
                            frame_id = kf.frame_id,
                            bytes = kf.payload.len(),
                            "Replayed cached IDR keyframe on client attach"
                        );
                        video_stream = Some(uni);
                        await_fresh_idr = true;
                    }
                }
            }

            loop {
                let pkt = match v_rx.recv().await {
                    Ok(p) => p,
                    Err(broadcast::error::RecvError::Lagged(n)) => {
                        debug!(
                            skipped = n,
                            "Dropped lagged frames -> rotating video uni-stream and requesting IDR"
                        );
                        if let Some(mut old) = video_stream.take() {
                            let _ = old.reset(0u32.into());
                        }
                        await_fresh_idr = false;
                        v_sess.request_keyframe_and_refresh();
                        continue;
                    }
                    Err(broadcast::error::RecvError::Closed) => break,
                };
                if v_conn.close_reason().is_some() {
                    break;
                }

                let header = pkt.encode_header();
                let payload = pkt.payload.clone();
                let is_sideband = pkt.frame_kind == FRAME_KIND_LOSSLESS_PNG
                    || pkt.frame_kind == FRAME_KIND_ST444_CHROMA;
                let is_keyframe = (pkt.flags & FLAG_KEYFRAME) != 0;

                if await_fresh_idr {
                    if is_keyframe && !is_sideband {
                        await_fresh_idr = false;
                    } else if !is_sideband {
                        continue;
                    }
                }

                // Cross-Layer Frame-Semantic RFC 9221 QUIC Datagram + Gilbert-Elliott Adaptive RS-FEC:
                // Control/ST-444 always stay on Priority-100 reliable streams; video frames switch
                // dynamically to burst-aware RS-FEC datagrams with tier-specific parity!
                if !is_sideband && v_sess.use_datagram_fec.load(Ordering::Relaxed) {
                    if let Some(mtu) = v_conn.max_datagram_size() {
                        if mtu > 128 {
                            let mut combined = Vec::with_capacity(header.len() + payload.len());
                            combined.extend_from_slice(&header);
                            combined.extend_from_slice(&payload);
                            let max_shard = (mtu - 24).min(DEFAULT_MAX_SHARD_BYTES);
                            let k_est = combined.len().div_ceil(max_shard);
                            let tier = if is_keyframe {
                                FrameSemanticTier::KeyOrBaseLayer
                            } else if (pkt.flags & FLAG_TEMPORAL_DISPOSABLE) != 0 {
                                FrameSemanticTier::DisposableInter
                            } else {
                                FrameSemanticTier::ReferenceInter
                            };
                            let fec_pct = v_sess
                                .scheduler
                                .lock()
                                .map(|sc| sc.decide(24_000, tier, k_est, 8.0).fec_overhead_pct)
                                .unwrap_or_else(|_| {
                                    v_sess.fec_overhead_pct.load(Ordering::Relaxed)
                                });
                            let eff_fec =
                                fec_pct.max(v_sess.fec_overhead_pct.load(Ordering::Relaxed));
                            if let Ok(shards) =
                                encode_frame_fec(pkt.frame_id, &combined, max_shard, eff_fec)
                            {
                                for shard in shards {
                                    let _ = v_conn.send_datagram(shard.encode_datagram());
                                }
                                continue;
                            }
                        }
                    }
                }

                if video_stream.is_none() {
                    if !is_keyframe || is_sideband {
                        // Always open a fresh video uni-stream on a video IDR keyframe so the
                        // client initializes VideoToolbox before any partial tile PNG arrives.
                        v_sess.request_keyframe_and_refresh();
                        continue;
                    }
                    match tokio::time::timeout(Duration::from_secs(3), v_conn.open_uni()).await {
                        Ok(Ok(uni)) => {
                            let _ = uni.set_priority(0);
                            video_stream = Some(uni);
                        }
                        Ok(Err(_)) => break,
                        Err(_) => {
                            warn!("Timed out waiting for QUIC uni-stream credit from client");
                            break;
                        }
                    }
                }

                if let Some(uni) = video_stream.as_mut() {
                    if uni.write_all(&header).await.is_err()
                        || uni.write_all(&payload).await.is_err()
                    {
                        video_stream = None;
                        v_sess.request_keyframe_and_refresh();
                    }
                }
            }
            if let Some(mut old) = video_stream.take() {
                let _ = old.finish();
            }
        });

        // Spawn continuous Opus Audio stream (one dedicated QUIC uni-stream 0x11)
        let a_task = if session.info.audio_enabled {
            let mut a_rx = session.audio_bcast.subscribe();
            let a_conn = conn.clone();
            Some(tokio::spawn(async move {
                let mut uni = match a_conn.open_uni().await {
                    Ok(u) => u,
                    Err(_) => return,
                };
                let hdr = encode_audio_stream_header(48_000, 2, 20);
                if uni.write_all(&hdr).await.is_err() {
                    return;
                }
                loop {
                    let pkt = match a_rx.recv().await {
                        Ok(p) => p,
                        Err(broadcast::error::RecvError::Lagged(_)) => continue,
                        Err(broadcast::error::RecvError::Closed) => break,
                    };
                    if pkt.opus.len() > u16::MAX as usize {
                        continue;
                    }
                    let mut prefix = [0u8; 10];
                    prefix[0..8].copy_from_slice(&pkt.pts_us.to_be_bytes());
                    prefix[8..10].copy_from_slice(&(pkt.opus.len() as u16).to_be_bytes());
                    if uni.write_all(&prefix).await.is_err()
                        || uni.write_all(&pkt.opus).await.is_err()
                    {
                        break;
                    }
                }
                let _ = uni.finish();
            }))
        } else {
            None
        };

        session.request_keyframe_and_refresh();
        self.session = Some(session);
        self.video_task = Some(v_task);
        self.audio_task = a_task;
    }
}

async fn handle_client(
    conn: quinn::Connection,
    daemon: Arc<DaemonState>,
    best_encoder: String,
    host_start: Instant,
) {
    let attached = Arc::new(AsyncMutex::new(ClientStreams {
        session: None,
        video_task: None,
        audio_task: None,
    }));

    loop {
        let (send, mut recv) = match conn.accept_bi().await {
            Ok(pair) => pair,
            Err(_) => break,
        };

        let c = conn.clone();
        let d = daemon.clone();
        let att = attached.clone();
        let enc_name = best_encoder.clone();

        tokio::spawn(async move {
            let mut kind = [0u8; 1];
            if recv.read_exact(&mut kind).await.is_err() {
                return;
            }
            match kind[0] {
                STREAM_CONTROL => {
                    // Prioritize control + ping/pong + clipboard well ahead of video bursts.
                    let _ = send.set_priority(100);
                    let send_shared = Arc::new(AsyncMutex::new(send));
                    let last_clip: Arc<Mutex<String>> =
                        Arc::new(Mutex::new(read_host_clipboard().await.unwrap_or_default()));

                    // Background watcher syncing Host (KDE Klipper / Wayland) -> Client clipboard.
                    let clip_send = send_shared.clone();
                    let clip_last = last_clip.clone();
                    let clip_conn = c.clone();
                    let clip_task = tokio::spawn(async move {
                        let mut tick = tokio::time::interval(Duration::from_millis(600));
                        loop {
                            tick.tick().await;
                            if clip_conn.close_reason().is_some() {
                                break;
                            }
                            if let Some(text) = read_host_clipboard().await {
                                let changed = {
                                    let mut guard = clip_last.lock().unwrap();
                                    if *guard != text {
                                        *guard = text.clone();
                                        true
                                    } else {
                                        false
                                    }
                                };
                                if changed {
                                    let msg = ControlMessage::ClipboardSync { text };
                                    let mut s = clip_send.lock().await;
                                    if write_control_msg(&mut s, &msg).await.is_err() {
                                        break;
                                    }
                                }
                            }
                        }
                    });

                    // Notify this client immediately when its attached Cloud App exits natively
                    // so the macOS player window closes automatically without showing an error!
                    let exit_send = send_shared.clone();
                    let exit_att = att.clone();
                    let exit_conn = c.clone();
                    let mut ev_rx = d.session_events.subscribe();
                    let exit_task = tokio::spawn(async move {
                        while let Ok((ended_sid, reason)) = ev_rx.recv().await {
                            if exit_conn.close_reason().is_some() {
                                break;
                            }
                            let matches_attached = exit_att
                                .lock()
                                .await
                                .session
                                .as_ref()
                                .is_some_and(|s| s.info.session_id == ended_sid);
                            if matches_attached {
                                {
                                    let mut s = exit_send.lock().await;
                                    let _ = write_control_msg(
                                        &mut s,
                                        &ControlMessage::SessionStopped { reason },
                                    )
                                    .await;
                                }
                                exit_att.lock().await.detach();
                            }
                        }
                    });

                    while let Ok(Some(msg)) = read_control_msg(&mut recv).await {
                        match msg {
                            ControlMessage::Hello { client_name, .. } => {
                                info!(client = %client_name, "Handshake Hello received");
                                let apps = d.list_apps().into_iter().map(|s| s.entry).collect();
                                let active_session = d.active_info().await;
                                let welcome = ControlMessage::Welcome {
                                    protocol_version: PROTOCOL_VERSION,
                                    host_name: d.host_name.clone(),
                                    encoder_name: enc_name.clone(),
                                    headless_capable: d.headless_capable,
                                    apps,
                                    active_session,
                                };
                                let mut s = send_shared.lock().await;
                                if write_control_msg(&mut s, &welcome).await.is_err() {
                                    break;
                                }
                            }
                            ControlMessage::ListApps {} => {
                                let apps = d.list_apps().into_iter().map(|s| s.entry).collect();
                                let active_session = d.active_info().await;
                                let resp = ControlMessage::AppsList {
                                    apps,
                                    active_session,
                                };
                                let mut s = send_shared.lock().await;
                                if write_control_msg(&mut s, &resp).await.is_err() {
                                    break;
                                }
                            }
                            ControlMessage::LaunchApp {
                                app_id,
                                width,
                                height,
                                fps,
                                codec,
                                audio,
                                scale,
                            } => {
                                info!(%app_id, width, height, fps, %codec, audio, scale, "Client requested LaunchApp");
                                match d
                                    .launch_or_attach(
                                        &app_id, width, height, fps, &codec, audio, scale,
                                    )
                                    .await
                                {
                                    Ok(sess) => {
                                        let i = sess.info.clone();
                                        let started = ControlMessage::SessionStarted {
                                            session_id: i.session_id,
                                            app_id: i.app_id,
                                            window_title: i.window_title,
                                            width: i.width,
                                            height: i.height,
                                            codec: i.codec,
                                            fps: i.fps,
                                            audio_enabled: i.audio_enabled,
                                            lossless_refinement: i.lossless_refinement,
                                            encoder_name: i.encoder_name,
                                        };
                                        // Send SessionStarted BEFORE attaching video stream so the client
                                        // resets its decoder before frame #0 (IDR) arrives on QUIC uni-stream!
                                        {
                                            let mut s = send_shared.lock().await;
                                            if write_control_msg(&mut s, &started).await.is_err() {
                                                break;
                                            }
                                        }
                                        att.lock().await.attach(c.clone(), sess.clone());
                                        #[cfg(target_os = "windows")]
                                        {
                                            let cur_send = send_shared.clone();
                                            let cur_conn = c.clone();
                                            let mut cur_rx = sess.cursor_bcast.subscribe();
                                            tokio::spawn(async move {
                                                while let Ok((visible, named)) = cur_rx.recv().await
                                                {
                                                    if cur_conn.close_reason().is_some() {
                                                        break;
                                                    }
                                                    let msg = ControlMessage::CursorShape {
                                                        visible,
                                                        hash: 0,
                                                        named,
                                                        width: 0,
                                                        height: 0,
                                                        hotspot_x: 0,
                                                        hotspot_y: 0,
                                                        rgba_base64: String::new(),
                                                    };
                                                    let mut s = cur_send.lock().await;
                                                    if write_control_msg(&mut s, &msg)
                                                        .await
                                                        .is_err()
                                                    {
                                                        break;
                                                    }
                                                }
                                            });
                                        }
                                    }
                                    Err(e) => {
                                        warn!(error = %e, "LaunchApp failed");
                                        let err_msg = ControlMessage::SessionError {
                                            message: format!("{e:#}"),
                                        };
                                        let mut s = send_shared.lock().await;
                                        if write_control_msg(&mut s, &err_msg).await.is_err() {
                                            break;
                                        }
                                    }
                                }
                            }
                            ControlMessage::DetachSession {} => {
                                att.lock().await.detach();
                                let mut s = send_shared.lock().await;
                                let _ = write_control_msg(
                                    &mut s,
                                    &ControlMessage::SessionStopped {
                                        reason: "detached".into(),
                                    },
                                )
                                .await;
                            }
                            ControlMessage::StopSession {} => {
                                att.lock().await.detach();
                                d.stop_session().await;
                                let mut s = send_shared.lock().await;
                                let _ = write_control_msg(
                                    &mut s,
                                    &ControlMessage::SessionStopped {
                                        reason: "stopped_by_client".into(),
                                    },
                                )
                                .await;
                            }
                            ControlMessage::RequestKeyframe { reason } => {
                                debug!(%reason, "Client PLI keyframe request");
                                if let Some(s) = att.lock().await.session.as_ref() {
                                    s.request_keyframe_and_refresh();
                                }
                            }
                            ControlMessage::SetLosslessRefinement { enabled } => {
                                info!(enabled, "Client toggled ST-444 & Lossless Sharpening");
                                if let Some(s) = att.lock().await.session.as_ref() {
                                    s.lossless_enabled.store(enabled, Ordering::Relaxed);
                                    s.roi_enabled.store(enabled, Ordering::Relaxed);
                                    s.request_keyframe_and_refresh();
                                }
                            }
                            ControlMessage::SetSt444Mode {
                                enabled,
                                roi_enabled,
                            } => {
                                info!(
                                    enabled,
                                    roi_enabled, "Client updated ST-444 & Hardware ROI mode"
                                );
                                if let Some(s) = att.lock().await.session.as_ref() {
                                    s.lossless_enabled.store(enabled, Ordering::Relaxed);
                                    s.roi_enabled.store(roi_enabled, Ordering::Relaxed);
                                    s.request_keyframe_and_refresh();
                                }
                            }
                            ControlMessage::SetCursorOverlay { visible } => {
                                debug!(visible, "Client toggled host software cursor overlay");
                                if let Some(s) = att.lock().await.session.as_ref() {
                                    s.cursor_overlay.store(visible, Ordering::Relaxed);
                                    s.request_keyframe_and_refresh();
                                }
                            }
                            ControlMessage::NetworkFeedback {
                                rtt_ms,
                                delay_gradient_ms,
                                packet_loss_pct,
                                mean_burst_len,
                                recv_fps: _,
                                vsync_phase_error_ms,
                                display_hz: _,
                            } => {
                                let decision = {
                                    let guard = att.lock().await;
                                    guard.session.as_ref().map(|s| {
                                        // Cross-Host Presentation PLL: target 2.0ms arrival lead before
                                        // client VSync; gently nudge host capture phase within +-1.5ms.
                                        if vsync_phase_error_ms > 0.01 {
                                            let err_ms = vsync_phase_error_ms - 2.0;
                                            let nudge_us =
                                                (err_ms * 250.0).clamp(-1500.0, 1500.0) as i64;
                                            s.vsync_phase_adjust_us
                                                .store(nudge_us, Ordering::Release);
                                        }
                                        let dec = s.gcc.lock().unwrap().on_feedback(
                                            NetworkFeedbackSample {
                                                rtt_ms,
                                                delay_gradient_ms,
                                                packet_loss_pct,
                                                now: Instant::now(),
                                            },
                                        );
                                        // Joint Rate-FEC allocation via Gilbert-Elliott burst estimator
                                        let sched_dec = s.scheduler.lock().unwrap().on_feedback(
                                            dec.target_bitrate_kbps,
                                            packet_loss_pct,
                                            mean_burst_len,
                                            rtt_ms,
                                        );
                                        if dec.bitrate_changed || sched_dec.fec_overhead_pct > 0 {
                                            s.media.set_bitrate_kbps(sched_dec.video_bitrate_kbps);
                                        }
                                        s.fec_overhead_pct
                                            .store(sched_dec.fec_overhead_pct, Ordering::Relaxed);
                                        (dec, sched_dec)
                                    })
                                };
                                if let Some((dec, sched_dec)) = decision {
                                    let upd = ControlMessage::RateUpdate {
                                        target_bitrate_kbps: sched_dec.video_bitrate_kbps,
                                        congestion_state: dec.state.as_str().to_string(),
                                        fec_overhead_pct: sched_dec.fec_overhead_pct,
                                    };
                                    let mut s = send_shared.lock().await;
                                    if write_control_msg(&mut s, &upd).await.is_err() {
                                        break;
                                    }
                                }
                            }
                            ControlMessage::ResizeSession {
                                width,
                                height,
                                scale,
                            } => {
                                info!(width, height, scale, "Client requested live ResizeSession");
                                #[cfg(target_os = "linux")]
                                if let Some(s) = att.lock().await.session.as_ref() {
                                    if let Some(h) = &s.headless {
                                        if let Err(e) =
                                            h.resize(u32::from(width), u32::from(height), scale)
                                        {
                                            warn!(error = %e, "Dynamic resize failed");
                                        }
                                    }
                                }
                                #[cfg(target_os = "windows")]
                                {
                                    if let Some(s) = att.lock().await.session.as_ref().cloned() {
                                        let media = s.media.clone();
                                        let target_fps = s.info.fps;
                                        tokio::task::spawn_blocking(move || {
                                            media.resize_display(
                                                u32::from(width),
                                                u32::from(height),
                                                target_fps,
                                                scale,
                                            );
                                        });
                                    }
                                }
                            }
                            ControlMessage::SetTransportMode {
                                use_datagram_fec,
                                fec_overhead_pct,
                            } => {
                                info!(
                                    use_datagram_fec,
                                    fec_overhead_pct, "Client updated transport mode"
                                );
                                if let Some(s) = att.lock().await.session.as_ref() {
                                    s.use_datagram_fec
                                        .store(use_datagram_fec, Ordering::Relaxed);
                                    if fec_overhead_pct > 0 {
                                        s.fec_overhead_pct
                                            .store(fec_overhead_pct.min(50), Ordering::Relaxed);
                                    }
                                    s.request_keyframe_and_refresh();
                                }
                            }
                            ControlMessage::ClipboardSync { text } => {
                                if !text.is_empty() && text.len() <= MAX_CLIPBOARD_BYTES {
                                    {
                                        let mut guard = last_clip.lock().unwrap();
                                        *guard = text.clone();
                                    }
                                    let _ = write_host_clipboard(&text).await;
                                }
                            }
                            ControlMessage::Ping { client_ts_us } => {
                                let pong = ControlMessage::Pong {
                                    client_ts_us,
                                    host_ts_us: host_start.elapsed().as_micros() as u64,
                                };
                                let mut s = send_shared.lock().await;
                                if write_control_msg(&mut s, &pong).await.is_err() {
                                    break;
                                }
                            }
                            _ => {}
                        }
                    }
                    clip_task.abort();
                    exit_task.abort();
                }
                STREAM_INPUT => {
                    while let Ok(Some(ev)) = read_input_event(&mut recv).await {
                        let sess = att.lock().await.session.clone();
                        if let Some(s) = sess {
                            s.input.handle(ev).await;
                        }
                    }
                }
                _ => {}
            }
        });
    }

    attached.lock().await.detach();
}

fn default_config_dir() -> PathBuf {
    #[cfg(target_os = "windows")]
    if let Ok(appdata) = std::env::var("APPDATA") {
        return PathBuf::from(appdata).join("Kagami");
    }
    if let Ok(xdg) = std::env::var("XDG_CONFIG_HOME") {
        PathBuf::from(xdg).join("kagami")
    } else if let Ok(home) = std::env::var("HOME") {
        PathBuf::from(home).join(".config/kagami")
    } else {
        std::env::temp_dir().join("kagami")
    }
}
