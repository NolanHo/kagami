// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import AppKit
import StreamCore
import SwiftUI

/// Sleek Apple-style frosted floating control dock shown on top-center hover or when pinned.
struct HudOverlayView: View {
  @ObservedObject var session: KagamiSession
  var onToggleFullScreen: () -> Void
  var onDisconnect: () -> Void

  private var rttColor: Color {
    let rtt = session.telemetry.rttMs
    if rtt <= 0 { return KagamiTheme.overlayTextSecondary }
    if rtt < 15 { return KagamiTheme.overlayLive }
    if rtt < 45 { return KagamiTheme.overlayWarn }
    return Color(red: 0.95, green: 0.42, blue: 0.36)
  }

  var body: some View {
    HStack(spacing: 8) {
      HStack(spacing: 6) {
        Circle()
          .fill(session.isConnected ? rttColor : KagamiTheme.overlayWarn)
          .frame(width: 6, height: 6)
        Text(
          String(
            format: "%.0f fps · %.1f ms · %@",
            session.telemetry.fps,
            session.telemetry.rttMs,
            session.telemetry.activeMode
          )
        )
        .font(.system(size: 11, weight: .medium))
        .monospacedDigit()
        .foregroundStyle(KagamiTheme.overlayTextPrimary)
        if session.telemetry.bitrateMbps > 0.1 {
          Text(String(format: "%.1fM", session.telemetry.bitrateMbps))
            .font(.system(size: 10.5))
            .monospacedDigit()
            .foregroundStyle(KagamiTheme.overlayTextMuted)
        }
      }
      .padding(.leading, 2)

      divider

      dockButton(
        icon: session.isPlayerFullScreen
          ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
        label: session.isPlayerFullScreen ? "退出全屏" : "全屏",
        active: session.isPlayerFullScreen,
        help: "切换原生全屏 (⌃⌘F)"
      ) {
        onToggleFullScreen()
      }

      dockButton(
        icon: "aspectratio",
        label: session.fillScreenMode ? "铺满" : "适应",
        active: session.fillScreenMode,
        help: "切换适应比例 / 铺满屏幕 (⌘0)"
      ) {
        session.fillScreenMode.toggle()
      }

      if session.activeAppId == "live-desktop" {
        dockButton(
          icon: "cursorarrow",
          label: session.hideLocalCursorInLiveDesktop ? "远端光标" : "0ms 光标",
          active: !session.hideLocalCursorInLiveDesktop,
          accent: KagamiTheme.overlayLive,
          help: "默认使用 0ms 本地 120Hz 硬件光标；若连接旧版主机可切换隐藏本地光标"
        ) {
          session.hideLocalCursorInLiveDesktop.toggle()
        }
      }

      dockButton(
        icon: "rectangle.on.rectangle.angled",
        label: session.telemetry.st444Active ? "4:4:4" : "清晰",
        active: session.losslessRefinementEnabled,
        accent: KagamiTheme.overlayAccent,
        help: "切换 ST-444 选择性 4:4:4 色度融合与 VA-API 32 区硬件 ROI 文字锐化"
      ) {
        session.toggleLosslessRefinement()
      }

      dockButton(
        icon: session.audioMuted ? "speaker.slash" : "speaker.wave.2",
        label: nil,
        active: !session.audioMuted && session.telemetry.audioEnabled,
        help: session.audioMuted ? "取消静音" : "静音远端音频"
      ) {
        session.audioMuted.toggle()
      }

      dockButton(
        icon: "scope",
        label: session.fpsPointerLock ? "锁鼠中" : nil,
        active: session.fpsPointerLock,
        accent: KagamiTheme.overlayWarn,
        help: "切换 FPS 相对锁鼠 (⌃⌘G)"
      ) {
        session.fpsPointerLock.toggle()
      }

      dockButton(
        icon: "arrow.clockwise",
        label: nil,
        active: false,
        help: "刷新画面关键帧 (⌥⌘R)"
      ) {
        session.requestKeyframe(reason: "dock_refresh")
      }

      divider

      dockButton(
        icon: session.showHud ? "pin.fill" : "pin",
        label: nil,
        active: session.showHud,
        help: session.showHud ? "取消常驻控制栏 (⌃⌘I)" : "常驻控制栏 (⌃⌘I)"
      ) {
        session.showHud.toggle()
      }

      Button {
        onDisconnect()
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 10, weight: .semibold))
          .foregroundStyle(KagamiTheme.overlayTextSecondary)
          .frame(width: 22, height: 22)
          .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
      }
      .buttonStyle(.plain)
      .help("返回控制台（保持远端后台运行）")
    }
    .padding(.horizontal, 11)
    .padding(.vertical, 6)
    .background(
      ZStack {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .fill(.ultraThinMaterial)
        RoundedRectangle(cornerRadius: 10, style: .continuous)
          .fill(KagamiTheme.overlaySurface)
      }
    )
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .strokeBorder(KagamiTheme.overlayBorder, lineWidth: 1)
    )
    .shadow(color: .black.opacity(0.42), radius: 14, y: 5)
    .preferredColorScheme(.dark)
  }

  private func dockButton(
    icon: String,
    label: String?,
    active: Bool,
    accent: Color = KagamiTheme.overlayTextPrimary,
    help: String,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 4) {
        Image(systemName: icon)
          .font(.system(size: 10.5, weight: .medium))
        if let label {
          Text(label)
            .font(.system(size: 10.5, weight: .medium))
        }
      }
      .foregroundStyle(active ? accent : KagamiTheme.overlayTextSecondary)
      .padding(.horizontal, label == nil ? 6 : 8)
      .padding(.vertical, 4)
      .background(
        active ? Color.white.opacity(0.14) : Color.white.opacity(0.05),
        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
      )
    }
    .buttonStyle(.plain)
    .help(help)
  }

  private var divider: some View {
    Rectangle()
      .fill(Color.white.opacity(0.14))
      .frame(width: 1, height: 13)
  }
}

/// Compact non-interactive telemetry overlay shown during FPS pointer lock (`⌘G`)
/// when the user enables the status HUD (`⌘I` / `⌃⌘I`). Never intercepts mouse or keyboard input.
struct CompactTelemetryHudView: View {
  @ObservedObject var session: KagamiSession

  private var rttColor: Color {
    let rtt = session.telemetry.rttMs
    if rtt <= 0 { return KagamiTheme.overlayTextSecondary }
    if rtt < 15 { return KagamiTheme.overlayLive }
    if rtt < 45 { return KagamiTheme.overlayWarn }
    return Color(red: 0.95, green: 0.42, blue: 0.36)
  }

  var body: some View {
    HStack(spacing: 8) {
      HStack(spacing: 5) {
        Circle()
          .fill(session.isConnected ? rttColor : KagamiTheme.overlayWarn)
          .frame(width: 6, height: 6)
        Text(session.telemetry.activeMode)
          .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
          .foregroundStyle(KagamiTheme.overlayTextPrimary)
      }

      sep
      metric(String(format: "%.0f fps", session.telemetry.fps))
      sep
      metric(String(format: "%.1f ms", session.telemetry.rttMs))
      sep
      metric(String(format: "%.1f Mbps", session.telemetry.bitrateMbps))

      if session.telemetry.gccTargetKbps > 0 {
        sep
        metric(String(format: "GCC %.1fM", Double(session.telemetry.gccTargetKbps) / 1000.0))
      }

      sep
      metric(String(format: "Enc %.1fms", session.telemetry.hostEncodeMs))

      sep
      metric(String(format: "Dec %.1fms", session.telemetry.clientDecodeMs))

      if session.telemetry.vsyncWaitMs > 0.01 {
        sep
        metric(
          String(
            format: "VSync %.1fms@%.0fHz",
            session.telemetry.vsyncWaitMs,
            session.telemetry.displayHz
          )
        )
      }

      if session.telemetry.st444Active {
        sep
        Text("ST-444")
          .font(.system(size: 10, weight: .semibold, design: .monospaced))
          .foregroundStyle(KagamiTheme.overlayAccent)
      }

      if session.fpsPointerLock {
        sep
        Text("锁鼠")
          .font(.system(size: 10, weight: .semibold))
          .foregroundStyle(KagamiTheme.overlayWarn)
      }
    }
    .padding(.horizontal, 11)
    .padding(.vertical, 5)
    .background(
      ZStack {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(.ultraThinMaterial)
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(KagamiTheme.overlaySurface)
      }
    )
    .overlay(
      RoundedRectangle(cornerRadius: 8, style: .continuous)
        .strokeBorder(KagamiTheme.overlayBorder, lineWidth: 1)
    )
    .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
    .preferredColorScheme(.dark)
  }

  private func metric(_ text: String) -> some View {
    Text(text)
      .font(.system(size: 11, weight: .medium))
      .monospacedDigit()
      .foregroundStyle(KagamiTheme.overlayTextPrimary)
  }

  private var sep: some View {
    Rectangle()
      .fill(Color.white.opacity(0.14))
      .frame(width: 1, height: 10)
  }
}
