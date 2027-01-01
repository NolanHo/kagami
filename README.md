# Kagami (鏡) — Native Cloud App Engine

> A **headless, window-level, ultra-low-latency Cloud App projection engine（原生云 App 引擎）** that projects Linux desktop apps, visual novels, strategy games, and 3D FPS titles directly onto your local Apple client as native windows — powered by a **Rust** background daemon (`host-rs`), a **native Swift** client (`client-apple`, macOS / iOS-ready), isolated **Opus** audio, **64×64 Dirty-Tile Hybrid Lossless Coding**, **mini-GCC Adaptive Bitrate Control**, and **Reed-Solomon GF(2^8) FEC** over **IETF QUIC v1**.

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

## Why Cloud Apps Instead of Traditional Streaming?

Existing remote tools optimize for the wrong extremes:
- **Remote desktop tools (RustDesk / VNC)** mirror an entire screen with low frame caps and software/RAM copies, causing visible stutter and blurry text on Wi-Fi.
- **Game streamers (Sunshine / Moonlight)** hijack physical monitors, require logging into a host desktop session, trap the cursor, and encode exclusively in **YUV 4:2:0**, leaving small UI text in visual novels, 4X/SLG strategy games, and productivity apps noticeably soft.

**Kagami** turns remote Linux apps and games into **first-class local Cloud Apps（云 App）**:
1. **Native Cloud App Lifecycle (`kagami-host`)**: Runs silently via `systemd --user` + linger with **0% GPU usage when idle**. Clicking any Cloud App in the macOS Console spins up an isolated headless Wayland compositor (`labwc -S` + XWayland) on the host GPU render node with live dynamic output resize (`wlr-randr`), dedicated zero-contention Wayland input thread, and **native auto-close** — clicking "Quit" inside the projected app immediately shuts down the remote sandbox (0% GPU) and closes the local macOS window automatically.
2. **Washi & Ink Native macOS Console + Auto-Hide Floating Control Dock**: Calm Japanese-minimalist macOS client featuring live cached desktop/app thumbnails, one-click **Window / Full-Screen Launch**, **single-cursor mode** for KDE desktops (zero double-cursor ghosting), **bidirectional macOS ↔ KDE Klipper clipboard sync** with native `⌘C/⌘V/⌘F/⌘S/⌘W/⌘T` → `Ctrl` mapping, silky trackpad & wheel scrolling, and exponential-backoff **auto-reconnect + sleep/wake recovery**.
3. **64×64 Dirty-Tile Hybrid Coding (v0.3)**: Consumes compositor `zwlr_screencopy` `Event::Damage` rectangles directly, hashes only dirty 64×64 tiles, and projects tight cropped lossless PNG patches (`rect_x, rect_y, rect_w, rect_h`) strictly for settled static UI/text regions while moving areas continue at 60 fps hardware VA-API video.
4. **Delay-Gradient Adaptive Bitrate Control (`mini-GCC`, v0.3)**: Client estimates inter-arrival one-way delay gradient + frame gaps and sends periodic `NetworkFeedback`; host runs a WebRTC-style AIMD overuse detector and live-updates VA-API hardware encoder bitrate in `PLAYING` state without restarting the pipeline.
5. **Systematic Reed-Solomon GF(2^8) FEC + RFC 9221 QUIC Datagrams (v0.3)**: Zero-dependency Cauchy-matrix `RS(k, m)` codec implemented identically in Rust (`host-rs/src/algo/fec.rs`) and Swift (`StreamCore/FecDecoder.swift`), complete with `0x20` datagram framing and a built-in Wi-Fi packet-loss benchmark (`kagami-host --bench-fec`).
6. **Isolated Per-App Opus Audio (`0x11`)**: Routes the projected Cloud App (and any child apps launched inside an independent desktop) into a private stereo PipeWire null-sink, encodes 48 kHz 20 ms Opus (`inband-fec`), and decodes natively via Apple **AudioToolbox (`kAudioFormatOpus`)** with automatic audio device switch recovery.
7. **Independent Input Lock & Telemetry HUD**:
   - **Free Mouse (default)**: Non-capturing normalized absolute pointer with 250 Hz zero-initial-latency motion coalescing and reliable >=22 ms click hold timing.
   - **FPS Pointer Lock (`⌘G` / `⌃⌘G`)**: Relative mouse delta forwarding (`0x05`) with automatic host software cursor overlay (`SetCursorOverlay`), fully decoupled from the click-through **Telemetry HUD (`⌘I` / `⌃⌘I`)** so you can monitor FPS, RTT, Mbps, and mini-GCC live while playing FPS games.

---

## Repository Layout

```text
kagami/
├── .editorconfig                  # Google Rust (4sp/100col) & Swift (2sp/100col) rules
├── .github/workflows/ci.yml       # Automated Rust & Swift lint, format, build, and unit tests
├── CONTRIBUTING.md                # Google style guide & Metal GPU visual testing workflow
├── protocol/
│   └── SPEC.md                    # Language-agnostic kagami/1 (v0.3) QUIC wire specification
├── host-rs/                       # Rust headless Cloud App daemon (Linux, v0.3.0)
│   ├── rustfmt.toml               # Google Rust formatting configuration
│   ├── clippy.toml                # Strict clippy complexity thresholds
│   └── src/
│       ├── algo/
│       │   ├── tile_hybrid.rs     # 64×64 dirty-tile hybrid lossless patch coder
│       │   ├── gcc.rs             # Delay-gradient adaptive bitrate controller (mini-GCC)
│       │   └── fec.rs             # Systematic GF(2^8) Cauchy Reed-Solomon FEC + benchmark
│       ├── main.rs                # QUIC daemon, IDR keyframe cache, native exit watcher
│       ├── apps.rs                # Auto-discovery (~/galgame, Steam Big Picture, L4D2, Desktop)
│       ├── clipboard.rs           # Pure-Rust KDE Klipper D-Bus / Wayland clipboard bridge
│       ├── headless.rs            # Headless labwc (-S auto-exit) + Event::Damage + input thread
│       ├── pipeline.rs            # Zero-CPU-swap RGBx -> GStreamer VA-API live-bitrate pipeline
│       ├── audio.rs               # Isolated PipeWire stereo sink + system monitor Opus encoder
│       ├── portal.rs              # Live KDE Plasma XDG Portal backend (HiDPI logical coords)
│       ├── protocol.rs            # kagami/1 wire framing (control, input, video, audio, clipboard)
│       ├── cert.rs                # Persistent ECDSA P-256 TLS identity + SHA-256 fingerprint
│       └── test_source.rs         # Built-in Visual Novel & Strategy Grid diagnostic generator
└── client-apple/                  # Pure SwiftPM Apple Cloud App client (zero external deps)
    ├── .swift-format              # Google Swift Style Guide (2-space indent, 100 columns)
    ├── Sources/StreamCore/        # Platform-agnostic QUIC + VideoToolbox + AudioToolbox + RS-FEC
    ├── Sources/KagamiMac/         # Washi & Ink macOS Console, PreviewStore, Floating Dock, Metal
    ├── Tests/StreamCoreTests/     # Swift Testing unit suite (headers, JSON, keycodes, RS-FEC)
    └── scripts/bundle-mac-app.sh  # Builds & installs /Applications/Kagami.app with Washi icon
```

---

## Quick Start (v0.3)

### 1. Build, Test & Run Cloud App Host Daemon (`host-rs` on Linux)

Requirements: Rust toolchain, `labwc`, `wlr-randr`, `xkbcli`, `pipewire-pulse` (`pactl`), GStreamer (`gst-plugins-base`, `gst-plugins-good`, `gst-plugins-bad`, `gst-plugin-va`).

```bash
cd host-rs
cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test
cargo build --release
./target/release/kagami-host --bench-fec
./target/release/kagami-host --bind 0.0.0.0:48910 --codec hevc
```

### 2. Build, Test & Install Native macOS Cloud App Client (`client-apple` on macOS)

Requirements: macOS 14+ with Swift 6+ Command Line Tools (no full Xcode required).

```bash
cd client-apple
swift format lint --strict --configuration .swift-format --recursive Sources Tests Package.swift
swift test
./scripts/bundle-mac-app.sh /Applications/Kagami.app
open /Applications/Kagami.app
```

Shortcuts inside a Cloud App window:
- **Top-center hover** — Reveal sleek auto-hide Floating Control Dock (Full-Screen, Fit/Fill, Single Cursor, Lossless, Mute, FPS Lock, Refresh, Pin, Detach)
- **`⌃⌘F`** — Toggle native macOS Full-Screen Space (also via green traffic-light button or Dock)
- **`⌘0`** — Toggle Aspect-Fit vs Fill-Screen
- **`⌘I` / `⌃⌘I`** — Toggle live Telemetry HUD (works independently during FPS pointer lock as a click-through corner readout)
- **`⌘G` / `⌃⌘G`** — Toggle FPS Relative Pointer Lock
- **`⌘C / ⌘V / ⌘F / ⌘S / ⌘W / ⌘T`** — Seamless macOS → Linux `Ctrl+...` mapping + bidirectional clipboard sync in desktop sessions
- **`⌥⌘R` / `⇧⌘R`** — Refresh keyframe / Reconnect host
- **`⇧⌘D`** — Stop remote Cloud App cleanly

---

## Roadmap

- [x] **v0.1 (MVP)**: Decoupled `kagami/1` QUIC protocol, AMD VA-API H.264/HEVC hardware encode, Progressive Lossless PNG refinement, native Swift `StreamCore` (`NWProtocolQUIC` + `VideoToolbox` + `Metal`), live telemetry HUD.
- [x] **v0.2 (Headless Cloud App Daemon & Audio)**: Background daemon with remote App Library launch/stop/detach, zero-monitor headless Wayland (`labwc` + `zwlr_screencopy` + virtual pointer/keyboard), isolated PipeWire → 48 kHz Opus audio (`0x11`) with native Apple `AudioToolbox` decoding, FPS Relative Mouse (`0x05`), `/Applications/Kagami.app` installer.
- [x] **v0.3 (Native Cloud App Experience & Adaptive Transport Algorithms)**:
  - Direct compositor `zwlr_screencopy` `Event::Damage` ingestion, dedicated Wayland input thread, zero-CPU-swap `RGBx → vapostproc`, live `ResizeSession` via `wlr-randr`, and native app-exit auto-close (`labwc -S` → `SessionStopped(app_exited)`)
  - Optional RFC 9221 QUIC Datagram transport with systematic **Cauchy Reed-Solomon GF(2^8) FEC** (`0x20`) + `--bench-fec` Wi-Fi packet-loss benchmark (both Rust & Swift)
  - Live delay-gradient adaptive bitrate controller (**mini-GCC**) updating VA-API encoder bitrate in `PLAYING` state
  - **64×64 dirty-tile hybrid coding** (live hardware video for motion + cropped lossless PNG patch compositing for static UI/text)
  - Washi & Ink native macOS Cloud App Console with live desktop thumbnails, top-center auto-hide Floating Control Dock, KDE single-cursor mode, bidirectional clipboard sync, auto-reconnect, and decoupled click-through FPS telemetry HUD
  - Full Google Rust & Swift style compliance (`rustfmt`, `clippy -D warnings`, `swift format lint --strict`, CI, unit tests, and `--verify-gui` Metal GPU pixel readback verifier)
- [ ] **v0.4 (Mobile Cloud Apps)**: iOS / iPadOS app wrapping `StreamCore` with touch & controller input.

---

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
