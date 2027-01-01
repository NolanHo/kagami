<p align="center">
  <img src="docs/figures/kagami_icon.png" width="96" height="96" alt="Kagami 双镜折射图标" />
</p>

<h1 align="center">Kagami (鏡) — 原生云 App 投射引擎</h1>

<p align="center">
  <a href="README.md">English</a> | <strong>简体中文</strong>
</p>

> 一款**无头化、窗口级、超低延迟的原生云 App 投射引擎（Native Cloud App Projection Engine）**，将 **Linux（Wayland/VA-API）** 与 **Windows 11（DXGI/AMF/NVENC/QSV/WASAPI）** 上的桌面应用、视觉小说（Galgame）、策略游戏（4X/SLG）与 3D FPS 游戏直接以原生窗口形态投射到 **macOS（SwiftPM/Metal）** 与 **Windows 11（WinUI 3 Fluent 2 / Direct3D 11 零拷贝 HLSL）**——整合 **内嵌 `wlroots-0.20` 多平面 DCC 零拷贝 DMA-BUF**、**滚动感知 ST-444 选择性 4:4:4 色度融合 + 32 区域 VA-API 硬件 ROI**、**AV1 屏幕内容编码（SCC）与 HEVC**、**0 ms 本地硬件光标**、**跨端 `CVDisplayLink` VSync 锁相环（PLL）**以及基于 **IETF QUIC v1** 的 **Gilbert-Elliott 突发丢包自适应柯西 Reed-Solomon `GF(2^8)` FEC**。

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE) [![技术报告 (中文 PDF)](https://img.shields.io/badge/中文技术报告-PDF-1F6F54.svg)](docs/Kagami_Technical_Report_ZH.pdf) [![Technical Report (EN PDF)](https://img.shields.io/badge/Report_EN-PDF-C84B31.svg)](docs/Kagami_Technical_Report_EN.pdf) [![Markdown 文档](https://img.shields.io/badge/文档-中文_%7C_EN-374151.svg)](docs/TECHNICAL_REPORT.zh-CN.md)

## 技术报告（中文 & English）

| 语言 | 学术排版矢量 PDF（支持 GitHub 直接在线阅览） | Markdown 原稿 |
|---|---|---|
| **简体中文** | **[Kagami_Technical_Report_ZH.pdf](docs/Kagami_Technical_Report_ZH.pdf)**（12 页，矢量图表与公式排版） | [docs/TECHNICAL_REPORT.zh-CN.md](docs/TECHNICAL_REPORT.zh-CN.md) |
| **English** | **[Kagami_Technical_Report_EN.pdf](docs/Kagami_Technical_Report_EN.pdf)**（13 pp., vector SVG figures & MathML） | [docs/TECHNICAL_REPORT.md](docs/TECHNICAL_REPORT.md) |

> 可通过 `python3 docs/build_pdfs.py` 从 Markdown 原稿与矢量基准图在本地一键重新编译双语 PDF。

## 核心实测一览：Kagami vs. Sunshine 与 Microsoft RDP

![Kagami 帕累托前沿与多维实测提升倍数](docs/figures/fig6_pareto_frontier.svg)

| 核心指标（AMD Radeon 780M ↔ Apple M5 5 GHz Wi-Fi 6 实测） | Sunshine + Moonlight | MS RDP（`AVC444v2` / KRDP） | **Kagami** | 实测差距 |
|---|---|---|---|---|
| **UI / 文字像素误差（对数 PSNR → 线性 MSE）** | `22.6–29.7 dB`（4:2:0 糊字上限） | `21.8–33.4 dB`（双流 H.264） | **`40.4–43.4 dB`**（`SSIM 0.9986`） | **像素误差降低 `23.4× – 95.1×`** |
| **静态阅读 / 暂停带宽** | `6.41 Mbps`（60 fps 空转） | `6.81 Mbps`（双流持续编码） | **`0.06 – 0.11 Mbps`**（1 Hz 跳帧） | **空闲带宽节省 `58× – 107×`** |
| **4:4:4 码率效率（视觉小说 / IDE 滚屏 / 3D+HUD）** | 仅 4:2:0（无 4:4:4） | `11.4 / 44.1 / 44.4 Mbps` | **`3.1 / 17.7 / 16.2 Mbps`**（AV1+ST444） | **较双流 RDP 省 `2.2× – 3.7×` 带宽** |
| **Mac 120 Hz 本地指针延迟** | `20 – 35 ms`（视频内嵌/捕获光标） | `0.0 ms`（硬件光标） | **`0.0 ms`**（`wp_cursor_shape_v1`） | **对齐 RDP 原生零延迟手感** |
| **5% Wi-Fi 突发丢包卡顿率（$L_b = 3$）** | `9.3%`（固定 FEC）/ `87.3%`（PLI） | `50.0%` 卡顿 · `172 ms` P99（TCP） | **`0.8%` 卡顿 · `12.4 ms` P99** | **卡顿降低 `11.6× – 62.5×`** |
| **1440p 硬件编码与窗口形态** | `~5–6 ms` · 劫持物理屏幕 | 仅 H.264（KRDP）· 整屏镜像 | **`5.99 ms` DMA-BUF · `0%` 待机 GPU + Rootless** | **追平 3D 芯片下限 + 原生云 App** |

> 完整算法推导、14 款竞品架构对比以及真双流 `[MS-RDPEGFX]` `AVC444v2` 硬件对照实验详见 [中文技术报告 (PDF)](docs/Kagami_Technical_Report_ZH.pdf) / [English Report (PDF)](docs/Kagami_Technical_Report_EN.pdf)。

---

## 为什么做“原生云 App”而不是传统串流？

现有远程工具长期卡在两个极端：
- **远程桌面工具（RustDesk / VNC / KRDP）**：面向静态桌面设计，帧率低、依赖 TCP 易触发队头阻塞（HoL），或缺少 HEVC/AV1 与独立音频通路，无法流畅运行 60/120 fps 游戏与重交互应用。
- **游戏串流工具（Sunshine / Moonlight）**：强制劫持物理显示器、需要宿主机先登录桌面、一上来就是全屏且锁定 **YUV 4:2:0** 编码，导致视觉小说字幕、4X/SLG 策略面板与暗色 IDE 代码发糊，同时在 120 Hz Mac 屏幕上存在明显的光标拖影。

**Kagami** 将远端 Linux 应用与游戏转变为**本地一等公民的原生云 App**：
1. **无头按需生命周期（`kagami-host`）**：通过 `systemd --user` + linger 静默常驻，**待机 GPU 占用严格为 0%**（常驻内存 `20.7 MiB`）。在 macOS 控制台点击任意应用即在宿主机 GPU 渲染节点拉起独立无头 Wayland 沙箱（`labwc` / 内嵌 `wlroots-0.20` + XWayland），支持实时物理 Retina 分辨率缩放（`ResizeSession`）；在应用内点击“退出”后，远端沙箱立即彻底销毁并自动关闭本地 macOS 窗口。
2. **澄澈水镜原生 macOS 控制台（浅色/深色系统自适应）+ 冷靛磨砂悬浮栏**：零第三方依赖纯 SwiftPM 构建，原生跟随 macOS 浅色/深色外观与 `NSVisualEffectView` 毛玻璃材质，配套双镜折射视觉标识，支持缓存缩略图、一键**窗口 / 全屏启动**、桌面单光标防重影模式、**macOS ↔ KDE Klipper 双向剪贴板同步**与 `⌘C/⌘V/⌘F/⌘S/⌘W/⌘T` → `Ctrl` 自动映射、平滑触控板/滚轮滚动，以及指数退避**断线自动重连与休眠唤醒恢复**。
3. **滚动感知 ST-444 选择性 4:4:4 色度融合 + 32 区域 VA-API 硬件 ROI + 静态零带宽跳帧**：实时将 `64×64` 脏瓦片划分为文字/UI 与 3D 自然运动区，通过直连 `libva + libavcodec` 注入 AMD/Intel VCN 硬件 `VAEncMiscParameterTypeROI`（$\Delta\text{QP} \approx -14$），客户端用 `MTLBlitCommandEncoder` 直接在显存中平移滚屏后的色度纹理（将 720 px/s IDE 滚屏色度流量压缩 **`83.9×`** 至 `3.18 Mbps`），静态阅读画面自动跳帧（`0.06–0.11 Mbps`，省 **`58×–107×`**），同时相比 4:2:0 串流将文字 PSNR 提升 **`+13.7` 至 `+19.8 dB`**（误差缩小 **`23.4×–95.1×`**）。
4. **内嵌 `wlroots-0.20` 多平面 DCC 零拷贝 DMA-BUF + Rootless 多窗口图集**：通过 `DRM_PRIME_2` 直接将 RDNA3 多平面 DCC 显存零拷贝导入 VA-API（`2560×1440` 主机编码提速 `1.54×` 至 `5.99 ms`），拦截 `wp_cursor_shape_v1` 提供 **0 ms 本地 120 Hz 硬件光标**，并在单条硬件编解码流上将多个远端 `xdg_toplevel` 窗口投射为独立的原生 macOS `NSWindow`。
5. **跨层帧语义 QUIC 调度 + Gilbert-Elliott 自适应 RS-FEC + VSync PLL**：在线两状态马尔可夫突发丢包估计器在 `mini-GCC` 带宽预算内联合分配视频与 RFC 9221 柯西 `GF(2^8)` RS-FEC 冗余（干净局域网 `0%` 冗余；5% Wi-Fi 突发丢包下卡顿率 `0.8%`，较固定 15% FEC 稳 `11.6×`）；`CVDisplayLink` 相位反馈将主机采集锁定在 120 Hz ProMotion 垂直同步前 `~2.0 ms`。
6. **端到端 AV1 屏幕内容编码（SCC）+ HEVC + 独立 PipeWire Opus 音频（`0x11`）**：完整打通 AMD VCN 4.0 ↔ Apple Silicon VideoToolbox AV1 与 HEVC 硬编硬解（AV1 解码 `1.56 ms`，QUIC RTT `3.33 ms`）及按应用隔离的 48 kHz 立体声 20 ms Opus 音频。
7. **独立键鼠锁与实时遥测 HUD**：
   - **自由鼠标（默认）**：非捕获归一化绝对指针，250 Hz 零首帧延迟合并与 >=22 ms 稳定点击保持。
   - **FPS 锁鼠（`⌘G` / `⌃⌘G`）**：相对位移转发（`0x05`）并自动开启宿主机菜单软光标覆盖（`SetCursorOverlay`），与点击穿透的**遥测状态栏（`⌘I` / `⌃⌘I`）**完全解耦，FPS 锁鼠游戏期间可随时查看 FPS、RTT、码率与拥塞状态。

---

## 仓库结构

```text
kagami/
├── .editorconfig                      # Google Rust (4sp/100col) & Swift (2sp/100col) 规范
├── .github/workflows/ci.yml           # 自动化 Rust / Swift / .NET 8 Windows CI（Lint、编译与单测）
├── CONTRIBUTING.md                    # 代码规范与 Metal GPU 视觉验证工作流
├── README.md                          # English README
├── README.zh-CN.md                    # 简体中文 README（本文档）
├── docs/
│   ├── TECHNICAL_REPORT.md            # 英文学术技术报告原稿
│   ├── TECHNICAL_REPORT.zh-CN.md      # 简体中文学术技术报告原稿
│   ├── Kagami_Technical_Report_EN.pdf # 英文学术排版矢量 PDF 技术报告（13 页）
│   ├── Kagami_Technical_Report_ZH.pdf # 中文学术排版矢量 PDF 技术报告（12 页）
│   ├── build_pdfs.py                  # 一键生成双语学术矢量 PDF 构建脚本
│   └── figures/                       # 由 KagamiBench 生成的 6 张出版级矢量 SVG 图表
├── bench/
│   ├── run_kagami_bench.py            # 可复现 VA-API 码流 PSNR/SSIM 与双流 AVC444v2 基准测试
│   ├── generate_figures.py            # 从 results.json 确定性生成学术矢量图表
│   └── results.json                   # AMD Radeon 780M VCN 4.0 真实硬件测试归档数据
├── protocol/
│   └── SPEC.md                        # 语言无关的 kagami/1 QUIC 线缆协议规范
├── host-rs/                           # 跨平台云 App 服务端守护进程（Rust + C/C++，支持 Linux & Windows 11）
│   ├── build.rs                       # 按平台编译 Linux libva/wlroots C 垫片与 Windows DXGI/AMF/WASAPI C++17 垫片
│   ├── csrc/
│   │   ├── kagami_va_enc.c            # [Linux] 直连 libva VPP BT.709 + 32 区域 ROI + DRM_PRIME_2 导入
│   │   ├── kagami_compositor.c        # [Linux] 内嵌 wlroots-0.20 零拷贝 DMA-BUF + Rootless 多窗口图集
│   │   └── kagami_win_host.cpp        # [Windows] DXGI 桌面采集、AMF/NVENC/QSV/MF 硬编、WASAPI Opus、SendInput
│   ├── scripts/install-win-host.ps1   # 一键安装 Windows 独立版 kagami-host.exe + FFmpeg DLL + UDP/48910 防火墙
│   └── src/
│       ├── algo/
│       │   ├── st444.rs               # 64×64 语义分类、滚动检测、32-ROI 与 QOI-CbCr ST-444
│       │   ├── scheduler.rs           # 跨层 QUIC + Gilbert-Elliott 自适应 RS-FEC 调度与消融
│       │   ├── tile_hybrid.rs         # 64×64 脏瓦片混合无损补帧编码器
│       │   ├── gcc.rs                 # 基于延迟梯度的自适应码率控制器（mini-GCC）
│       │   └── fec.rs                 # 系统化 GF(2^8) 柯西 Reed-Solomon FEC 与微基准
│       ├── win/                       # [Windows] 安全 Rust 宿主后端（DXGI 管线、应用目录、SendInput、WASAPI）
│       ├── va_enc.rs                  # 直连 VA-API ROI 与 DMA-BUF 编码器安全封装
│       ├── compositor.rs              # 内嵌 wlroots-0.20 零拷贝合成器与微基准
│       ├── qa_suite.rs                # 零人工 8 场景全栈 QUIC v1 自动化 E2E 验证套件
│       ├── main.rs                    # QUIC 守护进程、IDR 缓存、VSync PLL 与原生退出监听
│       ├── apps.rs                    # 自动应用发现（~/galgame、Steam、L4D2、桌面等）
│       ├── clipboard.rs               # 纯 Rust KDE Klipper D-Bus / Wayland 剪贴板桥接
│       ├── headless.rs                # 无头 Wayland + Retina 缩放 + VSync PLL + 独立输入线程
│       ├── pipeline.rs                # 直连 VaRoiEncoder、静态跳帧与零拷贝 PipeWire 管线
│       ├── audio.rs                   # 隔离 PipeWire 立体声接收器与 Opus 音频流编码
│       ├── portal.rs                  # 实体 KDE Plasma XDG Portal（cursor_mode=1 零延迟光标）
│       ├── protocol.rs                # kagami/1 协议编解码（AV1、ST-444、光标形态、Rootless）
│       ├── cert.rs                    # 持久化 ECDSA P-256 TLS 证书与 SHA-256 指纹
│       └── test_source.rs             # 内置视觉小说与策略网格交互诊断画面生成器
├── client-apple/                      # 纯 SwiftPM 原生 Apple 客户端（零第三方依赖）
│   ├── .swift-format                  # Google Swift 风格规范（2 空格缩进，100 列）
│   ├── Resources/AppIcon-1024.png     # C1 双镜折射 1024px macOS HIG 透明图标原稿
│   ├── Sources/StreamCore/            # QUIC + VideoToolbox (AV1/HEVC/H.264) + ST-444 + FEC + Opus
│   ├── Sources/KagamiMac/             # 澄澈水镜自适应控制台、CVDisplayLink Metal 4:4:4 融合、Rootless WM
│   ├── Tests/StreamCoreTests/         # Swift Testing 单元测试套件（AV1、ST-444 滚动头、光标、FEC）
│   └── scripts/bundle-mac-app.sh      # 编译打包并安装 /Applications/Kagami.app（含 C1 .icns）
└── client-win/                        # 原生 Windows 11 WinUI 3（Fluent 2 + Mica）& D3D11 零拷贝客户端
    ├── KagamiWin.sln                  # 解决方案：KagamiCore + KagamiWin + KagamiCore.Tests
    ├── src/KagamiCore/                # 原生 System.Net.Quic (MsQuic) + D3D11VA 零拷贝 + HLSL 5.0 ST-444 + Opus
    ├── src/KagamiWin/                 # WinUI 3 Fluent 2 Mica 控制台、SwapChainPanel、Raw Input 锁鼠、--smoke 自检
    ├── tests/KagamiCore.Tests/        # xUnit 协议帧、Win32->evdev 键码、ST-444 与 D3D11 HLSL GPU 单测
    └── scripts/install-win.ps1        # 一键发布免打包 WinUI 3 %LOCALAPPDATA%\Kagami\KagamiWin.exe + 桌面快捷方式
```

---

## 快速上手

### 1. 编译、验证与运行云 App 服务端（`host-rs` · 支持 Linux & Windows 11）

**Linux** 依赖：Rust 工具链、`labwc`、`wlr-randr`、`xkbcli`、`pipewire-pulse`（`pactl`）、`libva` / `libavcodec` / `wlroots-0.20` 及 GStreamer VA 插件。

```bash
cd host-rs
cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test
cargo build --release
./target/release/kagami-host --bench-st444
./target/release/kagami-host --bench-dmabuf
./target/release/kagami-host --bench-transport
./target/release/kagami-host --bench-fec
./target/release/kagami-host --qa-suite     # 零人工 8 场景全栈 QUIC E2E 回归验证（约 7.3s）
./target/release/kagami-host --bind 0.0.0.0:48910 --codec hevc
```

**Windows 11**（`kagami-host.exe` — 纯 Rust + C++17，支持 DXGI 零拷贝桌面采集 → `ID3D11VideoProcessor` VRAM 内 BGRA→NV12 BT.709 → `AV_PIX_FMT_D3D11` AMD AMF / NVIDIA NVENC / Intel QSV 零拷贝硬编、DXGI `GetFrameDirtyRects` 硬件脏矩形增量追踪、客户端驱动的 `ChangeDisplaySettingsExW` 动态分辨率切换、桌面默认开启 ST-444 4:4:4 锐利文字、WASAPI 回环 48 kHz Opus 音频、`SendInput` 内核键鼠注入与原生双向剪贴板）：

```powershell
# 可在 Windows 本机编译（MSVC/MinGW）或从 Linux 交叉编译（--target x86_64-pc-windows-gnu）
cd host-rs
cargo build --release
.\scripts\install-win-host.ps1 -StartService
# 可选：实机测试 D3D11 零拷贝硬编 vs CPU sws_scale 以及 DXGI 脏矩形 ST-444 加速比
& "$env:LOCALAPPDATA\KagamiHost\kagami-host.exe" --bench-win-gpu
```

### 2. 编译、测试与安装 macOS 原生客户端（`client-apple`）

依赖：macOS 14+ 与 Swift 6+ Command Line Tools（无需安装完整 Xcode）。

```bash
cd client-apple
swift format lint --strict --configuration .swift-format --recursive Sources Tests Package.swift
swift test
./scripts/bundle-mac-app.sh /Applications/Kagami.app
open /Applications/Kagami.app
```

云 App 窗口内常用快捷键：
- **鼠标悬停顶部居中**：呼出自动隐藏悬浮控制栏（全屏、等比/铺满、单光标、4:4:4 锐化、静音、FPS 锁鼠、刷新关键帧、置顶、断开）
- **`⌃⌘F`**：切换原生 macOS 全屏空间（亦支持绿色红绿灯按钮或悬浮栏）
- **`⌘0`**：切换等比缩放 / 铺满屏幕
- **`⌘I` / `⌃⌘I`**：开关实时遥测 HUD（FPS 锁鼠期间独立可用，鼠标点击自动穿透）
- **`⌘G` / `⌃⌘G`**：开关 FPS 相对位移指针锁定
- **`⌘C / ⌘V / ⌘F / ⌘S / ⌘W / ⌘T`**：自动映射为 Linux `Ctrl+...` 并在桌面会话中双向同步剪贴板
- **`⌥⌘R` / `⇧⌘R`**：强制刷新关键帧 / 重新连接宿主机
- **`⇧⌘D`**：优雅关闭远端云 App 并释放 GPU

### 3. 编译、验证与安装 Windows 11 原生 WinUI 3 客户端（`client-win`）

依赖：Windows 11（原生内置 `msquic.dll` 与 Direct3D 11）、.NET 8 SDK 及 FFmpeg 7.x 动态库（`winget install Gyan.FFmpeg.Shared --version 7.1.1`）。

```powershell
cd client-win
dotnet test tests\KagamiCore.Tests\KagamiCore.Tests.csproj -c Release
.\scripts\install-win.ps1
# 可选：针对远端 Linux 宿主机运行全栈 QUIC + D3D11 零拷贝 HLSL ST-444 自动化端到端自检
& "$env:LOCALAPPDATA\Kagami\KagamiWin.exe" --smoke --host 192.168.5.11 --app test --codec hevc
& "$env:LOCALAPPDATA\Kagami\KagamiWin.exe" --smoke --host 192.168.5.11 --app test --codec av1
```

Windows 云 App 窗口内常用快捷键：
- **鼠标悬停顶部居中**：呼出冷靛磨砂自动隐藏悬浮控制栏
- **`F11` / `Ctrl+Alt+F`**：切换无边框全屏模式
- **`Ctrl+Alt+I`**：开关点击穿透遥测 HUD（FPS、RTT、D3D11VA/libdav1d 解码耗时、ST-444 瓦片计数）
- **`Ctrl+Alt+G`**：开关 Win32 原始相对鼠标（`WM_INPUT`）FPS 锁鼠模式
- **`Ctrl+Alt+L`**：实时开关滚动感知 ST-444 4:4:4 无损色度锐化

---

## 开源协议

基于 [Apache License 2.0](LICENSE) 协议开源。
