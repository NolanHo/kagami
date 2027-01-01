# Kagami Wire Protocol Specification (`kagami/1`)

`kagami/1` is a language-agnostic, ultra-low-latency **Cloud App projection protocol** built on **IETF QUIC v1 (RFC 9000)** with **TLS 1.3** and optional **QUIC Datagrams (RFC 9221)**.

It is strictly decoupled from any host or client implementation so that Linux/Windows hosts can project remote desktop and game apps natively onto macOS/iOS/iPadOS/Android/Web clients.

---

## 1. Transport & Security

- **Transport**: IETF QUIC v1 over UDP (default port `48910`).
- **ALPN**: `"kagami/1"`.
- **TLS 1.3 Authentication**:
  - Host generates a persistent self-signed ECDSA P-256 certificate (`cert.der`, `key.der`) and prints its uppercase hex **SHA-256 fingerprint**.
  - Clients verify the peer certificate against the pinned SHA-256 fingerprint (or explicitly allow LAN TOFU mode).

---

## 2. Stream & Datagram Multiplexing Model

Every QUIC stream or datagram starts with a **1-byte discriminator**:

| Discriminator | Direction | QUIC Transport | Purpose |
|---|---|---|---|
| `0x01` | Client-initiated | Bidirectional Stream (Priority 10) | **Control Plane** (handshake, app catalog, remote launch/stop/resize, PLI, RTT ping/pong, mini-GCC feedback, cursor overlay) |
| `0x02` | Client-initiated | Bidirectional Stream (Priority 10) | **Input Plane** (absolute pointer, FPS relative pointer, clicks, scroll, keyboard) |
| `0x10` | Host-initiated | Persistent Unidirectional Stream (Priority 0) | **Video & 64×64 Hybrid Refinement Plane** (strictly ordered video frames + inline cropped lossless PNG patches; rotated only on congestion lag) |
| `0x11` | Host-initiated | Persistent Unidirectional Stream | **Audio Plane** (continuous 48 kHz stereo 20 ms Opus packets) |
| `0x20` | Host-initiated | QUIC Datagram (RFC 9221, optional) | **Reed-Solomon GF(2^8) FEC Video Shard** (zero-RTT erasure recovery for lossy Wi-Fi) |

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
      "id": "l4d2",
      "name": "Left 4 Dead 2",
      "category": "FPS",
      "description": "...",
      "default_width": 1600,
      "default_height": 900
    }
  ],
  "active_session": null
}
```

### 3.2 Remote Session Lifecycle

- **Query Apps / Running Session (Client → Host)**: `{"type": "list_apps"}`
- **Launch or Attach App (Client → Host)**:
  ```json
  {"type": "launch_app", "app_id": "l4d2", "width": 1600, "height": 900, "fps": 60, "codec": "hevc", "audio": true}
  ```
- **Live Dynamic Resize with Retina Scale (Client → Host)**:
  ```json
  {"type": "resize_session", "width": 3024, "height": 1964, "scale": 2.0}
  ```
- **Rootless Multi-Window Lifecycle (Host → Client)**: `window_opened`, `window_updated`, `window_closed` (`window_id`, `title`, `app_id`, `x`, `y`, `width`, `height`)
- **Rootless Multi-Window Control (Client → Host)**: `resize_window`, `close_window`, `focus_window`
- **Zero-Latency Cursor Shape Sync (Host → Client)**: `cursor_shape` (`visible`, `hash`, `named`, `width`, `height`, `hotspot_x`, `hotspot_y`, `rgba_base64`)
- **Stop / Detach (Client → Host)**: `{"type": "stop_session"}` / `{"type": "detach_session"}`
- **Host Notifications**: `session_started`, `session_stopped`, `session_error`

### 3.3 Streaming Control, mini-GCC, Clipboard & Cursor Overlay

- **Bidirectional Clipboard Sync (Client ↔ Host)**: `{"type": "clipboard_sync", "text": "..."}`
- **Keyframe / PLI Request**: `{"type": "request_keyframe", "reason": "decode_miss"}`
- **Toggle 64×64 Hybrid Lossless Sharpening**: `{"type": "set_lossless_refinement", "enabled": true}`
- **Toggle Host Software Cursor Overlay (for FPS lock menus)**: `{"type": "set_cursor_overlay", "visible": true}`
- **Toggle Optional QUIC Datagram + RS-FEC Mode**:
  ```json
  {"type": "set_transport_mode", "use_datagram_fec": true, "fec_overhead_pct": 15}
  ```
- **Client Network & VSync PLL Feedback (Client → Host, ~200 ms)**:
  ```json
  {"type": "network_feedback", "rtt_ms": 3.5, "delay_gradient_ms": 0.2, "packet_loss_pct": 0.0, "mean_burst_len": 1.0, "recv_fps": 60.0, "vsync_phase_error_ms": 2.0, "display_hz": 120.0}
  ```
- **Host mini-GCC Rate Update (Host → Client)**:
  ```json
  {"type": "rate_update", "target_bitrate_kbps": 16800, "congestion_state": "normal", "fec_overhead_pct": 0}
  ```
- **RTT Ping / Pong**:
  - `{"type": "ping", "client_ts_us": 1735530000123456}`
  - `{"type": "pong", "client_ts_us": 1735530000123456, "host_ts_us": 987654321}`

---

## 4. Video & 64×64 Hybrid Lossless Plane (`stream_type = 0x10`)

Frames are streamed sequentially on a persistent Host-initiated unidirectional QUIC stream with a **40-byte big-endian binary header**:

```text
Offset  Size  Type     Field
------  ----  -------  -----------------------------------------------------
0       1     u8       stream_type = 0x10
1       1     u8       frame_kind:
                         0 = H264_ANNEXB (Annex-B NAL units; SPS+PPS on IDR)
                         1 = HEVC_ANNEXB (Annex-B NAL units; VPS+SPS+PPS on IDR)
                         2 = LOSSLESS_PNG (full-frame or cropped 64×64 hybrid tile patch)
                         3 = AV1_OBU (AV1 OBU temporal unit; Sequence Header on keyframe)
                         4 = ST444_CHROMA (Selective 4:4:4 QOI-CbCr chroma tiles for Metal fusion)
2       1     u8       flags:
                         bit 0 (0x01) = KEYFRAME (IDR / independent frame)
                         bit 1 (0x02) = FULL_FRAME (clear for cropped partial tile patch)
                         bit 2 (0x04) = STILL_REFINEMENT
                         bit 3 (0x08) = TEMPORAL_DISPOSABLE (SVC T2 non-reference frame)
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

When `frame_kind == 2` and `FLAG_FULL_FRAME` is clear, clients composite the decoded lossless PNG at `(rect_x, rect_y, rect_w, rect_h)` over the current video framebuffer.

### 4.1 Scroll-Aware ST-444 Chroma Payload (`frame_kind == 4`)

When `frame_kind == 4` (`ST444_CHROMA`), the payload carries a compact header followed by `tile_count` QOI-compressed BT.709 `(Cb, Cr)` tiles:

```text
Offset  Size  Type     Field
------  ----  -------  -----------------------------------------------------
0       2     u16_be   tile_count (number of encoded 64×64 chroma tiles)
2       1     u8       flags:
                         bit 0 (0x01) = RESET_MASK (clear client 4:4:4 mask before upload)
                         bit 1 (0x02) = HAS_SCROLL_DY (6-byte header with i16_be scroll_dy)
3       1     u8       reserved = 0
[4]     [2]   i16_be   scroll_dy (present iff HAS_SCROLL_DY; positive = shift VRAM chroma up)
```

Each tile entry consists of `[u16 x][u16 y][u16 w][u16 h][u32 encoded_len][QOI-CbCr bytes]` using 4 opcodes (`00xxxxxx` RUN 1..64, `01xxxxxx` 64-slot INDEX, `10xxxyyy` 3-bit signed DIFF, `0xFE Cb Cr` LITERAL). Clients first shift persistent chroma and mask textures vertically by `scroll_dy` on the GPU (`MTLBlitCommandEncoder`), then upload only newly exposed edge tiles.

---

## 5. Optional QUIC Datagram FEC Shard (`0x20`)

When `use_datagram_fec` is enabled, each serialized `[40-byte video header || payload]` frame is split into `data_shards` (`k`) systematic shards plus `parity_shards` (`m`) Cauchy Reed-Solomon parity shards over `GF(2^8)` (`0x11d`):

```text
Offset  Size  Type     Field
------  ----  -------  -----------------------------------------------------
0       1     u8       datagram_type = 0x20
1       8     u64_be   frame_id
9       2     u16_be   shard_idx (0..k-1 data, k..k+m-1 parity)
11      2     u16_be   data_shards (k, 1..200)
13      2     u16_be   parity_shards (m, k+m <= 255)
15      4     u32_be   frame_len (original unpadded byte length)
19      M     bytes    shard payload bytes
```

Any `k` received shards reconstruct the exact original frame bytes with zero retransmission RTT.

---

## 6. Audio Plane (`stream_type = 0x11`)

Host opens one persistent unidirectional QUIC stream per active audio session:

**Stream Header (8 bytes, big-endian)**:
`[u8 0x11][u32_be sample_rate][u8 channels][u16_be frame_duration_ms]`

**Repeating Opus Packets**:
`[u64_be pts_us][u16_be opus_len][raw Opus bytes]`

---

## 7. Input Plane (`stream_type = 0x02`)

After sending the 1-byte `0x02` header on a client-initiated bidirectional stream, the client writes compact binary input events sequentially:

| `event_type` | Total Bytes | Payload Layout (big-endian) |
|---|---|---|
| `0x01` MouseMove (Absolute) | 9 | `[u8 0x01][f32 x_norm][f32 y_norm]` (`0.0..=1.0`, non-capturing pointer) |
| `0x02` MouseButton | 11 | `[u8 0x02][u8 button][u8 pressed][f32 x_norm][f32 y_norm]` (`x_norm < 0` skips warp for FPS clicks) |
| `0x03` MouseScroll | 9 | `[u8 0x03][f32 dx][f32 dy]` |
| `0x04` KeyEvent | 4 | `[u8 0x04][u16 linux_evdev_code][u8 pressed]` (`linux/input-event-codes.h`) |
| `0x05` MouseMoveRelative (FPS) | 9 | `[u8 0x05][f32 dx][f32 dy]` (relative pointer delta for 3D / FPS games) |
