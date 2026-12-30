# Kagami (鏡)

> A window-level, low-latency streaming engine built for **visual novels, strategy games, and crisp desktop apps** — featuring a **Rust** host, a **native Swift** Apple client (macOS / iOS-ready), and a decoupled **QUIC** protocol with **Progressive Lossless Text Sharpening**.

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

## Why Kagami?

Existing streaming tools optimize for the wrong extremes:
- **Remote desktop tools (RustDesk / VNC)** prioritize broad compatibility over frame pacing, causing noticeable stutter on Wi-Fi.
- **Game streaming suites (Sunshine / Moonlight)** hijack full-screen displays, trap the mouse cursor, and encode exclusively in **YUV 4:2:0**, leaving small UI text in strategy games (4X / SLG) and visual novels noticeably soft.

**Kagami** takes a different approach tailored to text-heavy games and single-window workflows:
1. **Single-Window Native Feel**: Stream just one window from Linux Wayland (via XDG ScreenCast + RemoteDesktop Portal & PipeWire) into a sleek, borderless native macOS window — no cursor lock, seamlessly move your mouse in and out to look up vocabulary or check messages.
2. **Hardware Video + Progressive Lossless Text Sharpening**: During motion, encode at 60 fps on AMD/Intel VA-API (H.264 / HEVC) and decode in Apple VideoToolbox + Metal. The moment a frame settles (~180 ms), Kagami automatically emits a **pixel-perfect lossless PNG refinement frame** — eliminating 4:2:0 chroma blur on fine text while dropping idle bandwidth near zero.
3. **Cleanly Decoupled C/S over IETF QUIC v1**: A single language-agnostic wire spec ([`protocol/SPEC.md`](protocol/SPEC.md)) bridges `quinn` (Rust) and `Network.framework` (Apple Swift) with zero FFI glue — making future **iOS / iPadOS / Android** clients straightforward.
4. **Built-in Algorithm Lab HUD**: Real-time overlay displaying encode time, decode time, RTT, bitrate, FPS, and frame mode (`H264` / `HEVC` / `LOSSLESS`), with live toggles for A/B testing streaming algorithms.

---

## Repository Layout

```text
kagami/
├── protocol/
│   └── SPEC.md          # Language-agnostic kagami/1 QUIC wire specification
├── host-rs/             # Rust streaming host (Linux Wayland Portal + PipeWire + VA-API + QUIC)
└── client-apple/        # Pure SwiftPM Apple client
    ├── Sources/StreamCore/  # Platform-agnostic QUIC + VideoToolbox + Metal core (macOS & iOS ready)
    └── Sources/KagamiMac/   # Minimalist native macOS SwiftUI + Metal window app
```

---

## Architecture

```text
┌─────────────────── Linux Host (host-rs) ───────────────────┐
│  Wayland Window (XDG Portal + PipeWire)  /  Test Pattern   │
│         │                                   │              │
│   [VA-API Hardware Enc]          [Stillness Hash + PNG]    │
│         └──────────────┬────────────────────┘              │
│                IETF QUIC v1 (quinn)                        │
└────────────────────────┼───────────────────────────────────┘
                         │  UDP (1 port, TLS 1.3)
                         │  • 0x01 Control (JSON, Bi-Stream)
                         │  • 0x02 Input   (Binary, Bi-Stream)
                         │  • 0x10 Video / Lossless (Uni-Stream / frame)
┌────────────────────────┼───────────────────────────────────┐
│           Apple Client (client-apple / Swift)              │
│   Network.framework (NWProtocolQUIC) ──▶ StreamCore        │
│         ├── VideoToolbox HW Decode ──┐                     │
│         └── Lossless PNG Overlay ────┴──▶ Metal View       │
│   Absolute Pointer / Keyboard ──────────▶ Input Stream     │
└────────────────────────────────────────────────────────────┘
```

---

## Quick Start (Prototype MVP)

### 1. Build & Run Host (`host-rs` on Linux)

Requirements: Rust toolchain, GStreamer 1.x (`gst-plugin-pipewire`, `gst-plugins-good`, `gst-plugins-bad` for VA-API).

```bash
cd host-rs
cargo build --release

# Mode A: Built-in animated Visual Novel / Strategy test pattern (zero GUI needed)
./target/release/kagami-host --source test --bind 0.0.0.0:48910 --codec h264

# Mode B: Capture a single Linux Wayland window (opens native KDE/GNOME Portal picker)
./target/release/kagami-host --source portal --bind 0.0.0.0:48910 --codec h264
```

### 2. Build & Run Client (`client-apple` on macOS)

Requirements: macOS with Apple Silicon / Intel & Swift 6+ Command Line Tools (no full Xcode required).

```bash
cd client-apple
swift build -c release
.build/release/KagamiMac --host 192.168.5.11 --port 48910
```

Press **`⌘H`** inside the Kagami window to toggle the live telemetry HUD, and **`⌘L`** to toggle Progressive Lossless Text Sharpening live.

---

## Algorithm Research Roadmap

- [x] **Phase 1 (MVP)**: Decoupled `kagami/1` QUIC protocol, PipeWire single-window capture + RemoteDesktop absolute input, VA-API H.264/HEVC hardware encode, stillness-triggered **Progressive Lossless PNG Refinement**, native Swift `StreamCore` (`NWProtocolQUIC` + `VideoToolbox` + `Metal`), live telemetry HUD.
- [ ] **Phase 2A (Audio)**: PipeWire per-application audio capture + low-latency Opus stream (`stream_type = 0x11`) with A/V clock sync.
- [ ] **Phase 2B (Wi-Fi Resilience)**: Optional QUIC Datagram transport with **Reed-Solomon FEC** + NACK benchmark mode.
- [ ] **Phase 2C (Congestion Control)**: Delay-gradient adaptive bitrate controller (**mini-GCC**) dynamically driving VA-API target bitrate.
- [ ] **Phase 2D (Hybrid Tile Coding)**: 64×64 dirty-tile classification (lossy video for motion regions + lossless patch for static UI/text regions).
- [ ] **Phase 3 (Mobile)**: iOS / iPadOS app wrapping `StreamCore` with touch-to-pointer & gesture input.

---

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
