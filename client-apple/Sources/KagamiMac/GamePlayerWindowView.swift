// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import AppKit
import StreamCore
import SwiftUI

struct GamePlayerWindowView: View {
  @ObservedObject var session: KagamiSession
  @State private var fpsBannerText: String?

  var body: some View {
    ZStack(alignment: .topTrailing) {
      MetalVideoRepresentable(session: session)
        .background(Color.black)

      if !session.hasVisibleFrame {
        VStack(spacing: 12) {
          ProgressView()
            .controlSize(.small)
            .tint(KagamiTheme.overlayTextPrimary)
          Text("正在启动 \(session.windowTitle)…")
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(KagamiTheme.overlayTextPrimary)
          let dbg = session.debugStats
          Text(
            "已收 \(dbg.videoReceived) 帧 · 已解码 \(dbg.decodedOk) 帧 · \(session.telemetry.resolution)"
          )
          .font(.system(size: 11, design: .monospaced))
          .foregroundStyle(KagamiTheme.overlayTextSecondary)
          Text("Wine / Steam 首次拉起通常需 2~5 秒；若长时间无画面可点下方刷新")
            .font(.system(size: 11))
            .foregroundStyle(KagamiTheme.overlayTextMuted)
          Button("刷新关键帧") {
            session.requestKeyframe(reason: "user_refresh")
          }
          .buttonStyle(.plain)
          .font(.system(size: 11.5, weight: .medium))
          .foregroundStyle(KagamiTheme.overlayTextPrimary)
          .padding(.horizontal, 13)
          .padding(.vertical, 6)
          .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
          .overlay(
            RoundedRectangle(cornerRadius: 7).strokeBorder(KagamiTheme.overlayBorder, lineWidth: 1)
          )
        }
        .padding(22)
        .background(
          KagamiTheme.overlaySurface,
          in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(KagamiTheme.overlayBorder, lineWidth: 1)
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }

      if session.showHud {
        HudOverlayView(session: session)
          .padding(.top, 12)
          .padding(.trailing, 12)
          .transition(.opacity)
      }

      if let toast = fpsBannerText {
        VStack {
          Text(toast)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(KagamiTheme.overlayTextPrimary)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(
              KagamiTheme.overlaySurface,
              in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(KagamiTheme.overlayBorder, lineWidth: 1)
            )
            .padding(.top, 16)
          Spacer()
        }
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
        .transition(.opacity)
      }
    }
    .frame(minWidth: 640, minHeight: 360)
    .navigationTitle(session.windowTitle)
    .preferredColorScheme(.dark)
    .onChange(of: session.fpsPointerLock) { _, locked in
      withAnimation(.easeInOut(duration: 0.2)) {
        fpsBannerText = locked ? "FPS 锁鼠已开启 — 按 ⌘G 释放光标" : "已释放自由光标"
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
        withAnimation(.easeOut(duration: 0.35)) {
          fpsBannerText = nil
        }
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification))
    { _ in
      // Safety: always release cursor lock if user Cmd-Tabs away!
      if session.fpsPointerLock {
        session.fpsPointerLock = false
      }
    }
    .onAppear {
      if let existing = session.latestPixelBuffer {
        KagamiMetalNSView.activeViewForDiag?.updatePixelBuffer(existing)
      } else {
        KagamiMetalNSView.activeViewForDiag?.clearPixelBuffer()
      }
      KagamiMetalNSView.activeViewForDiag?.forceRedraw()
      if session.isStreaming {
        session.requestKeyframe(reason: "window_appear")
      }
    }
    .onDisappear {
      session.fpsPointerLock = false
      if session.isStreaming {
        session.detachToLibrary()
      }
    }
  }
}
