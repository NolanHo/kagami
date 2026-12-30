mod cert;
mod pipeline;
mod portal;
mod protocol;
mod refiner;
mod test_source;

use anyhow::{Context, Result};
use clap::{Parser, ValueEnum};
use std::net::{IpAddr, SocketAddr};
use std::os::fd::AsRawFd;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::{broadcast, mpsc};
use tracing::{debug, info, warn};

use crate::pipeline::{CaptureConfig, MediaPipeline, PipelineConfig, VideoCodec};
use crate::portal::{PortalInput, PortalSession};
use crate::protocol::{
    read_control_msg, read_input_event, write_control_msg, ControlMessage, InputEvent,
    VideoFramePacket, ALPN_PROTOCOL, PROTOCOL_VERSION, STREAM_CONTROL, STREAM_INPUT,
};
use crate::test_source::InteractiveTestState;

#[derive(Debug, Clone, Copy, ValueEnum)]
enum SourceMode {
    /// Capture a single Wayland window (or monitor) via XDG ScreenCast + RemoteDesktop Portal
    Portal,
    /// Built-in animated Visual Novel + Strategy Grid test pattern (no GUI required)
    Test,
}

#[derive(Debug, Clone, Copy, ValueEnum)]
enum CodecArg {
    H264,
    Hevc,
}

#[derive(Parser, Debug)]
#[command(name = "kagami-host", version, about = "Kagami low-latency window streaming host")]
struct Args {
    /// Video source mode: `portal` (Wayland single-window) or `test` (built-in diagnostic scene)
    #[arg(long, value_enum, default_value_t = SourceMode::Portal)]
    source: SourceMode,

    /// UDP bind address for QUIC server
    #[arg(long, default_value = "0.0.0.0:48910")]
    bind: SocketAddr,

    /// Video codec (hardware VA-API preferred)
    #[arg(long, value_enum, default_value_t = CodecArg::H264)]
    codec: CodecArg,

    /// Target video bitrate in kbps
    #[arg(long, default_value_t = 12000)]
    bitrate: u32,

    /// Target framerate
    #[arg(long, default_value_t = 60)]
    fps: u32,

    /// Test pattern width (used with --source test)
    #[arg(long, default_value_t = 1280)]
    width: u32,

    /// Test pattern height (used with --source test)
    #[arg(long, default_value_t = 720)]
    height: u32,

    /// Stillness delay (ms) before emitting a lossless PNG text-sharpening refinement frame
    #[arg(long, default_value_t = 180)]
    still_ms: u64,

    /// Disable Progressive Lossless Text Sharpening by default
    #[arg(long, default_value_t = false)]
    no_lossless: bool,

    /// Optional extra IP SAN to embed when generating TLS cert (e.g. LAN IP 192.168.5.11)
    #[arg(long)]
    san_ip: Vec<IpAddr>,
}

#[derive(Clone)]
enum InputSink {
    Portal(PortalInput),
    Test(Arc<Mutex<InteractiveTestState>>),
}

impl InputSink {
    async fn handle(&self, ev: InputEvent, width: u32, height: u32) {
        match self {
            InputSink::Portal(p) => p.inject(ev, width, height).await,
            InputSink::Test(state) => {
                let mut st = state.lock().unwrap();
                st.last_interaction = Some(Instant::now());
                match ev {
                    InputEvent::MouseMove { x_norm, y_norm } => {
                        st.cursor_x = x_norm;
                        st.cursor_y = y_norm;
                    }
                    InputEvent::MouseButton {
                        pressed,
                        x_norm,
                        y_norm,
                        ..
                    } => {
                        st.cursor_x = x_norm;
                        st.cursor_y = y_norm;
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

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "kagami_host=info".into()),
        )
        .init();

    let args = Args::parse();

    // 1. Load or generate persistent self-signed ECDSA P-256 TLS identity
    let config_dir = default_config_dir();
    let identity = cert::load_or_generate(&config_dir, &args.san_ip)?;
    info!(
        cert = %identity.cert_path.display(),
        sha256 = %identity.sha256_fingerprint,
        "Loaded Kagami TLS identity"
    );

    // 2. Start capture source (Portal single-window or TestPattern)
    let (_portal_guard, capture_cfg, input_sink, window_title) = match args.source {
        SourceMode::Portal => {
            let portal = PortalSession::start_window_capture().await?;
            let fd = portal.pipewire_fd.as_raw_fd();
            let node_id = portal.stream_node_id;
            let w = portal.width;
            let h = portal.height;
            let inp = InputSink::Portal(portal.input_handle());
            (
                Some(portal),
                CaptureConfig::PipeWire {
                    fd,
                    node_id,
                    initial_width: w,
                    initial_height: h,
                },
                inp,
                "Wayland Window".to_string(),
            )
        }
        SourceMode::Test => {
            let st = Arc::new(Mutex::new(InteractiveTestState::default()));
            (
                None,
                CaptureConfig::TestPattern {
                    width: args.width,
                    height: args.height,
                    interactive: st.clone(),
                },
                InputSink::Test(st),
                "Kagami Interactive Test Scene".to_string(),
            )
        }
    };

    let codec = match args.codec {
        CodecArg::H264 => VideoCodec::H264,
        CodecArg::Hevc => VideoCodec::Hevc,
    };

    let lossless_enabled = Arc::new(AtomicBool::new(!args.no_lossless));

    // 3. Start GStreamer encode + progressive lossless refinement pipeline
    let (frame_tx, mut frame_rx) = mpsc::channel::<VideoFramePacket>(4);
    let media = Arc::new(MediaPipeline::start(
        PipelineConfig {
            source: capture_cfg,
            codec,
            bitrate_kbps: args.bitrate,
            fps: args.fps,
            still_delay_ms: args.still_ms,
            lossless_enabled: lossless_enabled.clone(),
        },
        frame_tx,
    )?);

    // Broadcast fan-out channel for connected QUIC clients
    let (bcast_tx, _) = broadcast::channel::<Arc<VideoFramePacket>>(8);
    {
        let bcast = bcast_tx.clone();
        tokio::spawn(async move {
            while let Some(pkt) = frame_rx.recv().await {
                let _ = bcast.send(Arc::new(pkt));
            }
        });
    }

    // 4. Configure QUIC server (IETF QUIC v1, ALPN = "kagami/1")
    let mut tls_cfg = rustls::ServerConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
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
    transport.max_concurrent_uni_streams(256u32.into());
    server_cfg.transport_config(Arc::new(transport));

    let endpoint = quinn::Endpoint::server(server_cfg, args.bind)
        .with_context(|| format!("bind QUIC endpoint on {}", args.bind))?;

    info!(
        listen = %args.bind,
        encoder = %media.encoder_name,
        codec = codec.as_str(),
        lossless_refinement = !args.no_lossless,
        "kagami-host ready! Connect your Apple client to this address."
    );
    println!("KAGAMI_READY addr={} sha256={}", args.bind, identity.sha256_fingerprint);

    let host_start = Instant::now();

    while let Some(incoming) = endpoint.accept().await {
        let bcast_rx = bcast_tx.subscribe();
        let media = media.clone();
        let input_sink = input_sink.clone();
        let lossless_enabled = lossless_enabled.clone();
        let window_title = window_title.clone();
        let fps = args.fps;

        tokio::spawn(async move {
            match incoming.await {
                Ok(conn) => {
                    let remote = conn.remote_address();
                    info!(%remote, "Client connected via QUIC");
                    if let Err(e) = handle_client(
                        conn,
                        bcast_rx,
                        media,
                        input_sink,
                        lossless_enabled,
                        window_title,
                        codec,
                        fps,
                        host_start,
                    )
                    .await
                    {
                        info!(%remote, reason = %e, "Client session ended");
                    }
                }
                Err(e) => warn!(error = %e, "QUIC handshake failed"),
            }
        });
    }

    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn handle_client(
    conn: quinn::Connection,
    mut bcast_rx: broadcast::Receiver<Arc<VideoFramePacket>>,
    media: Arc<MediaPipeline>,
    input_sink: InputSink,
    lossless_enabled: Arc<AtomicBool>,
    window_title: String,
    codec: VideoCodec,
    fps: u32,
    host_start: Instant,
) -> Result<()> {
    let video_started = Arc::new(AtomicBool::new(false));

    // Task A: Accept client-initiated bidirectional streams (0x01 Control, 0x02 Input)
    let accept_conn = conn.clone();
    let accept_media = media.clone();
    let accept_lossless = lossless_enabled.clone();
    let accept_started = video_started.clone();

    let bi_task = tokio::spawn(async move {
        loop {
            let (mut send, mut recv) = match accept_conn.accept_bi().await {
                Ok(pair) => pair,
                Err(e) => {
                    info!(error = %e, "accept_bi ended");
                    break;
                }
            };
            let m = accept_media.clone();
            let l = accept_lossless.clone();
            let started = accept_started.clone();
            let title = window_title.clone();
            let inp = input_sink.clone();

            tokio::spawn(async move {
                let sid = recv.id();
                let mut kind = [0u8; 1];
                if let Err(e) = recv.read_exact(&mut kind).await {
                    debug!(stream_id = %sid, error = %e, "Stream closed before type byte");
                    return;
                }
                info!(stream_id = %sid, stream_type = format_args!("0x{:02x}", kind[0]), "Accepted client stream");

                match kind[0] {
                    STREAM_CONTROL => loop {
                        match read_control_msg(&mut recv).await {
                            Ok(Some(msg)) => match msg {
                                ControlMessage::Hello { client_name, .. } => {
                                    info!(client = %client_name, "Received Hello handshake");
                                    let welcome = ControlMessage::Welcome {
                                        protocol_version: PROTOCOL_VERSION,
                                        session_id: "kagami-01".into(),
                                        window_title: title.clone(),
                                        width: m.dims.width.load(Ordering::Relaxed) as u16,
                                        height: m.dims.height.load(Ordering::Relaxed) as u16,
                                        codec: codec.as_str().into(),
                                        fps,
                                        lossless_refinement: l.load(Ordering::Relaxed),
                                        encoder_name: m.encoder_name.clone(),
                                    };
                                    if let Err(e) = write_control_msg(&mut send, &welcome).await {
                                        warn!(error = %e, "Failed sending Welcome");
                                        break;
                                    }
                                    started.store(true, Ordering::Release);
                                    m.request_keyframe();
                                }
                                ControlMessage::RequestKeyframe { reason } => {
                                    debug!(%reason, "Client requested keyframe (PLI)");
                                    m.request_keyframe();
                                }
                                ControlMessage::SetLosslessRefinement { enabled } => {
                                    info!(enabled, "Client toggled Progressive Lossless Sharpening");
                                    l.store(enabled, Ordering::Relaxed);
                                    m.request_keyframe();
                                }
                                ControlMessage::Ping { client_ts_us } => {
                                    let pong = ControlMessage::Pong {
                                        client_ts_us,
                                        host_ts_us: host_start.elapsed().as_micros() as u64,
                                    };
                                    if write_control_msg(&mut send, &pong).await.is_err() {
                                        break;
                                    }
                                }
                                _ => {}
                            },
                            Ok(None) => break,
                            Err(e) => {
                                warn!(error = %e, "Control stream read error");
                                break;
                            }
                        }
                    },
                    STREAM_INPUT => {
                        let dims = m.dims.clone();
                        while let Ok(Some(ev)) = read_input_event(&mut recv).await {
                            let w = dims.width.load(Ordering::Relaxed);
                            let h = dims.height.load(Ordering::Relaxed);
                            inp.handle(ev, w, h).await;
                        }
                    }
                    other => {
                        warn!(stream_type = other, "Ignoring unknown client stream type");
                    }
                }
            });
        }
    });

    // Task B: Push each video / lossless refinement frame on its own QUIC uni-stream
    let send_conn = conn.clone();
    loop {
        let pkt = match bcast_rx.recv().await {
            Ok(p) => p,
            Err(broadcast::error::RecvError::Lagged(n)) => {
                debug!(skipped = n, "Dropped lagged frames to preserve low latency");
                media.request_keyframe();
                continue;
            }
            Err(broadcast::error::RecvError::Closed) => break,
        };

        if !video_started.load(Ordering::Acquire) {
            continue;
        }

        if send_conn.close_reason().is_some() {
            break;
        }

        let header = pkt.encode_header();
        let payload = pkt.payload.clone();
        let c = send_conn.clone();

        // Spawn non-blocking send so one slow uni-stream never head-of-line blocks the next frame
        tokio::spawn(async move {
            if let Ok(mut uni) = c.open_uni().await {
                if uni.write_all(&header).await.is_ok() && uni.write_all(&payload).await.is_ok() {
                    let _ = uni.finish();
                }
            }
        });
    }

    bi_task.abort();
    Ok(())
}

fn default_config_dir() -> PathBuf {
    if let Ok(xdg) = std::env::var("XDG_CONFIG_HOME") {
        PathBuf::from(xdg).join("kagami")
    } else if let Ok(home) = std::env::var("HOME") {
        PathBuf::from(home).join(".config/kagami")
    } else {
        PathBuf::from("/tmp/kagami")
    }
}
