<p align="center">
  <img src="docs/figures/kagami_icon.png" width="96" height="96" alt="Kagami Dual Optical Glass Icon" />
</p>

<h1 align="center">Kagami (鏡) — Native Cloud App Engine</h1>

<p align="center">
  <strong>English</strong> | <a href="README.zh-CN.md">简体中文</a>
</p>

> A **headless, window-level, ultra-low-latency Cloud App projection engine（原生云 App 引擎）** that projects **Linux (Wayland/VA-API)** and **Windows 11 (DXGI/AMF/NVENC/QSV/WASAPI)** desktop apps, visual novels, strategy games, and 3D FPS titles directly onto your **Mac (SwiftPM/Metal)** and **Windows 11 (WinUI 3 Fluent 2 / Direct3D 11 Zero-Copy HLSL)** as native windows — combining **Embedded `wlroots-0.20` Zero-Copy DMA-BUF**, **ST-444 Selective 4:4:4 Chroma Fusion + 32-Region VA-API Hardware ROI**, **AV1 Screen Content Coding & HEVC**, **0 ms Local Hardware Cursor**, **Cross-Host `CVDisplayLink` VSync PLL**, and **Gilbert-Elliott Burst-Loss Adaptive Reed-Solomon `GF(2^8)` FEC** over **IETF QUIC v1**.

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE) [![Technical Report (EN PDF)](https://img.shields.io/badge/Report_EN-PDF-C84B31.svg)](docs/Kagami_Technical_Report_EN.pdf) [![技术报告 (中文 PDF)](https://img.shields.io/badge/中文报告-PDF-1F6F54.svg)](docs/Kagami_Technical_Report_ZH.pdf) [![Markdown Docs](https://img.shields.io/badge/Docs-EN_%7C_中文-374151.svg)](docs/TECHNICAL_REPORT.md)

## Technical Reports (English & 中文)

| Language | Vector PDF (Academic Preprint Layout) | Markdown Source |
|---|---|---|
| **English** | **[Kagami_Technical_Report_EN.pdf](docs/Kagami_Technical_Report_EN.pdf)** (13 pp., vector SVG figures & MathML) | [docs/TECHNICAL_REPORT.md](docs/TECHNICAL_REPORT.md) |
| **简体中文** | **[Kagami_Technical_Report_ZH.pdf](docs/Kagami_Technical_Report_ZH.pdf)** (12 页，矢量图表与公式排版) | [docs/TECHNICAL_REPORT.zh-CN.md](docs/TECHNICAL_REPORT.zh-CN.md) |

> Regenerate both PDFs locally from the Markdown sources & SVG benchmarks via `python3 docs/build_pdfs.py`.

## At-a-Glance: Kagami 1.0 vs. Sunshine & Microsoft RDP

![Kagami Pareto Frontier & 6-Dimension Scorecard](docs/figures/fig6_pareto_frontier.svg)

| Metric (Measured on AMD Radeon 780M ↔ Apple M5) | Sunshine + Moonlight | MS RDP (`AVC444v2` / KRDP) | **Kagami 1.0** | Effective Gap |
|---|---|---|---|---|
| **UI / Text Pixel Error (Log PSNR → Linear MSE)** | `22.6–29.7 dB` (4:2:0 blur ceiling) | `21.8–33.4 dB` (2× H.264) | **`40.4–43.4 dB`** (`SSIM 0.9986`) | **`23.4× – 95.1×` less error** |
| **Static Reading / Idle Bandwidth** | `6.41 Mbps` (60fps continuous) | `6.81 Mbps` (2× continuous) | **`0.06 – 0.11 Mbps`** | **`58× – 107×` less bandwidth** |
| **4:4:4 Bitrate Efficiency (Galgame / IDE / FPS)** | 4:2:0 only (no 4:4:4) | `11.4 / 44.1 / 44.4 Mbps` | **`3.1 / 17.7 / 16.2 Mbps`** (AV1+ST444) | **`2.2× – 3.7×` less than RDP 4:4:4** |
| **Local 120 Hz Mac Pointer Latency** | `20 – 35 ms` (video/captured cursor) | `0.0 ms` (hardware cursor) | **`0.0 ms`** (`wp_cursor_shape_v1`) | **0 → 1 vs. Sunshine** |
| **Wi-Fi 5% Burst Loss Stalls ($L_b = 3$)** | `9.3%` (Fixed FEC) / `87.3%` (PLI) | `50.0%` stall · `172 ms` P99 (TCP) | **`0.8%` stall · `12.4 ms` P99** | **`11.6× – 62.5×` fewer stalls** |
| **1440p Hardware Encode Floor & Lifecycle** | `~5–6 ms` · hijacks desktop | H.264 only · full desktop | **`5.99 ms` DMA-BUF · `0%` idle GPU + Rootless** | **Matches 3D floor + Native Cloud App** |

> Full methodology, dual-stream `AVC444v2` silicon benchmarks, and 14-system Related Work analysis live in the [English Report (PDF)](docs/Kagami_Technical_Report_EN.pdf) / [中文技术报告 (PDF)](docs/Kagami_Technical_Report_ZH.pdf) ([EN Markdown](docs/TECHNICAL_REPORT.md) · [中文 Markdown](docs/TECHNICAL_REPORT.zh-CN.md)).

## Why Cloud Apps Instead of Traditional Streaming?

Existing remote tools optimize for the wrong extremes:
- **Remote desktop tools (RustDesk / VNC)** mirror an entire screen with low frame caps and software/RAM copies, causing visible stutter and blurry text on Wi-Fi.
- **Game streamers (Sunshine / Moonlight)** hijack physical monitors, require logging into a host desktop session, trap the cursor, and encode exclusively in **YUV 4:2:0**, leaving small UI text in visual novels, 4X/SLG strategy games, and productivity apps noticeably soft.

**Kagami** turns remote Linux apps and games into **first-class local Cloud Apps（云 App）**:
1. **Native Cloud App Lifecycle (`kagami-host`)**: Runs silently via `systemd --user` + linger with **0% GPU usage when idle**. Clicking any Cloud App in the macOS Console spins up an isolated headless Wayland compositor (`labwc -S` + XWayland) on the host GPU render node with live dynamic output resize (`wlr-randr`), dedicated zero-contention Wayland input thread, and **native auto-close** — clicking "Quit" inside the projected app immediately shuts down the remote sandbox (0% GPU) and closes the local macOS window automatically.
2. **Clear Glass & Cool Indigo Native macOS Console (Adaptive Light & Dark Mode) + Smoked Glass Control Dock**: Zero-dependency SwiftPM macOS client that natively tracks macOS Light & Dark Mode with real `NSVisualEffectView` vibrancy, Dual Optical Glass identity, live cached desktop/app thumbnails, one-click **Window / Full-Screen Launch**, **single-cursor mode** for KDE desktops (zero double-cursor ghosting), **bidirectional macOS ↔ KDE Klipper clipboard sync** with native `⌘C/⌘V/⌘F/⌘S/⌘W/⌘T` → `Ctrl` mapping, silky trackpad & wheel scrolling, and exponential-backoff **auto-reconnect + sleep/wake recovery**.
3. **Scroll-Aware ST-444 Selective 4:4:4 Chroma-Boost + 32-Region VA-API Hardware ROI + Zero-Bandwidth Static Skip**: Classifies `64×64` dirty tiles into `ActiveTextUi` vs. `NaturalMotion`, drives AMD/Intel VCN hardware `VAEncMiscParameterTypeROI` ($\Delta\text{QP} \approx -14$) via direct `libva + libavcodec`, reuses scrolled chroma in GPU VRAM (`MTLBlitCommandEncoder`, cutting 720 px/s IDE scrolling chroma traffic **`83.9×`** to `3.18 Mbps`), and skips unchanged static frames (`0.06–0.11 Mbps` idle reading — **`58×–114×`** lower than Sunshine & RDP AVC444v2) while boosting UI text PSNR **`+13.7` to `+19.8 dB`** over 4:2:0 streamers at **`2.2×–3.7×` lower total bitrate** than Dual-Stream Microsoft RDP `AVC444v2`.
4. **Embedded `wlroots-0.20` Multi-Plane DCC Zero-Copy DMA-BUF + Rootless Multi-Window Atlas**: Imports GPU VRAM buffers directly via `DRM_PRIME_2` (`1.54×` faster host encode at `2560×1440`, `5.99 ms`), intercepts `wp_cursor_shape_v1` for **0 ms 120 Hz local hardware cursors**, and projects `xdg_toplevel` windows as independent native macOS `NSWindow`s from a single hardware encode/decode stream.
5. **Cross-Layer Frame-Semantic QUIC + Gilbert-Elliott Adaptive RS-FEC + VSync PLL**: Online 2-state Markov burst-loss estimation jointly splits `mini-GCC` bandwidth between video and Cauchy `GF(2^8)` RS-FEC over RFC 9221 Datagrams (`0%` overhead on clean LAN; `11.6×` fewer stalls than static 15% FEC under 5% Wi-Fi bursts), while `CVDisplayLink` phase feedback locks host capture `~2.0 ms` ahead of macOS 120 Hz ProMotion VSync.
6. **Hardware AV1 Screen Content Coding (`palette-mode` + `allow-intrabc`) + HEVC + Isolated Opus Audio (`0x11`)**: Full end-to-end AMD VCN 4.0 ↔ Apple Silicon VideoToolbox AV1 & HEVC hardware acceleration (`1.56 ms` AV1 decode, `3.33 ms` QUIC RTT) with isolated stereo 48 kHz 20 ms PipeWire Opus audio.
7. **Independent Input Lock & Telemetry HUD**:
   - **Free Mouse (default)**: Non-capturing normalized absolute pointer with 250 Hz zero-initial-latency motion coalescing and reliable >=22 ms click hold timing.
   - **FPS Pointer Lock (`⌘G` / `⌃⌘G`)**: Relative mouse delta forwarding (`0x05`) with automatic host software cursor overlay (`SetCursorOverlay`), fully decoupled from the click-through **Telemetry HUD (`⌘I` / `⌃⌘I`)** so you can monitor FPS, RTT, Mbps, and mini-GCC live while playing FPS games.

---

## Repository Layout

```text
kagami/
├── .editorconfig                  # Google Rust (4sp/100col) & Swift (2sp/100col) rules
├── .github/workflows/ci.yml       # Automated Rust, Swift & .NET 8 Windows CI (lint, build & tests)
├── CONTRIBUTING.md                # Google style guide & Metal GPU visual testing workflow
├── docs/
│   ├── TECHNICAL_REPORT.md             # Full English technical report (architecture, proofs & benchmarks)
│   ├── TECHNICAL_REPORT.zh-CN.md       # 完整简体中文技术报告（1:1 同步架构、推导与实测数据）
│   ├── Kagami_Technical_Report_EN.pdf  # Print-ready English vector PDF technical report
│   ├── Kagami_Technical_Report_ZH.pdf  # 排版精修简体中文矢量 PDF 技术报告
│   ├── build_pdfs.py                   # Reproducible Markdown + SVG + MathML -> PDF builder
│   └── figures/                        # Publication-grade SVG figures (Fig 1-6) from KagamiBench
├── bench/
│   ├── run_kagami_bench.py        # Reproducible VA-API bitstream PSNR/SSIM & silicon harness
│   ├── generate_figures.py        # Deterministic SVG chart generator from results.json
│   └── results.json               # Archived AMD Radeon 780M VCN 4.0 benchmark measurements
├── protocol/
│   └── SPEC.md                    # Language-agnostic kagami/1 QUIC wire specification
├── host-rs/                       # Cross-platform Rust + C/C++ Cloud App daemon (Linux & Windows 11)
│   ├── build.rs                   # Compiles Linux libva/wlroots C shims & Windows DXGI/AMF/WASAPI C++17 shim
│   ├── csrc/
│   │   ├── kagami_va_enc.c        # [Linux] Direct libva VPP BT.709 + 32-region VA-API ROI + DRM_PRIME_2
│   │   ├── kagami_compositor.c    # [Linux] Embedded wlroots-0.20 zero-copy DMA-BUF + Rootless atlas
│   │   └── kagami_win_host.cpp    # [Windows] DXGI Desktop Duplication, AMF/NVENC/QSV/MF, WASAPI Opus, SendInput
│   ├── scripts/install-win-host.ps1   # Installs standalone Windows kagami-host.exe + FFmpeg DLLs + UDP/48910 firewall
│   └── src/
│       ├── algo/
│       │   ├── st444.rs           # 64×64 semantic classifier, 32-ROI & QOI-CbCr ST-444 coder
│       │   ├── scheduler.rs       # Cross-layer QUIC + Gilbert-Elliott adaptive RS-FEC ablation
│       │   ├── tile_hybrid.rs     # 64×64 dirty-tile hybrid lossless patch coder
│       │   ├── gcc.rs             # Delay-gradient adaptive bitrate controller (mini-GCC)
│       │   └── fec.rs             # Systematic GF(2^8) Cauchy Reed-Solomon FEC + benchmark
│       ├── win/                   # [Windows] Safe Rust host backend (DXGI pipeline, app catalog, SendInput, WASAPI)
│       ├── va_enc.rs              # Safe Rust wrapper for direct VA-API ROI & DMA-BUF encoder
│       ├── compositor.rs          # Embedded wlroots-0.20 zero-copy compositor & benchmark
│       ├── main.rs                # QUIC daemon, IDR cache, VSync PLL, native exit watcher
│       ├── apps.rs                # Auto-discovery (~/galgame, Steam Big Picture, L4D2, Desktop)
│       ├── clipboard.rs           # Pure-Rust KDE Klipper D-Bus / Wayland clipboard bridge
│       ├── headless.rs            # Headless Wayland + Retina scale + VSync PLL + input thread
│       ├── pipeline.rs            # Direct VaRoiEncoder + zero-copy PipeWire DMA-BUF pipeline
│       ├── audio.rs               # Isolated PipeWire stereo sink + system monitor Opus encoder
│       ├── portal.rs              # Live KDE Plasma XDG Portal (cursor_mode=1 0ms cursor)
│       ├── protocol.rs            # kagami/1 wire framing (AV1, ST-444, CursorShape, Rootless)
│       ├── qa_suite.rs            # Zero-human 8-scenario full-stack QUIC E2E QA harness
│       ├── cert.rs                # Persistent ECDSA P-256 TLS identity + SHA-256 fingerprint
│       └── test_source.rs         # Built-in Visual Novel & Strategy Grid diagnostic generator
└── client-apple/                  # Pure SwiftPM Apple Cloud App client (zero external deps)
    ├── .swift-format              # Google Swift Style Guide (2-space indent, 100 columns)
    ├── Resources/AppIcon-1024.png      # C1 Dual Optical Glass Panes macOS HIG 1024px icon
    ├── Sources/StreamCore/             # QUIC + VideoToolbox (AV1/HEVC/H.264) + ST-444 + RS-FEC + Opus
    ├── Sources/KagamiMac/              # Adaptive Clear Glass Console, Metal 4:4:4, Rootless WM
    ├── Tests/StreamCoreTests/          # Swift Testing unit suite (AV1 av1C, ST-444, Cursor, RS-FEC)
    └── scripts/bundle-mac-app.sh       # Builds & installs /Applications/Kagami.app with C1 .icns icon
└── client-win/                    # Native Windows 11 WinUI 3 (Fluent 2 + Mica) & D3D11 Zero-Copy client
    ├── KagamiWin.sln                   # Solution: KagamiCore + KagamiWin + KagamiCore.Tests
    ├── src/KagamiCore/                 # Native System.Net.Quic (MsQuic) + D3D11VA Zero-Copy + HLSL 5.0 ST-444 + Opus
    ├── src/KagamiWin/                  # WinUI 3 Fluent 2 Mica Console, SwapChainPanel, Raw Input FPS Lock, --smoke E2E
    ├── tests/KagamiCore.Tests/         # xUnit wire protocol, KeycodeMap, ST-444 & D3D11 HLSL GPU unit suite
    └── scripts/install-win.ps1         # Publishes unpackaged WinUI 3 %LOCALAPPDATA%\Kagami\KagamiWin.exe + shortcut
```

---

## Quick Start

### 1. Build, Test & Run Cloud App Host Daemon (`host-rs` on Linux or Windows 11)

**Linux** requirements: Rust toolchain, `labwc`, `wlr-randr`, `xkbcli`, `pipewire-pulse` (`pactl`), GStreamer (`gst-plugins-base`, `gst-plugins-good`, `gst-plugins-bad`, `gst-plugin-va`).

```bash
cd host-rs
cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test
cargo build --release
./target/release/kagami-host --bench-st444
./target/release/kagami-host --bench-dmabuf
./target/release/kagami-host --bench-transport
./target/release/kagami-host --bench-fec
./target/release/kagami-host --qa-suite     # Verify all 8 live QUIC E2E invariants (~7.3s)
./target/release/kagami-host --bind 0.0.0.0:48910 --codec hevc
```

**Windows 11** (`kagami-host.exe` — Rust + C++17 Zero-Copy DXGI Desktop Duplication → `ID3D11VideoProcessor` BGRA→NV12 BT.709 → `AV_PIX_FMT_D3D11` AMD AMF / NVIDIA NVENC / Intel QSV hardware encode, DXGI `GetFrameDirtyRects` hardware damage tracking, dynamic `ChangeDisplaySettingsExW` client-driven resize, ST-444 4:4:4 crisp desktop text, WASAPI Loopback 48 kHz Opus, `SendInput` & Clipboard):

```powershell
# Build natively on Windows (MSVC/MinGW) or cross-compile from Linux (`--target x86_64-pc-windows-gnu`)
cd host-rs
cargo build --release
.\scripts\install-win-host.ps1 -StartService
# Optional: benchmark D3D11 zero-copy GPU encode vs CPU sws_scale & DXGI dirty-rect ST-444 latency
& "$env:LOCALAPPDATA\KagamiHost\kagami-host.exe" --bench-win-gpu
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

### 3. Build, Test & Install Native Windows 11 WinUI 3 Client (`client-win` on Windows 11)

Requirements: Windows 11 (built-in `msquic.dll` + Direct3D 11), .NET 8 SDK, and FFmpeg 7.x shared DLLs (`winget install Gyan.FFmpeg.Shared --version 7.1.1`).

```powershell
cd client-win
dotnet test tests\KagamiCore.Tests\KagamiCore.Tests.csproj -c Release
.\scripts\install-win.ps1
# Optional zero-human live GPU E2E smoke test against a Linux host:
& "$env:LOCALAPPDATA\Kagami\KagamiWin.exe" --smoke --host 192.168.5.11 --app test --codec hevc
& "$env:LOCALAPPDATA\Kagami\KagamiWin.exe" --smoke --host 192.168.5.11 --app test --codec av1
```

Shortcuts inside a Windows Cloud App window:
- **Top-center hover** — Reveal Smoked Midnight-Indigo Floating Control Dock
- **`F11` / `Ctrl+Alt+F`** — Toggle borderless native Full-Screen
- **`Ctrl+Alt+I`** — Toggle click-through Telemetry HUD (FPS, RTT, D3D11VA/libdav1d decode ms, ST-444 tiles)
- **`Ctrl+Alt+G`** — Toggle Win32 Raw Mouse (`WM_INPUT`) FPS Relative Pointer Lock
- **`Ctrl+Alt+L`** — Toggle Scroll-Aware ST-444 4:4:4 Chroma Refinement

---

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
