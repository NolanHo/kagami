// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import AppKit
import StreamCore
import SwiftUI

struct CliArgs {
  var host: String?
  var port: UInt16 = 48910
  var fingerprint: String?
  var launchAppId: String?
  var codec: String = "hevc"
  var width: UInt16 = 1280
  var height: UInt16 = 720
  var explicitSize: Bool = false
  var resizeTo: (UInt16, UInt16)?
  var scale: Float = 1.0
  var smokeSeconds: Double?
  var dumpFramePath: String?
  var verifyGui: Bool = false

  static func parse() -> CliArgs {
    var out = CliArgs()
    let args = CommandLine.arguments
    var i = 1
    while i < args.count {
      switch args[i] {
      case "--host":
        if i + 1 < args.count {
          out.host = args[i + 1]
          i += 1
        }
      case "--port":
        if i + 1 < args.count, let p = UInt16(args[i + 1]) {
          out.port = p
          i += 1
        }
      case "--fingerprint":
        if i + 1 < args.count {
          out.fingerprint = args[i + 1]
          i += 1
        }
      case "--launch":
        if i + 1 < args.count {
          out.launchAppId = args[i + 1]
          i += 1
        }
      case "--codec":
        if i + 1 < args.count {
          out.codec = args[i + 1]
          i += 1
        }
      case "--width":
        if i + 1 < args.count, let w = UInt16(args[i + 1]) {
          out.width = w
          out.explicitSize = true
          i += 1
        }
      case "--height":
        if i + 1 < args.count, let h = UInt16(args[i + 1]) {
          out.height = h
          out.explicitSize = true
          i += 1
        }
      case "--scale":
        if i + 1 < args.count, let sc = Float(args[i + 1]) {
          out.scale = sc
          i += 1
        }
      case "--resize":
        if i + 1 < args.count {
          let parts = args[i + 1].lowercased().split(separator: "x")
          if parts.count == 2, let rw = UInt16(parts[0]), let rh = UInt16(parts[1]) {
            out.resizeTo = (rw, rh)
          }
          i += 1
        }
      case "--smoke-seconds":
        if i + 1 < args.count, let s = Double(args[i + 1]) {
          out.smokeSeconds = s
          i += 1
        }
      case "--dump-frame":
        if i + 1 < args.count {
          out.dumpFramePath = args[i + 1]
          i += 1
        }
      case "--verify-gui":
        out.verifyGui = true
      default:
        break
      }
      i += 1
    }
    return out
  }
}

enum ResolutionPreset: String, CaseIterable, Identifiable {
  case auto = "应用默认"
  case p720 = "1280×720"
  case p900 = "1600×900"
  case p1080 = "1920×1080"

  var id: String { rawValue }

  var dims: (UInt16, UInt16)? {
    switch self {
    case .auto: return nil
    case .p720: return (1280, 720)
    case .p900: return (1600, 900)
    case .p1080: return (1920, 1080)
    }
  }
}

@main
struct KagamiMacApp: App {
  @StateObject private var session = KagamiSession()
  @StateObject private var hostStore = HostStore()
  private let cli: CliArgs

  init() {
    let parsed = CliArgs.parse()
    if let smoke = parsed.smokeSeconds {
      runHeadlessSmoke(cli: parsed, duration: smoke)
    }
    self.cli = parsed
    NSApplication.shared.setActivationPolicy(.regular)
    NSApplication.shared.activate(ignoringOtherApps: true)
  }

  var body: some Scene {
    Window("Kagami", id: "console") {
      ConsoleView(session: session, hostStore: hostStore, cli: cli)
    }
    .windowStyle(.hiddenTitleBar)
    .defaultSize(width: 920, height: 600)

    Window(session.windowTitle, id: "game-player") {
      GamePlayerWindowView(session: session)
    }
    .defaultSize(width: 1280, height: 748)
    .windowResizability(.contentMinSize)
    .commands {
      CommandMenu("云 App") {
        Button(session.showHud ? "取消常驻控制栏" : "常驻控制栏") {
          session.showHud.toggle()
        }
        .keyboardShortcut("i", modifiers: [.control, .command])

        Button(session.losslessRefinementEnabled ? "关闭无损文字锐化" : "开启无损文字锐化") {
          session.toggleLosslessRefinement()
        }
        .keyboardShortcut("l", modifiers: [.control, .command])

        Button(session.fpsPointerLock ? "退出 FPS 锁鼠" : "开启 FPS 锁鼠") {
          session.fpsPointerLock.toggle()
        }
        .keyboardShortcut("g", modifiers: [.control, .command])

        Button("切换全屏模式") {
          guard let win = KagamiMetalNSView.activeViewForDiag?.window ?? NSApp.keyWindow else {
            return
          }
          var behavior = win.collectionBehavior
          behavior.remove(.fullScreenNone)
          behavior.remove(.fullScreenAuxiliary)
          behavior.insert(.fullScreenPrimary)
          win.collectionBehavior = behavior
          win.toggleFullScreen(nil)
        }
        .keyboardShortcut("f", modifiers: [.control, .command])

        Button(session.fillScreenMode ? "恢复原始比例" : "铺满全屏画面") {
          session.fillScreenMode.toggle()
        }
        .keyboardShortcut("0", modifiers: .command)

        Divider()

        Button("刷新当前画面") {
          session.requestKeyframe(reason: "menu_refresh")
        }
        .keyboardShortcut("r", modifiers: [.option, .command])

        Button("重新连接主机") {
          session.reconnectNow()
        }
        .keyboardShortcut("r", modifiers: [.command, .shift])

        Divider()

        Button("停止远端运行") {
          session.stopRemoteApp()
        }
        .keyboardShortcut("d", modifiers: [.command, .shift])
      }
    }
  }
}
