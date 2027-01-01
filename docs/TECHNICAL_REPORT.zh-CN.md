# Kagami (鏡)：打破远程桌面清晰度与云游戏低延迟之间的帕累托前沿

**作者**：NolanHo  
**开源仓库**：`https://github.com/NolanHo/kagami`（Apache-2.0 协议）  
**真机实验平台**：AMD Ryzen 7 8840HS + Radeon 780M（VCN 4.0 / RDNA3，Mesa 26.3.3，CachyOS Linux 7.4）↔ Apple M5（Liquid Retina XDR `3024×1964 @ 120 Hz` ProMotion + 5K `120 Hz` HiDPI，macOS），5 GHz Wi-Fi 6 局域网。

---

## 摘要

交互式远程计算长期分裂为两个互不兼容的极端。以 **Microsoft RDP + Windows App、KRDP、RustDesk** 为代表的**远程桌面协议**重视文字清晰度、0 ms 本地硬件光标与动态 Retina DPI 缩放，但在 60/120 fps 连续运动或 Wi-Fi 突发丢包下极易因 TCP 队头阻塞（HoL）与双流全屏色度编码开销而崩盘。相反，以 **Sunshine + Moonlight、Parsec** 为代表的**游戏串流工具**依托硬件 YUV 4:2:0 编码实现了低延迟 3D 画面传输，却不可避免地导致彩色小字发糊、劫持物理显示器，且缺乏原生窗口级应用生命周期管理。

本文提出开源**原生云 App 投射引擎（Native Cloud App Projection Engine）Kagami (鏡)**——基于 Rust 服务端与纯 Swift 原生 Apple 客户端构建，通过五项紧耦合的系统机制打破上述帕累托前沿：

1. **滚动感知 ST-444 选择性 4:4:4 色度融合 + 32 区域 VA-API 硬件 ROI + 静态零带宽跳帧**：实时 `64×64` 语义瓦片分类器将画面划分为活跃文字/UI 与 3D/自然运动区域，驱动 AMD VCN 4.0 原生 `VAEncMiscParameterTypeROI`（$\Delta\text{QP} \approx -14$）保护全分辨率亮度 $Y$，并**仅对新露出或发生变化的文字瓦片**发送 QOI 压缩的 BT.709 `(Cb, Cr)` 色度——客户端通过 Metal `MTLBlitCommandEncoder` 直接在显存中平移滚动后的色度纹理（将 720 px/s IDE 滚屏色度带宽压缩 **`83.9×`**，从 `266.89` 降至 **`3.18 Mbps`**），在零像素变化的静态画面自动跳帧（将静态阅读带宽压低 **`58×–114×`**，降至 **`0.06–0.11 Mbps`**）。
2. **内嵌 `wlroots-0.20` 多平面 DCC 零拷贝合成器与图集裁剪 Rootless 多窗口**：将 AMD RDNA3 多平面 DCC 显存直接以 `DRM_PRIME_2` 零拷贝导入 VA-API，彻底消除 `wl_shm` CPU 回拷；同时将 $N$ 个远端 `xdg_toplevel` 窗口紧凑排布在单条硬件编解码流上，在 macOS 侧投射为 $N$ 个独立的原生 `NSWindow`。
3. **0 ms 本地 120 Hz 硬件光标 + 物理像素 1:1 Retina 动态缩放 + 跨端 VSync 锁相环（PLL）**：将光标从视频流剥离（`cursor_mode=1` / `wp_cursor_shape_v1`），按 macOS `backingScaleFactor` 实时协商物理分辨率，并基于 `CVDisplayLink` 将主机采集相位锁定在显示刷新前 `2.0 ms`。
4. **跨层帧语义 QUIC 调度 + Gilbert-Elliott 自适应 RS-FEC**：结合在线两状态马尔可夫突发丢包估计器、RFC 9221 QUIC 数据报上的系统化柯西 Reed-Solomon `GF(2^8)` 纠错码与时域 SVC 可丢弃帧，在 `mini-GCC` 带宽预算下联合分配视频与纠错码率（$R_v + R_f \le B_{\text{gcc}}$）。
5. **可复现硅片基准测试（`KagamiBench`）与零人工全栈 E2E QA 套件（`--qa-suite`）**：在 AMD Radeon 780M 真实硬件 60 帧（1.0 s @ 1080p60）编解码码流评测中，Kagami 相比 Sunshine/Moonlight HEVC 4:2:0 将文字/UI 区域 RGB PSNR 提升 **`+13.70 dB`**（视觉小说 `29.73 → 43.43 dB`，像素误差缩小 **`23.4×`**，SSIM `0.9988`）、**`+19.78 dB`**（720 px/s 暗色 IDE 滚屏 `23.16 → 42.94 dB`，误差缩小 **`95.1×`**，SSIM `0.9986`）与 **`+17.79 dB`**（3D FPS 边角 HUD，`+0.59 Mbps`），同时相比严格按微软 `[MS-RDPEGFX]` 规范实现的真双流硬件 `AVC444v2` 基线节省 **`2.21×–3.71×` 总带宽**并降低 **`~2×` 硬件编码耗时**。多平面 DMA-BUF 零拷贝将 `2560×1440` 主机编码加速 **`1.54×`**（`9.24 → 5.99 ms`），跨层 QUIC 在 5% Wi-Fi 突发丢包下将卡顿率降低 **`11.6×`**（`9.3% → 0.8%`），内置 8 场景 QUIC v1 自动化 QA 套件（`kagami-host --qa-suite`）在 **`7.33 s`** 内零人工校验整条媒体与交互链路。

---

## 1. 研究动机与业界基线解构

![图 6：打破远程桌面与游戏串流之间的帕累托前沿](figures/fig6_pareto_frontier.svg)

在 **Apple M5 Liquid Retina XDR（`3024×1964`，`2.0×`，`120 Hz` ProMotion）** 屏幕上，将 Kagami 与两大目标基线——**Microsoft RDP / KRDP 6.8.4 + Windows App** 及 **Sunshine 2026 + Moonlight**——进行对照实测，可以清晰划分**芯片物理下限（追平项）**与**系统架构代差（数量级 / 0→1 突破项）**：

- **3D 硬件编码硅片下限追平**：在纯全屏 3D 运动场景下，Sunshine 与 Kagami 调用的是同一块 AMD Radeon 780M VCN 4.0 硬件编码器（单帧物理耗时下限约 `3–6 ms`）。Kagami 通过内嵌 `wlroots-0.20` 零拷贝 DMA-BUF（`3.63 ms` @ 1080p、`5.99 ms` @ 1440p）叠加 `CVDisplayLink` VSync PLL（`2.0 ms` 显示等待），在 3D 延迟上追平并小幅优于 Sunshine，不引入额外开销。
- **数量级与 0→1 代差突破**：PSNR 为**对数尺度**（$\text{MSE Ratio} = 10^{\Delta\text{PSNR}/10}$），Kagami 相比 Sunshine 4:2:0 的 **`+13.7` 至 `+19.8 dB`** 增益并非线性百分比的微弱领先，而是**像素均方误差缩小 `23.4×` 至 `95.1×`**——将彩色小字从 `22–30 dB` 的 4:2:0 色度彩边区直接跃升至 **`> 40 dB` 视觉无损 Retina 级清晰度**（`SSIM 0.9985+`），同时补齐 **0 ms 本地 120 Hz 光标**、**`58×–107×` 静态零带宽省流**、**Retina 1:1 无头云 App / Rootless 多窗口**以及 **`11.6×–62×` 弱网抗突发丢包能力**。

| 评估维度 | Microsoft RDP / KRDP + Windows App | Sunshine + Moonlight | Kagami 1.0 | 实际差距本质 |
|---|---|---|---|---|
| **纯 3D 硬编延迟** | 受限（KRDP Linux 仅 H.264，无音频） | `~3–6 ms`（VCN 4.0 物理下限） | **`3.63 ms` (1080p) / `5.99 ms` (1440p)** | **追平 Sunshine 芯片物理下限** |
| **文字 / UI 锐度（对数 MSE）** | `21.8–33.4 dB`（AVC444v2 双流） | `22.6–29.7 dB`（4:2:0 物理天花板） | **`40.4–43.4 dB`（`SSIM 0.9986`）** | **像素误差缩小 `23.4×–95.1×`** |
| **静态阅读带宽** | `6.81 Mbps`（双流持续编码） | `6.41 Mbps`（60fps 持续空转） | **`0.06–0.11 Mbps`（1 Hz 跳帧）** | **空闲带宽节省 `58×–107×`** |
| **Mac 120 Hz 指针手感** | **0 ms** 本地 120 Hz 硬件光标 | 烤入视频 / 捕获光标（`20–35 ms`） | **0.0 ms 本地 120 Hz + `wp_cursor_shape_v1`** | **0 → 1（对齐 RDP 原生手感）** |
| **Retina 1:1 与应用形态** | 动态 `DISPLAYCONTROL` / RAIL | 劫持物理屏幕、全屏拉伸发虚 | **无头 `0%` 待机 GPU + Retina 1:1 + Rootless** | **0 → 1（原生云 App 形态）** |
| **Wi-Fi 5% 突发丢包（$L_b=3$）** | **50.0% 卡顿，172.2 ms P99**（TCP HoL） | `9.3%`（固定 15% FEC）/ `87.3%`（PLI） | **`0.8%` 卡顿，`12.4 ms` P99**（干净 LAN 0% FEC） | **卡顿率降低 `11.6×–62.5×`** |

早期原型（`Kagami v0.3`）在体感上落后于 Windows App 的五大工程根因也已逐一清除：（1）`cursor_mode=2` 将光标烤进视频流造成 20–35 ms 拖拽延迟；（2）未按 macOS `backingScaleFactor` 请求物理像素分辨率导致 Retina 双线性放大发糊；（3）4:2:0 色度下采样在滚动时无法触发静态 PNG 补帧；（4）`wl_shm` CPU 回拷与 GStreamer 丢弃 `memory:DMABuf` 造成额外 3 次显存拷贝与 4 帧队列积压；（5）解码线程异步调用 `MTKView.draw()` 引发与 120 Hz `CAMetalLayer` 的拍频抖动。

---

## 1.5 相关工作与业界竞品全景对比

为清晰界定 Kagami 在**商业企业级远程显示引擎**、**开源 Linux/游戏串流生态**以及 **2023–2026 顶会多媒体系统文献**中的技术定位，我们系统调研了 14 款代表性基线：

| 系统 / 协议 | 开源协议 | 传输协议 | 文字 / 4:4:4 策略 | 无头零拷贝 Linux | Rootless 多窗口 | Kagami 填补的核心空白 |
|---|---|---|---|---|---|---|
| **Amazon DCV (NICE DCV)** | 闭源商业 | QUIC（流 + 数据报） | 自适应 ROI + 全屏 4:4:4 + 静态跳帧 | 部分（侧重 X11/NVENC） | 否 | 闭源且绑定 AWS 生态；无开源 Wayland DCC DMA-BUF 与 Rootless 图集 |
| **Citrix HDX Thinwire + BUD** | 闭源商业 | EDT (UDP) / TCP | 选择性 H.264/H.265 + 渐进无损 | 企业级 VDA | Seamless Apps | 重型商业 VDI 栈与高额授权费 |
| **MS RDP (`[MS-RDPEGFX]` AVC444v2)** | 规范公开 / 闭源 | TCP / UDP-FEC | 双路全屏 H.264 4:2:0 合成 4:4:4 | KRDP 缺失 AVC444v2/HEVC/音频 | Windows RAIL | 2× 硬件编解码负载；3D 区域浪费海量副流带宽；TCP 队头阻塞严重 |
| **HP Anyware (PCoIP Ultra)** | 闭源商业 | UDP | CPU/GPU 混合渐进无损 | 工作站代理 | 否 | 闭源商业授权，面向工作站场景 |
| **Parsec / AnyDesk (`DeskRT`) / Jump (`Fluid`)** | 闭源商业 | 私有 UDP / DTLS | 付费 4:4:4（Parsec）；滚动/静态编码（`DeskRT`） | Linux Wayland 支持弱 | 否 | 闭源；Parsec 免费版锁死全屏持续 4:2:0 |
| **Sunshine / Apollo + Moonlight** | 开源 | RTP/UDP (GameStream) | 仅 YUV 4:2:0 视频 | KMS / PipeWire | 否 | 无 ST-444、无 32-ROI、无 0 ms 光标同步、劫持物理桌面 |
| **Wolf (Games on Whales)** | 开源 | Moonlight RTP/UDP | 仅 YUV 4:2:0 视频 | `gst-wayland-display` DMA-BUF | 否 | 受限于 Moonlight 客户端协议（无 4:4:4、无 Retina 动态缩放、无 Rootless） |
| **Xpra / Waypipe / WSLg / Selkies** | 开源 | TCP / SSH / WebRTC | 窗口级 PNG/滚动（Xpra）；WebRTC 4:4:4（Selkies） | X11/Wayland/VM | 是（Xpra/Waypipe/WSLg） | Xpra 缺少 120 Hz Metal+QUIC；Waypipe 仅限 Linux SSH/TCP；Selkies 受限于浏览器沙箱 |
| **Kagami 1.0（本文）** | **Apache-2.0** | **QUIC v1 + RFC 9221 GE RS-FEC** | **滚动感知 ST-444 + 32-ROI + 静态跳帧** | **内嵌 `wlroots-0.20` DCC DMA-BUF** | **图集裁剪原生 `NSWindow`** | **首个在开源协议下原生融合五大支柱的 Linux ↔ Apple Silicon 引擎** |

三项源自工业界标杆与学术前沿的关键洞见直接驱动了 Kagami 1.0 的深度优化：（1）借鉴 AnyDesk `DeskRT` 与 Xpra 滚动编码，在客户端 GPU 显存中用 `MTLBlitCommandEncoder` 平移色度纹理并仅传紧贴边缘的 `|scroll_dy|` 窄条带，将 IDE 滚屏色度流量压缩 **`83.9×`**；（2）借鉴 Amazon DCV 与 `DeskRT` 的静态跳帧策略，消除静态阅读场景 `6.4 Mbps` 空转；（3）承接 NSDI / MMSys（2023–2026）关于 Media-over-QUIC（*Salsify*、MoQ）与内容 ROI（*EyeNexus* 2025）的研究脉络，落地为完整的端到端生产系统。

---

## 2. 系统架构与 `kagami/1` 线缆协议

Kagami 将 Linux 主机守护进程（`host-rs`，待机仅占 `20.7 MiB` 内存、`0%` GPU）与原生 Apple 客户端（`client-apple`，纯 SwiftPM 零第三方依赖）完全解耦，基于 **IETF QUIC v1（RFC 9000）** + **TLS 1.3** 证书指纹钉扎与可选 **RFC 9221 QUIC 数据报**交互。

```mermaid
flowchart LR
    subgraph Host["Linux 主机 (AMD Ryzen 7 8840HS + Radeon 780M VCN 4.0)"]
        App["Linux / Wine / Steam 应用"] --> Comp["内嵌 wlroots-0.20 合成器 (无头 + Rootless 图集)"]
        Comp -->|"多平面 DCC DMA-BUF"| Enc["直连 libva + libavcodec 编码器 (HEVC / AV1 SCC, 32-ROI)"]
        Comp -->|"wp_cursor_shape_v1 + xdg_toplevel"| Ctrl["优先级 100 控制面"]
        Comp -->|"64x64 脏瓦片"| Cls["语义分类器 + 滚动感知 ST-444 QOI-CbCr"]
        Enc --> Sched["跨层 QUIC 调度器 (mini-GCC + Gilbert-Elliott RS-FEC)"]
        Cls --> Sched
    end

    subgraph Wire["5 GHz Wi-Fi 6 / 局域网 (IETF QUIC v1 + RFC 9221)"]
        Ctrl -->|"0x01 可靠流 Pri-100"| Rx["Swift StreamCore"]
        Sched -->|"0x10 视频流 / 0x20 RS-FEC 数据报"| Rx
    end

    subgraph Client["macOS 客户端 (Apple M5 + 120 Hz Liquid Retina XDR)"]
        Rx --> VT["VideoToolbox 硬解 (HEVC / AV1)"]
        Rx --> StDec["St444Decoder (RG8 色度 + R8 掩码)"]
        VT --> Metal["单 Pass Metal BT.709 4:4:4 融合 + UV 裁剪"]
        StDec --> Metal
        Metal --> Win["原生 NSWindow / Rootless 多窗口"]
        PLL["CVDisplayLink 120Hz VSync PLL"] -.->|"相位误差 + 突发丢包统计"| Sched
    end
```

[protocol/SPEC.md](../protocol/SPEC.md) 定义的五大逻辑平面：
- **`0x01` 控制面（双向流，Priority 100）**：握手、应用目录、`LaunchApp`、`ResizeSession(width, height, scale)`、`NetworkFeedback`（RTT、延迟梯度、丢包率、平均突发长度、VSync 相位误差、刷新率）、`CursorShape`、`ClipboardSync` 与 Rootless 窗口生命周期事件。
- **`0x02` 输入面（双向流，Priority 100）**：4–11 字节紧凑二进制输入帧，支持 250 Hz 零首帧延迟移动合并与原子点击批处理。
- **`0x10` 视频与 ST-444 平面（持久单向流，Priority 0）**：40 字节大端二进制帧头，统一承载 `H264_ANNEXB (0)`、`HEVC_ANNEXB (1)`、`LOSSLESS_PNG (2)`、`AV1_OBU (3)` 与 `ST444_CHROMA (4)`。
- **`0x20` 自适应 FEC 数据报（RFC 9221）**：Wi-Fi 出现丢包时动态切入的柯西 Reed-Solomon `GF(2^8)` 纠错分片。
- **`0x11` 音频平面（持久单向流）**：按应用隔离的 PipeWire 48 kHz 立体声 20 ms Opus 流，macOS 端由 AudioToolbox 原生解码。

---

## 3. 滚动感知 ST-444 选择性 4:4:4 色度融合与 32 区域硬件 ROI

### 3.1 消费级芯片的色度硬件约束
在 AMD Radeon 780M（VCN 4.0，Mesa 26.3.3）上检测 `vainfo` 揭示了消费级 GPU（AMD VCN、Intel QSV、主流 NVENC）的共性约束：硬件 H.264/HEVC/AV1 编码器**仅开放 `VA_RT_FORMAT_YUV420`**，但同时原生支持 **`VAConfigAttribEncROI: num_roi_regions=32`**。微软 RDP `AVC444v2` 通过编码第二条全屏 4:2:0 副流绕开此限制，代价是 GPU 编解码负载翻倍，且在 3D 背景与自然画面上浪费了 40–70% 冗余带宽。

### 3.2 实时 `64×64` 语义瓦片分类与直连 `libva` 32-ROI 注入
[host-rs/src/algo/st444.rs](../host-rs/src/algo/st444.rs) 中的 `ContentClassifier` 仅扫描合成器脏区域（$O(\text{dirty area})$，1080p 全扫仅 `2.09 ms`），提取三项亚微秒特征：（1）锐利亮度阶跃密度（$|\Delta Y| \ge 28$）；（2）色度阶跃能量（$|\Delta(R-G)| \ge 22$ 或 $|\Delta(B-G)| \ge 22$，精准捕获 4:2:0 毁坏的暗底彩色文字）；（3）4-bit 粗量化调色板基数（`<= 18` 对应 UI/文字，`> 22` 对应 3D/照片连续渐变）。连通文字瓦片经泛洪合并为最多 **32 个紧致包围盒**，通过零依赖 C 垫片（[host-rs/csrc/kagami_va_enc.c](../host-rs/csrc/kagami_va_enc.c)）以 `AV_FRAME_DATA_REGIONS_OF_INTEREST`（$\Delta\text{QP} \approx -14$）直注 AMD VCN 4.0 `VAEncMiscParameterTypeROI`（绕开 `gst-plugin-va` 不暴露 ROI 的缺陷）。

### 3.3 QOI-CbCr 旁路编码与单 Pass Metal BT.709 4:4:4 融合
硬件 ROI 已在 60/120 fps 滚动期间保住全分辨率亮度 $Y$，文字瓦片唯一缺失的信号是全分辨率 `(Cb, Cr)`。Kagami 仅提取变化文字瓦片的精确 BT.709 `(Cb, Cr)`，以四操作码 QOI 风格编码器（`RUN` 1..64、`INDEX` 64 槽哈希表、`SMALL_DIFF` $\Delta \in [-4, +3]$、`LITERAL`）无损压缩至原始 4:4:4 色度的 **`1/25.9`**。macOS 客户端（[St444Decoder.swift](../client-apple/Sources/StreamCore/St444Decoder.swift) + [MetalVideoView.swift](../client-apple/Sources/KagamiMac/MetalVideoView.swift)）将瓦片上传至常驻 `rg8Unorm` 色度纹理与 `r8Unorm` 瓦片掩码，在单 Pass Metal 片元着色器中用三条 GPU FMA 指令完成 4:4:4 还原（Apple M5 耗时 `< 0.05 ms`）：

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

该机制对 **H.264、HEVC、AV1** 完全通用，无需开启第二路 VideoToolbox 硬解会话。

### 3.4 滚动感知 GPU 显存复用与静态空闲零带宽跳帧
1. **全屏连续滚动（IDE / 浏览器 / 文档）**：1080p 满屏彩色代码以 `12 px/f`（`720 px/s` @ 60 fps）滚屏时，100% 瓦片哈希逐帧失效，朴素 ST-444 会飙升至 `266.89 Mbps`。`ContentClassifier` 计算跨步 FNV-1a 扫描线签名（1080p 约 `0.12 ms`），以质数步长（`step_by(3)`，避免与 16/20/24 px 字体行高产生周期混叠）匹配非纯色中心行并进行稠密验证（`detect_vertical_scroll`）。命中均匀纵向滚动 `scroll_dy` 后，Kagami 仅下发 6 字节滚动头（`flags & 0x02`、`i16 scroll_dy`）和**紧贴新露出区域的 `|scroll_dy|` 像素窄条带**；macOS 通过 `MTLBlitCommandEncoder` 在显存内平移已有 `rg8Unorm` 纹理并仅上传边缘窄条，将滚动色度带宽削减 **`83.9×`**（`266.89 → 3.18 Mbps`）。
2. **静态阅读与对话暂停**：当 `changed_tiles_in_frame == 0 && scroll_dy == 0` 且无 IDR 请求时，主机跳过 VA-API 硬件重复编码并保留 1 Hz 心跳帧，将静态阅读带宽从 Sunshine / RDP AVC444v2 的 `6.41–6.81 Mbps` 压降至 **`0.06–0.11 Mbps`**（节省 **`58×–114×`**），画质仍维持 `43.36 dB` 4:4:4。

---

## 4. 内嵌零拷贝合成器与图集裁剪 Rootless 多窗口

### 4.1 AMD RDNA3 多平面 DCC 零拷贝 DMA-BUF（`wlroots-0.20` → VA-API）
[host-rs/csrc/kagami_compositor.c](../host-rs/csrc/kagami_compositor.c) 与 [host-rs/src/compositor.rs](../host-rs/src/compositor.rs) 将无头 `wlroots-0.20` Wayland 合成器直接嵌入 `kagami-host`。每次输出提交（`output->events.commit`）即通过 `wlr_buffer_get_dmabuf` 将显存直交 `kagami_va_encode_dmabuf`。针对 AMD RDNA3（GFX11）默认启用 Delta Color Compression（`modifier = 0x0200000010401b04`）的多平面 `XR24` 缓冲区，我们实现了完整的 `DRM_PRIME_2` 零拷贝导入：（1）外层 `fourcc` 映射为 `VA_FOURCC_BGRX` 而 `layers[0].drm_format` 保留 `DRM_FORMAT_XRGB8888`；（2）通过 `lseek(..., SEEK_END)` 获取真实 GEM BO 大小并透传全部 `n_planes`（含 DCC 元数据平面）；（3）在显存内以 `VAEntrypointVideoProc` 硬件完成 BT.709 RGB→NV12 转换。

### 4.2 单流图集裁剪 Rootless 多窗口投射
不同于为 $N$ 个远端窗口拉起 $N$ 路独立硬件编码器的传统做法，Kagami 内嵌合成器将所有映射的 `xdg_toplevel` 表面紧凑排布到单张零拷贝 DMA-BUF 显存画布，并同步窗口几何元数据。macOS 端（[RootlessWindowManager.swift](../client-apple/Sources/KagamiMac/RootlessWindowManager.swift)）为每个 `window_id` 创建独立原生 `NSWindow`，其 Metal 顶点着色器直接从**同一张共享 `CVPixelBuffer` 纹理**按归一化 UV 矩形采样（`texCoord = uvOrigin + uv * uvSize`），以 $O(1)$ 编解码成本提供原生 Mission Control、窗口阴影、独立拖拽缩放与 `wp_cursor_shape_v1` 光标同步。

---

## 5. 跨层 QUIC 调度、自适应 RS-FEC 与跨端 VSync PLL

### 5.1 Gilbert-Elliott 突发丢包联合码率-FEC 分配
家庭 Wi-Fi 干扰呈现显著的相关突发丢包特征。[host-rs/src/algo/scheduler.rs](../host-rs/src/algo/scheduler.rs) 中的 `GilbertElliottEstimator` 根据客户端上报的丢包率与平均突发长度 $L_b$ 实时估计两状态马尔可夫转移概率 $r = 1/L_b$ 与 $p = \frac{\pi_B r}{1 - \pi_B}$。考虑到突发相关性将丢包方差放大为 i.i.d. 伯努利信道的 $(2 L_b - 1)$ 倍，针对 $k$ 个数据分片计算最小 Reed-Solomon 冗余分片数 $m^*$：

$$
m^* = \left\lceil k \pi_B + z_{\text{tier}} \sqrt{k \pi_B (1 - \pi_B) (2 L_b - 1)} + 0.5 L_b \right\rceil
$$

其中关键帧/基底层 `T0` 取 $z_{\text{tier}} = 3.2$（`~99.93%` 恢复率），`T1` 参考帧取 $z_{\text{tier}} = 2.6$（`~99.5%`），可丢弃 `T2` 帧采用低冗余并允许超时丢弃（绝不破坏参考链）。在 `mini-GCC` 链路预算 $B_{\text{gcc}}$ 内联合划分视频与纠错带宽，杜绝 FEC 自致拥塞：

$$
R_v = \left\lfloor \frac{B_{\text{gcc}}}{1 + m^*/k} \right\rfloor, \qquad R_f = B_{\text{gcc}} - R_v
$$

干净局域网（$\pi_B < 0.3\%$）下 $m^* = 0$，**100% 带宽用于画质**；突发丢包出现时无缝切入 RFC 9221 数据报 + 柯西 `GF(2^8)` RS-FEC（解码吞吐 `1,438 MB/s`），而控制、输入、光标形态与 ST-444 始终锁定 Priority-100 可靠流。

### 5.2 跨端 `CVDisplayLink` VSync 锁相环（PLL）
macOS 端严格由屏幕绑定的 `CVDisplayLink`（自动跟踪 120 Hz ProMotion / 外接 120 Hz 屏 / 60 Hz 4K 屏）驱动绘制，每 200 ms 上报到达至垂直同步的等待相位 $\Delta \phi = t_{\text{vsync}} - t_{\text{arrival}}$；主机采集以 $\pm 1.5\text{ ms}$ 限幅微调相位逼近目标 $\Delta \phi^* = 2.0\text{ ms}$，彻底消除拍频卡顿并将平均显示排队从 `8.3 ms` 压低至 **`~2.0 ms`**。

---

## 6. 真机硅片评测（`KagamiBench`）与自动化 QA

全部实验可通过 [bench/run_kagami_bench.py](../bench/run_kagami_bench.py)、[bench/generate_figures.py](../bench/generate_figures.py) 与 `kagami-host --bench-{st444,dmabuf,fec,transport}` 一键复现，原始 JSON 归档于 [bench/results.json](../bench/results.json)。

### 6.1 真实码流文字/UI 清晰度与带宽对比（含真双流微软 RDP `AVC444v2`，1080p60）

![图 1：真实解码码流 UI/文字清晰度与像素误差缩小倍数](figures/fig1_text_psnr.svg)

![图 5：总带宽对比——双流 RDP AVC444v2 vs 滚动感知 ST-444 与静态跳帧](figures/fig5_scroll_st444_vs_avc444.svg)

为避免只对比 4:2:0 串流器而产生稻草人基线，`KagamiBench` 在 AMD Radeon 780M 上严格按微软 `[MS-RDPEGFX]` §2.2.4.4.3 规范实现了**真双流硬件 `h264_vaapi` `AVC444v2` 编码器**（主流载 `Y` + 偶行偶列 `Cb,Cr`；副流 NV12 亮度/色度平面无损排布其余 3/4 全分辨率 `Cb,Cr` 相位）。所有方案均跑满 **1.0 s（60 帧 @ `1920×1080`，60 fps，BT.709）**：

| 负载场景（1.0 s / 60 帧 @ 1080p60） | 系统 / 编码方案 | 文字 PSNR (dB) | 相对 Sunshine 像素误差缩小 ($\text{MSE}^{-1}$) | 文字 SSIM | 总码率 (Mbps) | 主机编码 (ms/帧) |
|---|---|---|---|---|---|---|
| **Galgame / 视觉小说**（`28.9%` 对话框，每秒翻页 1 次） | KRDP H.264 4:2:0 | `29.40` | `0.93×`（`-0.33 dB`） | `0.9806` | `4.93` | `2.92` |
| | Sunshine HEVC 4:2:0 | `29.73` | `1.0×`（基线） | `0.9823` | `3.89` | `2.90` |
| | MS RDP `AVC444v2`（双流 H.264） | `33.42` | `2.3×`（`+3.69 dB`） | `0.9839` | `11.44`（`4.93+6.51`） | `5.75` |
| | **Kagami HEVC + ST-444** | **`43.43`** | **误差小 `23.4×`**（`+13.70 dB`） | **`0.9988`** | `4.81`（`+0.93`） | `2.90` |
| | **Kagami AV1 + ST-444** | **`43.15`** | **误差小 `22.0×`**（`+13.42 dB`） | **`0.9982`** | **`3.08`（省 `20.8%`）** | **`2.73`** |
| **暗色 IDE 平滑滚屏**（`12 px/f = 720 px/s`，`100%` 代码） | KRDP H.264 4:2:0 | `23.10` | `0.99×`（`-0.06 dB`） | `0.9251` | `18.13` | `3.03` |
| | Sunshine HEVC 4:2:0 | `23.16` | `1.0×`（基线） | `0.9282` | `16.80` | `2.91` |
| | MS RDP `AVC444v2`（双流 H.264） | `21.81` | `0.73×`（`-1.35 dB`） | `0.8230` | `44.14`（`18.13+26.01`） | `5.86` |
| | 朴素 ST-444（无滚动复用） | `42.94` | 误差小 `95.1×`（`+19.78 dB`） | `0.9986` | `283.69`（`+266.89`） | — |
| | **Kagami HEVC + 滚动 ST-444** | **`42.94`** | **误差小 `95.1×`**（`+19.78 dB`） | **`0.9986`** | **`19.98`（`+3.18`）** | `2.91` |
| | **Kagami AV1 + 滚动 ST-444** | **`42.49`** | **误差小 `85.7×`**（`+19.33 dB`） | **`0.9985`** | **`17.72`（`+3.18`）** | `2.92` |
| **3D FPS + 边角 HUD**（`5.4%` 4 Hz HUD，60fps 3D） | KRDP H.264 4:2:0 | `22.33` | `0.95×`（`-0.23 dB`） | `0.7729` | `16.73` | `2.95` |
| | Sunshine HEVC 4:2:0 | `22.56` | `1.0×`（基线） | `0.7624` | `17.30` | `2.91` |
| | MS RDP `AVC444v2`（双流 H.264） | `23.33` | `1.2×`（`+0.77 dB`） | `0.5939` | `44.36`（`16.73+27.63`） | `5.79` |
| | **Kagami HEVC + ST-444** | **`40.35`** | **误差小 `60.1×`**（`+17.79 dB`） | `0.7669` | `17.89`（`+0.59`） | `2.91` |
| | **Kagami AV1 + ST-444** | **`34.48`** | **误差小 `15.6×`**（`+11.92 dB`） | `0.6656` | **`16.15`（省 `6.6%`）** | `2.85` |
| **静态阅读 / 暂停**（`0%` 像素变化，1.0 s） | KRDP H.264 4:2:0 | `29.26` | `0.98×`（`-0.07 dB`） | `0.9685` | `5.33` | `2.92` |
| | Sunshine HEVC 4:2:0 | `29.33` | `1.0×`（基线） | `0.9688` | `6.41` | `2.88` |
| | MS RDP `AVC444v2`（双流 H.264） | `33.04` | `2.3×`（`+3.71 dB`） | `0.9808` | `6.81`（`5.33+1.49`） | `5.71` |
| | **Kagami HEVC + 静态跳帧** | **`43.36`** | **误差小 `25.3×`**（`+14.03 dB`） | **`0.9985`** | **`0.11`（省 `58×`）** | `0.05` |
| | **Kagami AV1 + 静态跳帧** | **`43.02`** | **误差小 `23.4×`**（`+13.69 dB`） | **`0.9983`** | **`0.06`（省 `107×`）** | `0.05` |

> **对数 dB 尺度说明**：由于 $\text{PSNR} = 10 \log_{10}(255^2 / \text{MSE})$，每提高 `10 dB` 代表像素均方误差缩小 **10 倍**。YUV 4:2:0 硬件在彩色小字上的物理天花板被锁死在 `25.08 dB`（即使无限码率依然可见彩边发糊），而 **`> 40 dB`（`SSIM 0.9985+`）** 即跨入广播级“视觉无损”区间，因此 `+13.7` 至 `+19.8 dB` 对应 **`23.4×` 至 `95.1×`** 的像素误差缩减。

核心结论：
- **选择性 ST-444 全面胜过双流 `AVC444v2`**：双流 H.264 使 GPU 编码耗时翻倍（`2.9 → 5.8 ms/帧`），在 3D FPS 场景白白耗费 **`27.63 Mbps`** 去编码 94.6% 3D 背景的色度残差（总计 `44.36 Mbps`，而 Kagami 仅 **`17.89 Mbps`**——省 **`2.48×`** 带宽且 HUD 清晰 **`+17.02 dB`**）；在满屏 IDE 滚屏中，副流 H.264 量化反而把 1–2 px 滚动色度压糊至 `21.81 dB`（`44.14 Mbps`），Kagami 窄条带无损 QOI-CbCr 则以 **`19.98 Mbps`**（省 **`2.21×`**）维持 **`42.94 dB`**。
- **AV1 + ST-444 严格支配 4:2:0 串流器**：在 Galgame（`3.08 vs 3.89 Mbps`，`-20.8%`）、3D FPS+HUD（`16.15 vs 17.30 Mbps`，`-6.6%`）与静态阅读（`0.06 vs 6.41 Mbps`，`-99.1%`）中，Kagami AV1 + ST-444 以**更低的总带宽**实现高出 **`+11.9` 至 `+19.3 dB`** 的清晰度。
- 在独立微基准 `kagami-host --bench-st444` 中，直连 `hevc_vaapi` 注入 11 个合并硬件 ROI 盒耗时 **`4.09 ms/帧`**（`39.7 KiB/帧`，较无 ROI 的 `35.3 KiB/帧` 定向倾斜 +12.5% 码率至文字区），`av1_vaapi` 耗时 **`8.45 ms/帧`**（`27.5 KiB/帧`）。

### 6.2 多平面 DCC 零拷贝 DMA-BUF 对比 `wl_shm` CPU 回拷

![图 2：主机采集+编码耗时对比——零拷贝 DMA-BUF vs wl_shm CPU 回拷](figures/fig2_dmabuf_speedup.svg)

经 `kagami-host --bench-dmabuf` 在 AMD Radeon 780M 真实 RDNA3 DCC 显存上实测（每组 30 帧）：

| 分辨率 | 编码器 | 传统 `wl_shm` CPU 回拷 (ms) | 内嵌 `wlroots-0.20` 零拷贝 DMA-BUF (ms) | 加速比 |
|---|---|---|---|---|
| `1920×1080` | `hevc_vaapi` | `5.05` | **`3.63`** | **`1.39×`**（`-1.42 ms`） |
| `1920×1080` | `av1_vaapi` | `9.04` | **`7.03`** | **`1.29×`**（`-2.01 ms`） |
| `2560×1440` | `hevc_vaapi` | `9.24` | **`5.99`** | **`1.54×`**（`-3.25 ms`） |
| `2560×1440` | `av1_vaapi` | `13.54` | **`10.89`** | **`1.24×`**（`-2.65 ms`） |

在 `2560×1440` 下，消除 CPU 回拷将 HEVC 耗时从超出 120 fps 帧预算（`8.33 ms`）的 `9.24 ms` 压至 **`5.99 ms`**，正式解锁 ProMotion Retina 120 fps 原生流畅投射。

### 6.3 跨层 QUIC 在 Gilbert-Elliott 突发丢包信道下的消融实验

![图 3：Gilbert-Elliott Wi-Fi 突发丢包下跨层 QUIC 对比各类基线](figures/fig3_transport_ablation.svg)

经 `kagami-host --bench-transport` 实测（`60 fps`，`36 KiB/帧`，`RTT = 6.0 ms`，每组 600 帧）：

| 信道环境 | 传输模式 | P50 (ms) | P95 (ms) | P99 (ms) | 卡顿率 | 平均 FEC 冗余 |
|---|---|---|---|---|---|---|
| **干净局域网 (`0%`)** | TCP/可靠流 (RDP) | `3.7` | `4.4` | `4.5` | `0.0%` | `0.0%` |
| | 固定 15% RS-FEC | `4.1` | `4.8` | `4.9` | `0.0%` | `15.0%` |
| | **Kagami 跨层调度** | **`3.7`** | **`4.4`** | **`4.5`** | **`0.0%`** | **`0.0%`** |
| **轻度随机丢包 (`2%`, $L_b=1.2$)** | TCP/可靠流 (RDP) | `10.3` | `41.5` | `57.0` | `45.7%` | `0.0%` |
| | UDP+PLI（无 FEC） | `14.9` | `21.0` | `21.1` | `83.3%` | `0.0%` |
| | 固定 15% RS-FEC | `4.1` | `4.8` | `4.9` | `0.0%` | `15.0%` |
| | **Kagami 跨层调度** | **`4.1`** | **`4.8`** | **`4.9`** | **`0.0%`** | **`10.4%`** |
| **Wi-Fi 突发丢包 (`5%`, $L_b=3.0$)** | TCP/可靠流 (RDP) | `69.2` | `153.1` | `172.2` | `50.0%` | `0.0%` |
| | UDP+PLI（无 FEC） | `15.0` | `20.9` | `21.1` | `87.3%` | `0.0%` |
| | 固定 15% RS-FEC | `4.3` | `13.2` | `13.9` | `9.3%` | `15.0%` |
| | **Kagami 跨层调度** | **`4.2`** | **`4.9`** | **`12.4`** | **`0.8%`** | `28.2%` |
| **重度突发丢包 (`10%`, $L_b=4.0$)** | TCP/可靠流 (RDP) | `175.7` | `184.3` | `184.4` | `64.8%` | `0.0%` |
| | 固定 15% RS-FEC | `4.4` | `13.7` | `14.0` | `25.3%` | `15.0%` |
| | **Kagami 跨层调度** | **`4.2`** | **`12.1`** | **`12.6`** | **`2.3%`** | `37.5%` |

`kagami-host --bench-fec` 进一步验证 1%/5%/10% 丢包下 64 KiB 帧恢复率 **100.0% 字节精确**，编码吞吐 **`330.7 / 184.7 / 136.5 MB/s`**、解码吞吐 **`1,438.2 / 433.4 / 252.8 MB/s`**（亚毫秒级）。

### 6.4 端到端真机局域网实测（`nolan-arch` ↔ `nolan-mac`）

![图 4：端到端运动到光子延迟拆解对比](figures/fig4_pipeline_breakdown.svg)

在同屋 5 GHz Wi-Fi 6 链路（`1200.9 Mbps` 对称，`-19 dBm`）上实测：
- **Kagami AV1 SCC（AMD VCN 4.0 → Apple M5 VideoToolbox AV1）**：**`59.9 fps`**、**`3.33 ms` QUIC RTT**、**`1.56 ms` 硬件解码**、`0` 丢帧、`0` 解码失败、首帧 `0.2 s`（Metal GPU 读回 `100.0%` 非黑屏）。
- **Kagami HEVC + 实时 Retina 1:1 缩放（`2560×1440 @ 2.0×`）**：**`4.18 ms` QUIC RTT**，`ResizeSession` `< 50 ms` 动态无缝生效、`0` 解码失败、`100.0%` GPU 非黑屏。
- **Kagami 1.0 真机 Metal ST-444 融合链路（`nolan-arch` ↔ `nolan-mac`）**：**HEVC + 32-ROI + ST-444**（RTT `4.84 ms`、解码 `2.60 ms`、首帧 `0.2 s`）与 **AV1 SCC + ST-444**（RTT `5.57 ms`、解码 `2.50 ms`、首帧 `0.1 s`）双模式均以 `0` 丢帧、`0` 解码失败与 `100.0%` GPU 非黑屏通过。
- **同机基线实测**：**KRDP 6.8.4** TCP `:3389` RTT `3.82 ms`，但仅支持 H.264、无音频、无无头应用沙箱；**RustDesk 1.5.5** 经中继打洞延迟 `63 ms`、`h265: false`、软编/内存拷贝锁定 `30 fps`。
- **主机守护进程待机开销**：`kagami-host.service` 待机常驻内存 **`20.7 MiB`**、**`0%` GPU**，104 秒待机累计 CPU 仅 `183 ms`。

### 6.5 零人工全栈自动化 E2E QA 套件（`kagami-host --qa-suite`）

交互式图形投射链路的端到端回归（如静默黑屏、AV1 OBU 序列头丢失、动态缩放卡死、音频断流）极难靠纯人工点击稳定捕获。[host-rs/src/qa_suite.rs](../host-rs/src/qa_suite.rs) 内置自包含的 IETF QUIC v1 自动化验证客户端，可在 **`7.33 s`** 内对线上 `kagami-host` 守护进程完成 **8 项全栈不变量**确定性验收：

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

每项媒体用例均将真实 QUIC 收到的硬件码流送入 `ffmpeg` 实际解码（校验非黑屏像素 `>= 80%` 及注入 `0x02` 键鼠输入后的像素校验和变化），逐瓦片验证 ST-444 QOI-CbCr 编解码往返，并断言动态 Retina 缩放、48 kHz Opus 音频、`< 500 ms` 缓存 IDR 秒重连与 `0%` GPU 彻底释放。

---

## 7. 真实系统排障教训与底层踩坑沉淀

1. **AMD RDNA3 多平面 DCC `DRM_PRIME_2` 导入陷阱**：直接把 DRM fourcc（`XR24`）写入 `VADRMPRIMESurfaceDescriptor.fourcc` 或遗漏 Plane 1（DCC 元数据）会导致 `vaCreateSurfaces` 静默报错；必须拆分 `VA_FOURCC_BGRX` 与 `DRM_FORMAT_XRGB8888`、用 `lseek(fd, 0, SEEK_END)` 查询真实 GEM BO 字节数并完整透传 `n_planes`。
2. **KDE 6 分数缩放指针相位偏移（`2560×1600 @ 1.75×`）**：`RemoteDesktop.NotifyPointerMotionAbsolute` 需要 KWin 的**逻辑流坐标**（`1463×914`）而非物理 PipeWire 尺寸，混用会导致鼠标呈线性相位漂移。
3. **KDE 6 XDG Portal 持久化与锁屏黑屏陷阱**：联合会话中 `ScreenCast.SelectSources` 禁止传 `persist_mode`/`restore_token`（必须只放在 `RemoteDesktop.SelectDevices`）；同时 `kscreenlocker` 锁屏后会静默输出纯黑帧而不报错，须前置检测 `org.freedesktop.ScreenSaver.GetActive`。
4. **Apple `Network.framework` 512 单向流配额耗尽**：每个关键帧新建 QUIC 单向流会在运行约 20 分钟后耗尽默认流配额导致冻结；改为单条持久视频单向流（仅在真实拥塞滞后时轮转）+ `initialMaxStreamsUnidirectional = 65535` 彻底根治。
5. **全帧 PNG 突发饿死 QUIC 控制面**：2–5 MiB 全屏 2K PNG 曾将 `Ping/Pong` RTT 挤升至 `~100 ms`；替换为有界 ST-444 色度补丁（`<= 180 KiB`）+ Priority-100 控制流后 RTT 稳定在 `3–4 ms`。

---

## 8. 局限性与后续工程演进方向

- **KDE 实体桌面自定义光标位图与 ST-444**：当前无头会话已完整具备零拷贝 DMA-BUF、32-ROI、ST-444 与 `wp_cursor_shape_v1`，而 `live-desktop` 实体桌面路径目前走零拷贝 PipeWire DMA-BUF + `cursor_mode=1`（0 ms 本地光标但不含 KDE 自定义位图）；直接以 `libpipewire` 读取 `SPA_META_Cursor` 即可补齐。
- **10-bit HDR（`P010`）扩展**：AMD VCN 4.0（`VAProfileHEVCMain10`）与 Apple M5 Liquid Retina XDR 均原生支持 10-bit PQ HDR，可将 ST-444 纹理扩展为 `rg16Unorm` 并开启 Metal `rgba16Float` EDR 渲染。
- **移动端与触控投射**：`StreamCore` 已完全平台无关，封装为 iPadOS/iOS 触控与手柄前端无需修改任何底层协议。

---

## 一键复现命令

```bash
# 1. Linux 主机端单测、硅片微基准与零人工 8 场景 E2E QA（需 VA-API + wlroots-0.20）
cd host-rs
cargo fmt --all -- --check && cargo clippy --all-targets -- -D warnings && cargo test
cargo build --release
./target/release/kagami-host --bench-st444
./target/release/kagami-host --bench-dmabuf
./target/release/kagami-host --bench-fec
./target/release/kagami-host --bench-transport
./target/release/kagami-host --qa-suite

# 2. 全量 KagamiBench 码流 PSNR/SSIM 基准、SVG 图表与中英文 PDF 技术报告生成
python3 bench/run_kagami_bench.py host-rs/target/release/kagami-host bench/results.json
python3 bench/generate_figures.py
python3 docs/build_pdfs.py

# 3. macOS 原生客户端格式校验、单测与打包（macOS 14+，Swift 6+）
cd client-apple
swift format lint --strict --configuration .swift-format --recursive Sources Tests Package.swift
swift test
./scripts/bundle-mac-app.sh /Applications/Kagami.app
```
