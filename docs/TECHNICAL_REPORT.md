# Kagami: Selective 4:4:4 Chroma Fusion and Cross-Layer QUIC for Low-Latency Remote Application Projection

**Nolan Ho**  
Technical Report · January 2027

---

## Abstract

Interactive remote computing systems have historically occupied two disjoint regions of the fidelity–latency design space. Remote desktop protocols (e.g., Microsoft RDP [1], KRDP, RustDesk) emphasize sub-pixel text clarity, zero-latency local cursors, and dynamic high-DPI scaling, yet suffer severe stalls under 60–120 Hz motion or wireless burst loss due to TCP head-of-line (HoL) blocking and dual-stream chroma overhead. Conversely, low-latency game streamers (e.g., Sunshine/Moonlight [6], Parsec) exploit hardware YUV 4:2:0 encoding for sub-frame 3D latency, but visibly degrade colored UI typography, hijack physical host displays, and lack window-level lifecycle semantics.

We present **Kagami**, an end-to-end cross-platform remote application projection system (Linux and Windows 11 hosts paired with native macOS and Windows 11 clients) designed to break this Pareto frontier across five co-designed layers: (1) **Scroll-Aware ST-444**, a semantic `64×64` tile classifier that couples hardware Region-of-Interest (ROI) encoding (32-region VA-API $\Delta\text{QP} \approx -14$ on Linux; DXGI `GetFrameDirtyRects` `15.1×` incremental scanning on Windows 11) with a lossless QOI-inspired `(Cb, Cr)` chroma sideband, GPU-side VRAM scroll shifting (`83.9×` scrolling traffic reduction), and zero-bandwidth static frame suppression (`58×–107×` idle reduction); (2) **cross-platform zero-copy GPU capture and compositing**—an embedded `wlroots-0.20` headless compositor exporting multi-plane RDNA3 Delta Color Compression (DCC) buffers zero-copy via `DRM_PRIME_2` with $O(1)$ rootless atlas multi-windowing on Linux, alongside a `DXGI` → `ID3D11VideoProcessor` → `AV_PIX_FMT_D3D11` zero-copy encode pipeline and `D3D11VA` + single-pass HLSL 5.0 ST-444 WinUI 3 client on Windows 11; (3) **zero-latency local cursor synchronization**, **pixel-exact arbitrary dynamic window resolution and Per-Monitor HiDPI scaling** (Wayland fractional scaling on Linux; WHQL Indirect Display Driver `IOCTL` mode synthesis plus `DisplayConfigSetDeviceInfo` DPI sync on Windows 11), and a cross-host `CVDisplayLink` VSync phase-locked loop (PLL); (4) **cross-layer frame-semantic QUIC scheduling** combining a Gilbert-Elliott burst-loss estimator [14] with systematic Cauchy Reed-Solomon `GF(2^8)` FEC over RFC 9221 datagrams [11] under a joint rate constraint ($R_v + R_f \le B_{\text{gcc}}$); and (5) an **automated 8-scenario end-to-end QUIC verification suite** that validates real decoded bitstreams, input-to-pixel causality, dynamic HiDPI resizing, audio delivery, and congestion control in `7.33 s`.

Evaluated on real AMD Radeon 780M (VCN 4.0) ↔ Apple M5 hardware over 5 GHz Wi-Fi 6 across 60-frame 1080p60 workloads, Kagami raises text-region RGB PSNR over HEVC 4:2:0 streaming by **`+13.70 dB`** on visual novels (`23.4×` lower MSE, SSIM `0.9988`), **`+19.78 dB`** on 720 px/s scrolling dark-mode IDE code (`95.1×` lower MSE, SSIM `0.9986`), and **`+17.79 dB`** on 3D HUD overlays (`60.1×` lower MSE), while consuming **`2.21×–3.71×` less bandwidth** and **`~2×` less GPU encode time** than a hardware dual-stream implementation of `[MS-RDPEGFX]` `AVC444v2` [1]. Multi-plane DMA-BUF zero-copy accelerates Linux `2560×1440` host encoding by **`1.54×`** (`9.24 → 5.99 ms`), and cross-layer QUIC reduces 5% burst-loss stalls by **`11.6×`** over fixed 15% FEC (`9.3% → 0.8%`) and **`62.5×`** over TCP/RDP (`50.0%`, P99 `172.2 ms`). On a secondary Windows 11 Pro 24H2 host (AMD Ryzen 7 5800H / Radeon Vega), Kagami's D3D11 zero-copy pipeline encodes 1080p HEVC in **`3.45 ms` (`289.5 fps`, `1.63×` faster)** and `2560×1600` HEVC in **`5.46 ms` (`183.1 fps`, `1.86×` faster)**, accelerates WinUI 3 client decode-and-render by **`13.8×`** (`7.18 → 0.52 ms`), bypasses native Windows RDP's `32 Hz` virtual-adapter ceiling to deliver live 60 Hz ST-444 + WASAPI Opus desktop projection (`54.7 ms` cold start, `3.24 ms` LAN RTT, `0.00–0.06 Mbps` idle), and executes pixel-exact mid-stream arbitrary resizing (`1512×982 → 2144×1340 @ 2.0×`) with zero frame drops.

---

## 1. Introduction

Modern interactive workloads frequently mix high-frequency natural motion with razor-sharp, sub-pixel colored typography—for example, visual novels with animated scenes beneath CJK/Latin dialogue boxes, grand strategy titles with dense telemetry grids, dark-mode IDEs during continuous scrolling, and 3D applications overlaid with corner HUDs. Projecting such applications remotely from a Linux workstation to a high-DPI 120 Hz laptop display exposes a fundamental architectural split between existing remote display paradigms.

**Remote desktop protocols** such as Microsoft RDP (`[MS-RDPEGFX]` `AVC444v2`) [1] and Citrix HDX [3] preserve text crispness, dynamic HiDPI negotiation, and zero-latency local pointer rendering. However, desktop-oriented designs suffer two structural limitations: (i) reliable TCP framing introduces catastrophic head-of-line (HoL) stalls under correlated wireless packet loss, and (ii) full-screen dual-stream 4:4:4 chroma coding doubles hardware encode/decode cost while wasting chroma bandwidth over motion-heavy regions where 4:2:0 subsampling is imperceptible.

**Game streaming systems** such as Sunshine/Moonlight [6] and Wolf [7] approach the hardware silicon latency floor (`3–6 ms` per frame) via zero-copy GPU capture and UDP transport, yet remain constrained by YUV 4:2:0 video-only pipelines. On consumer GPUs (AMD VCN, Intel QSV), hardware video encoders discard 75% of chroma samples, imposing a hard reconstruction ceiling of `~22–30 dB` PSNR on colored 1–2 px text regardless of bitrate. Furthermore, full-monitor capture hijacks physical displays, imposes 20–35 ms end-to-end latency on video-embedded cursors, and continuously transmits `3–6 Mbps` even on completely static screens.

![Figure 1: Pareto frontier analysis and multi-metric improvement factors across canonical workloads.](figures/fig6_pareto_frontier.svg)

Figure 1 illustrates how **Kagami** reconciles these competing requirements. On pure 3D motion, Kagami matches the single-encoder VCN 4.0 silicon floor (`3.63 ms` at 1080p, `5.99 ms` at 1440p) through an embedded `wlroots-0.20` multi-plane DCC zero-copy pipeline. Simultaneously, because PSNR is logarithmic ($\text{MSE Ratio} = 10^{\Delta\text{PSNR}/10}$), Kagami's `+13.7` to `+19.8 dB` gains over 4:2:0 streamers correspond to **`23.4×` to `95.1×` lower pixel mean-squared error**, crossing the `40 dB` perceptually lossless threshold while adding `0.0 ms` local 120 Hz cursors, `58×–107×` static idle bandwidth reduction, rootless multi-windowing, and burst-resilient QUIC FEC.

| Dimension | MS RDP / KRDP [1] | Sunshine / Moonlight [6] | Kagami | Quantitative Gap |
|---|---|---|---|---|
| 3D HW Encode Latency | H.264 only (KRDP) | `~3–6 ms` (VCN floor) | **`3.63 ms` (1080p) / `5.99 ms` (1440p)** | Silicon-floor parity |
| Text / UI Fidelity (Log MSE) | `21.8–33.4 dB` (dual H.264) | `22.6–29.7 dB` (4:2:0) | **`40.4–43.4 dB` (`SSIM 0.9986`)** | **`23.4×–95.1×` lower MSE** |
| Static Reading Bandwidth | `6.81 Mbps` (continuous) | `6.41 Mbps` (60 fps) | **`0.06–0.11 Mbps` (1 Hz skip)** | **`58×–107×` lower idle BW** |
| Local Pointer Latency | `0.0 ms` (HW cursor) | `20–35 ms` (video cursor) | **`0.0 ms` (`wp_cursor_shape_v1`)** | Zero-latency pointer |
| Display / Window Model | Full desktop or RAIL | Physical monitor hijack | **Headless `0%` idle GPU + Rootless** | Per-app window projection |
| 5% Wi-Fi Burst ($L_b=3$) | `50.0%` stall (`172.2 ms` P99) | `9.3%` (Fixed FEC) / `87.3%` (PLI) | **`0.8%` stall (`12.4 ms` P99)** | **`11.6×–62.5×` fewer stalls** |

This report makes four primary contributions:
1. **Scroll-Aware ST-444 + 32-Region Hardware ROI**: A tile-selective hybrid chroma architecture that achieves `>40 dB` 4:4:4 text fidelity on consumer 4:2:0 silicon while cutting scrolling chroma traffic `83.9×` via GPU VRAM blitting and suppressing static idle traffic to `0.06–0.11 Mbps`.
2. **Embedded Multi-Plane DCC Zero-Copy Compositing & Rootless Atlas**: A headless `wlroots-0.20` compositor importing AMD RDNA3 multi-plane DCC buffers directly into VA-API (`DRM_PRIME_2`) and projecting $N$ remote windows over one $O(1)$ hardware video stream.
3. **Cross-Layer Frame-Semantic QUIC Transport & VSync PLL**: Joint `mini-GCC` rate-FEC allocation driven by an online Gilbert-Elliott burst estimator over RFC 9221 datagrams, coupled with display-synchronized capture pacing.
4. **Reproducible Silicon Evaluation & Automated E2E QA**: Rigorous hardware evaluation on AMD Radeon 780M ↔ Apple M5—including a steel-manned hardware dual-stream `[MS-RDPEGFX]` `AVC444v2` baseline—and an 8-scenario zero-human verification harness.

---

## 2. Background and Related Work

Table 1 positions Kagami relative to fourteen representative commercial remote display engines, open-source Linux/gaming streaming stacks, and recent networked multimedia systems.

| System / Protocol | Availability | Transport | Text / 4:4:4 Coding | Zero-Copy Headless Linux | Rootless Windows | Primary Architectural Limitation |
|---|---|---|---|---|---|---|
| Amazon DCV [2] | Proprietary | QUIC (Streams+Dgram) | Adaptive ROI + full 4:4:4 + skip | Partial (X11/NVENC) | No | Closed-source; lacks Wayland DCC DMA-BUF & rootless atlas |
| Citrix HDX [3] | Proprietary | EDT (UDP) / TCP | Selective H.264/H.265 + BUD | Enterprise VDA | Seamless | Proprietary enterprise VDI stack |
| MS RDP AVC444v2 [1] | Open Spec / Prop. | TCP / UDP-FEC | Dual full-screen H.264 4:2:0 | KRDP lacks AVC444/HEVC | Windows RAIL | 2× encode/decode load; wastes chroma on 3D; TCP HoL |
| HP PCoIP Ultra [4] | Proprietary | UDP | CPU/GPU progressive lossless | Workstation agent | No | Proprietary workstation licensing |
| Parsec / AnyDesk [5] | Proprietary | UDP / DTLS | Paid 4:4:4; `DeskRT` scroll/skip | Limited Wayland | No | Closed-source; continuous 4:2:0 on free tier |
| Sunshine / Apollo [6] | Open Source | RTP/UDP | YUV 4:2:0 video only | KMS / PipeWire | No | No 4:4:4, no ROI, no 0 ms cursor, hijacks monitor |
| Wolf [7] | Open Source | Moonlight RTP/UDP | YUV 4:2:0 video only | `gst-wayland-display` | No | Bound to Moonlight client (4:2:0, no HiDPI/rootless) |
| Xpra [8] / Waypipe [9] | Open Source | TCP / SSH | Per-window PNG/scroll (Xpra) | X11 / Wayland | Yes | Lacks 120 Hz Metal+QUIC (Xpra); Linux-only TCP (Waypipe) |
| **Kagami (This Work)** | **Open Source** | **QUIC v1 + GE RS-FEC** | **Scroll ST-444 + 32-ROI + Skip** | **Linux `wlroots` + Win11 DXGI** | **Atlas `NSWindow` / WinUI 3** | **Unifies all five pillars natively across Linux, Windows 11 & macOS** |

**Commercial Hybrid & Scroll-Aware Codecs.** Amazon DCV [2] pioneered QUIC multiplexing with static frame suppression, while Citrix HDX Thinwire [3] and HP PCoIP Ultra [4] introduced build-to-lossless text refinement. AnyDesk's `DeskRT` [5] and Xpra [8] demonstrated scroll-region reuse to avoid retransmitting shifted viewports. Kagami adapts both static frame suppression and vertical scroll reuse into a modern GPU-accelerated pipeline: instead of CPU-side bitmap compositing, scroll shifts execute directly in client Metal VRAM (`MTLBlitCommandEncoder`) over an underlying hardware HEVC/AV1 video stream.

**Dual-Stream 4:4:4 vs. Selective Chroma Fusion.** Microsoft's `[MS-RDPEGFX]` `AVC444v2` [1] achieves 4:4:4 reproduction on 4:2:0 hardware by encoding a second full-resolution auxiliary H.264 stream carrying the remaining three-quarters of `(Cb, Cr)` phases. As our hardware measurements in Section 7.2 confirm, this doubles GPU encoder latency and expends up to `27.63 Mbps` coding chroma residuals across high-motion 3D backgrounds. By restricting lossless `(Cb, Cr)` coding strictly to classifier-selected `ActiveTextUi` tiles and tight newly-exposed scroll strips, Kagami attains higher text fidelity at `2.21×–3.71×` lower total bitrate.

**Low-Latency Video over QUIC & ROI Coding.** Fouladi et al. (*Salsify*, NSDI '18) [12] established tight codec–transport integration to prevent frame-level queuing, inspiring IETF QUIC datagrams (RFC 9221) [11] and Media-over-QUIC (MoQ) architectures. Recent ROI systems such as *EyeNexus* [15] steer encoder quantization budgets via saliency/gaze priors. Kagami extends this paradigm to interactive desktop-plus-gaming projection by combining semantic `64×64` text ROI with Gilbert-Elliott [14] burst-aware Reed-Solomon FEC under a unified `mini-GCC` [13] rate budget.

---

## 3. System Architecture and Wire Protocol

Kagami cleanly separates its cross-platform Rust + C/C++ host daemon (Linux headless daemon: `20.7 MiB` idle RSS, `0%` GPU; Windows 11 standalone PE32+ daemon: `0%` idle GPU, zero external non-OS DLLs beyond dynamic FFmpeg 7.x) from native clients on macOS (zero-dependency Swift over `Network.framework`, `VideoToolbox`, `AudioToolbox`, and `Metal`) and Windows 11 (native WinUI 3 Fluent 2 / Direct3D 11 `SwapChainPanel` / `MsQuic` / `D3D11VA` / HLSL 5.0) via the language-agnostic `kagami/1` wire protocol over IETF QUIC v1 (RFC 9000) [10] with TLS 1.3 certificate pinning and RFC 9221 datagrams [11].

```mermaid
flowchart LR
    subgraph Host["Linux Host (AMD Ryzen 7 8840HS + Radeon 780M VCN 4.0)"]
        App["Linux / Wine / Steam App"] --> Comp["Embedded wlroots-0.20 Compositor"]
        Comp --> Enc["Direct libva + libavcodec Encoder (32-ROI)"]
        Comp --> Cls["ContentClassifier + Scroll ST-444"]
        Enc --> Sched["Cross-Layer QUIC Scheduler"]
        Cls --> Sched
    end
    subgraph Client["macOS Client (Apple M5 + 120 Hz Retina)"]
        Sched --> Rx["Swift StreamCore"]
        Rx --> VT["VideoToolbox HW Decode"]
        Rx --> StDec["St444Decoder + VRAM Shift"]
        VT --> Metal["Single-Pass Metal BT.709 4:4:4 Fusion"]
        StDec --> Metal
        Metal --> Win["Native NSWindow / Rootless WM"]
    end
```

Five logical planes share a single QUIC connection with strict stream prioritization:

| Discriminator | QUIC Transport & Priority | Direction | Payload Semantics |
|---|---|---|---|
| `0x01` | Reliable Bi-Stream (Pri 100) | Client ↔ Host | Length-prefixed JSON control: handshake, catalog, `ResizeSession(w, h, scale)`, `NetworkFeedback`, `CursorShape`, clipboard, rootless WM lifecycle |
| `0x02` | Reliable Bi-Stream (Pri 100) | Client → Host | Compact 4–11 B binary input events; 250 Hz zero-initial-latency motion coalescing & atomic click+move batching |
| `0x10` | Persistent Uni-Stream (Pri 0) | Host → Client | 40 B big-endian header + `H264_ANNEXB (0)`, `HEVC_ANNEXB (1)`, `LOSSLESS_PNG (2)`, `AV1_OBU (3)`, or `ST444_CHROMA (4)` |
| `0x20` | Unreliable Datagram (RFC 9221) | Host → Client | Systematic Cauchy Reed-Solomon `GF(2^8)` video shards dynamically engaged under measured packet loss |
| `0x11` | Persistent Uni-Stream | Host → Client | Per-session isolated PipeWire 48 kHz stereo 20 ms Opus audio frames |

Using one persistent video uni-stream—rotated only upon genuine broadcast lag—prevents exhausting Apple `Network.framework`'s default 512 unidirectional stream credit window during long sessions, while Priority-100 scheduling isolates control, input, and ST-444 packets from video burst queuing.

---

## 4. Selective Tile 4:4:4 Coding and Hardware ROI

### 4.1 Consumer GPU Chroma Subsampling Constraints
Inspecting `vainfo` capabilities on AMD Radeon 780M (VCN 4.0, Mesa 26.3.3) confirms a constraint common across consumer silicon: hardware H.264, HEVC, and AV1 encoders exclusively expose `VA_RT_FORMAT_YUV420`, yet simultaneously support `VAConfigAttribEncROI` with up to `32` independent quantization regions per frame. Because 4:2:0 subsampling halves horizontal and vertical chroma resolution, colored 1–2 px text strokes incur irreversible color bleeding regardless of target bitrate.

### 4.2 Real-Time `64×64` Semantic Classification and Direct `libva` 32-ROI
Kagami's `ContentClassifier` inspects only compositor-damaged `64×64` tiles ($O(\text{dirty area})$, `2.09 ms` worst-case full-1080p scan on AMD Ryzen 7 8840HS) using three lightweight spatial statistics:
1. **Sharp Luma Edge Density**: fraction of strided horizontal pixel pairs satisfying $|\Delta Y| \ge 28$.
2. **Chroma Step Energy**: fraction of pairs satisfying $|\Delta(R-G)| \ge 22$ or $|\Delta(B-G)| \ge 22$, directly isolating colored glyphs against high-contrast backgrounds.
3. **Coarse 4-Bit Palette Cardinality**: unique 12-bit quantized RGB entries tracked in a 24-slot open table (`<= 18` characterizes synthetic UI/text; `> 22` indicates continuous natural/3D shading).

Connected `ActiveTextUi` tiles are flood-filled into at most `32` tight bounding boxes and passed directly through a zero-dependency C shim into `libavcodec`/`libva` via `AV_FRAME_DATA_REGIONS_OF_INTEREST` (`qoffset = -35/100`, corresponding to $\Delta\text{QP} \approx -14$ on AMD VCN `VAEncMiscParameterTypeROI`), bypassing GStreamer's `gst-plugin-va` which lacks ROI metadata forwarding.

### 4.3 QOI-CbCr Sideband and Single-Pass Metal 4:4:4 Fusion
Because hardware ROI preserves full-resolution luma $Y$ in the main 4:2:0 stream during continuous 60/120 Hz motion, `ActiveTextUi` tiles lack only full-resolution `(Cb, Cr)`. Kagami extracts exact BT.709 `(Cb, Cr)` strictly for mutated text tiles and encodes them with a symmetric four-opcode QOI-inspired stream (`RUN` 1..64, `INDEX` 64-entry hash table, `SMALL_DIFF` $\Delta \in [-4, +3]$, and `LITERAL`), achieving `25.9×` lossless compression over raw 4:4:4 chroma due to UI palette sparsity.

On the client, decoded tiles update a persistent `rg8Unorm` chroma texture and `r8Unorm` tile mask via `MTLTexture.replace(region:)`. A single-pass Metal fragment shader reconstructs 4:4:4 RGB in three GPU FMA instructions (`< 0.05 ms` on Apple M5):

$$
\begin{aligned}
Y &= 0.2126 R_{420} + 0.7152 G_{420} + 0.0722 B_{420} \qquad (1) \\
\begin{bmatrix} R_{444} \\ G_{444} \\ B_{444} \end{bmatrix}
&= \text{clamp}_{[0,1]}\!\left(
\begin{bmatrix} Y \\ Y \\ Y \end{bmatrix}
+ \begin{bmatrix} 0 & 1.5748 \\ -0.187324 & -0.468124 \\ 1.8556 & 0 \end{bmatrix}
\begin{bmatrix} C_b - 0.5 \\ C_r - 0.5 \end{bmatrix}
\right) \qquad (2)
\end{aligned}
$$

Eqs. (1)–(2) operate identically across H.264, HEVC, and AV1 without opening a second hardware video decoder.

### 4.4 Scroll-Aware VRAM Chroma Reuse and Static Frame Suppression
Naive tile-based 4:4:4 coding exhibits a pathological case during full-screen vertical scrolling (e.g., scrolling an IDE at `12 px/frame` = `720 px/s`), which invalidates 100% of tile hashes every frame and balloons naive ST-444 traffic to `266.89 Mbps`. To eliminate this bottleneck, `ContentClassifier` computes strided FNV-1a scanline signatures (`~0.12 ms` at 1080p) and matches non-solid central scanlines at prime stride (`step_by(3)`, preventing aliasing with 16/20/24 px font line heights) followed by dense verification across the central 60% viewport. Upon detecting a uniform vertical shift `scroll_dy`, the host emits a backward-compatible 6-byte ST-444 header (`flags & 0x02`, `i16 scroll_dy`) accompanied solely by a tight `|scroll_dy|`-pixel-tall newly exposed edge strip. The client shifts its persistent `rg8Unorm` chroma texture vertically in VRAM via `MTLBlitCommandEncoder` and uploads only the narrow edge strip, reducing scrolling ST-444 overhead **`83.9×`** (`266.89 → 3.18 Mbps`).

Complementarily, when zero tiles mutate (`changed_tiles == 0` and `scroll_dy == 0`) and no IDR keyframe is pending, the encoder suppresses redundant VA-API hardware encodes while maintaining a `1 Hz` keepalive—reducing static reading bitrate from `6.41–6.81 Mbps` down to **`0.06–0.11 Mbps`** (`58×–107×` reduction) at `43.36 dB` 4:4:4 fidelity.

---

## 5. Embedded Zero-Copy Compositing and Atlas-Cropped Multi-Windowing

### 5.1 Multi-Plane RDNA3 DCC Zero-Copy DMA-BUF (`wlroots-0.20` → VA-API)
Kagami embeds a headless `wlroots-0.20` Wayland compositor directly inside the host daemon. On each `output->events.commit`, `wlr_buffer_get_dmabuf` exports GPU VRAM directly into our VA-API encoder shim without CPU readback. On AMD RDNA3 (GFX11), headless GBM surfaces allocate with Delta Color Compression (`modifier = 0x0200000010401b04`), yielding multi-plane DMA-BUFs (color + DCC metadata planes) tagged `DRM_FORMAT_XRGB8888`. Zero-copy `libva` import requires three invariants: (1) setting `VADRMPRIMESurfaceDescriptor.fourcc = VA_FOURCC_BGRX` while keeping `layers[0].drm_format = DRM_FORMAT_XRGB8888`; (2) querying exact GEM BO sizes via `lseek(fd, 0, SEEK_END)` and forwarding all `n_planes` descriptors under `VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2`; and (3) converting RGB→NV12 BT.709 strictly in VRAM via `VAEntrypointVideoProc`.

### 5.2 $O(1)$ Atlas-Cropped Rootless Multi-Window Projection
To project $N$ independent Linux application windows without instantiating $N$ hardware encoder/decoder sessions, the embedded compositor shelf-packs mapped `xdg_toplevel` surfaces onto a single zero-copy DMA-BUF atlas and streams compact geometry updates (`WindowOpened`, `WindowUpdated`, `WindowClosed`). On macOS, each remote `window_id` instantiates a native floating `NSWindow` whose Metal vertex shader samples a normalized sub-rectangle (`texCoord = uvOrigin + uv * uvSize`) from the single shared decoded `CVPixelBuffer` texture—delivering native window management, shadows, independent resize/focus, and `wp_cursor_shape_v1` cursor synchronization at $O(1)$ codec cost.

### 5.3 Cross-Platform Windows 11 Zero-Copy Host, Arbitrary Dynamic Display Synthesis, and WinUI 3 Client
Extending Kagami to Windows 11 introduces three OS-specific bottlenecks that mirror—and directly challenge—Microsoft's native RDP (`TermService`) stack:

1. **Zero-Copy `DXGI` → `ID3D11VideoProcessor` → `AV_PIX_FMT_D3D11` Host Pipeline**: On Windows 11, our C++17 host shim acquires desktop frames directly in VRAM via `IDXGIOutputDuplication::AcquireNextFrame` into a `D3D11_BIND_RENDER_TARGET` BGRA texture (`< 0.05 ms` VRAM-to-VRAM copy). Hardware BT.709 full-to-studio BGRA→NV12 color-space conversion executes strictly inside the GPU via `ID3D11VideoProcessor::VideoProcessorBlt` directly onto an `AV_PIX_FMT_D3D11` `Texture2DArray` surface pool shared with `hevc_amf`, `h264_amf`, `nvenc`, or `qsv`—eliminating CPU `sws_scale` and PCIe frame upload completely. Simultaneously, exact DWM damage regions from `IDXGIOutputDuplication::GetFrameDirtyRects` feed directly into `ContentClassifier::analyze`, cutting ST-444 1080p typing classification latency **`15.1×`** (`2.22 → 0.147 ms`), while WASAPI system loopback (`AUDCLNT_STREAMFLAGS_LOOPBACK`) streams 48 kHz stereo Opus audio and `GetCursorInfo` emits 0 ms hardware cursor shapes.
2. **Arbitrary Pixel-Exact Dynamic Window Resolution & Per-Monitor HiDPI Scaling**: Native Windows RDP holds a notable usability advantage over traditional game streamers: dragging a client window dynamically resizes the remote desktop to arbitrary pixel dimensions and matches HiDPI scaling. Kagami matches and exceeds this capability at 60–120 Hz via a three-tier display engine: (i) **Tier 1 (`< 30 ms` exact match)** switches directly via `ChangeDisplaySettingsExW` if the requested mode already exists at `>= 59 Hz`; (ii) **Tier 2 (`~250 ms` arbitrary mode synthesis)** writes any even-aligned client dimension (`640×480` to `3840×2160`) into slot `"9"` of a WHQL-signed Indirect Display Driver (`usbmmIdd`) and triggers a hot monitor update via Win32 `DeviceIoControl(2307084)` without unsigned test drivers or PnP device restarts, followed by automatic DXGI device/encoder recreation and single-IDR recovery; (iii) **Tier 3 (physical monitor fallback)** snaps to the closest aspect-matched high-refresh mode. Every resize also syncs Windows 11 Per-Monitor DPI (`100%–250%`) via `DisplayConfigGetDeviceInfo(-3)` / `DisplayConfigSetDeviceInfo(-4)` and cleanly restores original resolution, registry defaults, and DPI upon session termination.
3. **Native WinUI 3 Fluent 2 / Direct3D 11 Zero-Copy Client**: On the client side, `KagamiWin` binds a Direct3D 11 `SwapChainPanel` to a single `ID3D11Device` shared with FFmpeg `D3D11VA` (`AV_PIX_FMT_D3D11`). Decoded NV12 slices transfer purely within VRAM via `CopySubresourceRegion` into a single-pass HLSL 5.0 pixel shader implementing Eqs. (1)–(2) with persistent ST-444 `R8G8_UNorm` chroma and `R8_UNorm` mask textures, delivering `13.8×` faster HEVC decode-and-render (`7.18 → 0.52 ms`) than CPU staging.

---

## 6. Cross-Layer QUIC Scheduling and Presentation VSync Locking

### 6.1 Gilbert-Elliott Burst Estimator and Joint Rate-FEC Allocation
Wireless LAN interference induces temporally correlated burst drops rather than independent Bernoulli losses. Our scheduler models channel state via a two-state Gilbert-Elliott Markov chain (`Good`/`Bad`) [14] updated continuously from client-reported loss rate $\pi_B$ and mean burst length $L_b$, with stationary transition probabilities $r = 1/L_b$ and $p = \frac{\pi_B r}{1 - \pi_B}$. Because correlated bursts inflate lost-shard variance by $(2 L_b - 1)$ relative to an i.i.d. channel, Kagami computes the minimum Cauchy Reed-Solomon `GF(2^8)` parity count $m^*$ for $k$ systematic data shards as:

$$
m^* = \left\lceil k \pi_B + z_{\text{tier}} \sqrt{k \pi_B (1 - \pi_B) (2 L_b - 1)} + 0.5 L_b \right\rceil \qquad (3)
$$

where $z_{\text{tier}} = 3.2$ (`~99.93%` single-shot recovery) protects IDR and base temporal-layer frames (`T0`), $z_{\text{tier}} = 2.6$ (`~99.5%`) protects `T1` reference inter-frames, and non-reference `T2` frames employ reduced parity with deadline dropping to preserve reference-chain integrity. Given the link capacity estimate $B_{\text{gcc}}$ from our delay-gradient controller (`mini-GCC` [13]), video bitrate $R_v$ and parity overhead $R_f$ are jointly partitioned to avoid FEC-induced self-congestion:

$$
R_v = \left\lfloor \frac{B_{\text{gcc}}}{1 + m^*/k} \right\rfloor, \qquad R_f = B_{\text{gcc}} - R_v \qquad (4)
$$

Under clean LAN conditions ($\pi_B < 0.3\%$), Eq. (3) yields $m^* = 0$, dedicating 100% of $B_{\text{gcc}}$ to video quality. Under burst loss, video frames transition seamlessly onto RFC 9221 datagrams (`0x20`) while control, input, cursor shape, and ST-444 chroma remain protected on Priority-100 reliable streams.

### 6.2 Cross-Host `CVDisplayLink` VSync Phase-Locked Loop
Client rendering is paced strictly by a per-display `CVDisplayLink` tracking active refresh rates (60–120 Hz ProMotion). Every `200 ms`, the client reports the arrival-to-VSync phase wait $\Delta \phi = t_{\text{vsync}} - t_{\text{arrival}}$. Host capture applies a clamped proportional correction ($\pm 1.5\text{ ms}$/cycle) targeting $\Delta \phi^* = 2.0\text{ ms}$, eliminating beat-frequency presentation judder and reducing average display wait from `8.3 ms` to `~2.0 ms`.

---

## 7. Evaluation

### 7.1 Experimental Setup and Workloads
All hardware measurements were collected on a dedicated testbed comprising a Linux host (**AMD Ryzen 7 8840HS**, **AMD Radeon 780M iGPU / VCN 4.0**, Mesa 26.3.3, Linux 7.4) and a macOS client (**Apple M5**, `3024×1964 @ 120 Hz` Liquid Retina XDR) connected over a 5 GHz Wi-Fi 6 LAN (`1200.9 Mbps` PHY, `-19 dBm`).

We evaluate four canonical 1080p60 workloads over `1.0 s` (`60 frames`, BT.709):
1. **Visual Novel (`28.9%` text area)**: Animated pastel background above a high-contrast dark dialogue panel with one dialogue page transition per second.
2. **Dark IDE Smooth Scroll (`100%` text area)**: Full-screen multi-color syntax-highlighted code scrolling continuously at `12 px/frame` (`720 px/s`).
3. **3D Motion + Corner HUD (`5.4%` text area)**: High-entropy 60 fps full-screen motion overlaid with dual corner telemetry HUDs updating at `4 Hz`.
4. **Static Reading (`100%` text area, `0%` change)**: Unchanging dark-mode documentation viewport over `1.0 s`.

To establish a rigorous 4:4:4 baseline alongside 4:2:0 streamers (**KRDP H.264 4:2:0**, **Sunshine HEVC 4:2:0**), we implemented a hardware dual-stream encoder strictly following Microsoft's `[MS-RDPEGFX]` §2.2.4.4.3 **`AVC444v2`** specification [1]: Stream 1 encodes standard NV12 `h264_vaapi` (`Y` + even/even `Cb,Cr`), while Stream 2 packs all remaining three-quarters of full-resolution `(Cb, Cr)` phases into a second `h264_vaapi` NV12 stream; both bitstreams are hardware-decoded and fused into 4:4:4 RGB.

### 7.2 Visual Fidelity and Bandwidth vs. 4:2:0 and Dual-Stream `AVC444v2`

![Figure 3: Decoded text-region RGB PSNR across canonical 1080p60 workloads on AMD Radeon 780M.](figures/fig1_text_psnr.svg)

![Figure 4: Steady-state total bitrate comparing dual-stream AVC444v2, Sunshine 4:2:0, and Scroll-Aware ST-444.](figures/fig5_scroll_st444_vs_avc444.svg)

Table 2 reports real decoded bitstream fidelity, equivalent linear pixel MSE reduction relative to Sunshine HEVC 4:2:0 ($\text{MSE}^{-1} = 10^{\Delta\text{PSNR}/10}$), SSIM, total bitrate (including exact measured QOI-CbCr sideband), and hardware encode latency.

| Workload (1.0 s / 60 f @ 1080p60) | System / Codec | Text PSNR (dB) | MSE Reduction vs. HEVC 4:2:0 | Text SSIM | Total Bitrate (Mbps) | Host Enc (ms/f) |
|---|---|---|---|---|---|---|
| **Visual Novel** (`28.9%` text) | KRDP H.264 4:2:0 | `29.40` | `0.93×` (`-0.33 dB`) | `0.9806` | `4.93` | `2.92` |
| | Sunshine HEVC 4:2:0 | `29.73` | `1.0×` (baseline) | `0.9823` | `3.89` | `2.90` |
| | MS-RDPEGFX `AVC444v2` | `33.42` | `2.3×` (`+3.69 dB`) | `0.9839` | `11.44` (`4.93+6.51`) | `5.75` |
| | **Kagami HEVC + ST-444** | **`43.43`** | **`23.4×`** (`+13.70 dB`) | **`0.9988`** | `4.81` (`+0.93`) | `2.90` |
| | **Kagami AV1 + ST-444** | **`43.15`** | **`22.0×`** (`+13.42 dB`) | **`0.9982`** | **`3.08`** (`-20.8%`) | **`2.73`** |
| **Dark IDE Scroll** (`720 px/s`) | KRDP H.264 4:2:0 | `23.10` | `0.99×` (`-0.06 dB`) | `0.9251` | `18.13` | `3.03` |
| | Sunshine HEVC 4:2:0 | `23.16` | `1.0×` (baseline) | `0.9282` | `16.80` | `2.91` |
| | MS-RDPEGFX `AVC444v2` | `21.81` | `0.73×` (`-1.35 dB`) | `0.8230` | `44.14` (`18.13+26.01`) | `5.86` |
| | Naive ST-444 (no shift) | `42.94` | `95.1×` (`+19.78 dB`) | `0.9986` | `283.69` (`+266.89`) | — |
| | **Kagami HEVC + Scroll ST-444** | **`42.94`** | **`95.1×`** (`+19.78 dB`) | **`0.9986`** | **`19.98`** (`+3.18`) | `2.91` |
| | **Kagami AV1 + Scroll ST-444** | **`42.49`** | **`85.7×`** (`+19.33 dB`) | **`0.9985`** | **`17.72`** (`+3.18`) | `2.92` |
| **3D Motion + HUD** (`5.4%` HUD) | KRDP H.264 4:2:0 | `22.33` | `0.95×` (`-0.23 dB`) | `0.7729` | `16.73` | `2.95` |
| | Sunshine HEVC 4:2:0 | `22.56` | `1.0×` (baseline) | `0.7624` | `17.30` | `2.91` |
| | MS-RDPEGFX `AVC444v2` | `23.33` | `1.2×` (`+0.77 dB`) | `0.5939` | `44.36` (`16.73+27.63`) | `5.79` |
| | **Kagami HEVC + ST-444** | **`40.35`** | **`60.1×`** (`+17.79 dB`) | `0.7669` | `17.89` (`+0.59`) | `2.91` |
| | **Kagami AV1 + ST-444** | **`34.48`** | **`15.6×`** (`+11.92 dB`) | `0.6656` | **`16.15`** (`-6.6%`) | `2.85` |
| **Static Reading** (`0%` change) | KRDP H.264 4:2:0 | `29.26` | `0.98×` (`-0.07 dB`) | `0.9685` | `5.33` | `2.92` |
| | Sunshine HEVC 4:2:0 | `29.33` | `1.0×` (baseline) | `0.9688` | `6.41` | `2.88` |
| | MS-RDPEGFX `AVC444v2` | `33.04` | `2.3×` (`+3.71 dB`) | `0.9808` | `6.81` (`5.33+1.49`) | `5.71` |
| | **Kagami HEVC + Static Skip** | **`43.36`** | **`25.3×`** (`+14.03 dB`) | **`0.9985`** | **`0.11`** (`58.3×` less) | `0.05` |
| | **Kagami AV1 + Static Skip** | **`43.02`** | **`23.4×`** (`+13.69 dB`) | **`0.9983`** | **`0.06`** (`106.8×` less) | `0.05` |

Three findings stand out from Table 2 and Figures 3–4:
- **Selective ST-444 outperforms dual-stream `AVC444v2` on all axes.** Dual-stream H.264 doubles hardware encode latency (`2.9 → 5.8 ms/f`) and expends `27.63 Mbps` encoding chroma residuals across animated 3D backgrounds (`44.36 Mbps` total vs. Kagami's `17.89 Mbps`, **`2.48×` less bandwidth** and **`+17.02 dB`** higher HUD PSNR). Under 720 px/s IDE scrolling, lossy quantization in `AVC444v2`'s auxiliary H.264 stream blurs dense 1–2 px glyphs (`21.81 dB` at `44.14 Mbps`), whereas Kagami's lossless QOI-CbCr edge strip preserves **`42.94 dB` (`SSIM 0.9986`) at `19.98 Mbps` (`2.21×` lower bitrate)**.
- **Ablation of scroll-aware VRAM reuse.** Disabling vertical scroll shifting forces ST-444 to emit `266.89 Mbps` during 720 px/s full-screen IDE scrolling; tight `|scroll_dy|`-tall edge strips cut chroma traffic **`83.9×`** to **`3.18 Mbps`**.
- **AV1 + ST-444 strictly dominates 4:2:0 game streaming.** On Visual Novel (`-20.8%`), 3D+HUD (`-6.6%`), and Static Reading (`-99.1%`), Kagami AV1 + ST-444 simultaneously achieves **`15.6×` to `85.7×` lower text MSE** at **lower total bitrate** than Sunshine HEVC 4:2:0. In isolated silicon microbenchmarks, direct `hevc_vaapi` with 11 merged hardware ROI regions executed in `4.09 ms/frame` (`39.7 KiB/f`, steering `+12.5%` bits into text areas vs. `35.3 KiB/f` unguided).

### 7.3 Zero-Copy Multi-Plane DCC DMA-BUF Capture Latency

![Figure 5: Host capture and hardware encode latency comparing zero-copy DMA-BUF against wl_shm CPU readback.](figures/fig2_dmabuf_speedup.svg)

Table 3 compares our embedded `wlroots-0.20` multi-plane DCC `DRM_PRIME_2` path against `wl_shm` CPU readback across 30 frames per configuration on AMD Radeon 780M:

| Resolution | Hardware Codec | `wl_shm` CPU-Copy (ms) | Embedded `wlroots-0.20` DMA-BUF (ms) | Speedup |
|---|---|---|---|---|
| `1920×1080` | `hevc_vaapi` | `5.05` | **`3.63`** | **`1.39×`** (`-1.42 ms`) |
| `1920×1080` | `av1_vaapi` | `9.04` | **`7.03`** | **`1.29×`** (`-2.01 ms`) |
| `2560×1440` | `hevc_vaapi` | `9.24` | **`5.99`** | **`1.54×`** (`-3.25 ms`) |
| `2560×1440` | `av1_vaapi` | `13.54` | **`10.89`** | **`1.24×`** (`-2.65 ms`) |

At `2560×1440`, eliminating CPU readback brings HEVC encoding from `9.24 ms` (exceeding a 120 fps `8.33 ms` budget) down to **`5.99 ms`**, enabling native 120 Hz HiDPI streaming.

### 7.4 Cross-Layer Transport Ablation Under Gilbert-Elliott Burst Loss

![Figure 6: P99 frame latency and stall ratio under Gilbert-Elliott burst loss (60 fps, 36 KiB/frame, 6.0 ms RTT).](figures/fig3_transport_ablation.svg)

Table 4 reports 600-frame transport ablations across four channel regimes (`60 fps`, `36 KiB/frame`, `6.0 ms` RTT):

| Channel Regime | Transport Strategy | P50 (ms) | P95 (ms) | P99 (ms) | Stall Ratio | Avg FEC |
|---|---|---|---|---|---|---|
| Clean LAN (`0%`) | TCP/Reliable (RDP) | `3.7` | `4.4` | `4.5` | `0.0%` | `0.0%` |
| | Fixed-15% RS-FEC | `4.1` | `4.8` | `4.9` | `0.0%` | `15.0%` |
| | **Kagami Cross-Layer** | **`3.7`** | **`4.4`** | **`4.5`** | **`0.0%`** | **`0.0%`** |
| Mild Random (`2%`, $L_b=1.2$) | TCP/Reliable (RDP) | `10.3` | `41.5` | `57.0` | `45.7%` | `0.0%` |
| | UDP+PLI (No FEC) | `14.9` | `21.0` | `21.1` | `83.3%` | `0.0%` |
| | Fixed-15% RS-FEC | `4.1` | `4.8` | `4.9` | `0.0%` | `15.0%` |
| | **Kagami Cross-Layer** | **`4.1`** | **`4.8`** | **`4.9`** | **`0.0%`** | **`10.4%`** |
| Wi-Fi Burst (`5%`, $L_b=3.0$) | TCP/Reliable (RDP) | `69.2` | `153.1` | `172.2` | `50.0%` | `0.0%` |
| | UDP+PLI (No FEC) | `15.0` | `20.9` | `21.1` | `87.3%` | `0.0%` |
| | Fixed-15% RS-FEC | `4.3` | `13.2` | `13.9` | `9.3%` | `15.0%` |
| | **Kagami Cross-Layer** | **`4.2`** | **`4.9`** | **`12.4`** | **`0.8%`** | `28.2%` |
| Heavy Burst (`10%`, $L_b=4.0$) | TCP/Reliable (RDP) | `175.7` | `184.3` | `184.4` | `64.8%` | `0.0%` |
| | Fixed-15% RS-FEC | `4.4` | `13.7` | `14.0` | `25.3%` | `15.0%` |
| | **Kagami Cross-Layer** | **`4.2`** | **`12.1`** | **`12.6`** | **`2.3%`** | `37.5%` |

Under 5% correlated bursts ($L_b = 3.0$), Kagami achieves **`11.6×` fewer stalls** than static 15% FEC (`0.8%` vs. `9.3%`) and **`62.5×` fewer stalls** with **`13.9×` lower P99 latency** than TCP/RDP (`12.4 ms` vs. `172.2 ms`), while incurring `0.0%` FEC overhead on clean LANs. Standalone Reed-Solomon `GF(2^8)` microbenchmarks confirm `100.0%` byte-exact recovery on 64 KiB frames at `330.7 / 184.7 / 136.5 MB/s` encode and `1,438.2 / 433.4 / 252.8 MB/s` decode throughput across 1%/5%/10% loss.

### 7.5 End-to-End Hardware LAN Evaluation

![Figure 7: End-to-end motion-to-photon pipeline latency decomposition over 5 GHz Wi-Fi 6.](figures/fig4_pipeline_breakdown.svg)

End-to-end measurements across our AMD Radeon 780M ↔ Apple M5 5 GHz Wi-Fi 6 link confirm sub-frame interactive responsiveness:
- **AV1 SCC Hardware Pipeline**: `59.9 fps`, `3.33 ms` QUIC RTT, `1.56 ms` Apple M5 VideoToolbox decode, `0` drops, `0` decode errors, `0.2 s` time-to-first-frame, `100.0%` GPU non-black readback.
- **HEVC + Live HiDPI Scaling (`2560×1440 @ 2.0×`)**: `4.18 ms` QUIC RTT, dynamic `ResizeSession` completed in `< 50 ms` with zero decode errors.
- **Live Metal ST-444 Fusion Verification**: Both HEVC + 32-ROI + ST-444 (`4.84 ms` RTT, `2.60 ms` decode, `0.2 s` first frame) and AV1 SCC + ST-444 (`5.57 ms` RTT, `2.50 ms` decode, `0.1 s` first frame) executed end-to-end with `0` drops, `0` shader/decode errors, and `100.0%` GPU readback.
- **Same-Hardware Baselines**: KRDP 6.8.4 exhibited `3.82 ms` TCP RTT but supports H.264 only (no HEVC/AV1, audio, or headless app sandboxing); RustDesk 1.5.5 incurred `63 ms` relay RTT with RAM-copied H.264 capped at `30 fps`. Host daemon idle memory remained `20.7 MiB` RSS at `0%` GPU utilization.

### 7.6 Windows 11 Zero-Copy Host & Client Evaluation vs. Native Windows RDP

To evaluate cross-platform generality and compare Kagami head-to-head against Microsoft's native Windows RDP server (`TermService`), we benchmarked a secondary Windows 11 Pro 24H2 workstation (**AMD Ryzen 7 5800H**, **AMD Radeon Vega iGPU**, WHQL-signed Indirect Display Driver `usbmmIdd`) paired with both the local **WinUI 3** client and the remote **Apple M5** macOS client over 5 GHz Wi-Fi LAN.

![Figure 8: Windows 11 zero-copy D3D11 host encoding, DXGI dirty-rect classification, and WinUI 3 client D3D11VA + HLSL ST-444 decode latency.](figures/fig7_win11_zerocopy.svg)

Table 5 summarizes isolated on-device GPU microbenchmarks (`--bench-win-gpu` on the host; 181-frame 1080p60 harness on the WinUI 3 client):

| Pipeline Stage (Windows 11 / AMD Vega) | Baseline Path (CPU Staging / Full Scan) | Kagami Zero-Copy GPU Path | Speedup |
|---|---|---|---|
| Host `1920×1080` HEVC Encode (`hevc_amf`) | `5.62 ms` (`178.0 fps`, `sws_scale`) | **`3.45 ms` (`289.5 fps`, `d3d11-zerocopy`)** | **`1.63×`** |
| Host `1920×1080` H.264 Encode (`h264_amf`) | `5.56 ms` (`180.0 fps`, `sws_scale`) | **`3.38 ms` (`295.9 fps`, `d3d11-zerocopy`)** | **`1.64×`** |
| Host `2560×1600` HEVC Encode (`hevc_amf`) | `10.16 ms` (`98.4 fps`, `sws_scale`) | **`5.46 ms` (`183.1 fps`, `d3d11-zerocopy`)** | **`1.86×`** |
| Host `1080p` ST-444 Classify (`128×64` typing) | `2.22 ms` (full-frame scan) | **`0.147 ms` (DXGI `GetFrameDirtyRects`)** | **`15.1×`** |
| Client WinUI 3 `1080p` HEVC Decode+Render | `7.18 ms` (CPU staging copy) | **`0.52 ms` (`D3D11VA` + HLSL ST-444, `181/181`)** | **`13.8×`** |
| Client WinUI 3 `1080p` H.264 Decode+Render | `6.92 ms` (CPU staging copy) | **`0.58 ms` (`D3D11VA` + HLSL ST-444, `181/181`)** | **`11.9×`** |
| Client WinUI 3 `1080p` AV1 Decode+Render | `3.82 ms` (CPU `sws_scale`) | **`1.44 ms` (`libdav1d` planar HLSL)** | **`2.65×`** |

Table 6 compares live cross-OS desktop projection from the Windows 11 host to the Apple M5 macOS client over 5 GHz Wi-Fi against Microsoft's native Windows RDP stack (`Windows App` → `TermService`) on the exact same machine:

| Dimension | Native Windows RDP (`TermService`) | Kagami Windows 11 Host → Apple M5 |
|---|---|---|
| Active Refresh Rate Ceiling | **`32 Hz`** (`Microsoft Remote Display Adapter`, `31.25 ms` floor) | **`60–120 Hz`** native DXGI (`289.5 fps` 1080p / `183.1 fps` 2.5K headroom) |
| Live Session Cold Start & RTT | TCP/RDP session setup; `31.25 ms` cadence | **`1.6 ms`** QUIC 1-RTT · **`54.7 ms`** DXGI+AMF+WASAPI startup · **`0.2 s`** first frame · **`3.24 ms`** LAN RTT |
| Text Clarity & Idle Bandwidth | Dual-stream `AVC444v2` (H.264); incremental dirty updates | Default desktop **ST-444 4:4:4** + **`0.00–0.06 Mbps`** static skip (`2.58 ms` M5 decode, `0` drops) |
| Arbitrary Dynamic Window Resize | Arbitrary pixel-exact virtual display + DPI | **Pixel-exact `640×480`–`3840×2160` + Per-Monitor DPI (`100%–250%`)**: live `1512×982@1.5×` (`0.6 s`) → mid-stream **`2144×1340@2.0×`** (`kf=2`, `3.27 ms` RTT, `0` drops) + clean teardown restore |
| Audio & Full-Motion DirectX | Redirected virtual audio; virtual GPU capped at 32 Hz | Native **WASAPI loopback 48 kHz Opus** (`audio=true`) + real GPU DWM + raw `SendInput` FPS mouse |

### 7.7 Automated End-to-End Verification Suite

Interactive streaming pipelines are prone to silent cross-layer regressions (e.g., black frames after codec switches, malformed AV1 OBU headers, stalled dynamic resizes, or dropped audio streams) that manual GUI inspection fails to catch reliably. We built a self-contained IETF QUIC v1 verification harness (`--qa-suite`) that deterministically checks eight end-to-end invariants against a live host daemon in `7.33 s`:

| # | Automated Invariant Verified Over Live QUIC v1 | Measured Outcome on AMD 780M |
|---|---|---|
| 1 | TLS 1.3 handshake, app catalog enumeration, and RTT probe | `6` apps, `RTT = 0.08 ms` |
| 2 | Live HEVC + 32-ROI + ST-444 bitstream `ffmpeg` decode & tile roundtrip | `105/105` frames, `100.0%` non-black, `817` ST-444 tiles, IDR `39 ms` |
| 3 | Live hardware AV1 OBU Sequence Header check + IVF-wrapped `ffmpeg` decode | `72/72` frames, `100.0%` non-black, `OBU_SEQ_HDR = true` |
| 4 | Closed-loop `0x02` binary pointer/click injection → decoded pixel checksum delta | Frame checksum mutated (`32084748 → 32080298`) |
| 5 | Headless Wayland desktop + live Retina `ResizeSession(1920, 1080, 2.0)` + Opus | Output `1920×1080 @ 2.0×`, `48 kHz` stereo OK, `150` Opus packets |
| 6 | Detach + fresh QUIC connection re-attach cached IDR latency (`< 500 ms`) | First IDR replayed in `0.5 ms` |
| 7 | Synthetic 5% burst-loss feedback ($L_b = 3.0$) → congestion & RS-FEC adaptation | `state = overusing`, `video_br = 9,043 kbps`, `fec = 38%` |
| 8 | Clean `StopSession` teardown and zero residual GPU allocation | `active_session = None`, `0%` GPU |

---

## 8. Implementation Experience and Limitations

**Systems Pitfalls Encountered.** Seven subtle OS and driver interactions materially impacted real-world stability: (1) *RDNA3 Multi-Plane DCC Import*: passing DRM fourcc `XR24` in `VADRMPRIMESurfaceDescriptor.fourcc` or omitting DCC Plane 1 causes silent `vaCreateSurfaces` failure; splitting `VA_FOURCC_BGRX` vs. `DRM_FORMAT_XRGB8888` and querying true GEM BO sizes via `lseek` resolves it. (2) *Fractional Scaling Coordinate Phase*: KDE KWin `RemoteDesktop.NotifyPointerMotionAbsolute` expects logical stream coordinates (`1463×914` at `1.75×` on `2560×1600`) rather than physical PipeWire dimensions. (3) *XDG Portal Persistence & Lock Screens*: `ScreenCast.SelectSources` rejects `persist_mode` on combined sessions (tokens belong strictly on `RemoteDesktop.SelectDevices`), and `kscreenlocker` emits silent black frames requiring upfront `ScreenSaver.GetActive` checks. (4) *QUIC Stream Credit Exhaustion*: opening per-keyframe unidirectional streams exhausts Apple `Network.framework`'s 512-stream window within ~20 minutes; a single persistent video stream eliminates mid-session stalls. (5) *Control Starvation*: unbounded 2–5 MiB full-frame lossless PNG bursts previously inflated RTT to `~100 ms` until replaced by bounded ST-444 chroma patches (`<= 180 KiB`) and Priority-100 control scheduling. (6) *D3D11 VideoProcessor BindFlags & Multi-Thread Protection*: on AMD D3D11 video drivers, `ID3D11VideoDevice::CreateVideoProcessorInputView` returns `E_INVALIDARG (0x80070057)` if the BGRA capture texture carries only `D3D11_BIND_SHADER_RESOURCE`; configuring `D3D11_BIND_RENDER_TARGET`, explicit `InputFrameRate`/`OutputFrameRate`, and `ID3D10Multithread::SetMultithreadProtected(TRUE)` eliminates the failure across both HEVC and H.264 AMF encoders. (7) *Disconnected Windows RDP Session Trap & Stale DXGI Adapter Snapshots*: closing a Microsoft RDP client leaves the user session detached from the GPU (`E_ACCESSDENIED` in DXGI and solid-black frames in GDI) until reattached to the local console (`tscon <id> /dest:console`); furthermore, after a dynamic IDD virtual-monitor replug, `IDXGIDevice::GetAdapter` retains a stale adapter view, requiring D3D11 device recreation upon `EnumOutputs(0)` failure so zero-copy DXGI capture recovers cleanly within one IDR frame.

**Limitations and Future Work.** While embedded headless sessions support zero-copy DMA-BUF, 32-ROI, ST-444, and `wp_cursor_shape_v1`, live desktop portal capture currently runs with `cursor_mode=1` without custom cursor bitmap extraction (`SPA_META_Cursor` via `libpipewire`). Extending ST-444 textures to `rg16Unorm` with `VAProfileHEVCMain10` (`P010`) and Metal `rgba16Float` EDR rendering is a direct path to 10-bit PQ HDR support. Finally, the platform-agnostic Swift transport core readily supports future iPadOS/iOS touch and controller frontends without protocol modification.

---

## 9. Conclusion

We presented **Kagami**, an interactive cross-platform remote application projection system spanning Linux and Windows 11 hosts alongside native macOS and Windows 11 clients that breaks the traditional trade-off between remote desktop typography fidelity and game-streaming latency. By pairing real-time `64×64` semantic classification, 32-region VA-API hardware ROI, and DXGI dirty-rect damage tracking (`15.1×` faster classification) with scroll-aware ST-444 chroma fusion, zero-bandwidth static frame skipping, multi-plane DCC and D3D11 zero-copy GPU pipelines, arbitrary pixel-exact dynamic window resizing with Per-Monitor HiDPI sync, rootless atlas multi-windowing, and Gilbert-Elliott burst-aware QUIC FEC, Kagami matches the hardware encode latency floor of dedicated 3D game streamers (`3.45–3.63 ms` at 1080p) while delivering `23.4×–95.1×` lower text reconstruction error, `58×–107×` lower static idle bandwidth, `2.21×–3.71×` lower bitrate than dual-stream `AVC444v2`, `13.8×` faster WinUI 3 client decode, `0.0 ms` local 120 Hz cursors, and `11.6×–62.5×` fewer stalls under wireless burst loss.

---

## References

1. Microsoft Corporation. *[MS-RDPEGFX]: Remote Desktop Protocol: Graphics Pipeline Extension (AVC444v2)*, Open Specifications Documentation, 2024.
2. Amazon Web Services. *Amazon DCV (formerly NICE DCV): High-Performance Remote Display Protocol Technical Overview*, 2024.
3. Citrix Systems. *HDX Thinwire Plus and Selective H.264/H.265 Build-to-Lossless Architecture*, Technical Whitepaper, 2023.
4. HP Inc. *HP Anyware PCoIP Ultra Protocol Technical Overview*, 2024.
5. AnyDesk Software GmbH. *DeskRT Low-Latency Interactive Desktop Codec Architecture*, 2023.
6. LizardByte. *Sunshine & Moonlight: Self-Hosted Hardware-Accelerated Game Streaming*, 2025.
7. Games on Whales. *Wolf: Headless Wayland Streaming Server with Zero-Copy DMA-BUF Capture*, 2025.
8. Xpra Project. *Xpra: Multi-Platform Persistent Rootless Application Forwarding and Scroll Encoding*, 2025.
9. M. Stoeckl. *Waypipe: Transparent Proxy for Wayland Applications*, 2024.
10. J. Iyengar and M. Thomson. *QUIC: A UDP-Based Multiplexed and Secure Transport*, IETF RFC 9000, May 2021.
11. T. Pauly, E. Kinnear, and D. Schinazi. *An Unreliable Datagram Extension to QUIC*, IETF RFC 9221, March 2022.
12. S. Fouladi, J. Emmons, E. Orbay, C. Wu, R. S. Wahby, and K. Winstein. *Salsify: Low-Latency Network Video through Tighter Integration between a Video Codec and a Transport Protocol*, USENIX NSDI, 2018.
13. S. Holmer, H. Lundin, G. Carlucci, L. De Cicco, and S. Mascolo. *A Google Congestion Control Algorithm for Real-Time Communication*, IETF draft-ietf-rmcat-gcc, 2017.
14. E. N. Gilbert. *Capacity of a Burst-Noise Channel*, Bell System Technical Journal, 39(5):1253–1265, 1960; E. O. Elliott, *Estimates of Error Rates for Codes on Burst-Noise Channels*, BSTJ, 42(5):1977–1997, 1963.
15. X. Zhang et al. *EyeNexus: Content- and Gaze-Aware Region-of-Interest Interactive Cloud Streaming*, ACM MMSys, 2025.
