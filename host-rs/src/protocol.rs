use anyhow::{bail, Result};
use bytes::{BufMut, Bytes, BytesMut};
use serde::{Deserialize, Serialize};

pub const ALPN_PROTOCOL: &[u8] = b"kagami/1";
pub const PROTOCOL_VERSION: u32 = 1;

pub const STREAM_CONTROL: u8 = 0x01;
pub const STREAM_INPUT: u8 = 0x02;
pub const STREAM_VIDEO: u8 = 0x10;
#[allow(dead_code)]
pub const STREAM_AUDIO: u8 = 0x11;

pub const FRAME_KIND_H264_ANNEXB: u8 = 0;
pub const FRAME_KIND_HEVC_ANNEXB: u8 = 1;
pub const FRAME_KIND_LOSSLESS_PNG: u8 = 2;

pub const FLAG_KEYFRAME: u8 = 0x01;
pub const FLAG_FULL_FRAME: u8 = 0x02;
pub const FLAG_STILL_REFINEMENT: u8 = 0x04;

pub const VIDEO_HEADER_LEN: usize = 40;
pub const MAX_CONTROL_MSG_LEN: usize = 1024 * 1024;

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
        #[serde(default = "default_fps")]
        preferred_fps: u32,
    },
    Welcome {
        protocol_version: u32,
        session_id: String,
        window_title: String,
        width: u16,
        height: u16,
        codec: String,
        fps: u32,
        lossless_refinement: bool,
        encoder_name: String,
    },
    RequestKeyframe {
        #[serde(default)]
        reason: String,
    },
    SetLosslessRefinement {
        enabled: bool,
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

#[derive(Debug, Clone, Copy)]
pub enum InputEvent {
    MouseMove {
        x_norm: f32,
        y_norm: f32,
    },
    MouseButton {
        button: u8,
        pressed: bool,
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
            let x_norm = f32::from_be_bytes(b[2..6].try_into().unwrap()).clamp(0.0, 1.0);
            let y_norm = f32::from_be_bytes(b[6..10].try_into().unwrap()).clamp(0.0, 1.0);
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
        assert_eq!(u16::from_be_bytes(hdr[24..26].try_into().unwrap()), 1280);
        assert_eq!(u16::from_be_bytes(hdr[26..28].try_into().unwrap()), 720);
        assert_eq!(u32::from_be_bytes(hdr[36..40].try_into().unwrap()), 4);
    }
}
