# Kagami：面向低延迟远程应用投射的选择性 4:4:4 色度融合与跨层 QUIC 架构

**Nolan Ho**  
技术报告 · 2027 年 1 月

---

## 摘要

交互式远程计算系统长期占据画质与延迟设计空间中互不兼容的两个极端。以 Microsoft RDP [1]、KRDP 及 RustDesk 为代表的远程桌面协议优先保证亚像素文字锐度、零延迟本地光标与动态高 DPI 缩放，但在 60–120 Hz 连续运动或无线突发丢包场景下，极易受 TCP 队头阻塞（HoL）与双流全屏色度编码开销拖累。相反，以 Sunshine/Moonlight [6] 和 Parsec 为代表的低延迟游戏串流系统借助硬件 YUV 4:2:0 编码逼近芯片延迟下限，却不可避免地使彩色小字产生色度渗色、劫持主机物理显示器，且缺乏窗口级应用生命周期管理。

本文提出端到端跨平台远程应用投射系统 **Kagami**（原生支持 Linux 与 Windows 11 双端主机以及 macOS 与 Windows 11 原生客户端），通过五个协同设计的系统层级打破上述帕累托前沿：（1）**滚动感知 ST-444**——基于实时 `64×64` 语义瓦片分类器协同驱动硬件感兴趣区域编码（Linux 端 32 区域 VA-API ROI，$\Delta\text{QP} \approx -14$；Windows 11 端 DXGI `GetFrameDirtyRects` 硬件脏矩形增量扫描提速 `15.1×`）与无损 QOI 风格 `(Cb, Cr)` 色度旁路，结合客户端显存纵向滚动平移（滚动流量压缩 `83.9×`）及零像素变化静态跳帧（静态带宽降低 `58×–107×`）；（2）**跨平台全显存零拷贝捕获与合成**——Linux 端内嵌 `wlroots-0.20` 无头合成器将 AMD RDNA3 多平面 DCC 显存通过 `DRM_PRIME_2` 零拷贝导入 VA-API 并实现单流 $O(1)$ 无根（Rootless）多窗口投射；Windows 11 端贯通 `DXGI` → `ID3D11VideoProcessor` → `AV_PIX_FMT_D3D11` 全显存零拷贝硬编与 WinUI 3 `D3D11VA` + 单 Pass HLSL 5.0 ST-444 客户端；（3）**零延迟本地硬件光标同步**、**任意像素级动态窗口分辨率与 Per-Monitor HiDPI 缩放**（Linux Wayland 分数缩放；Windows 11 WHQL 间接显示驱动 `IOCTL` 任意分辨率动态合成与 `DisplayConfigSetDeviceInfo` DPI 同步）及跨端 `CVDisplayLink` 垂直同步锁相环（PLL）；（4）**跨层帧语义 QUIC 调度**——融合两状态 Gilbert-Elliott 突发丢包估计器 [14] 与 RFC 9221 数据报 [11] 上的系统化柯西 Reed-Solomon `GF(2^8)` 纠错码，在联合码率约束（$R_v + R_f \le B_{\text{gcc}}$）下按帧语义分配冗余；（5）**8 场景零人工端到端 QUIC 自动化验证套件**，可在 `7.33 s` 内确定性校验真实解码码流、输入到像素因果变化、动态高 DPI 缩放、音频通路与拥塞控制反馈。

在 AMD Radeon 780M（VCN 4.0）↔ Apple M5 真实硬件平台（5 GHz Wi-Fi 6，1080p60 60 帧负载）上的实测表明：Kagami 相比 HEVC 4:2:0 串流基线将文字区域 RGB PSNR 分别提升 **`+13.70 dB`**（视觉小说，像素 MSE 降低 `23.4×`，SSIM `0.9988`）、**`+19.78 dB`**（720 px/s 暗色 IDE 滚屏，MSE 降低 `95.1×`，SSIM `0.9986`）与 **`+17.79 dB`**（3D 画面边角 HUD，MSE 降低 `60.1×`），同时相比严格按 `[MS-RDPEGFX]` 规范实现的硬件双流 `AVC444v2` 基线 [1] 节省 **`2.21×–3.71×` 总带宽**并降低 **`~2×` GPU 编码耗时**。多平面 DMA-BUF 零拷贝将 Linux `2560×1440` 主机编码加速 **`1.54×`**（`9.24 → 5.99 ms`）；跨层 QUIC 在 5% Wi-Fi 突发丢包下将卡顿率相比固定 15% FEC 降低 **`11.6×`**（`9.3% → 0.8%`），相比 TCP/RDP 降低 **`62.5×`**（`50.0%`，P99 `172.2 ms`）。在第二套 Windows 11 Pro 24H2 主机（AMD Ryzen 7 5800H / Radeon Vega 核显）上，Kagami D3D11 零拷贝编码将 1080p HEVC 压低至 **`3.45 ms`（`289.5 fps`，提速 `1.63×`）**、`2560×1600` HEVC 压低至 **`5.46 ms`（`183.1 fps`，提速 `1.86×`）**，WinUI 3 客户端零拷贝解码渲染加速 **`13.8×`**（`7.18 → 0.52 ms`），彻底突破 Windows 原生 RDP 虚拟适配器 `32 Hz` 刷新上限，实现 60 Hz ST-444 + WASAPI Opus 实时桌面投射（冷启动 `54.7 ms`、LAN RTT `3.24 ms`、静止 `0.00–0.06 Mbps`）与流中任意像素级动态缩放（`1512×982 → 2144×1340 @ 2.0×`，零丢帧）。

---

## 1. 引言

现代交互式应用普遍同时包含高频自然运动与亚像素级彩色细小排版，例如动画场景上方叠加中日英字幕的视觉小说、高密度数据面板的策略游戏、持续平滑滚屏的暗色集成开发环境（IDE）以及附带边角遥测 HUD 的 3D 应用。将此类应用从 Linux 主机远程投射至高 DPI 120 Hz 笔记本屏幕时，现有远程显示范式暴露出显著的结构性割裂。

以 Microsoft RDP（`[MS-RDPEGFX]` `AVC444v2`）[1] 与 Citrix HDX [3] 为代表的**远程桌面协议**能够维持文字清晰度、动态高 DPI 协商与零延迟本地指针。但面向传统桌面的架构存在两项固有瓶颈：（1）可靠 TCP 封装在相关无线丢包下引发严重的队头阻塞（HoL）；（2）全屏双流 4:4:4 编码使硬件编解码负载翻倍，并在 4:2:0 下采样不可察觉的 3D 运动背景上耗费大量冗余色度带宽。

以 Sunshine/Moonlight [6] 和 Wolf [7] 为代表的**游戏串流系统**通过零拷贝 GPU 捕获与 UDP 传输逼近芯片单帧延迟下限（`3–6 ms`），却受限于纯 YUV 4:2:0 视频管线。消费级 GPU（AMD VCN、Intel QSV）的硬件编码器丢弃 75% 色度采样，导致 1–2 px 彩色文字无论码率多高均被锁死在 `22–30 dB` 的重构上限。此外，整屏抓取会劫持主机物理显示器，给视频内嵌光标施加 `20–35 ms` 端到端延迟，并在完全静止画面下持续消耗 `3–6 Mbps` 码率。

![图 1：帕累托前沿分析及多维度实测提升倍数（AMD Radeon 780M ↔ Apple M5）。](figures/fig6_pareto_frontier.svg)

图 1 展示了 **Kagami** 如何弥合上述鸿沟。在纯 3D 全屏运动中，Kagami 依托内嵌 `wlroots-0.20` 多平面 DCC 零拷贝管线追平单编码器 VCN 4.0 硅片耗时下限（1080p `3.63 ms`、1440p `5.99 ms`）。与此同时，由于 PSNR 为对数尺度（$\text{MSE Ratio} = 10^{\Delta\text{PSNR}/10}$），Kagami 相比 4:2:0 串流器获得的 `+13.7` 至 `+19.8 dB` 增益等价于**像素均方误差降低 `23.4×` 至 `95.1×`**，一举跨过 `40 dB` 视觉无损阈值，并同步补齐 `0.0 ms` 本地 120 Hz 光标、`58×–107×` 静态空闲降流、无根多窗口投射与抗突发丢包 QUIC 纠错。

| 评测维度 | MS RDP / KRDP [1] | Sunshine / Moonlight [6] | Kagami | 定量差距 |
|---|---|---|---|---|
| 3D 硬件编码延迟 | 仅 H.264（KRDP） | `~3–6 ms`（VCN 下限） | **`3.63 ms` (1080p) / `5.99 ms` (1440p)** | 追平芯片物理下限 |
| 文字 / UI 清晰度（对数 MSE） | `21.8–33.4 dB`（双流 H.264） | `22.6–29.7 dB`（4:2:0） | **`40.4–43.4 dB`（`SSIM 0.9986`）** | **MSE 降低 `23.4×–95.1×`** |
| 静态阅读带宽 | `6.81 Mbps`（持续双流） | `6.41 Mbps`（60 fps 空转） | **`0.06–0.11 Mbps`（1 Hz 跳帧）** | **空闲带宽省 `58×–107×`** |
| 本地指针延迟 | `0.0 ms`（硬件光标） | `20–35 ms`（视频光标） | **`0.0 ms`（`wp_cursor_shape_v1`）** | 零延迟硬件指针 |
| 显示与窗口模型 | 整屏或 Windows RAIL | 劫持物理显示器 | **无头 `0%` 待机 GPU + Rootless** | 原生应用窗口投射 |
| 5% Wi-Fi 突发丢包（$L_b=3$） | `50.0%` 卡顿（`172.2 ms` P99） | `9.3%`（固定 FEC）/ `87.3%`（PLI） | **`0.8%` 卡顿（`12.4 ms` P99）** | **卡顿率降 `11.6×–62.5×`** |

本文的主要系统贡献归纳如下：
1. **滚动感知 ST-444 与 32 区域硬件 ROI**：提出瓦片级选择性 4:4:4 混合色度架构，在消费级 4:2:0 硬件编码器上实现 `>40 dB` 文字重构保真度，通过客户端显存移位将滚屏色度带宽缩减 `83.9×`，并通过静态跳帧将空闲码率降至 `0.06–0.11 Mbps`。
2. **内嵌多平面 DCC 零拷贝合成与图集多窗口**：构建内嵌 `wlroots-0.20` 无头合成器，将 AMD RDNA3 多平面 DCC 缓冲以 `DRM_PRIME_2` 零拷贝导入 VA-API，并在单条 $O(1)$ 硬件视频流上实现 $N$ 个无根窗口投射。
3. **跨层帧语义 QUIC 调度与垂直同步锁相**：将在线 Gilbert-Elliott 突发估计器与 RFC 9221 数据报柯西 RS-FEC 纳入统一 `mini-GCC` 码率预算，并结合 `CVDisplayLink` 相位反馈消除显示拍频抖动。
4. **严谨硬件对照与零人工 E2E 验证**：在 AMD Radeon 780M ↔ Apple M5 真机上完成包含真双流 `[MS-RDPEGFX]` `AVC444v2` 基线的全量评测，并构建 8 场景自动化 QUIC 验证套件。

---

## 2. 背景与相关工作

表 1 从传输协议、4:4:4 文字编码、Linux 无头零拷贝抓取与无根多窗口四个维度，对比了十四款具有代表性的商业引擎、开源串流系统与学术方案。

| 系统 / 协议 | 开放性 | 传输层 | 文字 / 4:4:4 策略 | 无头零拷贝 Linux | 无根多窗口 | 主要架构局限 |
|---|---|---|---|---|---|---|
| Amazon DCV [2] | 闭源商业 | QUIC（流+数据报） | 自适应 ROI + 全屏 4:4:4 + 跳帧 | 部分（X11/NVENC） | 否 | 闭源；缺少 Wayland DCC DMA-BUF 与图集多窗口 |
| Citrix HDX [3] | 闭源商业 | EDT (UDP) / TCP | 选择性 H.264/H.265 + BUD | 企业 VDA | Seamless | 商业企业 VDI 架构 |
| MS RDP AVC444v2 [1] | 规范公开 / 闭源 | TCP / UDP-FEC | 双路全屏 H.264 4:2:0 | KRDP 缺 AVC444/HEVC | Windows RAIL | 2× 编解码负载；3D 区域色度浪费；TCP HoL |
| HP PCoIP Ultra [4] | 闭源商业 | UDP | CPU/GPU 渐进无损 | 工作站代理 | 否 | 闭源工作站协议 |
| Parsec / AnyDesk [5] | 闭源商业 | UDP / DTLS | 付费 4:4:4；`DeskRT` 滚动/跳帧 | Wayland 支持弱 | 否 | 闭源；免费版持续 4:2:0 |
| Sunshine / Apollo [6] | 开源 | RTP/UDP | 仅 YUV 4:2:0 视频 | KMS / PipeWire | 否 | 无 4:4:4、无 ROI、无 0 ms 光标、劫持显示器 |
| Wolf [7] | 开源 | Moonlight RTP/UDP | 仅 YUV 4:2:0 视频 | `gst-wayland-display` | 否 | 受制于 Moonlight 协议（4:2:0、无高 DPI/无根） |
| Xpra [8] / Waypipe [9] | 开源 | TCP / SSH | 窗口级 PNG/滚动（Xpra） | X11 / Wayland | 是 | 缺 120 Hz Metal+QUIC（Xpra）；仅 Linux TCP（Waypipe） |
| **Kagami（本文）** | **开源** | **QUIC v1 + GE RS-FEC** | **滚动 ST-444 + 32-ROI + 跳帧** | **Linux `wlroots` + Win11 DXGI** | **图集 `NSWindow` / WinUI 3** | **跨 Linux、Windows 11 与 macOS 原生统一五大支柱** |

**商业混合与滚动编码技术。** Amazon DCV [2] 将 QUIC 多路复用与静态帧抑制引入高性能远程显示；Citrix HDX Thinwire [3] 与 HP PCoIP Ultra [4] 发展了面向文字的渐进无损精修；AnyDesk `DeskRT` [5] 与 Xpra [8] 验证了滚动区域复用对降低桌面带宽的有效性。Kagami 将静态跳帧与垂直滚动复用重构为现代 GPU 管线：滚动偏移不再由 CPU 位图搬运，而是直接由客户端 Metal 显存块拷贝（`MTLBlitCommandEncoder`）在硬件 HEVC/AV1 主流之上完成。

**双流 4:4:4 与选择性色度融合对比。** 微软 `[MS-RDPEGFX]` `AVC444v2` [1] 通过在 4:2:0 硬件上追加第二路全分辨率 H.264 副流承载其余 3/4 `(Cb, Cr)` 相位实现 4:4:4 重建。正如第 7.2 节硬件实验所示，该策略令 GPU 编码延迟加倍，并在高速 3D 背景上白白耗费高达 `27.63 Mbps` 副流码率。Kagami 仅对分类器检出的 `ActiveTextUi` 瓦片与新露出滚动窄条执行无损色度旁路，在画质更高的同时节省 `2.21×–3.71×` 总码率。

**基于 QUIC 的低延迟视频与 ROI 编码。** Fouladi 等人提出的 *Salsify*（NSDI '18）[12] 证明了编解码器与传输控制紧耦合对消除帧级排队的关键作用，并推动了 IETF RFC 9221 数据报 [11] 与 Media-over-QUIC（MoQ）演进；近期 *EyeNexus* [15] 等研究进一步探索了内容/注视点 ROI 码控。Kagami 将该范式拓展至桌面与游戏混合投射，在统一 `mini-GCC` [13] 预算下协同整合 32 区域硬件 ROI 与 Gilbert-Elliott [14] 突发感知 RS-FEC。

---

## 3. 系统架构与传输协议

Kagami 将跨平台 Rust + C/C++ 主机守护进程（Linux 无头守护进程待机常驻 `20.7 MiB`、GPU `0%`；Windows 11 独立 PE32+ 守护进程待机 GPU `0%`，除动态加载 FFmpeg 7.x 外无额外非系统 DLL）与 macOS 原生客户端（零第三方依赖 Swift，`Network.framework` / `VideoToolbox` / `AudioToolbox` / `Metal`）及 Windows 11 原生客户端（WinUI 3 Fluent 2 / Direct3D 11 `SwapChainPanel` / `MsQuic` / `D3D11VA` / HLSL 5.0）彻底解耦，统一通过基于 IETF QUIC v1（RFC 9000）[10]、TLS 1.3 证书钉扎与 RFC 9221 数据报 [11] 的 `kagami/1` 协议通信。

```mermaid
flowchart LR
    subgraph Host["Linux 主机 (AMD Ryzen 7 8840HS + Radeon 780M VCN 4.0)"]
        App["Linux / Wine / Steam 应用"] --> Comp["内嵌 wlroots-0.20 合成器"]
        Comp --> Enc["直连 libva + libavcodec 编码器 (32-ROI)"]
        Comp --> Cls["语义分类器 + 滚动 ST-444"]
        Enc --> Sched["跨层 QUIC 调度器"]
        Cls --> Sched
    end
    subgraph Client["macOS 客户端 (Apple M5 + 120 Hz Retina)"]
        Sched --> Rx["Swift StreamCore"]
        Rx --> VT["VideoToolbox 硬件解码"]
        Rx --> StDec["St444Decoder + 显存平移"]
        VT --> Metal["单 Pass Metal BT.709 4:4:4 融合"]
        StDec --> Metal
        Metal --> Win["原生 NSWindow / Rootless 多窗口"]
    end
```

单条 QUIC 连接内复用五个带严格优先级的逻辑平面：

| 标识字节 | QUIC 传输方式与优先级 | 方向 | 负载语义 |
|---|---|---|---|
| `0x01` | 可靠双向流（Pri 100） | 客户端 ↔ 主机 | 长度前缀 JSON 控制面：握手、目录、`ResizeSession(w, h, scale)`、`NetworkFeedback`、`CursorShape`、剪贴板与无根窗口生命周期 |
| `0x02` | 可靠双向流（Pri 100） | 客户端 → 主机 | 4–11 B 紧凑二进制输入；250 Hz 零首帧延迟移动合并与点击批处理 |
| `0x10` | 持久单向流（Pri 0） | 主机 → 客户端 | 40 B 大端帧头 + `H264_ANNEXB (0)`、`HEVC_ANNEXB (1)`、`LOSSLESS_PNG (2)`、`AV1_OBU (3)` 或 `ST444_CHROMA (4)` |
| `0x20` | 不可靠数据报（RFC 9221） | 主机 → 客户端 | 检测到丢包时动态启用的系统化柯西 Reed-Solomon `GF(2^8)` 视频分片 |
| `0x11` | 持久单向流 | 主机 → 客户端 | 按会话隔离的 PipeWire 48 kHz 立体声 20 ms Opus 音频流 |

视频平面仅维持单条持久单向流（仅在真实拥塞滞后时轮转），从根本上避免耗尽 Apple `Network.framework` 默认 512 条单向流配额；Priority-100 调度则确保控制、输入与 ST-444 旁路不受视频码率突发阻塞。

---

## 4. 选择性瓦片 4:4:4 编码与硬件 ROI

### 4.1 消费级 GPU 色度下采样约束
对 AMD Radeon 780M（VCN 4.0，Mesa 26.3.3）执行 `vainfo` 探测证实了主流消费级硬件的共性限制：H.264、HEVC 与 AV1 硬件编码器仅开放 `VA_RT_FORMAT_YUV420`，同时原生提供多达 `32` 个硬件量化区域（`VAConfigAttribEncROI`）。由于 4:2:0 下采样将水平与垂直色度分辨率各减半，1–2 px 彩色笔画会产生不可逆的色度渗色，提升视频码率无法突破该物理上限。

### 4.2 实时 `64×64` 语义瓦片分类与直连 `libva` 32-ROI
`ContentClassifier` 仅扫描合成器脏区域（$O(\text{dirty area})$，1080p 全帧最坏扫描耗时 `2.09 ms`），提取三项低开销空间特征：
1. **锐利亮度阶跃密度**：跨步水平像素对满足 $|\Delta Y| \ge 28$ 的比例。
2. **色度阶跃能量**：满足 $|\Delta(R-G)| \ge 22$ 或 $|\Delta(B-G)| \ge 22$ 的比例，精准识别高对比背景上的彩色字符。
3. **4-bit 粗量化调色板基数**：24 槽开放表内唯一 12-bit 量化色数（`<= 18` 表征人工 UI/文字；`> 22` 表征连续自然/3D 光影）。

连通 `ActiveTextUi` 瓦片经泛洪合并为不超过 `32` 个紧致矩形，经零依赖 C 垫片以 `AV_FRAME_DATA_REGIONS_OF_INTEREST`（`qoffset = -35/100`，对应 AMD VCN `VAEncMiscParameterTypeROI` 约 $\Delta\text{QP} \approx -14$）直注硬件编码器，绕开 `gst-plugin-va` 不透传 ROI 元数据的限制。

### 4.3 QOI-CbCr 旁路编码与单 Pass Metal 4:4:4 融合
硬件 ROI 已在 60/120 Hz 运动期间保护全分辨率亮度 $Y$，文字瓦片仅缺失全分辨率 `(Cb, Cr)`。Kagami 仅提取发生变化的文字瓦片的精确 BT.709 `(Cb, Cr)`，利用四操作码 QOI 风格编码器（`RUN` 1..64、`INDEX` 64 槽哈希表、`SMALL_DIFF` $\Delta \in [-4, +3]$ 与 `LITERAL`）编码，借助 UI 调色板稀疏性实现相对原始 4:4:4 色度 **`25.9×`** 的无损压缩比。

客户端将解码瓦片通过 `MTLTexture.replace(region:)` 更新至常驻 `rg8Unorm` 色度纹理与 `r8Unorm` 瓦片掩码，并在单 Pass Metal 片元着色器中以三条 GPU FMA 指令还原 4:4:4 RGB（Apple M5 耗时 `< 0.05 ms`）：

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

式 (1)–(2) 对 H.264、HEVC 与 AV1 完全通用，无需额外开启第二路硬件解码会话。

### 4.4 滚动感知显存复用与静态空闲跳帧
全屏纵向滚动（如 IDE 以 `12 px/帧` = `720 px/s` 连续滚屏）会使 100% 瓦片哈希逐帧失效，令朴素 ST-444 码率膨胀至 `266.89 Mbps`。为此，`ContentClassifier` 计算跨步 FNV-1a 扫描线签名（1080p 约 `0.12 ms`），以质数步长（`step_by(3)`，避免与 16/20/24 px 字体行高产生周期混叠）匹配非纯色中心扫描线并在视口中央 60% 区域执行稠密校验。确认均匀纵向偏移 `scroll_dy` 后，主机仅下发向后兼容的 6 字节滚动头（`flags & 0x02`、`i16 scroll_dy`）及紧贴新露出区域的 `|scroll_dy|` 像素窄条带；客户端以 `MTLBlitCommandEncoder` 在显存内平移常驻 `rg8Unorm` 纹理并仅覆写窄条带，将滚屏色度流量压降 **`83.9×`**（`266.89 → 3.18 Mbps`）。

与此同时，当帧间无任何瓦片变化（`changed_tiles == 0` 且 `scroll_dy == 0`）且无 IDR 请求时，编码管线跳过冗余 VA-API 硬件编码并维持 `1 Hz` 心跳，将静态阅读总码率从 `6.41–6.81 Mbps` 降至 **`0.06–0.11 Mbps`**（节省 `58×–107×`），且保持 `43.36 dB` 4:4:4 锐度。

---

## 5. 内嵌零拷贝合成与图集裁剪多窗口投射

### 5.1 AMD RDNA3 多平面 DCC 零拷贝 DMA-BUF（`wlroots-0.20` → VA-API）
Kagami 在主机守护进程内直接嵌入无头 `wlroots-0.20` Wayland 合成器，在每次 `output->events.commit` 回调中通过 `wlr_buffer_get_dmabuf` 将显存直交 VA-API 编码垫片，完全消除 CPU 回拷。在 AMD RDNA3（GFX11）架构下，无头 GBM 表面默认启用 Delta Color Compression（`modifier = 0x0200000010401b04`），生成标记为 `DRM_FORMAT_XRGB8888` 的多平面 DMA-BUF（色彩平面 + DCC 元数据平面）。实现 `libva` 零拷贝导入须满足三项不变量：（1）将 `VADRMPRIMESurfaceDescriptor.fourcc` 设为 `VA_FOURCC_BGRX` 而 `layers[0].drm_format` 保持 `DRM_FORMAT_XRGB8888`；（2）以 `lseek(fd, 0, SEEK_END)` 获取真实 GEM BO 尺寸并透传全部 `n_planes` 描述符（`VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2`）；（3）通过 `VAEntrypointVideoProc` 在显存内完成硬件 BT.709 RGB→NV12 转换。

### 5.2 $O(1)$ 图集裁剪无根多窗口投射
为避免 $N$ 个远端窗口触发 $N$ 路硬件编解码开销，内嵌合成器将所有映射的 `xdg_toplevel` 表面紧凑排布至单张零拷贝 DMA-BUF 图集，并同步窗口几何元数据（`WindowOpened`、`WindowUpdated`、`WindowClosed`）。客户端为每个 `window_id` 创建独立原生 `NSWindow`，其 Metal 顶点着色器直接从同一张共享解码 `CVPixelBuffer` 纹理按归一化 UV 子矩形采样（`texCoord = uvOrigin + uv * uvSize`），以 $O(1)$ 编解码代价提供原生窗口调度、阴影、独立缩放与 `wp_cursor_shape_v1` 光标同步。

### 5.3 Windows 11 全显存零拷贝主机、任意动态分辨率合成与 WinUI 3 客户端
将 Kagami 扩展至 Windows 11 需要直面三项与微软原生 RDP（`TermService`）正面竞争的系统级难题：

1. **全显存零拷贝 `DXGI` → `ID3D11VideoProcessor` → `AV_PIX_FMT_D3D11` 主机管线**：Windows 11 C++17 垫片通过 `IDXGIOutputDuplication::AcquireNextFrame` 将桌面帧直接以显存到显存拷贝（`< 0.05 ms`）送入 `D3D11_BIND_RENDER_TARGET` BGRA 纹理；随后在 GPU 内通过 `ID3D11VideoProcessor::VideoProcessorBlt` 完成 BT.709 全范围到广播范围的硬件 BGRA→NV12 色彩转换，直接输出至与 `hevc_amf`、`h264_amf`、`nvenc` 或 `qsv` 共享的 `AV_PIX_FMT_D3D11` `Texture2DArray` 池中，彻底消除 CPU `sws_scale` 与 PCIe 上传拷贝。与此同时，`IDXGIOutputDuplication::GetFrameDirtyRects` 提供的硬件 DWM 脏矩形直喂 `ContentClassifier::analyze`，将 1080p 打字场景的 ST-444 分类延迟压降 **`15.1×`**（`2.22 → 0.147 ms`）；WASAPI 系统回环（`AUDCLNT_STREAMFLAGS_LOOPBACK`）并行推送 48 kHz 立体声 Opus 音频，`GetCursorInfo` 零延迟同步系统硬件光标形态。
2. **任意像素级动态窗口分辨率与 Per-Monitor HiDPI 缩放**：相比传统游戏串流，Windows 原生 RDP 的核心易用性优势在于拖拽窗口即可任意像素级调整远端桌面分辨率并同步高 DPI 缩放。Kagami 在 60–120 Hz 硬件零拷贝下通过三级显示引擎追平并反超该能力：（i）**Tier 1（`< 30 ms` 无闪快切）**：若目标分辨率已在 `EnumDisplaySettingsW` 中存在（`>= 59 Hz`），直接 `ChangeDisplaySettingsExW` 切换；（ii）**Tier 2（`~250 ms` 任意像素合成）**：将客户端窗口任意偶数分辨率（`640×480` 至 `3840×2160`）写入 WHQL 签名间接显示驱动（`usbmmIdd`）槽位 `"9"` 并经 Win32 `DeviceIoControl(2307084)` 热更新虚拟显示器，无需测试签名驱动或 PnP 设备重启，随后 DXGI 自动重建设备/编码器并以单帧 IDR 无缝衔接；（iii）**Tier 3（物理屏通用兜底）**：普通物理显示器自动吸附比例最接近的高刷挡位。每次缩放均同步通过 `DisplayConfigGetDeviceInfo(-3)` / `DisplayConfigSetDeviceInfo(-4)` 将 Windows 11 单屏 DPI 调整至 `100%–250%`，并在会话结束时自动还原原始分辨率、注册表默认项与原 DPI。
3. **原生 WinUI 3 Fluent 2 / Direct3D 11 零拷贝客户端**：Windows 11 客户端 `KagamiWin` 将 Direct3D 11 `SwapChainPanel` 与 FFmpeg `D3D11VA`（`AV_PIX_FMT_D3D11`）绑定至同一 `ID3D11Device`，解码后的 NV12 切片经显存内 `CopySubresourceRegion` 直入单 Pass HLSL 5.0 着色器完成与式 (1)–(2) 等价的 BT.709 + ST-444（`R8G8_UNorm` + `R8_UNorm`）融合，较 CPU 暂存拷贝将 HEVC 解码渲染加速 **`13.8×`**（`7.18 → 0.52 ms`）。

---

## 6. 跨层 QUIC 调度与显示垂直同步锁相

### 6.1 Gilbert-Elliott 突发估计器与联合码率-FEC 分配
无线局域网干扰产生显著的时间相关突发丢包而非独立同分布（i.i.d.）丢包。调度器基于客户端上报的丢包率 $\pi_B$ 与平均突发长度 $L_b$ 在线维护两状态 Gilbert-Elliott 马尔可夫链（`Good`/`Bad`）[14]，平稳转移概率满足 $r = 1/L_b$ 与 $p = \frac{\pi_B r}{1 - \pi_B}$。鉴于突发相关性将分片丢失方差放大为伯努利信道的 $(2 L_b - 1)$ 倍，对 $k$ 个系统数据分片计算最小柯西 Reed-Solomon `GF(2^8)` 校验分片数 $m^*$：

$$
m^* = \left\lceil k \pi_B + z_{\text{tier}} \sqrt{k \pi_B (1 - \pi_B) (2 L_b - 1)} + 0.5 L_b \right\rceil \qquad (3)
$$

其中 IDR 关键帧与基底层（`T0`）取 $z_{\text{tier}} = 3.2$（单次恢复率 `~99.93%`），`T1` 参考帧取 $z_{\text{tier}} = 2.6$（`~99.5%`），非参考 `T2` 帧采用低冗余并允许超时丢弃以保护参考链完整。在延迟梯度控制器（`mini-GCC` [13]）给出的总链路容量 $B_{\text{gcc}}$ 下，联合划分视频码率 $R_v$ 与纠错码率 $R_f$，杜绝 FEC 引发自致拥塞：

$$
R_v = \left\lfloor \frac{B_{\text{gcc}}}{1 + m^*/k} \right\rfloor, \qquad R_f = B_{\text{gcc}} - R_v \qquad (4)
$$

干净局域网（$\pi_B < 0.3\%$）下式 (3) 自动给出 $m^* = 0$，100% 带宽服务画质；突发丢包出现时视频帧无缝切换至 RFC 9221 数据报（`0x20`），控制、输入、光标与 ST-444 始终驻留 Priority-100 可靠流。

### 6.2 跨端 `CVDisplayLink` 垂直同步锁相环
客户端渲染严格由显示器绑定的 `CVDisplayLink` 节拍驱动（自适应 60–120 Hz ProMotion）。每 `200 ms` 上报帧到达至垂直同步的相位等待 $\Delta \phi = t_{\text{vsync}} - t_{\text{arrival}}$，主机采集施加 $\pm 1.5\text{ ms}$/周期的限幅比例微调逼近目标 $\Delta \phi^* = 2.0\text{ ms}$，彻底消除拍频抖动并将平均显示排队从 `8.3 ms` 压低至 `~2.0 ms`。

---

## 7. 实验评测

### 7.1 实验环境与评测负载
全部硬件数据采集自固定双机平台：Linux 主机（**AMD Ryzen 7 8840HS**、**AMD Radeon 780M 核显 / VCN 4.0**、Mesa 26.3.3、Linux 7.4）与 macOS 客户端（**Apple M5**、`3024×1964 @ 120 Hz` Liquid Retina XDR），经 5 GHz Wi-Fi 6 局域网直连（`1200.9 Mbps` PHY，`-19 dBm`）。

评测覆盖四类 `1.0 s`（`60 帧`，BT.709）标准 1080p60 负载：
1. **视觉小说（`28.9%` 文字区）**：动态渐变背景叠加暗底高对比对话框，每秒翻页 1 次。
2. **暗色 IDE 平滑滚屏（`100%` 文字区）**：满屏多色语法高亮代码以 `12 px/帧`（`720 px/s`）持续滚动。
3. **3D 运动 + 边角 HUD（`5.4%` 文字区）**：高熵全屏 60 fps 运动叠加双角 `4 Hz` 更新遥测 HUD。
4. **静态阅读（`100%` 文字区，`0%` 变化）**：连续 `1.0 s` 无像素变化的暗色文档界面。

除 4:2:0 串流基线（**KRDP H.264 4:2:0**、**Sunshine HEVC 4:2:0**）外，我们严格依据微软 `[MS-RDPEGFX]` §2.2.4.4.3 规范实现了真实硬件双流 **`AVC444v2`** 编码器 [1]：主流编码 NV12 `h264_vaapi`（载 `Y` 与偶行偶列 `Cb,Cr`），副流在 NV12 平面中无损排布其余 3/4 全分辨率 `(Cb, Cr)` 相位并独立硬编，双路硬件解码后重建 4:4:4 RGB。

### 7.2 视觉保真度与带宽对比（4:2:0 与双流 `AVC444v2`）

![图 3：AMD Radeon 780M 真实编解码 1080p60 负载下的文字区域 RGB PSNR 与 MSE 缩减倍数。](figures/fig1_text_psnr.svg)

![图 4：双流 AVC444v2、Sunshine 4:2:0 与滚动感知 ST-444 稳态总带宽对比。](figures/fig5_scroll_st444_vs_avc444.svg)

表 2 汇总了真实解码码流的 PSNR、相对 Sunshine HEVC 4:2:0 的线性像素误差缩减倍数（$\text{MSE}^{-1} = 10^{\Delta\text{PSNR}/10}$）、SSIM、稳态总码率（含实测 QOI-CbCr 旁路）及单帧硬件编码耗时。

| 负载场景（1.0 s / 60 帧 @ 1080p60） | 系统 / 编码方案 | 文字 PSNR (dB) | 相对 HEVC 4:2:0 的 MSE 缩减 | 文字 SSIM | 总码率 (Mbps) | 主机编码 (ms/帧) |
|---|---|---|---|---|---|---|
| **视觉小说**（`28.9%` 文字） | KRDP H.264 4:2:0 | `29.40` | `0.93×`（`-0.33 dB`） | `0.9806` | `4.93` | `2.92` |
| | Sunshine HEVC 4:2:0 | `29.73` | `1.0×`（基线） | `0.9823` | `3.89` | `2.90` |
| | MS-RDPEGFX `AVC444v2` | `33.42` | `2.3×`（`+3.69 dB`） | `0.9839` | `11.44`（`4.93+6.51`） | `5.75` |
| | **Kagami HEVC + ST-444** | **`43.43`** | **`23.4×`**（`+13.70 dB`） | **`0.9988`** | `4.81`（`+0.93`） | `2.90` |
| | **Kagami AV1 + ST-444** | **`43.15`** | **`22.0×`**（`+13.42 dB`） | **`0.9982`** | **`3.08`**（`-20.8%`） | **`2.73`** |
| **暗色 IDE 滚屏**（`720 px/s`） | KRDP H.264 4:2:0 | `23.10` | `0.99×`（`-0.06 dB`） | `0.9251` | `18.13` | `3.03` |
| | Sunshine HEVC 4:2:0 | `23.16` | `1.0×`（基线） | `0.9282` | `16.80` | `2.91` |
| | MS-RDPEGFX `AVC444v2` | `21.81` | `0.73×`（`-1.35 dB`） | `0.8230` | `44.14`（`18.13+26.01`） | `5.86` |
| | 朴素 ST-444（无滚动复用） | `42.94` | `95.1×`（`+19.78 dB`） | `0.9986` | `283.69`（`+266.89`） | — |
| | **Kagami HEVC + 滚动 ST-444** | **`42.94`** | **`95.1×`**（`+19.78 dB`） | **`0.9986`** | **`19.98`**（`+3.18`） | `2.91` |
| | **Kagami AV1 + 滚动 ST-444** | **`42.49`** | **`85.7×`**（`+19.33 dB`） | **`0.9985`** | **`17.72`**（`+3.18`） | `2.92` |
| **3D 运动 + HUD**（`5.4%` HUD） | KRDP H.264 4:2:0 | `22.33` | `0.95×`（`-0.23 dB`） | `0.7729` | `16.73` | `2.95` |
| | Sunshine HEVC 4:2:0 | `22.56` | `1.0×`（基线） | `0.7624` | `17.30` | `2.91` |
| | MS-RDPEGFX `AVC444v2` | `23.33` | `1.2×`（`+0.77 dB`） | `0.5939` | `44.36`（`16.73+27.63`） | `5.79` |
| | **Kagami HEVC + ST-444** | **`40.35`** | **`60.1×`**（`+17.79 dB`） | `0.7669` | `17.89`（`+0.59`） | `2.91` |
| | **Kagami AV1 + ST-444** | **`34.48`** | **`15.6×`**（`+11.92 dB`） | `0.6656` | **`16.15`**（`-6.6%`） | `2.85` |
| **静态阅读**（`0%` 变化） | KRDP H.264 4:2:0 | `29.26` | `0.98×`（`-0.07 dB`） | `0.9685` | `5.33` | `2.92` |
| | Sunshine HEVC 4:2:0 | `29.33` | `1.0×`（基线） | `0.9688` | `6.41` | `2.88` |
| | MS-RDPEGFX `AVC444v2` | `33.04` | `2.3×`（`+3.71 dB`） | `0.9808` | `6.81`（`5.33+1.49`） | `5.71` |
| | **Kagami HEVC + 静态跳帧** | **`43.36`** | **`25.3×`**（`+14.03 dB`） | **`0.9985`** | **`0.11`**（省 `58.3×`） | `0.05` |
| | **Kagami AV1 + 静态跳帧** | **`43.02`** | **`23.4×`**（`+13.69 dB`） | **`0.9983`** | **`0.06`**（省 `106.8×`） | `0.05` |

表 2 与图 3–4 揭示了三项核心规律：
- **选择性 ST-444 全面优于双流 `AVC444v2`。** 双流 H.264 使硬件编码耗时翻倍（`2.9 → 5.8 ms/帧`），并在 3D 运动背景上耗费 `27.63 Mbps` 编码无意义色度残差（总计 `44.36 Mbps`，Kagami 仅 `17.89 Mbps`——省 **`2.48×`** 带宽且 HUD PSNR 高 **`+17.02 dB`**）。在 720 px/s IDE 滚屏中，副流 H.264 量化反而使 1–2 px 滚动字符色度失真（`21.81 dB` @ `44.14 Mbps`），而 Kagami 窄条带无损 QOI-CbCr 以 **`19.98 Mbps`**（省 **`2.21×`**）维持 **`42.94 dB`（`SSIM 0.9986`）**。
- **滚动显存复用消融验证。** 关闭显存滚动平移会使 720 px/s 满屏代码滚屏的 ST-444 流量飙升至 `266.89 Mbps`；窄条带方案将其削减 **`83.9×`** 至 **`3.18 Mbps`**。
- **AV1 + ST-444 严格支配 4:2:0 游戏串流。** 在视觉小说（`-20.8%`）、3D+HUD（`-6.6%`）与静态阅读（`-99.1%`）负载上，Kagami AV1 + ST-444 以**更低的总带宽**实现 **`15.6×` 至 `85.7×`** 的文字 MSE 缩减。在独立硬件 ROI 微基准中，直连 `hevc_vaapi` 注入 11 个 ROI 区域耗时 `4.09 ms/帧`（`39.7 KiB/帧`，较无 ROI 的 `35.3 KiB/帧` 向文字区倾斜 `+12.5%` 码率）。

### 7.3 多平面 DCC 零拷贝 DMA-BUF 捕获延迟

![图 5：主机捕获与硬件编码延迟对比——零拷贝 DMA-BUF 与 wl_shm CPU 回拷。](figures/fig2_dmabuf_speedup.svg)

表 3 给出 AMD Radeon 780M 上每组 30 帧的捕获加编码实测对比：

| 分辨率 | 硬件编码器 | `wl_shm` CPU 回拷 (ms) | 内嵌 `wlroots-0.20` DMA-BUF (ms) | 加速比 |
|---|---|---|---|---|
| `1920×1080` | `hevc_vaapi` | `5.05` | **`3.63`** | **`1.39×`**（`-1.42 ms`） |
| `1920×1080` | `av1_vaapi` | `9.04` | **`7.03`** | **`1.29×`**（`-2.01 ms`） |
| `2560×1440` | `hevc_vaapi` | `9.24` | **`5.99`** | **`1.54×`**（`-3.25 ms`） |
| `2560×1440` | `av1_vaapi` | `13.54` | **`10.89`** | **`1.24×`**（`-2.65 ms`） |

在 `2560×1440` 分辨率下，消除 CPU 回拷将 HEVC 单帧耗时从超出 120 fps 预算（`8.33 ms`）的 `9.24 ms` 压至 **`5.99 ms`**，支撑 120 Hz 高 DPI 原生投射。

### 7.4 Gilbert-Elliott 突发丢包信道传输消融

![图 6：Gilbert-Elliott 突发丢包下的 P99 帧延迟与卡顿率对比（60 fps，36 KiB/帧，6.0 ms RTT）。](figures/fig3_transport_ablation.svg)

表 4 汇总了四种信道条件下 600 帧传输消融结果：

| 信道条件 | 传输策略 | P50 (ms) | P95 (ms) | P99 (ms) | 卡顿率 | 平均 FEC |
|---|---|---|---|---|---|---|
| 干净局域网（`0%`） | TCP/可靠流（RDP） | `3.7` | `4.4` | `4.5` | `0.0%` | `0.0%` |
| | 固定 15% RS-FEC | `4.1` | `4.8` | `4.9` | `0.0%` | `15.0%` |
| | **Kagami 跨层调度** | **`3.7`** | **`4.4`** | **`4.5`** | **`0.0%`** | **`0.0%`** |
| 轻度随机（`2%`, $L_b=1.2$） | TCP/可靠流（RDP） | `10.3` | `41.5` | `57.0` | `45.7%` | `0.0%` |
| | UDP+PLI（无 FEC） | `14.9` | `21.0` | `21.1` | `83.3%` | `0.0%` |
| | 固定 15% RS-FEC | `4.1` | `4.8` | `4.9` | `0.0%` | `15.0%` |
| | **Kagami 跨层调度** | **`4.1`** | **`4.8`** | **`4.9`** | **`0.0%`** | **`10.4%`** |
| Wi-Fi 突发（`5%`, $L_b=3.0$） | TCP/可靠流（RDP） | `69.2` | `153.1` | `172.2` | `50.0%` | `0.0%` |
| | UDP+PLI（无 FEC） | `15.0` | `20.9` | `21.1` | `87.3%` | `0.0%` |
| | 固定 15% RS-FEC | `4.3` | `13.2` | `13.9` | `9.3%` | `15.0%` |
| | **Kagami 跨层调度** | **`4.2`** | **`4.9`** | **`12.4`** | **`0.8%`** | `28.2%` |
| 重度突发（`10%`, $L_b=4.0$） | TCP/可靠流（RDP） | `175.7` | `184.3` | `184.4` | `64.8%` | `0.0%` |
| | 固定 15% RS-FEC | `4.4` | `13.7` | `14.0` | `25.3%` | `15.0%` |
| | **Kagami 跨层调度** | **`4.2`** | **`12.1`** | **`12.6`** | **`2.3%`** | `37.5%` |

在 5% 相关突发丢包（$L_b = 3.0$）下，Kagami 卡顿率较固定 15% FEC 降低 **`11.6×`**（`0.8%` vs. `9.3%`），较 TCP/RDP 降低 **`62.5×`** 且 P99 延迟低 **`13.9×`**（`12.4 ms` vs. `172.2 ms`），同时在干净局域网下保持 `0.0%` 冗余。独立柯西 `GF(2^8)` 微基准验证 64 KiB 帧在 1%/5%/10% 丢包下恢复率 `100.0%`，编解码吞吐分别为 `330.7 / 184.7 / 136.5 MB/s` 与 `1,438.2 / 433.4 / 252.8 MB/s`。

### 7.5 端到端硬件局域网实测

![图 7：5 GHz Wi-Fi 6 链路端到端运动到光子延迟拆解（AMD Radeon 780M ↔ Apple M5）。](figures/fig4_pipeline_breakdown.svg)

在 AMD Radeon 780M ↔ Apple M5 5 GHz Wi-Fi 6 实网链路上的端到端测试显示：
- **AV1 SCC 硬件全链路**：`59.9 fps`、`3.33 ms` QUIC RTT、`1.56 ms` Apple M5 VideoToolbox 硬解、`0` 丢帧、`0` 解码错、首帧 `0.2 s`、GPU 读回 `100.0%` 非黑屏。
- **HEVC + 动态高 DPI 缩放（`2560×1440 @ 2.0×`）**：`4.18 ms` QUIC RTT，`ResizeSession` `< 50 ms` 无缝生效，`0` 解码错。
- **端到端 Metal ST-444 融合验证**：HEVC + 32-ROI + ST-444（RTT `4.84 ms`、解码 `2.60 ms`、首帧 `0.2 s`）与 AV1 SCC + ST-444（RTT `5.57 ms`、解码 `2.50 ms`、首帧 `0.1 s`）均达成 `0` 丢帧、`0` 着色器/解码错误与 `100.0%` GPU 非黑屏读回。
- **同机基线对比**：KRDP 6.8.4 TCP RTT `3.82 ms`，但仅支持 H.264（无 HEVC/AV1、音频及无头应用沙箱）；RustDesk 1.5.5 经中继 RTT 达 `63 ms` 且 RAM 拷贝 H.264 锁定 `30 fps`。主机守护进程待机常驻仅 `20.7 MiB` RSS、`0%` GPU。

### 7.6 Windows 11 零拷贝主机与客户端实测（对照 Windows 原生 RDP）

为验证跨平台泛化能力并与微软原生 Windows RDP 服务端（`TermService`）展开同机正面对照，我们在第二套 Windows 11 Pro 24H2 主机（**AMD Ryzen 7 5800H**、**AMD Radeon Vega 核显**、WHQL 签名间接显示驱动 `usbmmIdd`）上分别联合本机 **WinUI 3** 客户端与远端 **Apple M5** macOS 客户端（5 GHz Wi-Fi 局域网）进行了全链路实测。

![图 8：Windows 11 零拷贝 D3D11 主机编码、DXGI 脏矩形分类与 WinUI 3 客户端 D3D11VA + HLSL ST-444 解码延迟对比。](figures/fig7_win11_zerocopy.svg)

表 5 汇总了 Windows 11 本机 GPU 微基准（主机侧 `--bench-win-gpu`；WinUI 3 客户端 181 帧 1080p60 自动化测试）：

| 管线阶段（Windows 11 / AMD Vega） | 基线路径（CPU 拷贝 / 全屏扫描） | Kagami 全显存零拷贝路径 | 加速比 |
|---|---|---|---|
| 主机 `1920×1080` HEVC 编码（`hevc_amf`） | `5.62 ms`（`178.0 fps`，`sws_scale`） | **`3.45 ms`（`289.5 fps`，`d3d11-zerocopy`）** | **`1.63×`** |
| 主机 `1920×1080` H.264 编码（`h264_amf`） | `5.56 ms`（`180.0 fps`，`sws_scale`） | **`3.38 ms`（`295.9 fps`，`d3d11-zerocopy`）** | **`1.64×`** |
| 主机 `2560×1600` HEVC 编码（`hevc_amf`） | `10.16 ms`（`98.4 fps`，`sws_scale`） | **`5.46 ms`（`183.1 fps`，`d3d11-zerocopy`）** | **`1.86×`** |
| 主机 `1080p` ST-444 分类（`128×64` 打字区） | `2.22 ms`（全帧扫描） | **`0.147 ms`（DXGI `GetFrameDirtyRects`）** | **`15.1×`** |
| WinUI 3 客户端 `1080p` HEVC 解码渲染 | `7.18 ms`（CPU 暂存拷贝） | **`0.52 ms`（`D3D11VA` + HLSL ST-444，`181/181`）** | **`13.8×`** |
| WinUI 3 客户端 `1080p` H.264 解码渲染 | `6.92 ms`（CPU 暂存拷贝） | **`0.58 ms`（`D3D11VA` + HLSL ST-444，`181/181`）** | **`11.9×`** |
| WinUI 3 客户端 `1080p` AV1 解码渲染 | `3.82 ms`（CPU `sws_scale`） | **`1.44 ms`（`libdav1d` 平面 HLSL）** | **`2.65×`** |

表 6 对比了同一台 Windows 11 主机通过 5 GHz Wi-Fi 投射至 Apple M5 macOS 客户端时，Kagami 与微软原生 Windows RDP（`Windows App` → `TermService`）的端到端实测表现：

| 对比维度 | Windows 原生 RDP（`TermService`） | Kagami Windows 11 主机 → Apple M5 |
|---|---|---|
| 有效刷新率上限 | **`32 Hz`**（`Microsoft Remote Display Adapter`，`31.25 ms` 起步） | **`60–120 Hz`** 原生 DXGI（编码余量 1080p `289.5 fps` / 2.5K `183.1 fps`） |
| 冷启动与实网响应 | TCP/RDP 会话建链；受限于 `31.25 ms` 帧周期 | **`1.6 ms`** QUIC 1-RTT · **`54.7 ms`** DXGI+AMF+WASAPI 启动 · 首帧 **`0.2 s`** · LAN RTT **`3.24 ms`** |
| 文字锐度与静止带宽 | 双流 `AVC444v2`（H.264）；增量脏区更新 | 桌面默认 **ST-444 4:4:4** + **`0.00–0.06 Mbps`** 静态跳帧（M5 解码 `2.58 ms`，`0` 丢帧） |
| 任意动态窗口分辨率 | 虚拟显示任意像素缩放 + DPI | **像素级 `640×480`–`3840×2160` + 单屏 DPI（`100%–250%`）**：实测 `1512×982@1.5×`（`0.6 s`）→ 流中 **`2144×1340@2.0×`**（`kf=2`、`3.27 ms` RTT、`0` 丢帧）并自动还原 |
| 音频与全帧率 DirectX | 重定向虚拟音频；虚拟显卡锁死 32 Hz | 原生 **WASAPI 回环 48 kHz Opus**（`audio=true`）+ 真 GPU DWM + `SendInput` 原始 FPS 鼠标 |

### 7.7 自动化端到端验证套件

为替代低效且易漏检跨层回归（如切换编解码后黑屏、AV1 序列头缺失、动态缩放卡死或断音）的人工 GUI 点击测试，我们实现了内置 IETF QUIC v1 自动化验证客户端（`--qa-suite`），可在 `7.33 s` 内确定性校验 8 项全栈不变量：

| 序号 | 真实 QUIC v1 链路自动化验证不变量 | AMD 780M 实测结果 |
|---|---|---|
| 1 | TLS 1.3 握手、应用目录查询与 RTT 探测 | `6` 个应用，`RTT = 0.08 ms` |
| 2 | 真实 HEVC + 32-ROI + ST-444 码流 `ffmpeg` 硬/软解与瓦片往返 | `105/105` 帧，`100.0%` 非黑屏，`817` 个 ST-444 瓦片，IDR `39 ms` |
| 3 | 真实硬件 AV1 OBU 序列头校验 + IVF 封装 `ffmpeg` 解码 | `72/72` 帧，`100.0%` 非黑屏，`OBU_SEQ_HDR = true` |
| 4 | 闭环 `0x02` 二进制指针点击注入 → 解码帧像素校验和变化 | 帧校验和发生确定性变更（`32084748 → 32080298`） |
| 5 | 无头 Wayland 桌面 + 实时 Retina `ResizeSession(1920, 1080, 2.0)` + Opus | 输出 `1920×1080 @ 2.0×`，`48 kHz` 立体声正常，`150` 个 Opus 包 |
| 6 | 断开后新建 QUIC 连接重连，验证缓存 IDR 秒回放（`< 500 ms`） | 首帧 IDR 回放耗时 `0.5 ms` |
| 7 | 注入 5% 突发丢包反馈（$L_b = 3.0$）→ 拥塞退避与自适应 RS-FEC | `state = overusing`，`video_br = 9,043 kbps`，`fec = 38%` |
| 8 | 干净 `StopSession` 销毁与零 GPU 残留断言 | `active_session = None`，`0%` GPU |

---

## 8. 系统实现经验与局限性

**底层实现经验。** 七项隐蔽的驱动与系统交互曾显著影响稳定性：（1）*RDNA3 多平面 DCC 导入*——将 DRM fourcc `XR24` 填入 `VADRMPRIMESurfaceDescriptor.fourcc` 或遗漏 DCC Plane 1 会引发 `vaCreateSurfaces` 静默失败，须分离 `VA_FOURCC_BGRX` 与 `DRM_FORMAT_XRGB8888` 并通过 `lseek` 获取真实 GEM BO 尺寸；（2）*分数缩放坐标相位*——KDE KWin `RemoteDesktop.NotifyPointerMotionAbsolute` 要求逻辑流坐标（`2560×1600 @ 1.75×` 下为 `1463×914`）而非物理 PipeWire 尺寸；（3）*XDG Portal 持久化与锁屏*——联合会话中 `ScreenCast.SelectSources` 拒绝 `persist_mode`（令牌仅可传给 `RemoteDesktop.SelectDevices`），且 `kscreenlocker` 会静默输出纯黑帧，需前置探测 `ScreenSaver.GetActive`；（4）*QUIC 单向流配额耗尽*——每关键帧新建单向流会在约 20 分钟后耗尽 Apple `Network.framework` 512 流窗口，改为单条持久流即可根治；（5）*控制面饥饿*——无界 2–5 MiB 全屏 PNG 突发曾将 RTT 推高至 `~100 ms`，切换为有界 ST-444 色度补丁（`<= 180 KiB`）与 Priority-100 调度后彻底消除；（6）*D3D11 VideoProcessor 绑定标志与多线程保护*——AMD D3D11 视频驱动要求 `CreateVideoProcessorInputView` 的 BGRA 源纹理具备 `D3D11_BIND_RENDER_TARGET`（仅设 `D3D11_BIND_SHADER_RESOURCE` 返回 `E_INVALIDARG 0x80070057`），并配合显式 `InputFrameRate`/`OutputFrameRate` 与 `ID3D10Multithread::SetMultithreadProtected(TRUE)` 方可稳定驱动 HEVC/H.264 AMF 零拷贝编码；（7）*Windows RDP 断连黑屏陷阱与 DXGI 过期适配器快照*——关闭微软 RDP 客户端会将用户会话置为脱离 GPU 的断开态（DXGI 报 `E_ACCESSDENIED`、GDI 输出纯黑），须经 `tscon <id> /dest:console` 切回控制台；此外虚拟屏热拔插后 `IDXGIDevice::GetAdapter` 会持有过期适配器视图，须在 `EnumOutputs(0)` 失败时重建 `ID3D11Device` 以在单个 IDR 帧内无感恢复零拷贝采集。

**局限性与后续工作。** 当前无头会话已完整具备零拷贝 DMA-BUF、32-ROI、ST-444 与 `wp_cursor_shape_v1`，而实体桌面 Portal 路径尚以 `cursor_mode=1` 运行，未直接通过 `libpipewire` 读取 `SPA_META_Cursor` 自定义光标位图。将 ST-444 色度纹理拓展至 `rg16Unorm` 并结合 `VAProfileHEVCMain10`（`P010`）与 Metal `rgba16Float` EDR 渲染，可平滑演进至 10-bit PQ HDR。此外，平台无关的 Swift 传输核心可直接支撑后续 iPadOS/iOS 触控与手柄前端而无需修改协议。

---

## 9. 结论

本文设计并实现了覆盖 Linux 与 Windows 11 双端主机以及 macOS 与 Windows 11 原生客户端的跨平台远程应用投射系统 **Kagami**，有效打破了远程桌面排版锐度与云游戏低延迟之间的传统权衡。通过将实时 `64×64` 语义分类、32 区域 VA-API 硬件 ROI 与 DXGI 脏矩形追踪（提速 `15.1×`）、滚动感知 ST-444 色度融合、静态空闲跳帧、多平面 DCC 与 D3D11 全显存零拷贝管线、任意像素级动态窗口分辨率与 Per-Monitor HiDPI 同步、图集裁剪无根多窗口与 Gilbert-Elliott 突发感知 QUIC FEC 深度协同，Kagami 在保持与专用 3D 游戏串流系统同级硬件编码延迟下限（1080p `3.45–3.63 ms`）的同时，实现了 `23.4×–95.1×` 的文字像素误差缩减、`58×–107×` 的静态带宽节省、相比双流 `AVC444v2` 低 `2.21×–3.71×` 的总码率、WinUI 3 客户端 `13.8×` 解码提速、`0.0 ms` 本地 120 Hz 光标以及无线突发丢包下 `11.6×–62.5×` 的卡顿率下降。

---

## 参考文献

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
