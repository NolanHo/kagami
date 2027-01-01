// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import AppKit
import CoreVideo
import StreamCore

/// Manages native macOS floating `NSWindow` instances for Kagami Rootless Multi-Window
/// Cloud App projection (`xdg_toplevel` atlas-cropped zero-copy Metal views).
///
/// Instead of encoding N separate video streams, the embedded Linux compositor packs
/// all active `xdg_toplevel` surfaces onto a single zero-copy DMA-BUF canvas and sends
/// lightweight `WindowOpened` / `WindowUpdated` / `WindowClosed` geometry descriptors.
/// Each native macOS `NSWindow` renders its own UV-cropped sub-rect from the shared
/// `CVPixelBuffer` Metal texture with zero extra decode or VRAM overhead.
@MainActor
public final class RootlessWindowManager: NSObject, NSWindowDelegate {
  private struct Entry {
    let window: NSWindow
    let metalView: KagamiMetalNSView
    var descriptor: RootlessWindowDescriptor
  }

  private weak var session: KagamiSession?
  private var entries: [UInt32: Entry] = [:]
  private var canvasSize: CGSize = CGSize(width: 1920, height: 1080)

  public init(session: KagamiSession) {
    self.session = session
    super.init()
  }

  public func updateCanvasSize(width: Int, height: Int) {
    guard width > 0, height > 0 else { return }
    canvasSize = CGSize(width: CGFloat(width), height: CGFloat(height))
    for id in entries.keys {
      applyUvCrop(for: id)
    }
  }

  public func handleOpened(_ desc: RootlessWindowDescriptor) {
    if entries[desc.windowId] != nil {
      handleUpdated(desc)
      return
    }
    let metalView = KagamiMetalNSView()
    metalView.isDesktopSession = true
    let w = max(CGFloat(desc.width), 320)
    let h = max(CGFloat(desc.height), 200)
    let win = NSWindow(
      contentRect: NSRect(x: 160, y: 160, width: w, height: h),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    win.title = desc.title.isEmpty ? desc.appId : desc.title
    win.contentView = metalView
    win.delegate = self
    win.isReleasedWhenClosed = false
    win.hasShadow = true

    let winId = desc.windowId
    metalView.onInput = { [weak self] pkt in
      self?.routeRootlessInput(windowId: winId, packet: pkt)
    }
    metalView.onWindowResized = { [weak self] physSize, _ in
      guard let self, let session = self.session else { return }
      let rw = UInt16(min(3840, max(240, Int(physSize.width.rounded()))))
      let rh = UInt16(min(2160, max(160, Int(physSize.height.rounded()))))
      session.resizeRootlessWindow(windowId: winId, width: rw, height: rh)
    }

    entries[winId] = Entry(window: win, metalView: metalView, descriptor: desc)
    applyUvCrop(for: winId)
    if let pb = session?.latestPixelBuffer {
      metalView.updatePixelBuffer(pb)
    }
    win.makeKeyAndOrderFront(nil)
  }

  public func handleUpdated(_ desc: RootlessWindowDescriptor) {
    guard var entry = entries[desc.windowId] else {
      handleOpened(desc)
      return
    }
    entry.descriptor = desc
    if !desc.title.isEmpty {
      entry.window.title = desc.title
    }
    entries[desc.windowId] = entry
    applyUvCrop(for: desc.windowId)
  }

  public func handleClosed(windowId: UInt32) {
    guard let entry = entries.removeValue(forKey: windowId) else { return }
    entry.window.delegate = nil
    entry.window.close()
  }

  public func broadcastPixelBuffer(_ pb: CVPixelBuffer) {
    let w = CVPixelBufferGetWidth(pb)
    let h = CVPixelBufferGetHeight(pb)
    if w > 0 && h > 0 && (Int(canvasSize.width) != w || Int(canvasSize.height) != h) {
      updateCanvasSize(width: w, height: h)
    }
    for entry in entries.values {
      entry.metalView.updatePixelBuffer(pb)
    }
  }

  public func closeAll() {
    let allIds = Array(entries.keys)
    for id in allIds {
      handleClosed(windowId: id)
    }
  }

  private func applyUvCrop(for windowId: UInt32) {
    guard let entry = entries[windowId], canvasSize.width > 0, canvasSize.height > 0 else {
      return
    }
    let d = entry.descriptor
    let u0 = Float(max(0, d.x)) / Float(canvasSize.width)
    let v0 = Float(max(0, d.y)) / Float(canvasSize.height)
    let uw = Float(max(1, Int(d.width))) / Float(canvasSize.width)
    let vh = Float(max(1, Int(d.height))) / Float(canvasSize.height)
    entry.metalView.uvOrigin = SIMD2<Float>(u0, v0)
    entry.metalView.uvSize = SIMD2<Float>(min(1.0 - u0, uw), min(1.0 - v0, vh))
  }

  private func routeRootlessInput(windowId: UInt32, packet: InputPacket) {
    guard let entry = entries[windowId], let session else { return }
    let d = entry.descriptor
    let cw = max(Float(canvasSize.width), 1.0)
    let ch = max(Float(canvasSize.height), 1.0)

    switch packet {
    case .mouseMove(let lx, let ly):
      let gx = (Float(d.x) + lx * Float(d.width)) / cw
      let gy = (Float(d.y) + ly * Float(d.height)) / ch
      session.sendInput(.mouseMove(xNorm: gx, yNorm: gy))
    case .mouseButton(let btn, let pressed, let lx, let ly):
      if lx >= 0 && ly >= 0 {
        let gx = (Float(d.x) + lx * Float(d.width)) / cw
        let gy = (Float(d.y) + ly * Float(d.height)) / ch
        session.sendInput(.mouseButton(button: btn, pressed: pressed, xNorm: gx, yNorm: gy))
      } else {
        session.sendInput(packet)
      }
    default:
      session.sendInput(packet)
    }
  }

  // MARK: - NSWindowDelegate

  public func windowDidBecomeKey(_ notification: Notification) {
    guard let win = notification.object as? NSWindow,
      let id = entries.first(where: { $0.value.window === win })?.key
    else {
      return
    }
    session?.focusRootlessWindow(windowId: id)
  }

  public func windowShouldClose(_ sender: NSWindow) -> Bool {
    if let id = entries.first(where: { $0.value.window === sender })?.key {
      session?.closeRootlessWindow(windowId: id)
    }
    return false  // Host closes window cleanly via WindowClosed event once app acknowledges
  }
}
