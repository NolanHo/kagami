# Kagami Wire Protocol Specification (`kagami/1`, v0.2)

`kagami/1` is a language-agnostic, low-latency, window-centric streaming protocol built on **IETF QUIC v1 (RFC 9000)** with **TLS 1.3**.

It is strictly decoupled from any host or client implementation so that Linux/Windows hosts and macOS/iOS/iPadOS/Android/Web clients can interoperate cleanly.

---

## 1. Transport & Security

- **Transport**: IETF QUIC v1 over UDP (default port `48910`).
- **ALPN**: `"kagami/1"`.
- **TLS 1.3 Authentication**:
  - Host generates a persistent self-signed ECDSA P-256 certificate (`cert.der`, `key.der`) and prints its uppercase hex **SHA-256 fingerprint**.
  - Clients verify the peer certificate against the pinned SHA-256 fingerprint (or explicitly allow LAN TOFU mode).

---

## 2. Stream Multiplexing Model

Every QUIC stream starts with a **1-byte `stream_type`** discriminator:

| `stream_type` | Direction | QUIC Stream Kind | Purpose |
|---|---|---|---|
| `0x01` | Client-initiated | Bidirectional | **Control Plane** (handshake, app catalog, remote launch/stop, PLI keyframe, RTT ping/pong, settings) |
| `0x02` | Client-initiated | Bidirectional | **Input Plane** (reliable ordered absolute pointer, FPS relative pointer, clicks, scroll, keyboard) |
| `0x10` | Host-initiated | Unidirectional | **Video / Refinement Frame** (one QUIC uni-stream per frame — zero cross-frame HOL blocking) |
| `0x11` | Host-initiated | Unidirectional | **Audio Stream** (continuous Opus packets for the launched session) |

---

## 3. Control Plane (`stream_type = 0x01`)

After sending the 1-byte `0x01` header, both peers exchange length-prefixed UTF-8 JSON messages:

```text
+-------------------+-----------------------------+
| length (u32_be)   | UTF-8 JSON payload (N bytes)|
+-------------------+-----------------------------+
```

Maximum control message size: `1 MiB`.

### 3.1 Handshake & App Catalog

**Client → Host (`Hello`)**
```json
{
  "type": "hello",
  "protocol_version": 1,
  "client_name": "kagami-macos",
  "supported_codecs": ["h264", "hevc"],
  "supports_lossless_patch": true,
  "supports_audio_opus": true,
  "preferred_fps": 60
}
```

**Host → Client (`Welcome`)**
```json
{
  "type": "welcome",
  "protocol_version": 1,
  "host_name": "nolan-arch",
  "encoder_name": "vaapi-hevc",
  "headless_capable": true,
  "apps": [
    {
      "id": "amatsutsumi",
      "name": "Amatsutsumi (天津罪 英文版)",
      "category": "Galgame",
      "description": "Visual Novel (Wine / CMVS)",
      "default_width": 1280,
      "default_height": 720
    }
  ],
  "active_session": null
}
```

### 3.2 Remote Session Lifecycle (Daemon Mode)

- **Query Apps / Running Session (Client → Host)**:
  ```json
  {"type": "list_apps"}
  ```
- **Launch or Attach App (Client → Host)**:
  ```json
  {
    "type": "launch_app",
    "app_id": "amatsutsumi",
    "width": 1280,
    "height": 720,
    "fps": 60,
    "codec": "hevc",
    "audio": true
  }
  ```
- **Host Confirmation (`SessionStarted`)**:
  ```json
  {
    "type": "session_started",
    "session_id": "sess-1",
    "app_id": "amatsutsumi",
    "window_title": "Amatsutsumi (天津罪 英文版)",
    "width": 1280,
    "height": 720,
    "codec": "hevc",
    "fps": 60,
    "audio_enabled": true,
    "lossless_refinement": true,
    "encoder_name": "vaapi-hevc"
  }
  ```
- **Stop Remote App (`StopSession`, Client → Host)** / **Detach Keeping Background App Alive (`DetachSession`, Client → Host)**:
  ```json
  {"type": "stop_session"}
  ```
  ```json
  {"type": "detach_session"}
  ```
- **Host Session Notifications**:
  ```json
  {"type": "session_stopped", "reason": "stopped_by_client"}
  ```
  ```json
  {"type": "session_error", "message": "..."}
  ```

### 3.3 Streaming Control & Telemetry

- **Keyframe / PLI Request**: `{"type": "request_keyframe", "reason": "decode_miss"}`
- **Toggle Progressive Lossless Sharpening**: `{"type": "set_lossless_refinement", "enabled": true}`
- **RTT Ping / Pong**:
  - `{"type": "ping", "client_ts_us": 1735530000123456}`
  - `{"type": "pong", "client_ts_us": 1735530000123456, "host_ts_us": 987654321}`

---

## 4. Video & Lossless Refinement Plane (`stream_type = 0x10`)

Each video frame or progressive lossless sharpening frame is sent on its own Host-initiated unidirectional QUIC stream with a **40-byte big-endian binary header**:

```text
Offset  Size  Type     Field
------  ----  -------  -----------------------------------------------------
0       1     u8       stream_type = 0x10
1       1     u8       frame_kind:
                         0 = H264_ANNEXB (Annex-B NAL units; SPS+PPS on IDR)
                         1 = HEVC_ANNEXB (Annex-B NAL units; VPS+SPS+PPS on IDR)
                         2 = LOSSLESS_PNG (pixel-perfect lossless PNG refinement)
2       1     u8       flags:
                         bit 0 (0x01) = KEYFRAME (IDR / independent frame)
                         bit 1 (0x02) = FULL_FRAME
                         bit 2 (0x04) = STILL_REFINEMENT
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

---

## 5. Audio Plane (`stream_type = 0x11`)

Host opens one unidirectional QUIC stream per active audio session:

**Stream Header (8 bytes, big-endian)**:
```text
Offset  Size  Type     Field
------  ----  -------  -----------------------------------------------------
0       1     u8       stream_type = 0x11
1       4     u32_be   sample_rate (default 48000)
5       1     u8       channels (default 2)
6       2     u16_be   frame_duration_ms (default 20)
```

**Repeating Opus Packets**:
```text
Offset  Size  Type     Field
------  ----  -------  -----------------------------------------------------
0       8     u64_be   pts_us (host monotonic timestamp)
8       2     u16_be   opus_len (N bytes)
10      N     bytes    raw Opus packet
```

---

## 6. Input Plane (`stream_type = 0x02`)

After sending the 1-byte `0x02` header on a client-initiated bidirectional stream, the client writes compact binary input events sequentially:

| `event_type` | Total Bytes | Payload Layout (big-endian) |
|---|---|---|
| `0x01` MouseMove (Absolute) | 9 | `[u8 0x01][f32 x_norm][f32 y_norm]` (`0.0..=1.0`, non-capturing pointer for VN/SLG/desktop) |
| `0x02` MouseButton | 11 | `[u8 0x02][u8 button][u8 pressed][f32 x_norm][f32 y_norm]` (`button`: 1=Left, 2=Right, 3=Middle, 4=Back, 5=Forward; negative `x_norm` skips cursor warp for FPS relative clicks) |
| `0x03` MouseScroll | 9 | `[u8 0x03][f32 dx][f32 dy]` |
| `0x04` KeyEvent | 4 | `[u8 0x04][u16 linux_evdev_code][u8 pressed]` (standard Linux `input-event-codes.h`) |
| `0x05` MouseMoveRelative (FPS) | 9 | `[u8 0x05][f32 dx][f32 dy]` (relative pointer delta for 3D / FPS games such as Left 4 Dead 2) |
