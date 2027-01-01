// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import AppKit
import StreamCore
import SwiftUI

struct ConsoleView: View {
  @ObservedObject var session: KagamiSession
  @ObservedObject var hostStore: HostStore
  @ObservedObject private var previewStore = PreviewStore.shared

  @Environment(\.openWindow) private var openWindow
  @Environment(\.dismissWindow) private var dismissWindow

  @AppStorage("kagami.codec") private var selectedCodec: String = "hevc"
  @AppStorage("kagami.fps") private var targetFps: Int = 60
  @State private var resPreset: ResolutionPreset = .auto
  @State private var enableAudio: Bool = true
  @State private var selectedCategory: String = "All"

  @State private var showAddHostSheet = false
  @State private var showSettingsPopover = false
  @State private var editingHost: HostProfile?
  @State private var hoveredHostId: UUID?
  @State private var hoveredAppId: String?
  @State private var copiedFp = false

  private let cli: CliArgs

  init(session: KagamiSession, hostStore: HostStore, cli: CliArgs) {
    self.session = session
    self.hostStore = hostStore
    self.cli = cli
  }

  private var filteredApps: [AppEntry] {
    if selectedCategory == "All" { return session.apps }
    return session.apps.filter {
      $0.category.caseInsensitiveCompare(selectedCategory) == .orderedSame
    }
  }

  private var desktopApps: [AppEntry] {
    let list = filteredApps.filter { $0.category.caseInsensitiveCompare("desktop") == .orderedSame }
    // Put live-desktop first so primary physical desktop is always top-left.
    return list.sorted { lhs, _ in lhs.id == "live-desktop" }
  }

  private var libraryApps: [AppEntry] {
    filteredApps.filter { $0.category.caseInsensitiveCompare("desktop") != .orderedSame }
  }

  private var availableCategories: [String] {
    let preferredOrder = ["desktop", "galgame", "fps", "launcher", "diagnostic"]
    let present = Set(session.apps.map { $0.category.lowercased() })
    let ordered = preferredOrder.filter { present.contains($0) }
    let extras = present.subtracting(preferredOrder).sorted()
    return ["All"] + ordered + extras
  }

  private func appCount(for category: String) -> Int {
    if category == "All" { return session.apps.count }
    return session.apps.filter {
      $0.category.caseInsensitiveCompare(category) == .orderedSame
    }.count
  }

  private var currentSectionTitle: String {
    if selectedCategory == "All" { return "云 App" }
    return KagamiTheme.categoryLabel(selectedCategory)
  }

  private var streamSummaryLabel: String {
    let codec = selectedCodec.uppercased()
    let res = resPreset == .auto ? "Retina" : resPreset.rawValue
    let audio = enableAudio ? "音频" : "静音"
    return "\(codec) · \(targetFps)fps · \(res) · \(audio)"
  }

  private var rttAccent: Color {
    let rtt = session.telemetry.rttMs
    if rtt <= 0 { return KagamiTheme.inkSecondary }
    if rtt < 15 { return KagamiTheme.live }
    if rtt < 45 { return KagamiTheme.warn }
    return KagamiTheme.danger
  }

  var body: some View {
    HStack(spacing: 0) {
      sidebar
      Rectangle()
        .fill(KagamiTheme.hairline)
        .frame(width: 1)
        .ignoresSafeArea(.all, edges: .top)
      mainStage
    }
    .frame(minWidth: 860, minHeight: 560)
    .background(KagamiTheme.canvas.ignoresSafeArea())
    .sheet(isPresented: $showAddHostSheet) {
      HostEditorSheet(editing: nil) { profile in
        hostStore.upsert(profile)
        connect(to: profile)
      }
    }
    .sheet(item: $editingHost) { profile in
      HostEditorSheet(editing: profile) { updated in
        hostStore.upsert(updated)
        connect(to: updated)
      }
    }
    .onAppear {
      if let h = cli.host, !h.isEmpty {
        selectedCodec = cli.codec
        let p = hostStore.ensureHost(host: h, port: cli.port)
        connect(to: p)
      } else if !session.isConnected, let current = hostStore.selectedHost {
        connect(to: current)
      }
    }
    .onChange(of: session.isStreaming) { _, streaming in
      if streaming {
        openWindow(id: "game-player")
      } else if !session.isReconnecting {
        // If the window was in native macOS Full-Screen Space when the remote Cloud App quit,
        // closing the NSWindow cleanly exits Full-Screen and returns smoothly to the Console.
        if let win = KagamiMetalNSView.activeViewForDiag?.window,
          win.styleMask.contains(.fullScreen)
        {
          win.close()
        }
        dismissWindow(id: "game-player")
      }
    }
    .onChange(of: session.sessionOpenNonce) { _, _ in
      if session.isStreaming {
        openWindow(id: "game-player")
      }
    }
  }

  // MARK: - Left Sidebar (Clear Glass Vibrancy Rail)

  private var sidebar: some View {
    ZStack {
      NativeSidebarBackdrop()
      KagamiTheme.sidebarWash
    }
    .ignoresSafeArea(.all, edges: .top)
    .overlay(alignment: .topLeading) {
      VStack(alignment: .leading, spacing: 0) {
        HStack(spacing: 9) {
          KagamiGlassMark(size: 24)
          Text("Kagami")
            .font(.system(size: 16, weight: .semibold))
            .tracking(-0.3)
            .foregroundStyle(KagamiTheme.inkPrimary)
          Spacer()
          Text("1.0")
            .font(.system(size: 10, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(KagamiTheme.inkMuted)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(KagamiTheme.chipFill, in: RoundedRectangle(cornerRadius: 4))
        }
        .padding(.top, 36)
        .padding(.horizontal, 16)
        .padding(.bottom, 18)

        ScrollView(.vertical, showsIndicators: false) {
          VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
              HStack {
                Text("主机")
                  .font(.system(size: 11, weight: .semibold))
                  .foregroundStyle(KagamiTheme.inkMuted)
                Spacer()
                Button {
                  showAddHostSheet = true
                } label: {
                  Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(KagamiTheme.inkSecondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("添加远程主机")
              }
              .padding(.horizontal, 6)

              VStack(spacing: 3) {
                ForEach(hostStore.hosts) { item in
                  hostRow(item)
                }
              }
            }

            if session.isConnected && !session.apps.isEmpty {
              VStack(alignment: .leading, spacing: 6) {
                Text("分类")
                  .font(.system(size: 11, weight: .semibold))
                  .foregroundStyle(KagamiTheme.inkMuted)
                  .padding(.horizontal, 6)

                VStack(spacing: 2) {
                  ForEach(availableCategories, id: \.self) { cat in
                    categoryRow(cat)
                  }
                }
              }
            }
          }
          .padding(.horizontal, 12)
        }

        Spacer(minLength: 8)

        Rectangle()
          .fill(KagamiTheme.hairline)
          .frame(height: 1)

        sidebarFooter
          .padding(.horizontal, 16)
          .padding(.vertical, 12)
      }
    }
    .frame(width: 224)
  }

  private func hostRow(_ item: HostProfile) -> some View {
    let isSelected = hostStore.selectedHostId == item.id
    let isLive = isSelected && session.isConnected
    let isHovered = hoveredHostId == item.id

    return HStack(spacing: 9) {
      Circle()
        .fill(
          isLive
            ? KagamiTheme.live
            : (isSelected ? KagamiTheme.warn : KagamiTheme.inkMuted.opacity(0.45))
        )
        .frame(width: 7, height: 7)

      VStack(alignment: .leading, spacing: 1) {
        Text(item.name)
          .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
          .foregroundStyle(KagamiTheme.inkPrimary)
          .lineLimit(1)
        Text("\(item.host):\(item.port)")
          .font(.system(size: 10.5, design: .monospaced))
          .foregroundStyle(KagamiTheme.inkMuted)
          .lineLimit(1)
      }

      Spacer(minLength: 4)

      if isHovered || isSelected {
        Button {
          editingHost = item
        } label: {
          Image(systemName: "pencil")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(KagamiTheme.inkSecondary)
            .frame(width: 22, height: 22)
            .background(
              isHovered ? KagamiTheme.hoverPill : Color.clear,
              in: RoundedRectangle(cornerRadius: 5)
            )
        }
        .buttonStyle(.plain)
        .help("编辑主机地址与端口")
      }
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .background(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .fill(isSelected ? KagamiTheme.surface : Color.clear)
        .shadow(color: isSelected ? KagamiTheme.cardShadow : .clear, radius: 2, y: 1)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .strokeBorder(isSelected ? KagamiTheme.hairline : Color.clear, lineWidth: 0.75)
    )
    .contentShape(Rectangle())
    .onHover { over in
      hoveredHostId = over ? item.id : nil
    }
    .onTapGesture {
      hostStore.selectedHostId = item.id
      connect(to: item)
    }
    .contextMenu {
      Button("重新连接") {
        hostStore.selectedHostId = item.id
        connect(to: item)
      }
      Button("编辑主机…") {
        editingHost = item
      }
      if hostStore.hosts.count > 1 {
        Divider()
        Button("删除主机", role: .destructive) {
          hostStore.delete(item)
          if let next = hostStore.selectedHost {
            connect(to: next)
          }
        }
      }
    }
  }

  private func categoryRow(_ category: String) -> some View {
    let active = selectedCategory == category
    let count = appCount(for: category)

    return Button {
      selectedCategory = category
    } label: {
      HStack(spacing: 8) {
        RoundedRectangle(cornerRadius: 1.5)
          .fill(active ? KagamiTheme.accent : Color.clear)
          .frame(width: 2.5, height: 13)

        Image(systemName: KagamiTheme.icon(for: category))
          .font(.system(size: 12, weight: active ? .semibold : .regular))
          .foregroundStyle(active ? KagamiTheme.accent : KagamiTheme.inkSecondary)
          .frame(width: 16)

        Text(KagamiTheme.categoryLabel(category))
          .font(.system(size: 12.5, weight: active ? .semibold : .regular))
          .foregroundStyle(active ? KagamiTheme.inkPrimary : KagamiTheme.inkSecondary)

        Spacer()

        Text("\(count)")
          .font(.system(size: 11, weight: .medium))
          .monospacedDigit()
          .foregroundStyle(KagamiTheme.inkMuted)
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 6)
      .background(
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(active ? KagamiTheme.selectionFill : Color.clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private var sidebarFooter: some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 6) {
        Circle()
          .fill(session.isConnected ? KagamiTheme.live : KagamiTheme.warn)
          .frame(width: 6, height: 6)
        Text(
          session.isConnected
            ? session.hostName
            : (session.isReconnecting ? "重连中 (\(session.reconnectAttempt))" : "未连接")
        )
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(KagamiTheme.inkPrimary)
        .lineLimit(1)
        Spacer()
        if session.isConnected && session.telemetry.rttMs > 0 {
          Text(String(format: "%.1f ms", session.telemetry.rttMs))
            .font(.system(size: 11, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(rttAccent)
        }
      }

      if session.isConnected && !session.peerFingerprint.isEmpty {
        Button {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(session.peerFingerprint, forType: .string)
          copiedFp = true
          DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedFp = false }
        } label: {
          HStack(spacing: 4) {
            Image(systemName: copiedFp ? "checkmark" : "lock")
              .font(.system(size: 9))
            Text(copiedFp ? "已复制 TLS 指纹" : "QUIC · \(session.peerFingerprint.prefix(14))…")
              .font(
                copiedFp
                  ? .system(size: 10.5, weight: .medium)
                  : .system(size: 10, design: .monospaced)
              )
              .lineLimit(1)
          }
          .foregroundStyle(copiedFp ? KagamiTheme.live : KagamiTheme.inkMuted)
        }
        .buttonStyle(.plain)
        .help("点击复制主机 TLS SHA-256 完整指纹")
      } else {
        Text(session.statusText)
          .font(.system(size: 10))
          .foregroundStyle(KagamiTheme.inkMuted)
          .lineLimit(1)
      }
    }
  }

  // MARK: - Right Main Canvas

  private var mainStage: some View {
    VStack(spacing: 0) {
      topToolbar
      Rectangle()
        .fill(KagamiTheme.hairlineSubtle)
        .frame(height: 1)

      if session.isConnected {
        ScrollView {
          VStack(alignment: .leading, spacing: 22) {
            if let err = session.errorBanner {
              errorNotice(err)
            }

            if let running = session.runningSessionOnHost {
              runningSessionStrip(running)
            }

            if !desktopApps.isEmpty {
              desktopSection
            }

            if !libraryApps.isEmpty {
              librarySection
            }
          }
          .padding(.horizontal, 28)
          .padding(.top, 20)
          .padding(.bottom, 24)
        }
      } else {
        disconnectedEmptyState
      }

      bottomFootnoteBar
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(KagamiTheme.canvas)
  }

  private var topToolbar: some View {
    HStack(spacing: 12) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(currentSectionTitle)
          .font(.system(size: 19, weight: .semibold))
          .tracking(-0.3)
          .foregroundStyle(KagamiTheme.inkPrimary)

        if session.isConnected {
          Text("\(filteredApps.count) 项")
            .font(.system(size: 12, weight: .regular))
            .monospacedDigit()
            .foregroundStyle(KagamiTheme.inkMuted)
        }
      }

      Spacer()

      Button {
        showSettingsPopover.toggle()
      } label: {
        HStack(spacing: 6) {
          Image(systemName: "slider.horizontal.3")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(KagamiTheme.inkSecondary)
          Text(streamSummaryLabel)
            .font(.system(size: 12, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(KagamiTheme.inkPrimary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(KagamiTheme.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .strokeBorder(KagamiTheme.hairline, lineWidth: 1)
        )
      }
      .buttonStyle(.plain)
      .popover(isPresented: $showSettingsPopover, arrowEdge: .bottom) {
        streamSettingsPopover
      }

      Button {
        if session.isConnected {
          session.refreshApps()
        } else if let cur = hostStore.selectedHost {
          connect(to: cur)
        }
      } label: {
        Image(systemName: "arrow.clockwise")
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(KagamiTheme.inkSecondary)
          .frame(width: 28, height: 27)
          .background(
            KagamiTheme.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous)
          )
          .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
              .strokeBorder(KagamiTheme.hairline, lineWidth: 1)
          )
      }
      .buttonStyle(.plain)
      .help("刷新主机应用列表")
    }
    .padding(.horizontal, 28)
    .padding(.top, 14)
    .padding(.bottom, 12)
  }

  private var streamSettingsPopover: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("云 App 与桌面偏好")
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(KagamiTheme.inkPrimary)

      VStack(alignment: .leading, spacing: 6) {
        Text("视频编码")
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(KagamiTheme.inkSecondary)
        Picker("", selection: $selectedCodec) {
          Text("AV1 (SCC)").tag("av1")
          Text("HEVC").tag("hevc")
          Text("H.264").tag("h264")
        }
        .labelsHidden()
        .pickerStyle(.segmented)
      }

      VStack(alignment: .leading, spacing: 6) {
        Text("目标帧率")
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(KagamiTheme.inkSecondary)
        Picker("", selection: $targetFps) {
          Text("60 fps").tag(60)
          Text("120 fps (ProMotion)").tag(120)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
      }

      VStack(alignment: .leading, spacing: 6) {
        Text("分辨率")
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(KagamiTheme.inkSecondary)
        Picker("", selection: $resPreset) {
          ForEach(ResolutionPreset.allCases) { preset in
            Text(preset.rawValue).tag(preset)
          }
        }
        .labelsHidden()
        .frame(maxWidth: .infinity)
      }

      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text("Opus 独立音频")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(KagamiTheme.inkPrimary)
          Text("20ms 低延迟 PipeWire 音频回传")
            .font(.system(size: 10.5))
            .foregroundStyle(KagamiTheme.inkMuted)
        }
        Spacer()
        Toggle("", isOn: $enableAudio)
          .labelsHidden()
          .toggleStyle(.switch)
          .tint(KagamiTheme.accent)
          .controlSize(.small)
      }

      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text("双向剪贴板同步")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(KagamiTheme.inkPrimary)
          Text("macOS ↔ KDE 自动同步，支持 ⌘C / ⌘V")
            .font(.system(size: 10.5))
            .foregroundStyle(KagamiTheme.inkMuted)
        }
        Spacer()
        Toggle("", isOn: $session.clipboardSyncEnabled)
          .labelsHidden()
          .toggleStyle(.switch)
          .tint(KagamiTheme.accent)
          .controlSize(.small)
      }

      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text("隐藏本地光标（兼容旧主机）")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(KagamiTheme.inkPrimary)
          Text("默认关闭：启用 0ms 120Hz 原生硬件光标")
            .font(.system(size: 10.5))
            .foregroundStyle(KagamiTheme.inkMuted)
        }
        Spacer()
        Toggle("", isOn: $session.hideLocalCursorInLiveDesktop)
          .labelsHidden()
          .toggleStyle(.switch)
          .tint(KagamiTheme.accent)
          .controlSize(.small)
      }

      Rectangle()
        .fill(KagamiTheme.hairlineSubtle)
        .frame(height: 1)

      VStack(alignment: .leading, spacing: 4) {
        Text("快捷键")
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(KagamiTheme.inkSecondary)
        Text("⌃⌘F 全屏 · ⌘0 铺满 · ⌃⌘I 常驻栏 · ⌃⌘G 锁鼠")
          .font(.system(size: 11))
          .foregroundStyle(KagamiTheme.inkMuted)
      }
    }
    .padding(16)
    .frame(width: 296)
    .background(KagamiTheme.surface)
  }

  // MARK: - Section 1: Windows App-style Remote Desktop Hero Cards

  private var desktopSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("远程桌面")
          .font(.system(size: 12.5, weight: .semibold))
          .foregroundStyle(KagamiTheme.inkSecondary)
        Spacer()
        if session.telemetry.rttMs > 0 {
          Text(String(format: "局域网直连 · %.1f ms", session.telemetry.rttMs))
            .font(.system(size: 11.5))
            .monospacedDigit()
            .foregroundStyle(KagamiTheme.inkMuted)
        }
      }

      LazyVGrid(
        columns: [GridItem(.adaptive(minimum: 280, maximum: 460), spacing: 16)],
        spacing: 16
      ) {
        ForEach(desktopApps) { app in
          desktopHeroCard(app)
        }
      }
    }
  }

  private func desktopHeroCard(_ app: AppEntry) -> some View {
    let isThisRunning = session.runningSessionOnHost?.appId == app.id
    let isHovered = hoveredAppId == app.id
    let isLivePhysical = app.id == "live-desktop"
    let thumb = previewStore.thumbnail(host: session.connectedHostAddress, appId: app.id)

    return VStack(alignment: .leading, spacing: 0) {
      // 16:10 Visual Desktop Thumbnail Stage
      ZStack(alignment: .bottomLeading) {
        if let thumb {
          Image(nsImage: thumb)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(height: 144)
            .clipped()
            .overlay(
              LinearGradient(
                colors: [.clear, Color.black.opacity(0.45)],
                startPoint: .center,
                endPoint: .bottom
              )
            )
        } else {
          desktopSchematicPlaceholder(isLivePhysical: isLivePhysical)
            .frame(height: 144)
        }

        // Top-right live badge
        VStack {
          HStack {
            Spacer()
            if isThisRunning {
              HStack(spacing: 5) {
                Circle().fill(KagamiTheme.overlayLive).frame(width: 6, height: 6)
                Text("运行中")
                  .font(.system(size: 10, weight: .semibold))
                  .foregroundStyle(.white)
              }
              .padding(.horizontal, 8)
              .padding(.vertical, 3)
              .background(Color.black.opacity(0.62), in: Capsule())
            } else {
              Text(isLivePhysical ? "实机接管" : "独立无头")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(thumb == nil ? KagamiTheme.inkSecondary : Color.white.opacity(0.9))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                  thumb == nil ? KagamiTheme.chipFill : Color.black.opacity(0.48),
                  in: Capsule()
                )
            }
          }
          Spacer()
        }
        .padding(10)

        // Bottom-left resolution & codec spec pill
        HStack(spacing: 6) {
          Text(
            isLivePhysical
              ? "KDE Plasma · 60 fps"
              : "\(app.defaultWidth)×\(app.defaultHeight) · 自适应"
          )
          .font(.system(size: 11, weight: .medium))
          .monospacedDigit()
          .foregroundStyle(thumb == nil ? KagamiTheme.inkSecondary : .white)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(
          thumb == nil ? KagamiTheme.surface.opacity(0.9) : Color.black.opacity(0.55),
          in: RoundedRectangle(cornerRadius: 5, style: .continuous)
        )
        .padding(10)
      }
      .frame(maxWidth: .infinity)
      .clipped()

      Rectangle()
        .fill(KagamiTheme.hairlineSubtle)
        .frame(height: 1)

      // Card Footer: Title + Window / Full-Screen Actions
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 2) {
          Text(app.name)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(KagamiTheme.inkPrimary)
            .lineLimit(1)
          Text(
            isLivePhysical
              ? "0ms 硬件光标 · DMA-BUF 零拷贝 · 剪贴板"
              : "Retina 1:1 自适应 · 独立无头桌面"
          )
          .font(.system(size: 11.5))
          .foregroundStyle(KagamiTheme.inkSecondary)
          .lineLimit(1)
        }

        Spacer(minLength: 6)

        Button {
          launch(app, fullScreen: false)
        } label: {
          Text("窗口")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(KagamiTheme.inkPrimary)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(KagamiTheme.surface, in: RoundedRectangle(cornerRadius: 7))
            .overlay(
              RoundedRectangle(cornerRadius: 7).strokeBorder(KagamiTheme.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(session.isLaunching)

        Button {
          launch(app, fullScreen: true)
        } label: {
          HStack(spacing: 4) {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
              .font(.system(size: 9.5, weight: .semibold))
            Text(isThisRunning ? "全屏进入" : "全屏连接")
              .font(.system(size: 11.5, weight: .medium))
          }
          .foregroundStyle(KagamiTheme.primaryActionText)
          .padding(.horizontal, 12)
          .padding(.vertical, 6)
          .background(
            KagamiTheme.primaryActionBg,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
          )
        }
        .buttonStyle(.plain)
        .disabled(session.isLaunching)
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 12)
    }
    .background(KagamiTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .strokeBorder(
          isHovered ? KagamiTheme.accent.opacity(0.55) : KagamiTheme.hairline,
          lineWidth: 1
        )
    )
    .shadow(
      color: KagamiTheme.cardShadow,
      radius: isHovered ? 12 : 6,
      y: isHovered ? 4 : 2
    )
    .contentShape(Rectangle())
    .onHover { over in
      withAnimation(.easeOut(duration: 0.14)) {
        hoveredAppId = over ? app.id : nil
      }
    }
    .onTapGesture(count: 2) {
      if !session.isLaunching {
        launch(app, fullScreen: false)
      }
    }
  }

  private func desktopSchematicPlaceholder(isLivePhysical: Bool) -> some View {
    ZStack {
      LinearGradient(
        colors: [
          KagamiTheme.iconWell,
          KagamiTheme.accent.opacity(0.08),
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
      )
      // Dual overlapping optical glass panes echoing the C1 icon silhouette
      ZStack {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(KagamiTheme.accent.opacity(0.18))
          .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
              .strokeBorder(KagamiTheme.accent.opacity(0.35), lineWidth: 1)
          )
          .frame(width: 92, height: 58)
          .offset(x: -16, y: -7)

        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(KagamiTheme.surface.opacity(0.88))
          .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
              .strokeBorder(KagamiTheme.hairline, lineWidth: 1)
          )
          .frame(width: 92, height: 58)
          .offset(x: 16, y: 7)
          .overlay {
            Image(systemName: isLivePhysical ? "display" : "macwindow.on.rectangle")
              .font(.system(size: 17, weight: .light))
              .foregroundStyle(KagamiTheme.accent)
              .offset(x: 16, y: 7)
          }
      }
    }
  }

  // MARK: - Section 2: Clean Glass App & Game Index

  private var librarySection: some View {
    VStack(alignment: .leading, spacing: 10) {
      if !desktopApps.isEmpty {
        Text("应用与游戏")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(KagamiTheme.inkSecondary)
      }

      VStack(spacing: 0) {
        ForEach(Array(libraryApps.enumerated()), id: \.element.id) { index, app in
          appRow(app)
          if index < libraryApps.count - 1 {
            Rectangle()
              .fill(KagamiTheme.hairlineSubtle)
              .frame(height: 1)
              .padding(.leading, 64)
          }
        }
      }
      .background(KagamiTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
      .overlay(
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .strokeBorder(KagamiTheme.hairline, lineWidth: 1)
      )
      .shadow(color: KagamiTheme.cardShadow, radius: 6, y: 2)
    }
  }

  private func appRow(_ app: AppEntry) -> some View {
    let isThisRunning = session.runningSessionOnHost?.appId == app.id
    let isHovered = hoveredAppId == app.id

    return HStack(spacing: 14) {
      ZStack {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(isThisRunning ? KagamiTheme.live.opacity(0.14) : KagamiTheme.iconWell)
          .frame(width: 36, height: 36)
        Image(systemName: KagamiTheme.icon(for: app.category))
          .font(.system(size: 15, weight: .regular))
          .foregroundStyle(isThisRunning ? KagamiTheme.live : KagamiTheme.accent)
      }

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 7) {
          Text(app.name)
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(KagamiTheme.inkPrimary)
            .lineLimit(1)

          Text(isThisRunning ? "运行中" : KagamiTheme.categoryLabel(app.category))
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(isThisRunning ? KagamiTheme.live : KagamiTheme.inkSecondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
              isThisRunning ? KagamiTheme.live.opacity(0.12) : KagamiTheme.chipFill,
              in: RoundedRectangle(cornerRadius: 4, style: .continuous)
            )
        }

        Text(app.description)
          .font(.system(size: 12))
          .foregroundStyle(KagamiTheme.inkSecondary)
          .lineLimit(1)
      }

      Spacer(minLength: 12)

      Text("\(app.defaultWidth)×\(app.defaultHeight)")
        .font(.system(size: 11.5, weight: .regular))
        .monospacedDigit()
        .foregroundStyle(KagamiTheme.inkMuted)

      Button {
        launch(app, fullScreen: false)
      } label: {
        HStack(spacing: 5) {
          if session.isLaunching {
            ProgressView()
              .controlSize(.mini)
          } else {
            Image(systemName: isThisRunning ? "macwindow" : "play.fill")
              .font(.system(size: 9.5, weight: .semibold))
          }
          Text(isThisRunning ? "打开窗口" : "启动")
            .font(.system(size: 12, weight: .medium))
        }
        .foregroundStyle(
          (isHovered || isThisRunning) ? KagamiTheme.primaryActionText : KagamiTheme.inkPrimary
        )
        .padding(.horizontal, 13)
        .padding(.vertical, 6)
        .background(
          (isHovered || isThisRunning) ? KagamiTheme.primaryActionBg : KagamiTheme.surface,
          in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .strokeBorder(
              (isHovered || isThisRunning) ? Color.clear : KagamiTheme.hairline,
              lineWidth: 1
            )
        )
      }
      .buttonStyle(.plain)
      .disabled(session.isLaunching)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 13)
    .background(isHovered ? KagamiTheme.surfaceHover : Color.clear)
    .contentShape(Rectangle())
    .onHover { over in
      withAnimation(.easeOut(duration: 0.12)) {
        hoveredAppId = over ? app.id : nil
      }
    }
    .onTapGesture(count: 2) {
      if !session.isLaunching {
        launch(app, fullScreen: false)
      }
    }
  }

  private func errorNotice(_ message: String) -> some View {
    HStack(spacing: 10) {
      Image(systemName: "exclamationmark.circle")
        .foregroundStyle(KagamiTheme.warn)
      Text(message)
        .font(.system(size: 12.5))
        .foregroundStyle(KagamiTheme.inkPrimary)
        .lineLimit(2)
      Spacer()
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .background(
      KagamiTheme.warn.opacity(0.10),
      in: RoundedRectangle(cornerRadius: 9, style: .continuous)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 9, style: .continuous)
        .strokeBorder(KagamiTheme.warn.opacity(0.30), lineWidth: 1)
    )
  }

  private func runningSessionStrip(_ running: ActiveSessionInfo) -> some View {
    HStack(spacing: 14) {
      RoundedRectangle(cornerRadius: 1.5)
        .fill(KagamiTheme.live)
        .frame(width: 3, height: 34)

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(session.isStreaming ? "正在游玩" : "后台运行中")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(KagamiTheme.live)
          Text("·")
            .foregroundStyle(KagamiTheme.inkMuted)
          Text(running.windowTitle)
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(KagamiTheme.inkPrimary)
            .lineLimit(1)
        }
        Text(
          "\(running.width)×\(running.height) · \(running.fps) fps · \(running.encoderName) · 音频\(running.audioEnabled ? "开" : "关")"
        )
        .font(.system(size: 11.5))
        .monospacedDigit()
        .foregroundStyle(KagamiTheme.inkSecondary)
      }

      Spacer()

      Button {
        if session.isStreaming {
          openWindow(id: "game-player")
        } else {
          session.launchAppById(
            running.appId,
            width: running.width,
            height: running.height,
            codec: running.codec,
            audio: running.audioEnabled,
            fullScreen: false
          )
        }
      } label: {
        Text(session.isStreaming ? "切到窗口" : "打开窗口")
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(KagamiTheme.primaryActionText)
          .padding(.horizontal, 13)
          .padding(.vertical, 6)
          .background(
            KagamiTheme.primaryActionBg,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
          )
      }
      .buttonStyle(.plain)

      Button {
        session.stopRemoteApp()
      } label: {
        Text("停止")
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(KagamiTheme.danger)
          .padding(.horizontal, 11)
          .padding(.vertical, 6)
          .background(
            KagamiTheme.danger.opacity(0.10),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
          )
          .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
              .strokeBorder(KagamiTheme.danger.opacity(0.28), lineWidth: 1)
          )
      }
      .buttonStyle(.plain)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 11)
    .background(KagamiTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .strokeBorder(KagamiTheme.hairline, lineWidth: 1)
    )
    .shadow(color: KagamiTheme.cardShadow, radius: 5, y: 2)
  }

  private var disconnectedEmptyState: some View {
    VStack(spacing: 14) {
      Spacer()
      ProgressView()
        .controlSize(.small)
      Text(session.statusText)
        .font(.system(size: 12.5))
        .foregroundStyle(KagamiTheme.inkSecondary)
      HStack(spacing: 10) {
        if let current = hostStore.selectedHost {
          Button("重新连接 \(current.name)") {
            connect(to: current)
          }
          .buttonStyle(.plain)
          .font(.system(size: 12.5, weight: .medium))
          .foregroundStyle(KagamiTheme.primaryActionText)
          .padding(.horizontal, 16)
          .padding(.vertical, 7)
          .background(
            KagamiTheme.primaryActionBg,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
          )

          Button("修改主机 IP") {
            editingHost = current
          }
          .buttonStyle(.plain)
          .font(.system(size: 12.5, weight: .medium))
          .foregroundStyle(KagamiTheme.inkPrimary)
          .padding(.horizontal, 14)
          .padding(.vertical, 7)
          .background(KagamiTheme.surface, in: RoundedRectangle(cornerRadius: 7))
          .overlay(
            RoundedRectangle(cornerRadius: 7).strokeBorder(KagamiTheme.hairline, lineWidth: 1)
          )
        }
      }
      Spacer()
    }
    .frame(maxWidth: .infinity)
  }

  private var bottomFootnoteBar: some View {
    HStack {
      Text("移至画面顶部居中呼出控制坞 · ⌃⌘F 全屏 · ⌘0 铺满 · ⌘C/⌘V 双向剪贴板")
        .font(.system(size: 11))
        .foregroundStyle(KagamiTheme.inkMuted)
      Spacer()
      if session.isConnected && session.headlessCapable {
        Text("Headless Wayland · ST-444 4:4:4")
          .font(.system(size: 11))
          .foregroundStyle(KagamiTheme.inkMuted)
      }
    }
    .padding(.horizontal, 28)
    .padding(.vertical, 10)
    .background(KagamiTheme.canvas)
  }

  private func launch(_ app: AppEntry, fullScreen: Bool) {
    let dims = resPreset.dims
    var reqW = dims?.0
    var reqH = dims?.1
    var reqScale: Float = 1.0
    // For desktop in Auto mode, match exact target Mac Retina pixels + backingScaleFactor
    // (fullscreen -> full screen dimensions; windowed -> default player window dimensions)
    if app.id == "desktop", dims == nil, let screen = NSScreen.main {
      let backing = Float(max(screen.backingScaleFactor, 1.0))
      let logicalW: Float =
        fullScreen ? Float(screen.frame.width) : min(Float(screen.visibleFrame.width), 1280)
      let logicalH: Float =
        fullScreen ? Float(screen.frame.height) : min(Float(screen.visibleFrame.height), 748)
      let physW = logicalW * backing
      let physH = logicalH * backing
      let clampedW = min(3840, max(1280, (Int(physW) / 2) * 2))
      let clampedH = min(2160, max(720, (Int(physH) / 2) * 2))
      reqW = UInt16(clampedW)
      reqH = UInt16(clampedH)
      let clampRatio = Float(clampedW) / max(physW, 1)
      reqScale = max(1.0, min(2.5, backing * clampRatio))
    }
    session.launchApp(
      app,
      width: reqW,
      height: reqH,
      fps: UInt32(targetFps),
      codec: selectedCodec,
      audio: enableAudio,
      fullScreen: fullScreen,
      scale: reqScale
    )
  }

  private func connect(to profile: HostProfile) {
    let fp = profile.fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
    let cfg = ConnectionConfig(
      host: profile.host,
      port: profile.port,
      expectedFingerprint: fp.isEmpty ? nil : fp,
      allowInsecure: fp.isEmpty
    )
    session.connect(config: cfg)
  }
}
