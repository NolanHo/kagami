# Kagami (鏡)

> A **headless, window-level, low-latency streaming engine** built for **visual novels, strategy games, and FPS/desktop apps** — featuring a **Rust** background daemon, a **native Swift** Apple client (macOS / iOS-ready), isolated **Opus** audio, and **Progressive Lossless Text Sharpening** over **IETF QUIC v1**.

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

## Why Kagami?

Existing streaming tools optimize for the wrong extremes:
- **Remote desktop tools (RustDesk / VNC)** prioritize broad compatibility over frame pacing, causing stutter on Wi-Fi.
- **Game streaming suites (Sunshine / Moonlight)** hijack physical monitors, require logging into a desktop session, trap the cursor, and stream exclusively in **YUV 4:2:0**, leaving small UI text in strategy games (4X / SLG) and visual novels noticeably soft.

**Kagami** flips the model:
1. **Truly Headless Background Daemon (`kagami-host`)**: Runs silently in the background (`systemd --user` + linger) with **0% GPU usage when idle**. When you click a game in the client, Kagami spins up an isolated headless Wayland compositor (`labwc` + XWayland on your GPU render node) — **no desktop environment required, no physical monitor wakeup, no portal approval popups, no sound leaking from host speakers**.
2. **Client-Driven Game Library**: Open `Kagami.app` on macOS, browse your auto-discovered games, pick resolution/codec (`HEVC` / `H.264`), and click **Launch** — or **Detach** to keep a game running in the background and resume seamlessly later.
3. **Hardware Video + Progressive Lossless Text Sharpening**: During motion, encode on AMD/Intel **VA-API** (H.264 / HEVC) driven by compositor-level `zwlr_screencopy` damage notifications and decode natively in **Apple VideoToolbox + Metal**. When a frame settles (~180 ms), Kagami automatically sends a **pixel-perfect lossless PNG refinement frame** — eliminating 4:2:0 chroma blur on fine text while dropping idle bandwidth near zero.
4. **Isolated Per-Session Opus Audio (`0x11`)**: Routes only the launched game into a private PipeWire virtual sink, encodes 48 kHz stereo 20 ms Opus (`inband-fec`), and decodes natively via Apple **AudioToolbox (`kAudioFormatOpus`)** with zero third-party C libraries.
5. **Dual Input Modes (Visual Novel / Strategy + FPS)**:
   - **Free Mouse (default)**: Non-capturing normalized absolute pointer — smoothly slide your cursor in and out of the macOS window to look up vocabulary or reply to messages.
   - **FPS Pointer Lock (`⌘G`)**: Relative mouse delta forwarding (`0x05`) for 3D / FPS games (e.g., Left 4 Dead 2).
6. **Decoupled C/S over IETF QUIC v1**: A single language-agnostic wire spec ([`protocol/SPEC.md`](protocol/SPEC.md)) connects `quinn` (Rust) and `Network.framework` (Apple Swift) with zero FFI glue — ready for **iOS / iPadOS / Android** clients.

---

## Repository Layout

```text
kagami/
├── protocol/
│   └── SPEC.md              # Language-agnostic kagami/1 QUIC wire specification
├── host-rs/                 # Rust headless streaming daemon (Linux)
│   └── src/
│       ├── main.rs          # QUIC daemon, session manager, control/input/video/audio router
│       ├── apps.rs          # App catalog (~/.config/kagami/apps.toml + ~/galgame auto-discovery)
│       ├── headless.rs      # Headless labwc + pure-Rust zwlr_screencopy + virtual pointer/keyboard
│       ├── pipeline.rs      # GStreamer VA-API H.264/HEVC encoder + PLI ForceKeyUnit
│       ├── audio.rs         # Isolated PipeWire virtual sink + 48kHz Opus encoder
│       ├── refiner.rs       # Stillness detector + fast Progressive Lossless PNG refiner
│       ├── protocol.rs      # kagami/1 wire framing (control, input, video, audio)
│       ├── cert.rs          # Persistent ECDSA P-256 TLS identity + SHA-256 fingerprint
│       └── test_source.rs   # Built-in animated Visual Novel & Strategy Grid diagnostic scene
└── client-apple/            # Pure SwiftPM Apple client (zero external dependencies)
    ├── Sources/StreamCore/  # Platform-agnostic QUIC + VideoToolbox + AudioToolbox Opus core (macOS & iOS)
    ├── Sources/KagamiMac/   # Native macOS SwiftUI Game Library + Metal player + FPS Pointer Lock
    └── scripts/bundle-mac-app.sh  # Builds & installs /Applications/Kagami.app with custom icon
```

---

## Quick Start (v0.2)

### 1. Build & Run Host Daemon (`host-rs` on Linux)

Requirements: Rust toolchain, `labwc`, `wlr-randr`, `xkbcli`, `pipewire-pulse` (`pactl`), GStreamer (`gst-plugins-base`, `gst-plugins-good`, `gst-plugins-bad`, `gst-plugin-va`).

```bash
cd host-rs
cargo build --release
./target/release/kagami-host --bind 0.0.0.0:48910 --codec hevc
```

Add custom games in `~/.config/kagami/apps.toml` (games under `~/galgame/*/launch.sh` are discovered automatically).

### 2. Build & Install Native macOS App (`client-apple` on macOS)

Requirements: macOS 14+ with Swift 6+ Command Line Tools (no full Xcode required).

```bash
cd client-apple
./scripts/bundle-mac-app.sh /Applications/Kagami.app
open /Applications/Kagami.app
```

Shortcuts inside the streaming window:
- **`⌘H`** — Toggle live algorithm telemetry HUD
- **`⌘L`** — Toggle Progressive Lossless Text Sharpening live
- **`⌘G`** — Toggle FPS Relative Pointer Lock (for 3D / FPS games)
- **`⌘B`** — Detach back to Game Library (keeps remote game running in background)
- **`⇧⌘D`** — Stop remote game and return to Library

---

## Algorithm Research Roadmap

- [x] **v0.1 (MVP)**: Decoupled `kagami/1` QUIC protocol, AMD VA-API H.264/HEVC hardware encode, Progressive Lossless PNG refinement, native Swift `StreamCore` (`NWProtocolQUIC` + `VideoToolbox` + `Metal`), live telemetry HUD.
- [x] **v0.2 (Headless Daemon & Audio)**: Background daemon with remote App Library launch/stop/detach, zero-monitor headless Wayland (`labwc` + pure-Rust `zwlr_screencopy` damage capture + `zwlr_virtual_pointer` / `zwp_virtual_keyboard`), isolated PipeWire → 48 kHz Opus audio (`0x11`) with native Apple `AudioToolbox` decoding, FPS Relative Mouse (`0x05` / `⌘G`), `/Applications/Kagami.app` installer.
- [ ] **v0.3 (Embedded Compositor & Streaming Algorithms)**:
  - Embedded Rust `smithay` headless Wayland compositor (direct `wl_surface.damage_buffer` + dynamic resize)
  - Optional QUIC Datagram transport with **Reed-Solomon FEC** + NACK benchmark mode for lossy Wi-Fi
  - Delay-gradient adaptive bitrate controller (**mini-GCC**)
  - 64×64 dirty-tile hybrid coding (lossy video for motion + lossless patch for static UI)
- [ ] **v0.4 (Mobile)**: iOS / iPadOS app wrapping `StreamCore` with touch & controller input.

---

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
