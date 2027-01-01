# Kagami: Breaking the Pareto Frontier Between Remote Desktop Fidelity and Cloud Gaming Latency

**Author**: NolanHo  
**Repository**: `https://github.com/NolanHo/kagami` (Apache-2.0)  
**Testbed Hardware**: AMD Ryzen 7 8840HS + Radeon 780M (VCN 4.0 / RDNA3, Mesa 26.3.3, CachyOS Linux 7.4) ↔ Apple M5 (Liquid Retina XDR `3024×1964 @ 120 Hz` ProMotion + 5K `120 Hz` HiDPI, macOS) over 5 GHz Wi-Fi 6 LAN.

---

## Abstract

Interactive remote computing has historically split into two incompatible extremes. **Remote desktop systems** (Microsoft RDP + Windows App, KRDP, RustDesk) prioritize text legibility, 0 ms local hardware cursors, and dynamic Retina DPI scaling, yet collapse under 60/120 fps motion or Wi-Fi burst loss due to TCP Head-of-Line (HoL) blocking and heavy dual-stream chroma overhead. Conversely, **game streamers** (Sunshine + Moonlight, Parsec) deliver low-latency 3D video via hardware YUV 4:2:0 encoding, but visibly blur small colored UI fonts, hijack physical monitors, and lack native window lifecycle integration.

We present **Kagami (鏡)**, an open-source **Native Cloud App Projection Engine** written in Rust and Swift that breaks this Pareto frontier across five tightly coupled mechanisms:

1. **ST-444 Selective 4:4:4 Chroma-Boost + 32-Region VA-API Hardware ROI**: A real-time `64×64` semantic tile classifier separates active text/UI from 3D/natural motion, drives native AMD VCN 4.0 `VAEncMiscParameterTypeROI` ($\Delta\text{QP} \approx -14$) for sharp full-resolution luma, and transmits QOI-compressed BT.709 `(Cb, Cr)` chroma *exclusively* for active text tiles — reconstructed in `< 0.05 ms` by a single-pass Apple Metal fragment shader.
2. **Embedded `wlroots-0.20` Multi-Plane DCC Zero-Copy Compositor & Atlas-Cropped Rootless Multi-Windowing**: Eliminates `wl_shm` CPU copies by importing RDNA3 multi-plane DCC GPU buffers directly into VA-API (`DRM_PRIME_2`), while packing `N` remote `xdg_toplevel` windows onto a single hardware encode/decode stream projected as `N` independent native macOS `NSWindow`s.
3. **0 ms Local 120 Hz Hardware Cursor + Pixel-Exact Retina 1:1 Dynamic Scaling + Cross-Host VSync PLL**: Strips cursors from video (`cursor_mode=1` / `wp_cursor_shape_v1`), negotiates physical Retina `backingScaleFactor` dynamically, and phase-locks host capture to macOS `CVDisplayLink` (`2.0 ms` arrival lead).
4. **Cross-Layer Frame-Semantic QUIC Scheduling + Gilbert-Elliott Adaptive RS-FEC**: Pairs an online 2-state Markov burst-loss estimator with systematic Cauchy Reed-Solomon `GF(2^8)` FEC over RFC 9221 QUIC Datagrams and Temporal SVC disposable frames, allocating video and parity budgets jointly ($R_v + R_f \le B_{\text{gcc}}$).
5. **Reproducible Silicon Evaluation (`KagamiBench`)**: On real AMD Radeon 780M hardware bitstreams (`1080p60`), Kagami improves UI/text RGB PSNR over Sunshine/Moonlight HEVC 4:2:0 by **`+13.47 dB`** on visual novels (`29.98 → 43.45 dB`, SSIM `0.9986`), **`+19.76 dB`** on scrolling dark-mode IDE code (`22.58 → 42.34 dB`, SSIM `0.9984`), and **`+17.64 dB`** on 3D FPS corner HUDs for only **`+0.19 Mbps` (`0.65%`)** overhead — while **AV1 SCC + ST-444** delivers **`+12.64` to `+18.05 dB`** higher text clarity at **`18.9%–31.7%` lower total bitrate**. Multi-plane DMA-BUF zero-copy cuts `2560×1440` host encode latency **`1.59×`** (`9.20 → 5.80 ms`), and Cross-Layer QUIC slashes stalls **`11.6×`** under 5% Wi-Fi burst loss (`9.3% → 0.8%`; TCP/RDP: `50.0%`, P99 `172.2 ms`).

---

## 1. Motivation & Empirical Deconstruction of Industry Baselines

Evaluating Kagami directly against our two target baselines — **RDP + Windows App (KRDP 6.8.4)** and **Sunshine 2026 + Moonlight** — on an **Apple M5 Liquid Retina XDR (`3024×1964`, `2.0×`, `120 Hz` ProMotion)** display revealed why naive video streamers feel subjectively inferior to Microsoft Windows App during desktop and hybrid UI interaction, and why RDP fails for interactive 60/120 fps applications:

| Dimension | Microsoft RDP / KRDP + Windows App | Sunshine + Moonlight | Kagami 1.0 |
|---|---|---|---|
| **Pointer Feel** | **0 ms** local 120 Hz hardware cursor + shape bitmaps | Video-embedded or captured cursor (15–30 ms drag) | **0 ms** local 120 Hz hardware cursor + `wp_cursor_shape_v1` sync |
| **Text / UI Sharpness** | AVC444v2 (2× full-screen 4:2:0 streams) or ClearCodec; crisp Retina | YUV 4:2:0 only (**22–30 dB** on colored 1–2px text) | **ST-444 Selective 4:4:4 + 32-Region VA-API ROI** (`40–43 dB`, `+0.19–2.8 Mbps`) |
| **Retina 1:1 Scaling** | Dynamic `DISPLAYCONTROL` with `backingScaleFactor` | Fixed monitor mode; bilinear stretch blur on Mac | Auto `ResizeSession(physW, physH, scale)` + Metal `nearest` 1:1 |
| **60/120 fps Motion & 3D** | Limited (KRDP Linux: H.264 only, no HEVC/AV1, no audio) | Excellent (DMA-BUF → VA-API/NVENC → UDP) | **DMA-BUF → HEVC / AV1 SCC** (`3.49 ms` 1080p, `5.80 ms` 1440p) |
| **Wi-Fi Burst Loss (5%)** | Severe TCP HoL blocking (**50% stall, 172 ms P99**) | Static FEC / NACK | **Gilbert-Elliott Adaptive RS-FEC + Temporal SVC** (**0.8% stall, 12.4 ms P99**) |
| **Application Model** | Whole-desktop mirror (or Windows RAIL) | Hijacks physical monitor; fullscreen only | **Headless per-app sandbox + Rootless multi-window (`0%` idle GPU)** |

During early prototyping (`Kagami v0.3`), five concrete implementation bottlenecks accounted for the perceptual gap against Windows App:

1. **Baked-In Video Cursor (`cursor_mode=2`)**: Compositing the cursor into PipeWire frames forced hiding `NSCursor`, imposing full input-capture-encode-network-decode-present latency (~20–35 ms) at 60 Hz onto every pointer motion on a 120 Hz display.
2. **Logical vs. Physical Retina Mismatch**: Resizing headless outputs to macOS logical points (`1512×982`) instead of physical Retina pixels (`3024×1964 @ 2.0×`) caused 2× bilinear upscaling blur.
3. **Chroma Subsampling + Low-Quality Encoder Defaults**: `format=NV12` (4:2:0) with `target-usage=7` visibly softened dark-mode syntax highlighting and CJK strokes during scrolling, where static PNG refinement cannot fire.
4. **Hidden Capture Copies & Pipeline Queuing**: `wl_shm` GPU→CPU readbacks copied `16 MiB` three times per frame at 2.5K, while GStreamer `pipewiresrc ! video/x-raw` discarded `memory:DMABuf` and buffered up to 4 frames (`66 ms`).
5. **Asynchronous Off-VSync Presentation**: Triggering `MTKView.draw()` directly from network decode callbacks fought macOS `CAMetalLayer` VSync cadence, introducing 8–16 ms beat-frequency judder.

Kagami 1.0 eliminates all five root causes systematically.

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

### 6.1 Decoded Bitstream Text/UI Fidelity Across 3 Cloud App Workloads (1080p60)

![Fig 1. Decoded UI/Text-Region Visual Fidelity](figures/fig1_text_psnr.svg)

Real AMD Radeon 780M VCN 4.0 hardware-encoded and decoded bitstreams (`1920×1080 @ 60 fps`, BT.709):

| Workload | System / Codec | UI/Text PSNR (dB) | UI/Text SSIM | Full-Frame PSNR (dB) | Total Bitrate (Mbps) | Δ Text PSNR vs. Sunshine 4:2:0 |
|---|---|---|---|---|---|---|
| **Galgame / Visual Novel** (30% text box) | KRDP H.264 4:2:0 | `29.88` | `0.9818` | `34.76` | `15.29` | `-0.10 dB` |
| | Sunshine HEVC 4:2:0 | `29.98` | `0.9823` | `34.88` | `13.88` | Baseline |
| | **Kagami HEVC + ST-444** | **`43.45`** | **`0.9986`** | **`44.31`** | `14.72` (`+0.84`) | **`+13.47 dB`** |
| | **Kagami AV1 + ST-444** | **`42.62`** | **`0.9982`** | **`43.79`** | **`9.48` (`-31.7%`)** | **`+12.64 dB`** |
| **Dark IDE / SLG Scroll** (100% syntax text) | KRDP H.264 4:2:0 | `22.41` | `0.9185` | `22.41` | `49.29` | `-0.17 dB` |
| | Sunshine HEVC 4:2:0 | `22.58` | `0.9227` | `22.58` | `48.84` | Baseline |
| | **Kagami HEVC + ST-444** | **`42.34`** | **`0.9984`** | **`42.34`** | `51.64` (`+2.80`) | **`+19.76 dB`** |
| | **Kagami AV1 + ST-444** | **`40.63`** | **`0.9974`** | **`40.63`** | **`39.59` (`-18.9%`)** | **`+18.05 dB`** |
| **3D FPS + Corner HUD** (6.8% HUD) | KRDP H.264 4:2:0 | `22.48` | `0.7941` | `25.79` | `28.27` | `-0.17 dB` |
| | Sunshine HEVC 4:2:0 | `22.65` | `0.7661` | `25.76` | `29.08` | Baseline |
| | **Kagami HEVC + ST-444** | **`40.29`** | `0.7717` | **`26.39`** | `29.27` (`+0.19`) | **`+17.64 dB`** |
| | **Kagami AV1 + ST-444** | **`37.76`** | `0.6908` | `24.30` | **`20.71` (`-28.8%`)** | **`+15.11 dB`** |

**Key Takeaways**:
- On real hardware bitstreams, 4:2:0 chroma subsampling caps colored UI text at **`22–30 dB`** regardless of H.264/HEVC/AV1 bitrate. Adding ST-444 boosts text fidelity by **`+13.47` to `+19.76 dB`** (`SSIM 0.9974–0.9986`).
- Because ST-444 scales strictly with *active text area*, a 3D FPS game with corner HUDs (6.8% area) gains **`+17.64 dB`** HUD sharpness for only **`+0.19 Mbps` (`0.65%`)** — whereas full-screen RDP AVC444v2 wastes chroma bitrate across the entire 3D background.
- Combining **AV1 + ST-444** simultaneously **wins on quality (`+12.64` to `+18.05 dB`) AND saves `18.9%–31.7%` bandwidth** over HEVC 4:2:0.
- In the isolated `kagami-host --bench-st444` silicon microbenchmark, direct `hevc_vaapi` with 11 merged hardware ROI boxes ran in **`4.32 ms/frame`** (`39.7 KiB/f`, shifting +12.5% bits into text regions vs `35.3 KiB/f` unguided) and `av1_vaapi` in **`7.13 ms/frame`** (`27.5 KiB/f`).

### 6.2 Zero-Copy Multi-Plane DCC DMA-BUF vs. `wl_shm` CPU-Copy

![Fig 2. Host Capture + Encode Latency: Zero-Copy DMA-BUF vs. wl_shm CPU-Copy](figures/fig2_dmabuf_speedup.svg)

Measured via `kagami-host --bench-dmabuf` (30 frames/run, real AMD Radeon 780M RDNA3 DCC buffers):

| Resolution | Codec | Legacy `wl_shm` CPU-Copy (ms) | Embedded `wlroots-0.20` DMA-BUF (ms) | Speedup |
|---|---|---|---|---|
| `1920×1080` | `hevc_vaapi` | `5.57` | **`3.49`** | **`1.60×`** (`-2.08 ms`) |
| `1920×1080` | `av1_vaapi` | `8.90` | **`7.29`** | **`1.22×`** (`-1.61 ms`) |
| `2560×1440` | `hevc_vaapi` | `9.20` | **`5.80`** | **`1.59×`** (`-3.40 ms`) |
| `2560×1440` | `av1_vaapi` | `13.79` | **`10.76`** | **`1.28×`** (`-3.03 ms`) |

At `2560×1440`, eliminating CPU readback moves HEVC encoding from `9.20 ms` (exceeding 120 fps's `8.33 ms` frame budget) cleanly down to **`5.80 ms`**, unlocking native 120 fps streaming on ProMotion Retina screens.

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

Additionally, `kagami-host --bench-fec` confirms **100.0% byte-exact recovery** across 1%/5%/10% loss on 64 KiB frames at **`333.0 / 187.2 / 140.2 MB/s`** encode and **`1,492.2 / 435.6 / 262.0 MB/s`** decode throughput (sub-millisecond per frame).

### 6.4 End-to-End Hardware LAN Validation (`nolan-arch` ↔ `nolan-mac`)

![Fig 4. End-to-End Motion-to-Photon Pipeline Breakdown](figures/fig4_pipeline_breakdown.svg)

Live measurements across the in-room 5 GHz Wi-Fi 6 link (`1200.9 Mbps` symmetric, `-19 dBm`):
- **Kagami AV1 SCC (`vaav1enc palette-mode + intrabc` → Apple M5 VideoToolbox AV1)**: **`59.9 fps`**, **`3.33 ms` QUIC RTT**, **`1.56 ms` hardware decode**, `0` drops, `0` decode failures, `0.2 s` first visible frame (`100.0%` Metal GPU readback).
- **Kagami HEVC + Live Retina 1:1 Resize (`2560×1440 @ 2.0×`)**: **`4.18 ms` QUIC RTT**, dynamic `ResizeSession(2560, 1440, 2.0)` completed live in `< 50 ms`, `0` decode failures, `100.0%` Metal GPU readback.
- **Baseline Comparisons on Same Machines**:
  - **KRDP 6.8.4**: `3.82 ms` TCP `:3389` RTT, VA-API H.264 only (no HEVC/AV1, no audio, no isolated per-app headless sandbox, TCP HoL vulnerable).
  - **RustDesk 1.5.5**: `63 ms` TCP punch-hole via relay, `h265: false`, `ffmpeg_ram` H.264 capped at `30 fps`.
- **Host Daemon Idle Efficiency**: `kagami-host.service` consumes **`20.7 MiB` RAM**, **`0%` GPU**, and `183 ms` total CPU over 104 s idle (`systemctl --user status`).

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

# 2. Full KagamiBench bitstream PSNR/SSIM suite + SVG figure regeneration
python3 bench/run_kagami_bench.py host-rs/target/release/kagami-host bench/results.json
python3 bench/generate_figures.py

# 3. Native Apple client verification (macOS 14+, Swift 6+)
cd client-apple
swift format lint --strict --configuration .swift-format --recursive Sources Tests Package.swift
swift test
./scripts/bundle-mac-app.sh /Applications/Kagami.app
```
