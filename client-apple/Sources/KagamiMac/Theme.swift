// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import AppKit
import SwiftUI

/// Adaptive "Clear Glass & Cool Indigo (澄澈水镜)" palette that tracks macOS Light & Dark Mode
/// natively with zero warm beige tint and zero neon gradients.
enum KagamiTheme {
  private static func adaptive(light: NSColor, dark: NSColor) -> Color {
    Color(
      nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
      }
    )
  }

  private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> NSColor {
    NSColor(srgbRed: r / 255.0, green: g / 255.0, blue: b / 255.0, alpha: a)
  }

  // MARK: - Adaptive Console Glass Surfaces (Light: Clear Morning / Dark: Midnight Indigo)

  static let canvas = adaptive(
    light: rgb(244, 248, 251),
    dark: rgb(12, 19, 30)
  )
  static let sidebarWash = adaptive(
    light: rgb(230, 239, 247, 0.48),
    dark: rgb(15, 25, 40, 0.56)
  )
  static let surface = adaptive(
    light: rgb(255, 255, 255),
    dark: rgb(19, 30, 46)
  )
  static let surfaceHover = adaptive(
    light: rgb(247, 251, 254),
    dark: rgb(25, 39, 59)
  )
  static let chipFill = adaptive(
    light: rgb(234, 241, 247),
    dark: rgb(27, 42, 64)
  )
  static let iconWell = adaptive(
    light: rgb(235, 243, 250),
    dark: rgb(22, 36, 56)
  )
  static let selectionFill = adaptive(
    light: rgb(2, 132, 199, 0.10),
    dark: rgb(56, 189, 248, 0.16)
  )
  static let hoverPill = adaptive(
    light: rgb(15, 29, 50, 0.06),
    dark: rgb(255, 255, 255, 0.09)
  )
  static let hairline = adaptive(
    light: rgb(214, 226, 238),
    dark: rgb(186, 230, 253, 0.13)
  )
  static let hairlineSubtle = adaptive(
    light: rgb(229, 238, 246),
    dark: rgb(186, 230, 253, 0.07)
  )
  static let cardShadow = adaptive(
    light: rgb(14, 28, 48, 0.06),
    dark: rgb(0, 0, 0, 0.36)
  )

  // MARK: - Adaptive Typography

  static let inkPrimary = adaptive(
    light: rgb(14, 26, 43),
    dark: rgb(239, 246, 252)
  )
  static let inkSecondary = adaptive(
    light: rgb(74, 94, 120),
    dark: rgb(154, 176, 201)
  )
  static let inkMuted = adaptive(
    light: rgb(122, 143, 168),
    dark: rgb(99, 122, 150)
  )

  // MARK: - Optical Accents (Cerulean / Ice-Cyan / Aqua-Teal)

  /// Primary optical accent matching the C1 Dual Glass icon refraction.
  static let accent = adaptive(
    light: rgb(2, 132, 199),
    dark: rgb(56, 189, 248)
  )
  /// Primary CTA button fill (deep midnight indigo in Light Mode; luminous cerulean in Dark Mode).
  static let primaryActionBg = adaptive(
    light: rgb(14, 28, 48),
    dark: rgb(2, 132, 199)
  )
  static let primaryActionText = Color.white
  /// Clear aqua-teal for active/connected status.
  static let live = adaptive(
    light: rgb(13, 148, 136),
    dark: rgb(45, 212, 191)
  )
  /// Amber for connecting / warning notices.
  static let warn = adaptive(
    light: rgb(217, 119, 6),
    dark: rgb(251, 191, 36)
  )
  /// Restrained coral-rose used strictly for destructive Stop actions.
  static let danger = adaptive(
    light: rgb(225, 29, 72),
    dark: rgb(251, 113, 133)
  )

  // MARK: - Smoked Midnight-Indigo Glass (Exclusively for Player Dock & HUD Overlays)

  static let overlaySurface = Color(red: 0.043, green: 0.078, blue: 0.133).opacity(0.80)
  static let overlayBorder = Color(red: 0.729, green: 0.902, blue: 0.992).opacity(0.18)
  static let overlayTextPrimary = Color(red: 0.941, green: 0.973, blue: 1.0)
  static let overlayTextSecondary = Color(red: 0.690, green: 0.780, blue: 0.875)
  static let overlayTextMuted = Color(red: 0.486, green: 0.592, blue: 0.710)
  static let overlayAccent = Color(red: 0.220, green: 0.741, blue: 0.973)
  static let overlayLive = Color(red: 0.176, green: 0.831, blue: 0.749)
  static let overlayWarn = Color(red: 0.984, green: 0.749, blue: 0.141)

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

/// Precision vector twin of the C1 "Dual Optical Glass Panes" macOS app icon.
struct KagamiGlassMark: View {
  var size: CGFloat = 24

  var body: some View {
    ZStack {
      // Deep midnight-indigo anodized squircle base
      RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        .fill(
          LinearGradient(
            colors: [
              Color(red: 0.098, green: 0.180, blue: 0.302),
              Color(red: 0.055, green: 0.106, blue: 0.188),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
          )
        )
        .overlay(
          RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
            .strokeBorder(Color.white.opacity(0.16), lineWidth: max(0.5, size * 0.03))
        )

      // Rear cerulean optical glass pane
      RoundedRectangle(cornerRadius: size * 0.13, style: .continuous)
        .fill(
          LinearGradient(
            colors: [
              Color(red: 0.220, green: 0.741, blue: 0.973),
              Color(red: 0.012, green: 0.455, blue: 0.761),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
          )
        )
        .overlay(
          RoundedRectangle(cornerRadius: size * 0.13, style: .continuous)
            .strokeBorder(Color.white.opacity(0.45), lineWidth: max(0.45, size * 0.025))
        )
        .frame(width: size * 0.44, height: size * 0.48)
        .offset(x: -size * 0.10, y: -size * 0.08)

      // Front frosted glacial glass pane
      RoundedRectangle(cornerRadius: size * 0.13, style: .continuous)
        .fill(
          LinearGradient(
            colors: [
              Color.white.opacity(0.72),
              Color(red: 0.78, green: 0.89, blue: 0.98).opacity(0.36),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
          )
        )
        .overlay(
          RoundedRectangle(cornerRadius: size * 0.13, style: .continuous)
            .strokeBorder(Color.white.opacity(0.75), lineWidth: max(0.5, size * 0.028))
        )
        .frame(width: size * 0.44, height: size * 0.48)
        .offset(x: size * 0.10, y: size * 0.09)
    }
    .frame(width: size, height: size)
  }
}
