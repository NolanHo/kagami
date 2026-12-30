# Kagami (鏡)

> A **headless, window-level, low-latency streaming engine** built for **visual novels, strategy games, FPS, and Linux desktop apps** — featuring a **Rust** background daemon (`host-rs`), a **native Swift** Apple client (`client-apple`, macOS / iOS-ready), isolated **Opus** audio, **64×64 Dirty-Tile Hybrid Lossless Coding**, **mini-GCC Adaptive Bitrate Control**, and **Reed-Solomon GF(2^8) FEC** over **IETF QUIC v1**.

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

## Why Kagami?

Existing streaming tools optimize for the wrong extremes:
- **Remote desktop tools (RustDesk / VNC)** prioritize compatibility over frame pacing, causing stutter on Wi-Fi.
- **Game streaming suites (Sunshine / Moonlight)** hijack physical monitors, require logging into a desktop session, trap the cursor, and stream exclusively in **YUV 4:2:0**, leaving small UI text in strategy games (4X / SLG) and visual novels noticeably soft.

**Kagami** flips the model:
1. **Truly Headless Background Daemon (`kagami-host`)**: Runs silently via `systemd --user` + linger with **0% GPU usage when idle**. Launching a game spins up an isolated headless Wayland compositor (`labwc` + XWayland) on your GPU render node with **live dynamic output resize (`wlr-randr`)** and a **dedicated zero-contention Wayland input thread** — no physical monitor wakeup, no desktop session required, no host speaker leakage.
2. **64×64 Dirty-Tile Hybrid Coding (v0.3)**: Consumes compositor `zwlr_screencopy` `Event::Damage` rectangles directly, hashes only dirty 64×64 tiles, and streams tight cropped lossless PNG patches (`rect_x, rect_y, rect_w, rect_h`) strictly for settled static UI/text regions while moving areas continue at 60 fps hardware VA-API video.
3. **Delay-Gradient Adaptive Bitrate Control (`mini-GCC`, v0.3)**: Client estimates inter-arrival one-way delay gradient + frame gaps and sends periodic `NetworkFeedback`; host runs a WebRTC-style AIMD overuse detector and live-updates VA-API hardware encoder bitrate in `PLAYING` state without restarting the pipeline.
4. **Systematic Reed-Solomon GF(2^8) FEC + RFC 9221 QUIC Datagrams (v0.3)**: Zero-dependency Cauchy-matrix `RS(k, m)` codec implemented identically in Rust (`host-rs/src/algo/fec.rs`) and Swift (`StreamCore/FecDecoder.swift`), complete with `0x20` datagram framing and a built-in Wi-Fi packet-loss benchmark (`kagami-host --bench-fec`).
5. **Isolated Per-Session Opus Audio (`0x11`)**: Routes only the launched app into a private PipeWire null-sink, encodes 48 kHz stereo 20 ms Opus (`inband-fec`), and decodes natively via Apple **AudioToolbox (`kAudioFormatOpus`)**.
6. **Dual Input Modes + Multi-Monitor Safe FPS Lock**:
   - **Free Mouse (default)**: Non-capturing normalized absolute pointer with 250 Hz zero-initial-latency motion coalescing and reliable >=22 ms click hold timing for VGUI/Wine menus.
   - **FPS Pointer Lock (`⌘G`)**: Relative mouse delta forwarding (`0x05`) with automatic host software cursor overlay (`SetCursorOverlay`) so in-game `Esc` pause menus still display a cursor seamlessly, plus native macOS **Full-Screen (`⌘F`)**.

---

## Repository Layout

```text
kagami/
├── .editorconfig                  # Google Rust (4sp/100col) & Swift (2sp/100col) rules
├── .github/workflows/ci.yml       # Automated Rust & Swift lint, format, build, and unit tests
├── CONTRIBUTING.md                # Google style guide & Metal GPU visual testing workflow
├── protocol/
│   └── SPEC.md                    # Language-agnostic kagami/1 (v0.3) QUIC wire specification
├── host-rs/                       # Rust headless streaming daemon (Linux, v0.3.0)
│   ├── rustfmt.toml               # Google Rust formatting configuration
│   ├── clippy.toml                # Strict clippy complexity thresholds
│   └── src/
│       ├── algo/
│       │   ├── tile_hybrid.rs     # 64×64 dirty-tile hybrid lossless patch coder
│       │   ├── gcc.rs             # Delay-gradient adaptive bitrate controller (mini-GCC)
│       │   └── fec.rs             # Systematic GF(2^8) Cauchy Reed-Solomon FEC + benchmark
│       ├── main.rs                # QUIC daemon, persistent video stream, RFC 9221 datagrams
│       ├── apps.rs                # Auto-discovery (~/galgame, Steam Big Picture, L4D2, Desktop)
│       ├── headless.rs            # Headless labwc + Event::Damage + dedicated Wayland input thread
│       ├── pipeline.rs            # Zero-CPU-swap RGBx -> GStreamer VA-API live-bitrate pipeline
│       ├── audio.rs               # Isolated PipeWire virtual sink + 48 kHz Opus encoder
│       ├── portal.rs              # Live KDE Plasma XDG Portal backend (restore_token)
│       ├── protocol.rs            # kagami/1 wire framing (control, input, video, audio)
│       ├── cert.rs                # Persistent ECDSA P-256 TLS identity + SHA-256 fingerprint
│       └── test_source.rs         # Built-in Visual Novel & Strategy Grid diagnostic generator
└── client-apple/                  # Pure SwiftPM Apple client (zero external dependencies)
    ├── .swift-format              # Google Swift Style Guide (2-space indent, 100 columns)
    ├── Sources/StreamCore/        # Platform-agnostic QUIC + VideoToolbox + AudioToolbox + RS-FEC
    ├── Sources/KagamiMac/         # Modular macOS SwiftUI console, Metal player & SmokeVerifier
    ├── Tests/StreamCoreTests/     # XCTest unit suite (wire headers, keycodes, GF(2^8) RS-FEC)
    └── scripts/bundle-mac-app.sh  # Builds & installs /Applications/Kagami.app with custom icon
```

---

## Quick Start (v0.3)

### 1. Build, Test & Run Host Daemon (`host-rs` on Linux)

Requirements: Rust toolchain, `labwc`, `wlr-randr`, `xkbcli`, `pipewire-pulse` (`pactl`), GStreamer (`gst-plugins-base`, `gst-plugins-good`, `gst-plugins-bad`, `gst-plugin-va`).

```bash
cd host-rs
cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test
cargo build --release
./target/release/kagami-host --bench-fec
./target/release/kagami-host --bind 0.0.0.0:48910 --codec hevc
```

### 2. Build, Test & Install Native macOS App (`client-apple` on macOS)

Requirements: macOS 14+ with Swift 6+ Command Line Tools (no full Xcode required).

```bash
cd client-apple
swift test
./scripts/bundle-mac-app.sh /Applications/Kagami.app
open /Applications/Kagami.app
```

Shortcuts inside the game window:
- **`⌘I`** — Toggle live telemetry HUD (FPS, Mbps, mini-GCC target, RTT, Decode ms)
- **`⌘F`** — Toggle native macOS Full-Screen mode
- **`⌘G`** — Toggle FPS Relative Pointer Lock (auto-enables host cursor overlay for `Esc` menus)
- **`⌘L`** — Toggle 64×64 Hybrid Lossless Text Sharpening live
- **`⇧⌘D`** — Stop remote session cleanly

---

## Algorithm Research Roadmap

- [x] **v0.1 (MVP)**: Decoupled `kagami/1` QUIC protocol, AMD VA-API H.264/HEVC hardware encode, Progressive Lossless PNG refinement, native Swift `StreamCore` (`NWProtocolQUIC` + `VideoToolbox` + `Metal`), live telemetry HUD.
- [x] **v0.2 (Headless Daemon & Audio)**: Background daemon with remote App Library launch/stop/detach, zero-monitor headless Wayland (`labwc` + `zwlr_screencopy` + virtual pointer/keyboard), isolated PipeWire → 48 kHz Opus audio (`0x11`) with native Apple `AudioToolbox` decoding, FPS Relative Mouse (`0x05` / `⌘G`), `/Applications/Kagami.app` installer.
- [x] **v0.3 (Compositor Damage, Dynamic Resize & Streaming Algorithms)**:
  - Direct compositor `zwlr_screencopy` `Event::Damage` ingestion, dedicated zero-contention Wayland input thread, zero-CPU-swap `RGBx → vapostproc`, and live `ResizeSession` via `wlr-randr` (keeping `labwc` as the rock-solid XWayland/Vulkan production compositor backend)
  - Optional RFC 9221 QUIC Datagram transport with systematic **Cauchy Reed-Solomon GF(2^8) FEC** (`0x20`) + `--bench-fec` Wi-Fi packet-loss benchmark (both Rust & Swift)
  - Live delay-gradient adaptive bitrate controller (**mini-GCC**) updating VA-API encoder bitrate in `PLAYING` state
  - **64×64 dirty-tile hybrid coding** (live hardware video for motion + cropped lossless PNG patch compositing for static UI/text)
  - Full Google Rust & Swift style compliance (`rustfmt`, `clippy -D warnings`, `swift format`, CI, unit tests, and `--verify-gui` Metal GPU pixel readback verifier)
- [ ] **v0.4 (Mobile)**: iOS / iPadOS app wrapping `StreamCore` with touch & controller input.

---

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
