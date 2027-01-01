// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import AppKit
import StreamCore
import SwiftUI

struct GamePlayerWindowView: View {
  @ObservedObject var session: KagamiSession
  @State private var fpsBannerText: String?
  @State private var isHoveringTopBar = false
  @State private var collapseWorkItem: DispatchWorkItem?

  private var isDockExpanded: Bool {
    if session.fpsPointerLock { return false }
    return session.showHud || isHoveringTopBar
  }

  var body: some View {
    ZStack(alignment: .top) {
      MetalVideoRepresentable(
        session: session,
        isHoveringOverlayControls: isHoveringTopBar
      )
      .background(Color.black)

      // Loading / Stall / Auto-reconnect diagnostic overlay
      if !session.hasVisibleFrame || session.stallMessage != nil || session.isReconnecting {
        VStack(spacing: 12) {
          ProgressView()
            .controlSize(.small)
            .tint(KagamiTheme.overlayTextPrimary)
          Text(
            session.isReconnecting
              ? "正在重新连接 \(session.hostName)…"
              : (!session.hasVisibleFrame ? "正在启动 \(session.windowTitle)…" : "画面传输异常")
          )
          .font(.system(size: 14, weight: .semibold))
          .foregroundStyle(KagamiTheme.overlayTextPrimary)

          if let msg = session.stallMessage {
            Text(msg)
              .font(.system(size: 12))
              .foregroundStyle(KagamiTheme.overlayWarn)
              .multilineTextAlignment(.center)
              .frame(maxWidth: 380)
          }

          let dbg = session.debugStats
          Text(
            "已收 \(dbg.videoReceived) 帧 · 已解码 \(dbg.decodedOk) 帧 · 失败 \(dbg.decodeFailed) · \(session.telemetry.resolution)"
          )
          .font(.system(size: 11.5))
          .monospacedDigit()
          .foregroundStyle(KagamiTheme.overlayTextSecondary)

          HStack(spacing: 10) {
            Button("刷新画面") {
              session.requestKeyframe(reason: "user_refresh")
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(KagamiTheme.overlayTextPrimary)
            .padding(.horizontal, 13)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
            .overlay(
              RoundedRectangle(cornerRadius: 7).strokeBorder(
                KagamiTheme.overlayBorder, lineWidth: 1)
            )

            Button("重新连接") {
              session.reconnectNow()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(KagamiTheme.overlayTextSecondary)
            .padding(.horizontal, 13)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
            .overlay(
              RoundedRectangle(cornerRadius: 7).strokeBorder(
                KagamiTheme.overlayBorder, lineWidth: 1)
            )
          }
        }
        .padding(22)
        .background(
          ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.ultraThinMaterial)
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(KagamiTheme.overlaySurface)
          }
        )
        .overlay(
          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(KagamiTheme.overlayBorder, lineWidth: 1)
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }

      // Top-center floating control dock when cursor is free;
      // when FPS pointer lock (G) is active, keep HUD status (I) completely independent as a
      // non-interactive click-through telemetry bar in the top-right corner!
      if session.fpsPointerLock {
        if session.showHud {
          HStack {
            Spacer()
            CompactTelemetryHudView(session: session)
          }
          .padding(.top, 12)
          .padding(.trailing, 14)
          .allowsHitTesting(false)
          .transition(.opacity)
        }
      } else {
        VStack(spacing: 0) {
          if isDockExpanded {
            HudOverlayView(
              session: session,
              onToggleFullScreen: togglePlayerFullScreen,
              onDisconnect: {
                captureLivePreview()
                session.detachToLibrary()
              }
            )
            .padding(.top, 10)
            .transition(.move(edge: .top).combined(with: .opacity))
          } else {
            Capsule()
              .fill(Color.white.opacity(0.34))
              .frame(width: 44, height: 4)
              .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
              .padding(.top, 6)
              .padding(.horizontal, 90)
              .padding(.bottom, 12)
              .contentShape(Rectangle())
          }
        }
        .onHover { hovering in
          collapseWorkItem?.cancel()
          if hovering {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.86)) {
              isHoveringTopBar = true
            }
          } else {
            let item = DispatchWorkItem {
              withAnimation(.easeOut(duration: 0.18)) {
                isHoveringTopBar = false
              }
            }
            collapseWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
          }
        }
      }

      if let toast = fpsBannerText {
        VStack {
          Text(toast)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(KagamiTheme.overlayTextPrimary)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(
              ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(
                  KagamiTheme.overlaySurface
                )
              }
            )
            .overlay(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(KagamiTheme.overlayBorder, lineWidth: 1)
            )
            .padding(.top, 52)
          Spacer()
        }
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
        .transition(.opacity)
      }
    }
    .frame(minWidth: 640, maxWidth: .infinity, minHeight: 360, maxHeight: .infinity)
    .navigationTitle(session.windowTitle)
    .preferredColorScheme(.dark)
    .onChange(of: session.hasVisibleFrame) { _, visible in
      if visible {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
          captureLivePreview()
        }
      }
    }
    .onChange(of: session.fpsPointerLock) { _, locked in
      withAnimation(.easeInOut(duration: 0.2)) {
        fpsBannerText = locked ? "FPS 锁鼠已开启 — 按 ⌃⌘G 释放光标" : "已释放自由光标"
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
        withAnimation(.easeOut(duration: 0.35)) {
          fpsBannerText = nil
        }
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification))
    { _ in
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
      collapseWorkItem?.cancel()
      captureLivePreview()
      session.fpsPointerLock = false
      if session.isStreaming {
        session.detachToLibrary()
      }
    }
  }

  private func togglePlayerFullScreen() {
    guard let win = KagamiMetalNSView.activeViewForDiag?.window ?? NSApp.keyWindow else { return }
    var behavior = win.collectionBehavior
    behavior.remove(.fullScreenNone)
    behavior.remove(.fullScreenAuxiliary)
    behavior.insert(.fullScreenPrimary)
    win.collectionBehavior = behavior
    win.toggleFullScreen(nil)
  }

  private func captureLivePreview() {
    guard let pb = session.latestPixelBuffer,
      let appId = session.activeAppId
    else {
      return
    }
    let host = session.connectedHostAddress
    DispatchQueue.global(qos: .utility).async {
      PreviewStore.shared.saveSnapshot(from: pb, host: host, appId: appId)
    }
  }
}
