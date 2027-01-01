// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

//! Wire framing and control message definitions for `kagami/1` (v0.3).

use anyhow::{bail, Result};
use bytes::{BufMut, Bytes, BytesMut};
use serde::{Deserialize, Serialize};

pub const ALPN_PROTOCOL: &[u8] = b"kagami/1";
pub const PROTOCOL_VERSION: u32 = 1;

pub const STREAM_CONTROL: u8 = 0x01;
pub const STREAM_INPUT: u8 = 0x02;
pub const STREAM_VIDEO: u8 = 0x10;
pub const STREAM_AUDIO: u8 = 0x11;

pub const FRAME_KIND_H264_ANNEXB: u8 = 0;
pub const FRAME_KIND_HEVC_ANNEXB: u8 = 1;
pub const FRAME_KIND_LOSSLESS_PNG: u8 = 2;
pub const FRAME_KIND_AV1_OBU: u8 = 3;
pub const FRAME_KIND_ST444_CHROMA: u8 = 4;

pub const FLAG_KEYFRAME: u8 = 0x01;
pub const FLAG_FULL_FRAME: u8 = 0x02;
pub const FLAG_STILL_REFINEMENT: u8 = 0x04;
pub const FLAG_TEMPORAL_DISPOSABLE: u8 = 0x08;

pub const VIDEO_HEADER_LEN: usize = 40;
pub const AUDIO_STREAM_HEADER_LEN: usize = 8;
pub const MAX_CONTROL_MSG_LEN: usize = 1024 * 1024;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AppEntry {
    pub id: String,
    pub name: String,
    pub category: String,
    pub description: String,
    pub default_width: u16,
    pub default_height: u16,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ActiveSessionInfo {
    pub session_id: String,
    pub app_id: String,
    pub window_title: String,
    pub width: u16,
    pub height: u16,
    pub codec: String,
    pub fps: u32,
    pub audio_enabled: bool,
    pub lossless_refinement: bool,
    pub encoder_name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ControlMessage {
    Hello {
        protocol_version: u32,
        client_name: String,
        #[serde(default)]
        supported_codecs: Vec<String>,
        #[serde(default = "default_true")]
        supports_lossless_patch: bool,
        #[serde(default = "default_true")]
        supports_audio_opus: bool,
        #[serde(default = "default_fps")]
        preferred_fps: u32,
    },
    Welcome {
        protocol_version: u32,
        host_name: String,
        encoder_name: String,
        headless_capable: bool,
        apps: Vec<AppEntry>,
        active_session: Option<ActiveSessionInfo>,
    },
    ListApps {},
    AppsList {
        apps: Vec<AppEntry>,
        active_session: Option<ActiveSessionInfo>,
    },
    LaunchApp {
        app_id: String,
        #[serde(default = "default_width")]
        width: u16,
        #[serde(default = "default_height")]
        height: u16,
        #[serde(default = "default_fps")]
        fps: u32,
        #[serde(default = "default_codec")]
        codec: String,
        #[serde(default = "default_true")]
        audio: bool,
        #[serde(default = "default_scale")]
        scale: f32,
    },
    SessionStarted {
        session_id: String,
        app_id: String,
        window_title: String,
        width: u16,
        height: u16,
        codec: String,
        fps: u32,
        audio_enabled: bool,
        lossless_refinement: bool,
        encoder_name: String,
    },
    StopSession {},
    DetachSession {},
    SessionStopped {
        reason: String,
    },
    SessionError {
        message: String,
    },
    RequestKeyframe {
        #[serde(default)]
        reason: String,
    },
    SetLosslessRefinement {
        enabled: bool,
    },
    /// Toggle ST-444 Selective 4:4:4 Chroma-Boost and 32-region VA-API hardware ROI.
    SetSt444Mode {
        enabled: bool,
        #[serde(default = "default_true")]
        roi_enabled: bool,
    },
    SetCursorOverlay {
        visible: bool,
    },
    /// Periodic client-side network & display VSync feedback driving mini-GCC, Gilbert-Elliott FEC, and VSync PLL.
    NetworkFeedback {
        rtt_ms: f64,
        delay_gradient_ms: f64,
        #[serde(default)]
        packet_loss_pct: f64,
        #[serde(default = "default_burst_len")]
        mean_burst_len: f64,
        #[serde(default)]
        recv_fps: f64,
        /// Measured arrival-to-VSync wait on client display in ms (PLL target = 2.0ms).
        #[serde(default)]
        vsync_phase_error_ms: f64,
        /// Active client display refresh rate in Hz (e.g. 60.0 or 120.0 ProMotion).
        #[serde(default)]
        display_hz: f64,
    },
    /// Host-side mini-GCC rate control state broadcast for HUD display.
    RateUpdate {
        target_bitrate_kbps: u32,
        congestion_state: String,
        fec_overhead_pct: u8,
    },
    /// Live dynamic output resize request with HiDPI scale (Retina 1:1 pixel alignment).
    ResizeSession {
        width: u16,
        height: u16,
        #[serde(default = "default_scale")]
        scale: f32,
    },
    /// Optional RFC 9221 QUIC Datagram + Reed-Solomon FEC transport mode toggle.
    SetTransportMode {
        use_datagram_fec: bool,
        #[serde(default)]
        fec_overhead_pct: u8,
    },
    /// Bidirectional UTF-8 clipboard synchronization (client <-> host).
    ClipboardSync {
        text: String,
    },
    /// Zero-latency client hardware cursor shape update (host -> client).
    CursorShape {
        visible: bool,
        hash: u64,
        #[serde(default)]
        named: String,
        width: u16,
        height: u16,
        hotspot_x: u16,
        hotspot_y: u16,
        #[serde(default)]
        rgba_base64: String,
    },
    /// Rootless multi-window atlas lifecycle events (host -> client).
    WindowOpened {
        window_id: u32,
        title: String,
        #[serde(default)]
        app_id: String,
        x: i32,
        y: i32,
        width: u16,
        height: u16,
    },
    WindowUpdated {
        window_id: u32,
        title: String,
        x: i32,
        y: i32,
        width: u16,
        height: u16,
    },
    WindowClosed {
        window_id: u32,
    },
    /// Rootless window control requests (client -> host).
    ResizeWindow {
        window_id: u32,
        width: u16,
        height: u16,
    },
    CloseWindow {
        window_id: u32,
    },
    FocusWindow {
        window_id: u32,
    },
    Ping {
        client_ts_us: u64,
    },
    Pong {
        client_ts_us: u64,
        host_ts_us: u64,
    },
}

fn default_true() -> bool {
    true
}
fn default_fps() -> u32 {
    60
}
fn default_width() -> u16 {
    1280
}
fn default_height() -> u16 {
    720
}
fn default_codec() -> String {
    "hevc".to_string()
}
fn default_scale() -> f32 {
    1.0
}
fn default_burst_len() -> f64 {
    1.0
}

#[derive(Debug, Clone)]
pub struct VideoFramePacket {
    pub frame_kind: u8,
    pub flags: u8,
    pub frame_id: u64,
    pub capture_ts_us: u64,
    pub encode_us: u32,
    pub width: u16,
    pub height: u16,
    pub rect_x: u16,
    pub rect_y: u16,
    pub rect_w: u16,
    pub rect_h: u16,
    pub payload: Bytes,
}

impl VideoFramePacket {
    pub fn encode_header(&self) -> [u8; VIDEO_HEADER_LEN] {
        let mut buf = BytesMut::with_capacity(VIDEO_HEADER_LEN);
        buf.put_u8(STREAM_VIDEO);
        buf.put_u8(self.frame_kind);
        buf.put_u8(self.flags);
        buf.put_u8(0);
        buf.put_u64(self.frame_id);
        buf.put_u64(self.capture_ts_us);
        buf.put_u32(self.encode_us);
        buf.put_u16(self.width);
        buf.put_u16(self.height);
        buf.put_u16(self.rect_x);
        buf.put_u16(self.rect_y);
        buf.put_u16(self.rect_w);
        buf.put_u16(self.rect_h);
        buf.put_u32(self.payload.len() as u32);
        let mut arr = [0u8; VIDEO_HEADER_LEN];
        arr.copy_from_slice(&buf);
        arr
    }
}

#[derive(Debug, Clone)]
pub struct AudioPacket {
    pub pts_us: u64,
    pub opus: Bytes,
}

pub fn encode_audio_stream_header(
    sample_rate: u32,
    channels: u8,
    frame_ms: u16,
) -> [u8; AUDIO_STREAM_HEADER_LEN] {
    let mut buf = BytesMut::with_capacity(AUDIO_STREAM_HEADER_LEN);
    buf.put_u8(STREAM_AUDIO);
    buf.put_u32(sample_rate);
    buf.put_u8(channels);
    buf.put_u16(frame_ms);
    let mut arr = [0u8; AUDIO_STREAM_HEADER_LEN];
    arr.copy_from_slice(&buf);
    arr
}

#[derive(Debug, Clone, Copy)]
pub enum InputEvent {
    MouseMove {
        x_norm: f32,
        y_norm: f32,
    },
    MouseButton {
        button: u8,
        pressed: bool,
        /// Negative value signals FPS relative-mode click (do not warp cursor).
        x_norm: f32,
        y_norm: f32,
    },
    MouseScroll {
        dx: f32,
        dy: f32,
    },
    KeyEvent {
        evdev_code: u16,
        pressed: bool,
    },
    MouseMoveRelative {
        dx: f32,
        dy: f32,
    },
}

pub async fn read_control_msg(recv: &mut quinn::RecvStream) -> Result<Option<ControlMessage>> {
    let mut len_buf = [0u8; 4];
    match recv.read_exact(&mut len_buf).await {
        Ok(()) => {}
        Err(quinn::ReadExactError::FinishedEarly(0)) => return Ok(None),
        Err(e) => return Err(e.into()),
    }
    let len = u32::from_be_bytes(len_buf) as usize;
    if len == 0 || len > MAX_CONTROL_MSG_LEN {
        bail!("invalid control message length: {len}");
    }
    let mut body = vec![0u8; len];
    recv.read_exact(&mut body).await?;
    let msg: ControlMessage = serde_json::from_slice(&body)?;
    Ok(Some(msg))
}

pub async fn write_control_msg(send: &mut quinn::SendStream, msg: &ControlMessage) -> Result<()> {
    let body = serde_json::to_vec(msg)?;
    let len = (body.len() as u32).to_be_bytes();
    send.write_all(&len).await?;
    send.write_all(&body).await?;
    Ok(())
}

pub async fn read_input_event(recv: &mut quinn::RecvStream) -> Result<Option<InputEvent>> {
    let mut kind = [0u8; 1];
    match recv.read_exact(&mut kind).await {
        Ok(()) => {}
        Err(quinn::ReadExactError::FinishedEarly(0)) => return Ok(None),
        Err(e) => return Err(e.into()),
    }
    match kind[0] {
        0x01 => {
            let mut b = [0u8; 8];
            recv.read_exact(&mut b).await?;
            let x_norm = f32::from_be_bytes(b[0..4].try_into().unwrap()).clamp(0.0, 1.0);
            let y_norm = f32::from_be_bytes(b[4..8].try_into().unwrap()).clamp(0.0, 1.0);
            Ok(Some(InputEvent::MouseMove { x_norm, y_norm }))
        }
        0x02 => {
            let mut b = [0u8; 10];
            recv.read_exact(&mut b).await?;
            let button = b[0];
            let pressed = b[1] != 0;
            let raw_x = f32::from_be_bytes(b[2..6].try_into().unwrap());
            let raw_y = f32::from_be_bytes(b[6..10].try_into().unwrap());
            let (x_norm, y_norm) = if raw_x < 0.0 || raw_y < 0.0 {
                (-1.0, -1.0)
            } else {
                (raw_x.clamp(0.0, 1.0), raw_y.clamp(0.0, 1.0))
            };
            Ok(Some(InputEvent::MouseButton {
                button,
                pressed,
                x_norm,
                y_norm,
            }))
        }
        0x03 => {
            let mut b = [0u8; 8];
            recv.read_exact(&mut b).await?;
            let dx = f32::from_be_bytes(b[0..4].try_into().unwrap());
            let dy = f32::from_be_bytes(b[4..8].try_into().unwrap());
            Ok(Some(InputEvent::MouseScroll { dx, dy }))
        }
        0x04 => {
            let mut b = [0u8; 3];
            recv.read_exact(&mut b).await?;
            let evdev_code = u16::from_be_bytes(b[0..2].try_into().unwrap());
            let pressed = b[2] != 0;
            Ok(Some(InputEvent::KeyEvent {
                evdev_code,
                pressed,
            }))
        }
        0x05 => {
            let mut b = [0u8; 8];
            recv.read_exact(&mut b).await?;
            let dx = f32::from_be_bytes(b[0..4].try_into().unwrap());
            let dy = f32::from_be_bytes(b[4..8].try_into().unwrap());
            Ok(Some(InputEvent::MouseMoveRelative { dx, dy }))
        }
        other => bail!("unknown input event type: 0x{other:02x}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn video_header_is_40_bytes_and_big_endian() {
        let pkt = VideoFramePacket {
            frame_kind: FRAME_KIND_LOSSLESS_PNG,
            flags: FLAG_KEYFRAME | FLAG_FULL_FRAME | FLAG_STILL_REFINEMENT,
            frame_id: 42,
            capture_ts_us: 1_000_000,
            encode_us: 2345,
            width: 1280,
            height: 720,
            rect_x: 0,
            rect_y: 0,
            rect_w: 1280,
            rect_h: 720,
            payload: Bytes::from_static(b"abcd"),
        };
        let hdr = pkt.encode_header();
        assert_eq!(hdr.len(), 40);
        assert_eq!(hdr[0], STREAM_VIDEO);
        assert_eq!(hdr[1], FRAME_KIND_LOSSLESS_PNG);
        assert_eq!(hdr[2], 0x07);
        assert_eq!(u64::from_be_bytes(hdr[4..12].try_into().unwrap()), 42);
        assert_eq!(u32::from_be_bytes(hdr[36..40].try_into().unwrap()), 4);
    }

    #[test]
    fn audio_header_is_8_bytes() {
        let h = encode_audio_stream_header(48_000, 2, 20);
        assert_eq!(h[0], STREAM_AUDIO);
        assert_eq!(u32::from_be_bytes(h[1..5].try_into().unwrap()), 48_000);
        assert_eq!(h[5], 2);
        assert_eq!(u16::from_be_bytes(h[6..8].try_into().unwrap()), 20);
    }
}
