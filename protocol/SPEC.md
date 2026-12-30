# Kagami Wire Protocol Specification (`kagami/1`)

`kagami/1` is a language-agnostic, low-latency, window-centric streaming protocol built on **IETF QUIC v1 (RFC 9000)** with **TLS 1.3**.

It is strictly decoupled from any host or client implementation so that Linux/Windows hosts and macOS/iOS/iPadOS/Android/Web clients can interoperate cleanly.

---

## 1. Transport & Security

- **Transport**: IETF QUIC v1 over UDP (default port `48910`).
- **ALPN**: `"kagami/1"`.
- **TLS 1.3 Authentication**:
  - Host generates a persistent self-signed ECDSA P-256 certificate (`cert.pem`, `key.pem`) and prints its uppercase hex **SHA-256 fingerprint** (`SPKI` or full DER cert hash).
  - Clients verify the peer certificate against the pinned SHA-256 fingerprint (or explicitly allow TOFU/dev mode on trusted LANs).

---

## 2. Stream Multiplexing Model

Every QUIC stream starts with a **1-byte `stream_type`** discriminator:

| `stream_type` | Direction | QUIC Stream Kind | Purpose |
|---|---|---|---|
| `0x01` | Client-initiated | Bidirectional | **Control Plane** (handshake, PLI keyframe request, RTT ping/pong, settings, clipboard) |
| `0x02` | Client-initiated | Bidirectional | **Input Plane** (reliable ordered absolute pointer, clicks, scroll, keyboard) |
| `0x10` | Host-initiated | Unidirectional | **Video / Refinement Frame** (one QUIC uni-stream per frame — zero cross-frame HOL blocking) |
| `0x11` | Host-initiated | Unidirectional | **Audio Packet** (Opus frame, Phase 2) |

> **Why one QUIC uni-stream per video frame?**
> Unlike TCP (global head-of-line blocking) or raw UDP datagrams (manual fragmentation/reassembly), one uni-stream per video frame eliminates cross-frame HOL blocking while letting native `quinn` (Rust) and Apple `Network.framework` (`NWProtocolQUIC`) handle packetization cleanly. In Phase 2, an optional `QUIC Datagram + Reed-Solomon FEC` transport mode can be negotiated in `Hello`/`Welcome`.

---

## 3. Control Plane (`stream_type = 0x01`)

After sending the 1-byte `0x01` header, both peers exchange length-prefixed UTF-8 JSON messages:

```text
+-------------------+-----------------------------+
| length (u32_be)   | UTF-8 JSON payload (N bytes)|
+-------------------+-----------------------------+
```

Maximum control message size: `1 MiB`.

### 3.1 Handshake

**Client → Host (`Hello`)**
```json
{
  "type": "hello",
  "protocol_version": 1,
  "client_name": "kagami-macos",
  "supported_codecs": ["h264", "hevc"],
  "supports_lossless_patch": true,
  "preferred_fps": 60
}
```

**Host → Client (`Welcome`)**
```json
{
  "type": "welcome",
  "protocol_version": 1,
  "session_id": "kagami-01",
  "window_title": "Amatsutsumi",
  "width": 1280,
  "height": 720,
  "codec": "h264",
  "fps": 60,
  "lossless_refinement": true,
  "encoder_name": "vaapi-h264"
}
```

### 3.2 Control Messages (Post-Handshake)

- **Keyframe / PLI Request (Client → Host)**:
  ```json
  {"type": "request_keyframe", "reason": "decoder_init"}
  ```
- **Toggle Progressive Lossless Sharpening (Client → Host)**:
  ```json
  {"type": "set_lossless_refinement", "enabled": true}
  ```
- **RTT Ping / Pong**:
  ```json
  {"type": "ping", "client_ts_us": 1735530000123456}
  ```
  ```json
  {"type": "pong", "client_ts_us": 1735530000123456, "host_ts_us": 987654321}
  ```

---

## 4. Video & Lossless Refinement Plane (`stream_type = 0x10`)

Each video frame or progressive lossless sharpening frame is sent on its own Host-initiated unidirectional QUIC stream with a **40-byte big-endian binary header**:

```text
Offset  Size  Type     Field
------  ----  -------  -----------------------------------------------------
0       1     u8       stream_type = 0x10
1       1     u8       frame_kind:
                         0 = H264_ANNEXB (Annex-B NAL units; SPS+PPS prepended on IDR)
                         1 = HEVC_ANNEXB (Annex-B NAL units; VPS+SPS+PPS prepended on IDR)
                         2 = LOSSLESS_PNG (pixel-perfect RGBA/RGB PNG still refinement)
2       1     u8       flags:
                         bit 0 (0x01) = KEYFRAME (IDR / independent frame)
                         bit 1 (0x02) = FULL_FRAME
                         bit 2 (0x04) = STILL_REFINEMENT (lossless text sharpen frame)
3       1     u8       reserved = 0
4       8     u64_be   frame_id (monotonic counter)
12      8     u64_be   capture_ts_us (host monotonic clock in microseconds)
20      4     u32_be   encode_us (host capture+encode latency in microseconds)
24      2     u16_be   width (full stream width in pixels)
26      2     u16_be   height (full stream height in pixels)
28      2     u16_be   rect_x (patch origin X; 0 for full frame)
30      2     u16_be   rect_y (patch origin Y; 0 for full frame)
32      2     u16_be   rect_w (patch width; equals width for full frame)
34      2     u16_be   rect_h (patch height; equals height for full frame)
36      4     u32_be   payload_len (N bytes)
40      N     bytes    payload
```

The Host finishes (`FIN`) the unidirectional stream immediately after writing `payload_len` bytes.

### Progressive Lossless Refinement Semantics
1. During motion (dialogue animation, map pan, cutscenes), Host streams hardware-encoded `H264_ANNEXB` or `HEVC_ANNEXB` frames (`frame_kind = 0|1`).
2. When pixel content remains unchanged for `still_delay_ms` (default `180 ms`), Host emits **one** `LOSSLESS_PNG` frame (`frame_kind = 2`, `flags = KEYFRAME | FULL_FRAME | STILL_REFINEMENT`).
3. Client displays the crisp lossless texture over/instead of the last 4:2:0 video frame until a newer video `frame_id` arrives, eliminating YUV 4:2:0 chroma blur on small text while keeping idle bandwidth near zero.

---

## 5. Input Plane (`stream_type = 0x02`)

After sending the 1-byte `0x02` header on a client-initiated bidirectional stream, the client writes compact binary input events sequentially:

| `event_type` | Total Bytes | Payload Layout (big-endian) |
|---|---|---|
| `0x01` MouseMove | 9 | `[u8 0x01][f32 x_norm][f32 y_norm]` (`0.0..=1.0`, normalized to stream window) |
| `0x02` MouseButton | 11 | `[u8 0x02][u8 button][u8 pressed][f32 x_norm][f32 y_norm]` (`button`: 1=Left, 2=Right, 3=Middle, 4=Back, 5=Forward) |
| `0x03` MouseScroll | 9 | `[u8 0x03][f32 dx][f32 dy]` |
| `0x04` KeyEvent | 4 | `[u8 0x04][u16 linux_evdev_code][u8 pressed]` (standard Linux `input-event-codes.h` keycode) |

Absolute normalized coordinates `(x_norm, y_norm)` allow cursor-free, non-capturing window interaction ideal for visual novels, strategy games, and desktop apps—as well as direct touch mapping on mobile clients (iOS/iPadOS/Android).
