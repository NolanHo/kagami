// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import AppKit
import SwiftUI

/// Restrained "Washi & Ink (和紙と墨)" palette inspired by Japanese stationery and native macOS craft.
enum KagamiTheme {
  // MARK: - Light Washi Console Surfaces

  static let canvas = Color(red: 0.969, green: 0.965, blue: 0.949)
  static let sidebarWash = Color(red: 0.937, green: 0.929, blue: 0.910)
  static let surface = Color(red: 0.996, green: 0.994, blue: 0.988)
  static let surfaceHover = Color(red: 0.980, green: 0.976, blue: 0.964)
  static let chipFill = Color(red: 0.933, green: 0.925, blue: 0.906)
  static let iconWell = Color(red: 0.945, green: 0.937, blue: 0.918)

  static let hairline = Color(red: 0.875, green: 0.863, blue: 0.839)
  static let hairlineSubtle = Color(red: 0.918, green: 0.910, blue: 0.890)

  // MARK: - Sumi Ink Typography

  static let inkPrimary = Color(red: 0.114, green: 0.110, blue: 0.102)
  static let inkSecondary = Color(red: 0.392, green: 0.380, blue: 0.353)
  static let inkMuted = Color(red: 0.569, green: 0.553, blue: 0.518)

  // MARK: - Restrained Natural Pigments

  /// Traditional vermilion seal accent (朱色 / Shu-iro).
  static let vermilion = Color(red: 0.784, green: 0.243, blue: 0.169)
  /// Kyoto matcha green for live/connected status.
  static let matcha = Color(red: 0.176, green: 0.486, blue: 0.341)
  /// Warm ochre for connecting or warning banners.
  static let ochre = Color(red: 0.718, green: 0.447, blue: 0.125)

  // MARK: - Dark Neutral Glass (Exclusively for Game Player & HUD Overlays)

  static let overlaySurface = Color(red: 0.086, green: 0.086, blue: 0.090).opacity(0.86)
  static let overlayBorder = Color.white.opacity(0.14)
  static let overlayTextPrimary = Color(white: 0.96)
  static let overlayTextSecondary = Color(white: 0.70)
  static let overlayTextMuted = Color(white: 0.50)
  static let overlayLive = Color(red: 0.34, green: 0.82, blue: 0.56)
  static let overlayWarn = Color(red: 0.95, green: 0.72, blue: 0.32)

  static func icon(for category: String) -> String {
    switch category.lowercased() {
    case "all": return "square.grid.2x2"
    case "desktop": return "macwindow"
    case "galgame": return "book.closed"
    case "fps": return "scope"
    case "launcher": return "gamecontroller"
    case "diagnostic": return "waveform.path.ecg"
    default: return "app"
    }
  }

  static func categoryLabel(_ raw: String) -> String {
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
}

/// Native macOS frosted vibrancy backdrop for the sidebar rail.
struct NativeSidebarBackdrop: NSViewRepresentable {
  func makeNSView(context: Context) -> NSVisualEffectView {
    let view = NSVisualEffectView()
    view.material = .sidebar
    view.blendingMode = .behindWindow
    view.state = .active
    return view
  }

  func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Miniature traditional Japanese Hanko seal stamp (`鏡`).
struct KagamiHankoSeal: View {
  var size: CGFloat = 24

  var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: size * 0.18, style: .continuous)
        .fill(KagamiTheme.vermilion)
        .frame(width: size, height: size)
      Text("鏡")
        .font(.system(size: size * 0.56, weight: .bold, design: .serif))
        .foregroundStyle(Color(red: 0.99, green: 0.98, blue: 0.96))
    }
  }
}
