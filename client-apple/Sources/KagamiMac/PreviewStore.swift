// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import AppKit
import CoreGraphics
import CoreVideo
import Foundation

/// Caches miniature JPEG thumbnails of remote desktops and apps so the Console displays
/// real live visual previews (similar to Windows App / Apple Screen Sharing).
final class PreviewStore: ObservableObject {
  static let shared = PreviewStore()

  @Published private(set) var thumbnails: [String: NSImage] = [:]

  private let cacheDir: URL

  private init() {
    let base =
      FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSTemporaryDirectory())
    self.cacheDir = base.appendingPathComponent("Kagami/previews", isDirectory: true)
    try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    loadCachedThumbnails()
  }

  func thumbnail(host: String, appId: String) -> NSImage? {
    thumbnails[cacheKey(host: host, appId: appId)]
  }

  func saveSnapshot(from pixelBuffer: CVPixelBuffer, host: String, appId: String) {
    guard !host.isEmpty, !appId.isEmpty else { return }
    let key = cacheKey(host: host, appId: appId)
    let fileURL = cacheDir.appendingPathComponent("\(key).jpg")

    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

    guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
    let srcW = CVPixelBufferGetWidth(pixelBuffer)
    let srcH = CVPixelBufferGetHeight(pixelBuffer)
    let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
    guard srcW > 0, srcH > 0 else { return }

    let data = Data(bytes: base, count: bpr * srcH)
    guard let provider = CGDataProvider(data: data as CFData),
      let cgImage = CGImage(
        width: srcW,
        height: srcH,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: bpr,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(
          rawValue: CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.noneSkipFirst.rawValue
        ),
        provider: provider,
        decode: nil,
        shouldInterpolate: true,
        intent: .defaultIntent
      )
    else {
      return
    }

    // Scale down to a crisp 640px-wide thumbnail for instant UI rendering and tiny disk footprint.
    let targetW = min(640, srcW)
    let targetH = max(1, Int(Double(srcH) * Double(targetW) / Double(srcW)))
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: targetW,
      pixelsHigh: targetH,
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: true,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bytesPerRow: 0,
      bitsPerPixel: 0
    )
    guard let rep else { return }

    NSGraphicsContext.saveGraphicsState()
    if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
      NSGraphicsContext.current = ctx
      ctx.imageInterpolation = .high
      ctx.cgContext.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
    }
    NSGraphicsContext.restoreGraphicsState()

    guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82]) else {
      return
    }
    try? jpeg.write(to: fileURL, options: .atomic)

    if let img = NSImage(data: jpeg) {
      DispatchQueue.main.async {
        self.thumbnails[key] = img
      }
    }
  }

  private func loadCachedThumbnails() {
    guard
      let entries = try? FileManager.default.contentsOfDirectory(
        at: cacheDir,
        includingPropertiesForKeys: nil
      )
    else {
      return
    }
    var loaded: [String: NSImage] = [:]
    for url in entries where url.pathExtension.lowercased() == "jpg" {
      let key = url.deletingPathExtension().lastPathComponent
      if let img = NSImage(contentsOf: url) {
        loaded[key] = img
      }
    }
    self.thumbnails = loaded
  }

  private func cacheKey(host: String, appId: String) -> String {
    let safeHost = host.replacingOccurrences(
      of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
    let safeApp = appId.replacingOccurrences(
      of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
    return "\(safeHost)__\(safeApp)"
  }
}
