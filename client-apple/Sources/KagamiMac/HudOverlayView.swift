// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import AppKit
import StreamCore
import SwiftUI

struct HudOverlayView: View {
  @ObservedObject var session: KagamiSession

  private var modeColor: Color {
    if session.telemetry.isLosslessActive {
      return KagamiTheme.overlayLive
    }
    return KagamiTheme.overlayTextPrimary
  }

  var body: some View {
    HStack(spacing: 10) {
      HStack(spacing: 5) {
        Circle()
          .fill(session.isConnected ? KagamiTheme.overlayLive : KagamiTheme.overlayWarn)
          .frame(width: 6, height: 6)
        Text(session.telemetry.activeMode)
          .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
          .foregroundStyle(modeColor)
      }

      divider
      metric(String(format: "%.0f fps", session.telemetry.fps))
      divider
      metric(String(format: "%.1f Mbps", session.telemetry.bitrateMbps))
      if session.telemetry.gccTargetKbps > 0 {
        divider
        metric(String(format: "GCC %.1fM", Double(session.telemetry.gccTargetKbps) / 1000.0))
      }
      divider
      metric(String(format: "RTT %.1fms", session.telemetry.rttMs))
      divider
      metric(String(format: "Dec %.1fms", session.telemetry.clientDecodeMs))

      if session.telemetry.audioEnabled {
        divider
        Image(systemName: "speaker.wave.2")
          .font(.system(size: 10))
          .foregroundStyle(KagamiTheme.overlayTextSecondary)
      }

      divider

      Button {
        session.toggleLosslessRefinement()
      } label: {
        Text(session.losslessRefinementEnabled ? "无损 ON" : "无损 OFF")
          .font(.system(size: 10, weight: .medium))
          .foregroundStyle(
            session.losslessRefinementEnabled
              ? KagamiTheme.overlayLive : KagamiTheme.overlayTextMuted
          )
          .padding(.horizontal, 7)
          .padding(.vertical, 3)
          .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
      }
      .buttonStyle(.plain)
      .help("切换静止无损文字锐化 (⌘L)")

      Button {
        session.fpsPointerLock.toggle()
      } label: {
        Text(session.fpsPointerLock ? "锁鼠" : "自由光标")
          .font(.system(size: 10, weight: .medium))
          .foregroundStyle(
            session.fpsPointerLock ? KagamiTheme.overlayWarn : KagamiTheme.overlayTextSecondary
          )
          .padding(.horizontal, 7)
          .padding(.vertical, 3)
          .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
      }
      .buttonStyle(.plain)
      .help("切换 FPS 相对鼠标锁定 (⌘G)")

      Button {
        session.fillScreenMode.toggle()
      } label: {
        Text(session.fillScreenMode ? "铺满" : "适应")
          .font(.system(size: 10, weight: .medium))
          .foregroundStyle(
            session.fillScreenMode ? KagamiTheme.overlayTextPrimary : KagamiTheme.overlayTextMuted
          )
          .padding(.horizontal, 7)
          .padding(.vertical, 3)
          .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
      }
      .buttonStyle(.plain)
      .help("切换适应比例 / 铺满屏幕 (⌘0)")

      Button {
        NSApp.keyWindow?.toggleFullScreen(nil)
      } label: {
        Image(systemName: "arrow.up.left.and.arrow.down.right")
          .font(.system(size: 10, weight: .medium))
          .foregroundStyle(KagamiTheme.overlayTextSecondary)
          .padding(.horizontal, 5)
          .padding(.vertical, 3)
      }
      .buttonStyle(.plain)
      .help("切换全屏模式 (⌘F / ⌃⌘F)")

      Button {
        session.showHud = false
      } label: {
        Image(systemName: "xmark")
          .font(.system(size: 9.5, weight: .semibold))
          .foregroundStyle(KagamiTheme.overlayTextMuted)
          .padding(3)
      }
      .buttonStyle(.plain)
      .help("隐藏指示条 (⌘I)")
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 6)
    .background(
      KagamiTheme.overlaySurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 9, style: .continuous)
        .strokeBorder(KagamiTheme.overlayBorder, lineWidth: 1)
    )
    .shadow(color: .black.opacity(0.35), radius: 10, y: 3)
    .preferredColorScheme(.dark)
  }

  private func metric(_ text: String) -> some View {
    Text(text)
      .font(.system(size: 10.5, weight: .medium, design: .monospaced))
      .foregroundStyle(KagamiTheme.overlayTextPrimary)
  }

  private var divider: some View {
    Rectangle()
      .fill(Color.white.opacity(0.14))
      .frame(width: 1, height: 10)
  }
}
