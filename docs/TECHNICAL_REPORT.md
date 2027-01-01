# Kagami: Breaking the Pareto Frontier Between Remote Desktop Fidelity and Cloud Gaming Latency

**Author**: NolanHo  
**Repository**: `https://github.com/NolanHo/kagami` (Apache-2.0)  
**Testbed Hardware**: AMD Ryzen 7 8840HS + Radeon 780M (VCN 4.0 / RDNA3, Mesa 26.3.3, CachyOS Linux 7.4) ↔ Apple M5 (Liquid Retina XDR `3024×1964 @ 120 Hz` ProMotion + 5K `120 Hz` HiDPI, macOS) over 5 GHz Wi-Fi 6 LAN.

---

## Abstract

Interactive remote computing has historically split into two incompatible extremes. **Remote desktop systems** (Microsoft RDP + Windows App, KRDP, RustDesk) prioritize text legibility, 0 ms local hardware cursors, and dynamic Retina DPI scaling, yet collapse under 60/120 fps motion or Wi-Fi burst loss due to TCP Head-of-Line (HoL) blocking and heavy dual-stream chroma overhead. Conversely, **game streamers** (Sunshine + Moonlight, Parsec) deliver low-latency 3D video via hardware YUV 4:2:0 encoding, but visibly blur small colored UI fonts, hijack physical monitors, and lack native window lifecycle integration.

We present **Kagami (鏡)**, an open-source **Native Cloud App Projection Engine** written in Rust and Swift that breaks this Pareto frontier across five tightly coupled mechanisms:

1. **Scroll-Aware ST-444 Selective 4:4:4 Chroma-Boost + 32-Region VA-API Hardware ROI + Zero-Bandwidth Static Skip**: A real-time `64×64` semantic tile classifier separates active text/UI from 3D/natural motion, drives native AMD VCN 4.0 `VAEncMiscParameterTypeROI` ($\Delta\text{QP} \approx -14$) for sharp full-resolution luma, and transmits QOI-compressed BT.709 `(Cb, Cr)` chroma *exclusively* for newly exposed or mutated text tiles — reusing scrolled chroma directly in client GPU VRAM via `MTLBlitCommandEncoder` (cutting scrolling chroma traffic **`83.9×`**, from `266.89` down to **`3.18 Mbps`**) and skipping unchanged static frames (cutting idle reading bandwidth **`58×–114×`** to **`0.06–0.11 Mbps`**).
2. **Embedded `wlroots-0.20` Multi-Plane DCC Zero-Copy Compositor & Atlas-Cropped Rootless Multi-Windowing**: Eliminates `wl_shm` CPU copies by importing RDNA3 multi-plane DCC GPU buffers directly into VA-API (`DRM_PRIME_2`), while packing `N` remote `xdg_toplevel` windows onto a single hardware encode/decode stream projected as `N` independent native macOS `NSWindow`s.
3. **0 ms Local 120 Hz Hardware Cursor + Pixel-Exact Retina 1:1 Dynamic Scaling + Cross-Host VSync PLL**: Strips cursors from video (`cursor_mode=1` / `wp_cursor_shape_v1`), negotiates physical Retina `backingScaleFactor` dynamically, and phase-locks host capture to macOS `CVDisplayLink` (`2.0 ms` arrival lead).
4. **Cross-Layer Frame-Semantic QUIC Scheduling + Gilbert-Elliott Adaptive RS-FEC**: Pairs an online 2-state Markov burst-loss estimator with systematic Cauchy Reed-Solomon `GF(2^8)` FEC over RFC 9221 QUIC Datagrams and Temporal SVC disposable frames, allocating video and parity budgets jointly ($R_v + R_f \le B_{\text{gcc}}$).
5. **Reproducible Silicon Evaluation (`KagamiBench`) & Zero-Human Automated E2E QA (`--qa-suite`)**: Across 1.0 s (60-frame) real AMD Radeon 780M bitstreams (`1080p60`), Kagami improves UI/text RGB PSNR over Sunshine/Moonlight HEVC 4:2:0 by **`+13.70 dB`** on visual novels (`29.73 → 43.43 dB`, SSIM `0.9988`), **`+19.78 dB`** on 720 px/s scrolling dark-mode IDE code (`23.16 → 42.94 dB`, SSIM `0.9986`), and **`+17.79 dB`** on 3D FPS corner HUDs (`+0.59 Mbps`), while using **`2.21×–3.71×` less bandwidth** and **`~2×` lower GPU encode cost** than a steel-manned hardware implementation of Microsoft's dual-stream `[MS-RDPEGFX]` `AVC444v2`. Multi-plane DMA-BUF zero-copy cuts `2560×1440` host encode latency **`1.54×`** (`9.24 → 5.99 ms`), Cross-Layer QUIC slashes stalls **`11.6×`** under 5% Wi-Fi burst loss (`9.3% → 0.8%`), and a built-in 8-scenario QUIC v1 QA harness (`kagami-host --qa-suite`) verifies the entire stack automatically in **`7.33 s`** without manual GUI testing.

---

## 1. Motivation & Empirical Deconstruction of Industry Baselines

![Fig 6. Breaking the Remote Desktop vs. Game Streaming Pareto Frontier](figures/fig6_pareto_frontier.svg)

Evaluating Kagami directly against our two target baselines — **RDP + Windows App (KRDP 6.8.4)** and **Sunshine 2026 + Moonlight** — on an **Apple M5 Liquid Retina XDR (`3024×1964`, `2.0×`, `120 Hz` ProMotion)** display clarifies *both* where game streamers already hit the hardware floor and where Kagami opens an **order-of-magnitude / 0→1 gap**:

- **Silicon Floor Parity (3D Hardware Encode)**: On pure full-screen 3D motion, both Sunshine and Kagami drive the exact same AMD Radeon 780M VCN 4.0 hardware encoder (`~3–6 ms/frame`). Kagami's embedded `wlroots-0.20` zero-copy DMA-BUF (`3.63 ms` @ 1080p, `5.99 ms` @ 1440p) + `CVDisplayLink` VSync PLL (`2.0 ms` display wait) matches Sunshine's raw 3D latency floor without overhead.
- **Order-of-Magnitude & 0→1 Breakthroughs**: Because PSNR is a **logarithmic** scale ($\text{MSE Ratio} = 10^{\Delta\text{PSNR}/10}$), Kagami's **`+13.7` to `+19.8 dB`** gain over Sunshine 4:2:0 is not a modest percentage bump — it represents **`23.4×` to `95.1×` lower pixel error**, lifting colored UI text from the `22–30 dB` chroma-blur zone into the **`> 40 dB` perceptually lossless Retina-grade regime** (`SSIM 0.9985+`) while adding **0 ms local 120 Hz cursors**, **`58×–107×` lower static idle bandwidth**, **Retina 1:1 headless Cloud Apps / Rootless windows**, and **`11.6×–62×` fewer Wi-Fi burst stalls**.

| Dimension | Microsoft RDP / KRDP + Windows App | Sunshine + Moonlight | Kagami 1.0 | Effective Advantage |
|---|---|---|---|---|
| **Pure 3D HW Encode Speed** | Limited (KRDP Linux: H.264 only, no audio) | `~3–6 ms` (VCN 4.0 floor) | **`3.63 ms` (1080p) / `5.99 ms` (1440p)** | **Matches Sunshine silicon floor** |
| **Text / UI Sharpness (Log MSE)** | `21.8–33.4 dB` (AVC444v2 dual-stream) | `22.6–29.7 dB` (4:2:0 ceiling) | **`40.4–43.4 dB` (`SSIM 0.9986`)** | **`23.4×–95.1×` less pixel error** |
| **Static Reading Bandwidth** | `6.81 Mbps` (AVC444v2 continuous) | `6.41 Mbps` (60fps continuous) | **`0.06–0.11 Mbps` (1 Hz skip)** | **`58×–107×` less idle traffic** |
| **Pointer Feel (120 Hz Mac)** | **0 ms** local 120 Hz hardware cursor | Video-embedded / captured (`20–35 ms`) | **0.0 ms local 120 Hz + `wp_cursor_shape_v1`** | **0 → 1 (RDP-grade pointer)** |
| **Retina 1:1 & Windowing** | Dynamic `DISPLAYCONTROL` / RAIL | Hijacks monitor; fullscreen stretch | **Headless `0%` idle GPU + Retina 1:1 + Rootless** | **0 → 1 (Native Cloud App)** |
| **Wi-Fi Burst Loss (5%, $L_b=3$)** | **50.0% stall, 172.2 ms P99** (TCP HoL) | `9.3%` (Fixed-15% FEC) / `87.3%` (PLI) | **`0.8%` stall, `12.4 ms` P99** (0% LAN FEC) | **`11.6×–62.5×` fewer stalls** |

During early prototyping (`Kagami v0.3`), five concrete implementation bottlenecks accounted for the perceptual gap against Windows App:

1. **Baked-In Video Cursor (`cursor_mode=2`)**: Compositing the cursor into PipeWire frames forced hiding `NSCursor`, imposing full input-capture-encode-network-decode-present latency (~20–35 ms) at 60 Hz onto every pointer motion on a 120 Hz display.
2. **Logical vs. Physical Retina Mismatch**: Resizing headless outputs to macOS logical points (`1512×982`) instead of physical Retina pixels (`3024×1964 @ 2.0×`) caused 2× bilinear upscaling blur.
3. **Chroma Subsampling + Low-Quality Encoder Defaults**: `format=NV12` (4:2:0) with `target-usage=7` visibly softened dark-mode syntax highlighting and CJK strokes during scrolling, where static PNG refinement cannot fire.
4. **Hidden Capture Copies & Pipeline Queuing**: `wl_shm` GPU→CPU readbacks copied `16 MiB` three times per frame at 2.5K, while GStreamer `pipewiresrc ! video/x-raw` discarded `memory:DMABuf` and buffered up to 4 frames (`66 ms`).
5. **Asynchronous Off-VSync Presentation**: Triggering `MTKView.draw()` directly from network decode callbacks fought macOS `CAMetalLayer` VSync cadence, introducing 8–16 ms beat-frequency judder.

Kagami 1.0 eliminates all five root causes systematically.

---

## 1.5 Related Work & Competitive Landscape Positioning

To situate Kagami against both **enterprise commercial remote display engines** and **open-source Linux/gaming projects** (as well as 2023–2026 multimedia systems literature), we audited 14 production baselines across transport, hybrid text coding, headless capture, and multi-windowing:

| System / Protocol | License | Transport | Text / 4:4:4 Strategy | Headless Zero-Copy Linux | Rootless Windows | Key Gap Addressed by Kagami |
|---|---|---|---|---|---|---|
| **Amazon DCV (NICE DCV)** | Proprietary | QUIC (Streams + Datagrams) | Adaptive ROI + full-frame 4:4:4 + static skip | Partial (X11/NVENC focus) | No | Closed-source AWS-tied; no open rootless Atlas or Wayland DCC DMA-BUF |
| **Citrix HDX Thinwire + BUD** | Proprietary | EDT (UDP) / TCP | Selective H.264/H.265 + Build-to-Lossless | Enterprise VDA | Seamless Apps | Closed-source enterprise VDI; heavy licensing & desktop stack |
| **MS RDP (`[MS-RDPEGFX]` AVC444v2)** | Open Spec / Prop. | TCP / UDP-FEC | Dual full-screen H.264 4:2:0 streams | KRDP lacks AVC444v2/HEVC/audio | Windows RAIL | 2× encode/decode load; wastes chroma stream on 3D areas; fragile TCP HoL |
| **HP Anyware (PCoIP Ultra)** | Proprietary | UDP | CPU/GPU hybrid progressive lossless | Workstation agent | No | Closed-source; workstation/enterprise focus |
| **Parsec / AnyDesk (`DeskRT`) / Jump (`Fluid`)** | Proprietary | Custom UDP / DTLS | Paid 4:4:4 (Parsec); scroll/static codec (`DeskRT`) | Weak Linux Wayland | No | Closed-source; Parsec locks to full-screen continuous 4:2:0 on free tier |
| **Sunshine / Apollo + Moonlight** | Open Source | RTP/UDP (GameStream) | YUV 4:2:0 video only | KMS / PipeWire | No | No ST-444, no 32-ROI, no 0 ms cursor sync, hijacks desktop session |
| **Wolf (Games on Whales)** | Open Source | Moonlight RTP/UDP | YUV 4:2:0 video only | `gst-wayland-display` DMA-BUF | No | Constrained by Moonlight client (no 4:4:4, no Retina scale, no Rootless) |
| **Xpra / Waypipe / WSLg / Selkies** | Open Source | TCP / SSH / WebRTC | Per-window PNG/scroll (Xpra); WebRTC 4:4:4 (Selkies) | X11/Wayland/VM | Yes (Xpra/Waypipe/WSLg) | Xpra lacks 120 Hz Metal+QUIC; Waypipe is Linux-only TCP; Selkies is browser-bound |
| **Kagami 1.0 (This Work)** | **Apache-2.0** | **QUIC v1 + RFC 9221 GE RS-FEC** | **Scroll-Aware ST-444 + 32-ROI + Static Skip** | **Embedded `wlroots-0.20` DCC DMA-BUF** | **Atlas-Cropped Native `NSWindow`s** | **First OSS engine unifying all five pillars natively (Linux ↔ Apple Silicon)** |

Three specific techniques from commercial leaders directly informed Kagami 1.0's latest optimizations:
1. **Scroll-Aware Chroma Reuse (inspired by AnyDesk `DeskRT` & Xpra Scroll Encoding)**: Naive tile-based 4:4:4 bursts during continuous IDE scrolling (`266.89 Mbps`); detecting uniform vertical scroll shifts and executing a GPU-to-GPU VRAM texture shift (`MTLBlitCommandEncoder`) eliminates `97%+` of scrolled chroma pixels, transmitting only a tight `|scroll_dy|`-pixel newly exposed edge strip (`3.18 Mbps`, **`83.9×` reduction**).
2. **Zero-Bandwidth Static Idle Frame Skipping (inspired by Amazon DCV & `DeskRT`)**: Unlike game streamers (Sunshine/Parsec) that burn `3.4–6.4 Mbps` re-encoding unchanged reading screens at 60 fps, Kagami suppresses redundant VA-API hardware encodes when zero tiles mutate (`~0.06–0.11 Mbps` with 1 Hz keepalive).
3. **Media-over-QUIC (MoQ) & Content-Aware ROI Research (MMSys / NSDI 2023–2026)**: Recent academic work demonstrates low-latency QUIC frame-semantic dropping (*Salsify*, MoQ) and gaze/content ROI (*EyeNexus* 2025). Kagami extends this line into a complete production Cloud App system fusing 32-region VA-API ROI, selective BT.709 chroma fusion, and Gilbert-Elliott burst-loss RS-FEC.

---

## 2. System Architecture & `kagami/1` Wire Protocol

Kagami decouples the Linux host daemon (`host-rs`, idle footprint `20.7 MiB` RAM, `0%` GPU) from the native Apple client (`client-apple`, pure SwiftPM with zero third-party dependencies) across the language-agnostic `kagami/1` protocol over **IETF QUIC v1 (RFC 9000)** with **TLS 1.3** certificate pinning and optional **RFC 9221 QUIC Datagrams**.

```mermaid
flowchart LR
    subgraph Host["Linux Host (AMD Ryzen 7 8840HS + Radeon 780M VCN 4.0)"]
        App["Linux / Wine / Steam App"] --> Comp["Embedded wlroots-0.20 Compositor (Headless + Rootless Atlas)"]
        Comp -->|"Multi-Plane DCC DMA-BUF"| Enc["Direct libva + libavcodec Encoder (HEVC / AV1 SCC, 32-Region ROI)"]
        Comp -->|"wp_cursor_shape_v1 + xdg_toplevel"| Ctrl["Priority-100 Control Plane"]
        Comp -->|"Dirty 64x64 Tiles"| Cls["ContentClassifier + ST-444 QOI-CbCr"]
        Enc --> Sched["Cross-Layer QUIC Scheduler (mini-GCC + Gilbert-Elliott RS-FEC)"]
        Cls --> Sched
    end

    subgraph Wire["5 GHz Wi-Fi 6 / LAN (IETF QUIC v1 + RFC 9221)"]
        Ctrl -->|"0x01 Reliable Pri-100"| Rx["Swift StreamCore"]
        Sched -->|"0x10 Stream / 0x20 RS-FEC Datagrams"| Rx
    end

    subgraph Client["macOS Client (Apple M5 + 120 Hz Liquid Retina XDR)"]
        Rx --> VT["VideoToolbox HW Decode (HEVC / AV1)"]
        Rx --> StDec["St444Decoder (RG8 Chroma + R8 Mask)"]
        VT --> Metal["Single-Pass Metal BT.709 4:4:4 Fusion + UV Crop"]
        StDec --> Metal
        Metal --> Win["Native NSWindow / Rootless Multi-Window"]
        PLL["CVDisplayLink 120Hz VSync PLL"] -.->|"Phase Error + Burst Stats"| Sched
    end
```

Key protocol planes in [protocol/SPEC.md](../protocol/SPEC.md):
- **`0x01` Control Plane (Bidirectional, Priority 100)**: Handshake, app catalog, `LaunchApp(width, height, fps, codec, scale)`, `ResizeSession(width, height, scale)`, `NetworkFeedback` (RTT, delay gradient, loss, burst length, VSync phase error, display Hz), `CursorShape`, `ClipboardSync`, and Rootless window lifecycle (`WindowOpened`, `WindowUpdated`, `WindowClosed`, `ResizeWindow`, `CloseWindow`, `FocusWindow`).
- **`0x02` Input Plane (Bidirectional, Priority 100)**: Compact 4–11 byte binary events with 250 Hz zero-initial-latency motion coalescing and atomic click+move batching.
- **`0x10` Video & ST-444 Plane (Persistent Uni-Stream, Priority 0)**: 40-byte big-endian header carrying `H264_ANNEXB (0)`, `HEVC_ANNEXB (1)`, `LOSSLESS_PNG (2)`, `AV1_OBU (3)`, and `ST444_CHROMA (4)`.
- **`0x20` Adaptive FEC Datagrams (RFC 9221)**: Systematic Cauchy Reed-Solomon `GF(2^8)` shards dynamically engaged under Wi-Fi loss.
- **`0x11` Audio Plane (Persistent Uni-Stream)**: Isolated per-app stereo 48 kHz 20 ms PipeWire Opus packets decoded natively via Apple AudioToolbox.

---

## 3. ST-444 Selective 4:4:4 Chroma-Boost & 32-Region Hardware ROI

### 3.1 The Consumer Silicon Chroma Constraint
Probing `vainfo` on AMD Radeon 780M (VCN 4.0, Mesa 26.3.3) confirmed a fundamental hardware constraint shared across nearly all consumer GPUs (AMD VCN, Intel QSV, older NVENC): hardware H.264, HEVC, and AV1 encoders expose **`VA_RT_FORMAT_YUV420` exclusively**, while simultaneously exposing **`VAConfigAttribEncROI: num_roi_regions=32`**.

Microsoft RDP's `AVC444v2` works around 4:2:0 silicon by encoding a *second full-screen* 4:2:0 stream containing chroma residuals — doubling encode/decode load and wasting 40–70% extra bandwidth on natural textures and 3D game regions where 4:2:0 chroma subsampling is perceptually invisible.

### 3.2 Real-Time `64×64` Semantic Tile Classification & Direct `libva` 32-ROI
In [host-rs/src/algo/st444.rs](../host-rs/src/algo/st444.rs), `ContentClassifier` inspects only compositor-dirty `64×64` tiles ($O(\text{dirty area})$, `1.78 ms` full-1080p scan on AMD 8840HS) using three sub-microsecond features:
1. **Sharp Luma Edge Density**: Fraction of strided horizontal pairs with $|\Delta Y| \ge 28$.
2. **Chroma Step Energy**: Fraction of pairs with $|\Delta(R-G)| \ge 22$ or $|\Delta(B-G)| \ge 22$ (specifically targeting colored UI text on dark/light backgrounds destroyed by 4:2:0).
3. **Coarse 4-Bit Palette Cardinality**: Number of distinct 12-bit quantized RGB colors in a 24-slot open table (`<= 18` indicates synthetic UI/text; `> 22` indicates continuous 3D/photo shading).

Connected `ActiveTextUi` tiles are flood-filled into up to **32 tight bounding boxes** and passed directly via our zero-dependency C shim ([host-rs/csrc/kagami_va_enc.c](../host-rs/csrc/kagami_va_enc.c)) as `AV_FRAME_DATA_REGIONS_OF_INTEREST` (`qoffset = -35/100`, $\Delta\text{QP} \approx -14$) into AMD VCN 4.0 `VAEncMiscParameterTypeROI` (bypassing GStreamer's `gst-plugin-va`, which does not expose VA-API ROI metadata).

### 3.3 QOI-Style CbCr Sideband & Single-Pass Metal BT.709 4:4:4 Fusion
Because hardware ROI protects full-resolution luma $Y$ in the main 4:2:0 stream even while scrolling at 60/120 fps, the *only* missing signal in `ActiveTextUi` tiles is full-resolution `(Cb, Cr)`. Kagami extracts exact BT.709 `(Cb, Cr)` strictly for changed `ActiveTextUi` tiles and compresses them using a symmetric 4-opcode QOI-inspired stream (`RUN` 1..64, `INDEX` 64-entry hash table, `SMALL_DIFF` $\Delta \in [-4, +3]$, and `LITERAL`), achieving **`25.9×` lossless chroma compression** over raw 4:4:4 chroma because UI text tiles contain few distinct foreground/background chroma pairs.

On macOS ([St444Decoder.swift](../client-apple/Sources/StreamCore/St444Decoder.swift) + [MetalVideoView.swift](../client-apple/Sources/KagamiMac/MetalVideoView.swift)), decoded tiles upload via `MTLTexture.replace(region:)` into a persistent `rg8Unorm` chroma texture + `r8Unorm` `64×64` mask texture. A single-pass Metal fragment shader fuses hardware-decoded full-resolution luma $Y$ with exact ST-444 `(Cb, Cr)` in three GPU FMA instructions (`< 0.05 ms` on Apple M5):

$$
\begin{aligned}
Y &= 0.2126 R_{420} + 0.7152 G_{420} + 0.0722 B_{420} \\
\begin{bmatrix} R_{444} \\ G_{444} \\ B_{444} \end{bmatrix}
&= \text{clamp}_{[0,1]}\!\left(
\begin{bmatrix} Y \\ Y \\ Y \end{bmatrix}
+ \begin{bmatrix} 0 & 1.5748 \\ -0.187324 & -0.468124 \\ 1.8556 & 0 \end{bmatrix}
\begin{bmatrix} C_b - 0.5 \\ C_r - 0.5 \end{bmatrix}
\right)
\end{aligned}
$$

This works identically across **H.264, HEVC, and AV1** on any 4:2:0 hardware encoder without a second VideoToolbox decode session.

### 3.4 Scroll-Aware GPU Chroma Reuse & Zero-Bandwidth Static Idle Skipping
Two practical remote-desktop workloads stress naive tile-based 4:4:4 coders:
1. **Continuous Full-Screen Scrolling (IDE / Browser / Documentation)**: Scrolling 1080p colored syntax text at `12 px/frame` (`720 px/s` @ 60 fps) mutates 100% of `64×64` tile hashes every frame. Naive ST-444 would re-transmit all `510` tiles every frame (`266.89 Mbps`). Instead, `ContentClassifier` computes strided FNV-1a scanline signatures (`~0.12 ms` @ 1080p) and matches non-solid central scanlines at prime stride (`step_by(3)`, avoiding aliasing with 16/20/24 px font line heights) followed by dense verification (`detect_vertical_scroll`). When a uniform vertical shift `scroll_dy` is detected, Kagami emits a backward-compatible 6-byte ST-444 header (`flags & 0x02`, `i16 scroll_dy`) plus **only a tight `|scroll_dy|`-pixel-tall newly exposed edge strip**. On macOS, `KagamiMetalNSView` shifts its persistent `rg8Unorm` chroma texture vertically in VRAM via `MTLBlitCommandEncoder` and uploads only the narrow edge strip — slashing scrolling ST-444 overhead **`83.9×`** (`266.89 → 3.18 Mbps`).
2. **Static Reading & Pause Screens**: When `changed_tiles_in_frame == 0 && scroll_dy == 0` and no IDR is pending, `kagami-host` skips hardware VA-API re-encoding while retaining a 1 Hz keepalive frame — dropping idle reading bandwidth from `6.41–6.81 Mbps` (Sunshine / RDP AVC444v2) down to **`0.06–0.11 Mbps`** (`58×–114×` savings) at `43.36 dB` 4:4:4 fidelity.

---

## 4. Embedded Zero-Copy Compositor & Atlas-Cropped Rootless Multi-Windowing

### 4.1 Multi-Plane RDNA3 DCC Zero-Copy DMA-BUF (`wlroots-0.20` → VA-API)
In [host-rs/csrc/kagami_compositor.c](../host-rs/csrc/kagami_compositor.c) and [host-rs/src/compositor.rs](../host-rs/src/compositor.rs), Kagami embeds a headless `wlroots-0.20` Wayland compositor directly inside `kagami-host`. On every GPU output commit (`output->events.commit`), `wlr_buffer_get_dmabuf` exports the composited VRAM buffer directly to `kagami_va_encode_dmabuf`.

Crucially, AMD RDNA3 (GFX11) headless GBM buffers allocate with Delta Color Compression (`modifier = 0x0200000010401b04`), producing **multi-plane DMA-BUFs** (color plane + DCC metadata plane) with DRM fourcc `XR24` (`DRM_FORMAT_XRGB8888`). Importing these zero-copy into `libva` requires:
1. Mapping `DRM_FORMAT_XRGB8888` → `VA_FOURCC_BGRX` on `VADRMPRIMESurfaceDescriptor.fourcc` while preserving `DRM_FORMAT_XRGB8888` on `layers[0].drm_format`;
2. Passing all `n_planes` descriptors (`fds`, `offsets`, `strides`, and true GEM BO size via `lseek(..., SEEK_END)`) with `VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2`;
3. Executing GPU hardware RGB→NV12 BT.709 conversion in VRAM via `VAProfileNone / VAEntrypointVideoProc` (`VAProcPipelineParameterBuffer`).

### 4.2 Atlas-Cropped Rootless Multi-Window Projection
Rather than spawning $N$ independent hardware encoders for $N$ remote Linux windows, Kagami's embedded compositor shelf-packs all mapped `xdg_toplevel` surfaces onto a single zero-copy DMA-BUF GPU canvas and streams lightweight geometry metadata (`WindowOpened`, `WindowUpdated`, `WindowClosed`). On macOS ([RootlessWindowManager.swift](../client-apple/Sources/KagamiMac/RootlessWindowManager.swift)), each `window_id` spawns an independent native floating `NSWindow` whose Metal vertex shader samples a normalized UV sub-rectangle (`texCoord = uvOrigin + uv * uvSize`) from the **single shared `CVPixelBuffer` Metal texture** — giving native Mission Control, shadows, per-window dragging/resizing, and `wp_cursor_shape_v1` hardware cursor synchronization at $O(1)$ encoder/decoder cost.

---

## 5. Cross-Layer QUIC Scheduling, Adaptive RS-FEC & Cross-Host VSync PLL

### 5.1 Gilbert-Elliott Burst-Loss Joint Rate-FEC Allocation
Real home Wi-Fi interference produces correlated burst drops rather than i.i.d. packet losses. In [host-rs/src/algo/scheduler.rs](../host-rs/src/algo/scheduler.rs), `GilbertElliottEstimator` tracks a 2-state Markov chain (`Good`/`Bad`) from client feedback (`packet_loss_pct`, `mean_burst_len` $L_b$) via stationary transitions $r = 1/L_b$ and $p = \frac{\pi_B r}{1 - \pi_B}$. Because correlated bursts amplify lost-shard variance by $(2 L_b - 1)$ over an i.i.d. binomial channel, Kagami computes the minimum Reed-Solomon parity count $m^*$ for $k$ data shards as:

$$
m^* = \left\lceil k \pi_B + z_{\text{tier}} \sqrt{k \pi_B (1 - \pi_B) (2 L_b - 1)} + 0.5 L_b \right\rceil
$$

with $z_{\text{tier}} = 3.2$ (`~99.93%` recovery) for IDR / base temporal layer `T0` and $z_{\text{tier}} = 2.6$ (`~99.5%`) for `T1` inter-frames, while disposable `T2` frames use reduced parity and deadline dropping (never breaking reference chains). Given `mini-GCC`'s total link budget $B_{\text{gcc}}$, video bitrate and FEC parity are allocated jointly without self-inflicted congestion:

$$
R_v = \left\lfloor \frac{B_{\text{gcc}}}{1 + m^*/k} \right\rfloor, \qquad R_f = B_{\text{gcc}} - R_v
$$

On clean LANs ($\pi_B < 0.3\%$), $m^* = 0$ and **100% of $B_{\text{gcc}}$ goes to video sharpness**; when Wi-Fi burst loss appears, Kagami automatically engages RFC 9221 QUIC Datagrams + Cauchy `GF(2^8)` RS-FEC (`1,492 MB/s` decode throughput on AMD 8840HS) while keeping Control, Input, CursorShape, and ST-444 chroma pinned to Priority-100 reliable streams.

### 5.2 Cross-Host `CVDisplayLink` VSync Phase-Locked Loop (PLL)
On macOS ([MetalVideoView.swift](../client-apple/Sources/KagamiMac/MetalVideoView.swift)), presentation is paced strictly by a per-display `CVDisplayLink` (tracking 120 Hz ProMotion Built-in XDR, 120 Hz external Mi Monitor, and 60 Hz 4K monitors dynamically). For each presented frame, the client measures arrival-to-VSync wait $\Delta \phi = t_{\text{vsync}} - t_{\text{arrival}}$ and reports it every 200 ms. Host capture applies a clamped proportional nudge ($\pm 1.5\text{ ms}$/cycle) targeting $\Delta \phi^* = 2.0\text{ ms}$, eliminating beat-frequency judder and cutting average display wait from `8.3 ms` to **`~2.0 ms`**.

---

## 6. Experimental Evaluation (`KagamiBench`)

All experiments are reproducible via [bench/run_kagami_bench.py](../bench/run_kagami_bench.py), [bench/generate_figures.py](../bench/generate_figures.py), and `kagami-host --bench-{st444,dmabuf,fec,transport}`. Raw outputs are archived in [bench/results.json](../bench/results.json).

### 6.1 Decoded Bitstream Text/UI Fidelity & Bandwidth vs. Dual-Stream RDP `AVC444v2` (1080p60)

![Fig 1. Decoded UI/Text-Region Visual Fidelity](figures/fig1_text_psnr.svg)

![Fig 5. Total Bandwidth: Dual-Stream RDP AVC444v2 vs. Scroll-Aware ST-444 & Static Skip](figures/fig5_scroll_st444_vs_avc444.svg)

To avoid a strawman comparison against 4:2:0-only streamers, `KagamiBench` implements a **real dual-stream AMD VA-API hardware encoder** faithful to Microsoft's `[MS-RDPEGFX]` §2.2.4.4.3 `AVC444v2` specification (Stream 1: full-screen `h264_vaapi` NV12 carrying `Y` + even/even `Cb,Cr`; Stream 2: full-screen `h264_vaapi` NV12 carrying all remaining 3/4 full-resolution `Cb,Cr` phases across its Luma and UV planes). All codecs were encoded and decoded over **1.0 s (60 frames @ `1920×1080`, 60 fps, BT.709)** on real AMD Radeon 780M VCN 4.0 silicon:

| Workload (1.0 s / 60 frames @ 1080p60) | System / Codec | UI/Text PSNR (dB) | Pixel Error vs. Sunshine ($\text{MSE}^{-1}$) | UI/Text SSIM | Total Bitrate (Mbps) | Host Enc (ms/f) |
|---|---|---|---|---|---|---|
| **Galgame / Visual Novel** (`28.9%` text box, 1 page-turn/s) | KRDP H.264 4:2:0 | `29.40` | `0.93×` (`-0.33 dB`) | `0.9806` | `4.93` | `2.92` |
| | Sunshine HEVC 4:2:0 | `29.73` | `1.0×` (Baseline) | `0.9823` | `3.89` | `2.90` |
| | MS RDP `AVC444v2` (2× H.264) | `33.42` | `2.3×` (`+3.69 dB`) | `0.9839` | `11.44` (`4.93+6.51`) | `5.75` |
| | **Kagami HEVC + ST-444** | **`43.43`** | **`23.4×` less err** (`+13.70 dB`) | **`0.9988`** | `4.81` (`+0.93`) | `2.90` |
| | **Kagami AV1 + ST-444** | **`43.15`** | **`22.0×` less err** (`+13.42 dB`) | **`0.9982`** | **`3.08` (`-20.8%`)** | **`2.73`** |
| **Dark IDE Smooth Scroll** (`12 px/f = 720 px/s`, `100%` text) | KRDP H.264 4:2:0 | `23.10` | `0.99×` (`-0.06 dB`) | `0.9251` | `18.13` | `3.03` |
| | Sunshine HEVC 4:2:0 | `23.16` | `1.0×` (Baseline) | `0.9282` | `16.80` | `2.91` |
| | MS RDP `AVC444v2` (2× H.264) | `21.81` | `0.73×` (`-1.35 dB`) | `0.8230` | `44.14` (`18.13+26.01`) | `5.86` |
| | Naive ST-444 (no scroll shift) | `42.94` | `95.1×` less err (`+19.78 dB`) | `0.9986` | `283.69` (`+266.89`) | — |
| | **Kagami HEVC + Scroll ST-444** | **`42.94`** | **`95.1×` less err** (`+19.78 dB`) | **`0.9986`** | **`19.98` (`+3.18`)** | `2.91` |
| | **Kagami AV1 + Scroll ST-444** | **`42.49`** | **`85.7×` less err** (`+19.33 dB`) | **`0.9985`** | **`17.72` (`+3.18`)** | `2.92` |
| **3D FPS + Corner HUD** (`5.4%` HUD @ 4 Hz, 60fps 3D) | KRDP H.264 4:2:0 | `22.33` | `0.95×` (`-0.23 dB`) | `0.7729` | `16.73` | `2.95` |
| | Sunshine HEVC 4:2:0 | `22.56` | `1.0×` (Baseline) | `0.7624` | `17.30` | `2.91` |
| | MS RDP `AVC444v2` (2× H.264) | `23.33` | `1.2×` (`+0.77 dB`) | `0.5939` | `44.36` (`16.73+27.63`) | `5.79` |
| | **Kagami HEVC + ST-444** | **`40.35`** | **`60.1×` less err** (`+17.79 dB`) | `0.7669` | `17.89` (`+0.59`) | `2.91` |
| | **Kagami AV1 + ST-444** | **`34.48`** | **`15.6×` less err** (`+11.92 dB`) | `0.6656` | **`16.15` (`-6.6%`)** | `2.85` |
| **Static Reading / Idle** (`0%` pixel change, 1.0 s) | KRDP H.264 4:2:0 | `29.26` | `0.98×` (`-0.07 dB`) | `0.9685` | `5.33` | `2.92` |
| | Sunshine HEVC 4:2:0 | `29.33` | `1.0×` (Baseline) | `0.9688` | `6.41` | `2.88` |
| | MS RDP `AVC444v2` (2× H.264) | `33.04` | `2.3×` (`+3.71 dB`) | `0.9808` | `6.81` (`5.33+1.49`) | `5.71` |
| | **Kagami HEVC + Static Skip** | **`43.36`** | **`25.3×` less err** (`+14.03 dB`) | **`0.9985`** | **`0.11` (`58×` less)** | `0.05` |
| | **Kagami AV1 + Static Skip** | **`43.02`** | **`23.4×` less err** (`+13.69 dB`) | **`0.9983`** | **`0.06` (`107×` less)** | `0.05` |

> **Interpreting Logarithmic dB Gains**: Because $\text{PSNR} = 10 \log_{10}(255^2 / \text{MSE})$, every `+10 dB` cuts pixel mean-squared error by **10×**. `22–30 dB` (YUV 4:2:0 hardware ceiling, capped at `25.08 dB` on colored syntax text even at infinite bitrate) exhibits visible color fringing and soft glyph edges, whereas **`> 40 dB` (`SSIM 0.9985+`)** crosses the broadcast perceptually-lossless threshold — making **`+13.7` to `+19.8 dB`** a **`23.4×` to `95.1×`** reduction in reconstruction error.

**Key Takeaways**:
- **Why Dual-Stream `AVC444v2` Loses to Selective ST-444**: Encoding a second full-screen H.264 auxiliary chroma stream doubles VCN 4.0 GPU encode latency (`2.9 → 5.8 ms/f`) and wastes **`27.63 Mbps`** encoding chroma residuals of fast 3D background motion (`44.36 Mbps` total vs. Kagami HEVC+ST-444's `17.89 Mbps` — **`2.48×` less bandwidth** and **`+17.02 dB`** crisper HUDs). Even on 100% scrolling code, H.264 quantization in Stream 2 blurs dense 1–2 px chroma (`21.81 dB` at `44.14 Mbps`), whereas Kagami's lossless QOI-CbCr edge strip maintains **`42.94 dB` (`SSIM 0.9986`) at `19.98 Mbps` (`2.21×` less bandwidth)**.
- **Ablation Proof of Tight-Strip Scroll-Aware ST-444**: Without GPU scroll shifting, naive ST-444 emits `266.89 Mbps` during 720 px/s full-screen IDE scrolling; tight `|scroll_dy|`-tall edge strips slash chroma overhead **`83.9×`** to **`3.18 Mbps`**.
- **AV1 + ST-444 Strictly Dominates 4:2:0 Game Streamers**: On Galgame (`3.08` vs `3.89 Mbps`, `-20.8%`), 3D FPS+HUD (`16.15` vs `17.30 Mbps`, `-6.6%`), and Static Reading (`0.06` vs `6.41 Mbps`, `-99.1%`), **Kagami AV1 + ST-444** delivers **`+11.92` to `+19.33 dB`** higher text clarity at **lower total bitrate** than Sunshine HEVC 4:2:0.
- In the isolated `kagami-host --bench-st444` silicon microbenchmark, direct `hevc_vaapi` with 11 merged hardware ROI boxes ran in **`4.09 ms/frame`** (`39.7 KiB/f`, shifting +12.5% bits into text regions vs `35.3 KiB/f` unguided) and `av1_vaapi` in **`8.45 ms/frame`** (`27.5 KiB/f`).

### 6.2 Zero-Copy Multi-Plane DCC DMA-BUF vs. `wl_shm` CPU-Copy

![Fig 2. Host Capture + Encode Latency: Zero-Copy DMA-BUF vs. wl_shm CPU-Copy](figures/fig2_dmabuf_speedup.svg)

Measured via `kagami-host --bench-dmabuf` (30 frames/run, real AMD Radeon 780M RDNA3 DCC buffers):

| Resolution | Codec | Legacy `wl_shm` CPU-Copy (ms) | Embedded `wlroots-0.20` DMA-BUF (ms) | Speedup |
|---|---|---|---|---|
| `1920×1080` | `hevc_vaapi` | `5.05` | **`3.63`** | **`1.39×`** (`-1.42 ms`) |
| `1920×1080` | `av1_vaapi` | `9.04` | **`7.03`** | **`1.29×`** (`-2.01 ms`) |
| `2560×1440` | `hevc_vaapi` | `9.24` | **`5.99`** | **`1.54×`** (`-3.25 ms`) |
| `2560×1440` | `av1_vaapi` | `13.54` | **`10.89`** | **`1.24×`** (`-2.65 ms`) |

At `2560×1440`, eliminating CPU readback moves HEVC encoding from `9.24 ms` (exceeding 120 fps's `8.33 ms` frame budget) cleanly down to **`5.99 ms`**, unlocking native 120 fps streaming on ProMotion Retina screens.

### 6.3 Cross-Layer QUIC Transport Ablation Under Gilbert-Elliott Burst Loss

![Fig 3. Cross-Layer QUIC vs. Baselines Under Gilbert-Elliott Wi-Fi Burst Loss](figures/fig3_transport_ablation.svg)

Measured via `kagami-host --bench-transport` (`60 fps`, `36 KiB/frame`, `RTT = 6.0 ms`, `600 frames/run`):

| Channel Profile | Mode | P50 (ms) | P95 (ms) | P99 (ms) | Stall Ratio | Avg FEC |
|---|---|---|---|---|---|---|
| **Clean LAN (`0%`)** | TCP/Reliable (RDP) | `3.7` | `4.4` | `4.5` | `0.0%` | `0.0%` |
| | Fixed-15% RS-FEC | `4.1` | `4.8` | `4.9` | `0.0%` | `15.0%` |
| | **Kagami Cross-Layer** | **`3.7`** | **`4.4`** | **`4.5`** | **`0.0%`** | **`0.0%`** |
| **Mild Random (`2%`, $L_b=1.2$)** | TCP/Reliable (RDP) | `10.3` | `41.5` | `57.0` | `45.7%` | `0.0%` |
| | UDP+PLI (No FEC) | `14.9` | `21.0` | `21.1` | `83.3%` | `0.0%` |
| | Fixed-15% RS-FEC | `4.1` | `4.8` | `4.9` | `0.0%` | `15.0%` |
| | **Kagami Cross-Layer** | **`4.1`** | **`4.8`** | **`4.9`** | **`0.0%`** | **`10.4%`** |
| **Wi-Fi Burst (`5%`, $L_b=3.0$)** | TCP/Reliable (RDP) | `69.2` | `153.1` | `172.2` | `50.0%` | `0.0%` |
| | UDP+PLI (No FEC) | `15.0` | `20.9` | `21.1` | `87.3%` | `0.0%` |
| | Fixed-15% RS-FEC | `4.3` | `13.2` | `13.9` | `9.3%` | `15.0%` |
| | **Kagami Cross-Layer** | **`4.2`** | **`4.9`** | **`12.4`** | **`0.8%`** | `28.2%` |
| **Heavy Burst (`10%`, $L_b=4.0$)** | TCP/Reliable (RDP) | `175.7` | `184.3` | `184.4` | `64.8%` | `0.0%` |
| | Fixed-15% RS-FEC | `4.4` | `13.7` | `14.0` | `25.3%` | `15.0%` |
| | **Kagami Cross-Layer** | **`4.2`** | **`12.1`** | **`12.6`** | **`2.3%`** | `37.5%` |

Additionally, `kagami-host --bench-fec` confirms **100.0% byte-exact recovery** across 1%/5%/10% loss on 64 KiB frames at **`330.7 / 184.7 / 136.5 MB/s`** encode and **`1,438.2 / 433.4 / 252.8 MB/s`** decode throughput (sub-millisecond per frame).

### 6.4 End-to-End Hardware LAN Validation (`nolan-arch` ↔ `nolan-mac`)

![Fig 4. End-to-End Motion-to-Photon Pipeline Breakdown](figures/fig4_pipeline_breakdown.svg)

Live measurements across the in-room 5 GHz Wi-Fi 6 link (`1200.9 Mbps` symmetric, `-19 dBm`):
- **Kagami AV1 SCC (`vaav1enc palette-mode + intrabc` → Apple M5 VideoToolbox AV1)**: **`59.9 fps`**, **`3.33 ms` QUIC RTT**, **`1.56 ms` hardware decode**, `0` drops, `0` decode failures, `0.2 s` first visible frame (`100.0%` Metal GPU readback).
- **Kagami HEVC + Live Retina 1:1 Resize (`2560×1440 @ 2.0×`)**: **`4.18 ms` QUIC RTT**, dynamic `ResizeSession(2560, 1440, 2.0)` completed live in `< 50 ms`, `0` decode failures, `100.0%` Metal GPU readback.
- **Kagami 1.0 Live ST-444 Metal Fusion Verification (`nolan-arch` ↔ `nolan-mac`)**: Both **HEVC + 32-ROI + ST-444** (`4.84 ms` RTT, `2.60 ms` decode, `0.2 s` first visible) and **AV1 SCC + ST-444** (`5.57 ms` RTT, `2.50 ms` decode, `0.1 s` first visible) verified end-to-end with `0` drops, `0` decode failures, and `100.0%` Metal GPU non-black readback.
- **Baseline Comparisons on Same Machines**:
  - **KRDP 6.8.4**: `3.82 ms` TCP `:3389` RTT, VA-API H.264 only (no HEVC/AV1, no audio, no isolated per-app headless sandbox, TCP HoL vulnerable).
  - **RustDesk 1.5.5**: `63 ms` TCP punch-hole via relay, `h265: false`, `ffmpeg_ram` H.264 capped at `30 fps`.
- **Host Daemon Idle Efficiency**: `kagami-host.service` consumes **`20.7 MiB` RAM**, **`0%` GPU**, and `183 ms` total CPU over 104 s idle (`systemctl --user status`).

### 6.5 Zero-Human Full-Stack Automated E2E QA Suite (`kagami-host --qa-suite`)

Manual GUI testing of interactive streaming pipelines is slow and misses cross-layer regressions (e.g., silent black frames, broken AV1 OBU headers, stuck resize transitions, or dropped audio streams). Inspired by systems testbeds (*Salsify*, MMSys MoQ, Wolf CI), [host-rs/src/qa_suite.rs](../host-rs/src/qa_suite.rs) embeds a self-contained IETF QUIC v1 verification client (`kagami-host --qa-suite`) that deterministically validates **8 full-stack invariants** against a live `kagami-host` daemon in **`7.33 s`** with zero human interaction:

```text
=== Kagami Zero-Human Full-Stack E2E QA Suite (127.0.0.1:48910) ===
[PASS 1/8] QUIC Handshake & Catalog (6 apps, RTT=0.08 ms)
[PASS 2/8] HEVC + 32-ROI + ST-444 E2E (rx=105f, dec=105f, nonBlack=100.0%, st444_tiles=817, kf=39ms)
[PASS 4/8] Interactive Input Plane (0x02) -> Live Pixel Verification (csum 32084748 -> 32080298)
[PASS 3/8] Hardware AV1 OBU E2E (rx=72f, dec=72f, nonBlack=100.0%, seqHdr=true)
[PASS 5/8] Headless Wayland + Live Retina Resize (1280x720 -> 1920x1080@2x) + Opus Audio (48kHz stereo OK, pkts=150)
[PASS 7/8] Cross-Layer Congestion & Gilbert-Elliott RS-FEC Feedback (state=overusing, video_br=9043kbps, fec=38%)
[PASS 6/8] Reconnect Cached IDR Instant Replay (first_idr=0.5 ms < 500 ms)
[PASS 8/8] Clean StopSession Teardown (active_session=None, 0% GPU)
=== ALL 8/8 ZERO-HUMAN E2E QA SCENARIOS PASSED in 7.33s ===
```

Every media scenario decodes the real QUIC-received hardware bitstreams with `ffmpeg` (verifying `>= 80%` non-black pixels and frame checksum mutations across injected `0x02` mouse/click events), round-trips live ST-444 QOI-CbCr wire payloads tile-by-tile, validates live Wayland `ResizeSession(1920, 1080, 2.0)` + 48 kHz Opus audio delivery, and asserts `< 500 ms` cached IDR reconnect and `0%` GPU session teardown.

---

## 7. Real-World Systems Lessons & Engineering Pitfalls

1. **AMD RDNA3 Multi-Plane DCC `DRM_PRIME_2` Import**: Passing a DRM fourcc (`XR24`) in `VADRMPRIMESurfaceDescriptor.fourcc` or omitting plane 1 (DCC metadata) causes silent `vaCreateSurfaces` failure; splitting `VA_FOURCC_BGRX` vs `DRM_FORMAT_XRGB8888`, querying true GEM BO size via `lseek(fd, 0, SEEK_END)`, and forwarding all `n_planes` enables clean zero-copy VA-API import.
2. **KDE 6 Fractional Scaling Phase Offset (`2560×1600 @ 1.75×`)**: `RemoteDesktop.NotifyPointerMotionAbsolute` expects KWin's *logical* stream coordinates (`1463×914`), not physical PipeWire buffer dimensions (`2560×1600`), causing a subtle progressive cursor phase offset if mismatched.
3. **KDE 6 XDG Portal Persistence & Lock Screen Traps**: `ScreenCast.SelectSources` rejects `persist_mode`/`restore_token` on combined sessions (`Remote desktop sessions cannot persist`); tokens belong exclusively on `RemoteDesktop.SelectDevices`. Furthermore, `kscreenlocker` silently outputs pure black PipeWire frames with zero error, requiring upfront `org.freedesktop.ScreenSaver.GetActive` detection.
4. **Apple `Network.framework` 512 Uni-Stream Exhaustion**: Opening a new QUIC unidirectional stream per keyframe exhausts Apple's default stream credit window after ~20 minutes; switching to a single persistent video uni-stream (rotated only on real congestion lag) + `initialMaxStreamsUnidirectional = 65535` eliminates mid-session freezes permanently.
5. **QUIC Control Starvation by Full-Frame Lossless Bursts**: Emitting uncompressed 2–5 MiB full-frame 2K PNGs starved `Ping/Pong` RTT to ~100 ms until replaced by bounded ST-444 chroma patches (`<= 180 KiB`) + Priority-100 control stream scheduling.

---

## 8. Limitations & Open Engineering Frontiers

- **Live KDE Desktop ST-444 & Cursor Bitmap Metadata**: While embedded headless sessions already leverage zero-copy DMA-BUF, hardware ROI, ST-444, and `wp_cursor_shape_v1`, the `live-desktop` KDE portal path currently uses zero-copy PipeWire DMA-BUF + `cursor_mode=1` (0 ms local cursor without custom KDE bitmap sync); reading `SPA_META_Cursor` directly via `libpipewire` would add full custom cursor bitmaps on KDE too.
- **10-Bit HDR (`P010`) Extension**: Both AMD VCN 4.0 (`VAProfileHEVCMain10`) and Apple M5 Liquid Retina XDR support 10-bit PQ HDR; extending ST-444 chroma textures to `rg16Unorm` + `rgba16Float` Metal EDR rendering is a natural next step.
- **Mobile & Touch Projection**: `StreamCore` is already platform-agnostic Swift; wrapping it in an iPadOS/iOS touch + game-controller UI requires zero protocol changes.

---

## Reproduction Commands

```bash
# 1. Host unit tests & built-in silicon benchmarks (Linux host with VA-API + wlroots-0.20)
cd host-rs
cargo fmt --all -- --check && cargo clippy --all-targets -- -D warnings && cargo test
cargo build --release
./target/release/kagami-host --bench-st444
./target/release/kagami-host --bench-dmabuf
./target/release/kagami-host --bench-fec
./target/release/kagami-host --bench-transport
./target/release/kagami-host --qa-suite     # Runs all 8 zero-human full-stack E2E tests against live daemon

# 2. Full KagamiBench bitstream PSNR/SSIM suite, SVG charts & EN/ZH PDF reports
python3 bench/run_kagami_bench.py host-rs/target/release/kagami-host bench/results.json
python3 bench/generate_figures.py
python3 docs/build_pdfs.py

# 3. Native Apple client verification (macOS 14+, Swift 6+)
cd client-apple
swift format lint --strict --configuration .swift-format --recursive Sources Tests Package.swift
swift test
./scripts/bundle-mac-app.sh /Applications/Kagami.app
```
