// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import AppKit
import StreamCore
import SwiftUI

struct ConsoleView: View {
  @ObservedObject var session: KagamiSession
  @ObservedObject var hostStore: HostStore
  @StateObject private var backdrop = BackdropStore()

  @Environment(\.openWindow) private var openWindow
  @Environment(\.dismissWindow) private var dismissWindow

  @AppStorage("kagami.codec") private var selectedCodec: String = "hevc"
  @State private var resPreset: ResolutionPreset = .auto
  @State private var enableAudio: Bool = true
  @State private var selectedCategory: String = "All"

  @State private var showAddHostSheet = false
  @State private var editingHost: HostProfile?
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

  private var availableCategories: [String] {
    let cats = Array(Set(session.apps.map(\.category))).sorted()
    return ["All"] + cats
  }

  var body: some View {
    ZStack {
      SakuraAtmosphereView(paused: session.isStreaming)
        .ignoresSafeArea()

      HStack(spacing: 0) {
        hostSidebar
        Divider().overlay(Color.white.opacity(0.08))
        mainStage
      }
    }
    .frame(minWidth: 960, minHeight: 600)
    .preferredColorScheme(.dark)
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
      } else {
        dismissWindow(id: "game-player")
      }
    }
  }

  // MARK: - Left Host Manager Sidebar

  private var hostSidebar: some View {
    VStack(alignment: .leading, spacing: 14) {
      // Brand emblem
      HStack(spacing: 10) {
        ZStack {
          RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(KagamiTheme.sakuraGradient)
            .frame(width: 36, height: 36)
            .shadow(color: KagamiTheme.sakura.opacity(0.45), radius: 8, y: 2)
          Text("鏡")
            .font(.system(size: 20, weight: .bold, design: .serif))
            .foregroundStyle(.white)
        }
        VStack(alignment: .leading, spacing: 1) {
          Text("KAGAMI")
            .font(.system(size: 16, weight: .heavy, design: .rounded))
            .tracking(1.4)
            .foregroundStyle(KagamiTheme.textPrimary)
          Text("桜宵 • v0.3")
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(KagamiTheme.sakura)
        }
        Spacer()
      }
      .padding(.top, 8)

      // Hosts header + Add button
      HStack {
        Text("主机管理")
          .font(.system(size: 11, weight: .bold, design: .rounded))
          .foregroundStyle(KagamiTheme.textMuted)
          .tracking(0.8)
        Spacer()
        Button {
          showAddHostSheet = true
        } label: {
          HStack(spacing: 3) {
            Image(systemName: "plus")
              .font(.system(size: 10, weight: .bold))
            Text("添加")
              .font(.system(size: 11, weight: .semibold))
          }
          .foregroundStyle(KagamiTheme.sakura)
          .padding(.horizontal, 8)
          .padding(.vertical, 3)
          .background(KagamiTheme.sakura.opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
      }

      // Host list
      ScrollView {
        VStack(spacing: 8) {
          ForEach(hostStore.hosts) { item in
            hostRow(item)
          }
        }
      }

      Spacer(minLength: 6)

      // Active node telemetry & TLS info card
      if session.isConnected {
        VStack(alignment: .leading, spacing: 7) {
          HStack(spacing: 6) {
            Circle().fill(KagamiTheme.mint).frame(width: 7, height: 7)
            Text(session.hostName)
              .font(.system(size: 12, weight: .bold))
              .foregroundStyle(KagamiTheme.textPrimary)
            Spacer()
            Text(String(format: "%.1f ms", session.telemetry.rttMs))
              .font(.system(size: 10, weight: .semibold, design: .monospaced))
              .foregroundStyle(KagamiTheme.mint)
          }
          HStack {
            Text(session.headlessCapable ? "无头渲染就绪" : "仅桌面模式")
              .font(.system(size: 10))
              .foregroundStyle(KagamiTheme.textSecondary)
            Spacer()
            Text("QUIC v1")
              .font(.system(size: 10, design: .monospaced))
              .foregroundStyle(KagamiTheme.lavender)
          }
          if !session.peerFingerprint.isEmpty {
            Button {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(session.peerFingerprint, forType: .string)
              copiedFp = true
              DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedFp = false }
            } label: {
              HStack(spacing: 4) {
                Image(systemName: copiedFp ? "checkmark" : "lock.shield")
                  .font(.system(size: 9))
                Text(copiedFp ? "已复制 TLS 指纹" : "TLS \(session.peerFingerprint.prefix(17))…")
                  .font(.system(size: 9, design: .monospaced))
                  .lineLimit(1)
              }
              .foregroundStyle(KagamiTheme.textMuted)
            }
            .buttonStyle(.plain)
            .help("点击复制主机 TLS SHA-256 完整指纹")
          }
        }
        .padding(12)
        .background(KagamiTheme.cardBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(
            Color.white.opacity(0.10)))
      }
    }
    .padding(16)
    .frame(width: 248)
    .background(KagamiTheme.sidebarBg)
  }

  private func hostRow(_ item: HostProfile) -> some View {
    let isSelected = hostStore.selectedHostId == item.id
    let isLive = isSelected && session.isConnected

    return HStack(spacing: 10) {
      ZStack {
        Circle()
          .fill(isLive ? KagamiTheme.mint.opacity(0.22) : Color.white.opacity(0.08))
          .frame(width: 28, height: 28)
        Image(systemName: "desktopcomputer")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(
            isLive
              ? KagamiTheme.mint : (isSelected ? KagamiTheme.sakura : KagamiTheme.textSecondary))
      }

      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 5) {
          Text(item.name)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(KagamiTheme.textPrimary)
            .lineLimit(1)
          if isLive {
            Circle().fill(KagamiTheme.mint).frame(width: 6, height: 6)
          }
        }
        Text("\(item.host):\(item.port)")
          .font(.system(size: 10, design: .monospaced))
          .foregroundStyle(KagamiTheme.textSecondary)
        if !item.note.isEmpty {
          Text(item.note)
            .font(.system(size: 10))
            .foregroundStyle(KagamiTheme.textMuted)
            .lineLimit(1)
        }
      }
      Spacer(minLength: 2)
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 9)
    .background(
      RoundedRectangle(cornerRadius: 11, style: .continuous)
        .fill(isSelected ? KagamiTheme.sakura.opacity(0.16) : Color.white.opacity(0.03))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 11, style: .continuous)
        .strokeBorder(
          isSelected ? KagamiTheme.sakura.opacity(0.55) : Color.white.opacity(0.06), lineWidth: 1)
    )
    .contentShape(Rectangle())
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

  // MARK: - Right Main Stage

  private var mainStage: some View {
    VStack(alignment: .leading, spacing: 16) {
      animeHeroBanner

      if let err = session.errorBanner {
        HStack(spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(KagamiTheme.amber)
          Text(err)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(KagamiTheme.textPrimary)
            .lineLimit(2)
          Spacer()
        }
        .padding(11)
        .background(KagamiTheme.amber.opacity(0.18), in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(KagamiTheme.amber.opacity(0.45)))
      }

      if let running = session.runningSessionOnHost {
        runningSessionBanner(running)
      }

      if session.isConnected {
        // Category filter chips
        HStack(spacing: 8) {
          ForEach(availableCategories, id: \.self) { cat in
            let active = selectedCategory == cat
            Button {
              selectedCategory = cat
            } label: {
              Text(categoryLabel(cat))
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(active ? .white : KagamiTheme.textSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(
                  active
                    ? AnyShapeStyle(KagamiTheme.sakuraGradient)
                    : AnyShapeStyle(Color.white.opacity(0.07)),
                  in: Capsule()
                )
            }
            .buttonStyle(.plain)
          }
          Spacer()
        }

        ScrollView {
          LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 255, maximum: 360), spacing: 14)],
            spacing: 14
          ) {
            ForEach(filteredApps) { app in
              appCard(app)
            }
          }
          .padding(.vertical, 2)
        }
      } else {
        Spacer()
        VStack(spacing: 12) {
          ProgressView().tint(KagamiTheme.sakura)
          Text(session.statusText)
            .font(.system(size: 13, design: .monospaced))
            .foregroundStyle(KagamiTheme.textSecondary)
          if let current = hostStore.selectedHost {
            Button("重新连接 \(current.name)") { connect(to: current) }
              .buttonStyle(.plain)
              .font(.system(size: 13, weight: .semibold))
              .foregroundStyle(.white)
              .padding(.horizontal, 18)
              .padding(.vertical, 8)
              .background(KagamiTheme.sakuraGradient, in: Capsule())
          }
        }
        .frame(maxWidth: .infinity)
        Spacer()
      }

      bottomControlDock
    }
    .padding(.horizontal, 22)
    .padding(.vertical, 18)
  }

  private var animeHeroBanner: some View {
    ZStack(alignment: .leading) {
      // Optional custom anime wallpaper softly glazed behind twilight gradient
      if let img = backdrop.image {
        GeometryReader { geo in
          Image(nsImage: img)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
        .overlay(
          LinearGradient(
            colors: [
              Color(red: 0.06, green: 0.04, blue: 0.14).opacity(0.86),
              Color(red: 0.10, green: 0.06, blue: 0.20).opacity(0.62),
              Color(red: 0.07, green: 0.05, blue: 0.15).opacity(0.75),
            ],
            startPoint: .leading,
            endPoint: .trailing
          )
        )
      } else {
        LinearGradient(
          colors: [
            Color(red: 0.20, green: 0.10, blue: 0.34).opacity(0.88),
            Color(red: 0.11, green: 0.09, blue: 0.24).opacity(0.92),
            Color(red: 0.10, green: 0.18, blue: 0.32).opacity(0.86),
          ],
          startPoint: .topLeading,
          endPoint: .bottomTrailing
        )
      }

      // Subtle decorative Japanese Kanji watermark on right
      HStack {
        Spacer()
        Text("鏡")
          .font(.system(size: 112, weight: .ultraLight, design: .serif))
          .foregroundStyle(Color.white.opacity(0.08))
          .padding(.trailing, 24)
      }

      HStack(alignment: .center) {
        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 8) {
            Text(hostStore.selectedHost?.name ?? "Kagami Host")
              .font(.system(size: 22, weight: .heavy, design: .rounded))
              .foregroundStyle(.white)
            Text(session.isConnected ? "ONLINE" : "CONNECTING")
              .font(.system(size: 10, weight: .bold, design: .monospaced))
              .foregroundStyle(session.isConnected ? KagamiTheme.mint : KagamiTheme.amber)
              .padding(.horizontal, 8)
              .padding(.vertical, 3)
              .background(
                (session.isConnected ? KagamiTheme.mint : KagamiTheme.amber).opacity(0.20),
                in: Capsule()
              )
          }
          Text("单窗口低延迟串流 • AMD VA-API 硬编 + 静止无损文字锐化 + 独立 Opus 音频")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(KagamiTheme.textSecondary)
        }

        Spacer()

        HStack(spacing: 8) {
          Button {
            backdrop.pickCustomBackdrop()
          } label: {
            HStack(spacing: 5) {
              Image(systemName: "photo.artframe")
              Text("换壁纸")
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(KagamiTheme.textPrimary)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.38), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18)))
          }
          .buttonStyle(.plain)

          Button {
            if session.isConnected {
              session.refreshApps()
            } else if let cur = hostStore.selectedHost {
              connect(to: cur)
            }
          } label: {
            HStack(spacing: 5) {
              Image(systemName: "arrow.clockwise")
              Text("刷新")
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(KagamiTheme.textPrimary)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.38), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18)))
          }
          .buttonStyle(.plain)
        }
      }
      .padding(.horizontal, 20)
    }
    .frame(height: 108)
    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .strokeBorder(KagamiTheme.borderGradient, lineWidth: 1)
    )
    .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
  }

  private func runningSessionBanner(_ running: ActiveSessionInfo) -> some View {
    HStack(spacing: 12) {
      ZStack {
        Circle().fill(KagamiTheme.mint.opacity(0.22)).frame(width: 30, height: 30)
        Circle().fill(KagamiTheme.mint).frame(width: 9, height: 9)
      }
      VStack(alignment: .leading, spacing: 2) {
        Text(session.isStreaming ? "正在游玩：\(running.windowTitle)" : "后台运行中：\(running.windowTitle)")
          .font(.system(size: 13, weight: .bold))
          .foregroundStyle(KagamiTheme.textPrimary)
        Text(
          "\(running.width)×\(running.height) @ \(running.fps)fps  •  \(running.encoderName)  •  音频 \(running.audioEnabled ? "开启" : "关闭")"
        )
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(KagamiTheme.textSecondary)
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
            audio: running.audioEnabled
          )
        }
      } label: {
        Text(session.isStreaming ? "切到窗口" : "打开窗口")
          .font(.system(size: 12, weight: .bold))
          .foregroundStyle(Color(red: 0.03, green: 0.14, blue: 0.10))
          .padding(.horizontal, 14)
          .padding(.vertical, 7)
          .background(KagamiTheme.mint, in: Capsule())
      }
      .buttonStyle(.plain)

      Button {
        session.stopRemoteApp()
      } label: {
        Text("停止运行")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(KagamiTheme.textPrimary)
          .padding(.horizontal, 12)
          .padding(.vertical, 7)
          .background(Color.red.opacity(0.28), in: Capsule())
          .overlay(Capsule().strokeBorder(Color.red.opacity(0.55)))
      }
      .buttonStyle(.plain)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
    .background(
      Color(red: 0.06, green: 0.18, blue: 0.16).opacity(0.75),
      in: RoundedRectangle(cornerRadius: 14, style: .continuous)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 14, style: .continuous)
        .strokeBorder(KagamiTheme.mint.opacity(0.45), lineWidth: 1)
    )
  }

  private func appCard(_ app: AppEntry) -> some View {
    let accent = KagamiTheme.accent(for: app.category)
    let icon = KagamiTheme.icon(for: app.category)
    let isThisRunning = session.runningSessionOnHost?.appId == app.id
    let isHovered = hoveredAppId == app.id

    return VStack(alignment: .leading, spacing: 12) {
      HStack {
        ZStack {
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(accent.opacity(0.20))
            .frame(width: 36, height: 36)
          Image(systemName: icon)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(accent)
        }
        Spacer()
        Text(isThisRunning ? "运行中" : categoryLabel(app.category))
          .font(.system(size: 10, weight: .bold, design: .rounded))
          .foregroundStyle(isThisRunning ? KagamiTheme.mint : accent)
          .padding(.horizontal, 9)
          .padding(.vertical, 3)
          .background((isThisRunning ? KagamiTheme.mint : accent).opacity(0.18), in: Capsule())
      }

      VStack(alignment: .leading, spacing: 5) {
        Text(app.name)
          .font(.system(size: 15, weight: .bold, design: .rounded))
          .foregroundStyle(KagamiTheme.textPrimary)
          .lineLimit(1)
        Text(app.description)
          .font(.system(size: 11.5))
          .foregroundStyle(KagamiTheme.textSecondary)
          .lineLimit(2)
          .frame(height: 32, alignment: .topLeading)
      }

      HStack {
        Text("\(app.defaultWidth)×\(app.defaultHeight)")
          .font(.system(size: 11, weight: .medium, design: .monospaced))
          .foregroundStyle(KagamiTheme.textMuted)
        Spacer()
        Button {
          let dims = resPreset.dims
          session.launchApp(
            app,
            width: dims?.0,
            height: dims?.1,
            codec: selectedCodec,
            audio: enableAudio
          )
        } label: {
          HStack(spacing: 5) {
            if session.isLaunching {
              ProgressView().controlSize(.mini).tint(.white)
            } else {
              Image(systemName: "play.fill").font(.system(size: 10))
            }
            Text(isThisRunning ? "打开窗口" : "启动")
              .font(.system(size: 12, weight: .bold))
          }
          .foregroundStyle(.white)
          .padding(.horizontal, 14)
          .padding(.vertical, 7)
          .background(
            LinearGradient(
              colors: [accent, accent.opacity(0.75)],
              startPoint: .topLeading,
              endPoint: .bottomTrailing
            ),
            in: Capsule()
          )
          .shadow(color: accent.opacity(0.38), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .disabled(session.isLaunching)
      }
    }
    .padding(16)
    .background(
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .fill(isHovered ? KagamiTheme.cardHoverBg : KagamiTheme.cardBg)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 16, style: .continuous)
        .strokeBorder(
          isHovered ? accent.opacity(0.60) : Color.white.opacity(0.11),
          lineWidth: isHovered ? 1.2 : 1
        )
    )
    .shadow(color: .black.opacity(isHovered ? 0.42 : 0.25), radius: isHovered ? 14 : 8, y: 4)
    .onHover { over in
      withAnimation(.easeOut(duration: 0.15)) {
        hoveredAppId = over ? app.id : nil
      }
    }
  }

  private var bottomControlDock: some View {
    HStack(spacing: 16) {
      HStack(spacing: 8) {
        Text("编码")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(KagamiTheme.textSecondary)
        Picker("", selection: $selectedCodec) {
          Text("HEVC").tag("hevc")
          Text("H.264").tag("h264")
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .frame(width: 120)
      }

      HStack(spacing: 8) {
        Text("分辨率")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(KagamiTheme.textSecondary)
        Picker("", selection: $resPreset) {
          ForEach(ResolutionPreset.allCases) { p in
            Text(p.rawValue).tag(p)
          }
        }
        .labelsHidden()
        .frame(width: 116)
      }

      HStack(spacing: 6) {
        Text("Opus 音频")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(KagamiTheme.textSecondary)
        Toggle("", isOn: $enableAudio)
          .labelsHidden()
          .toggleStyle(.switch)
          .tint(KagamiTheme.sakura)
          .controlSize(.small)
      }

      Spacer()

      Text("⌘I 状态条  •  ⌘F 全屏  •  ⌘G FPS锁鼠  •  ⌘L 无损锐化")
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(KagamiTheme.textMuted)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
    .background(KagamiTheme.cardBg, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(Color.white.opacity(0.09))
    )
  }

  private func categoryLabel(_ raw: String) -> String {
    switch raw.lowercased() {
    case "all": return "全部"
    case "desktop": return "桌面"
    case "galgame": return "Galgame"
    case "launcher": return "平台"
    case "diagnostic": return "测试"
    case "fps": return "FPS"
    default: return raw
    }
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
