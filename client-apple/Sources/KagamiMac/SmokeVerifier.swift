// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import AppKit
import CoreVideo
import ImageIO
import StreamCore
import SwiftUI
import UniformTypeIdentifiers

private struct PixelStats {
  var meanLuma: Double = 0
  var nonBlackPct: Double = 0
  var maxChannel: UInt8 = 0
}

private func analyzeBGRAPixelBuffer(_ pb: CVPixelBuffer) -> PixelStats {
  CVPixelBufferLockBaseAddress(pb, .readOnly)
  defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
  guard let base = CVPixelBufferGetBaseAddress(pb) else { return PixelStats() }
  let w = CVPixelBufferGetWidth(pb)
  let h = CVPixelBufferGetHeight(pb)
  let stride = CVPixelBufferGetBytesPerRow(pb)
  let ptr = base.assumingMemoryBound(to: UInt8.self)

  let step = 8
  var sampled = 0
  var nonBlack = 0
  var lumaSum: Double = 0
  var maxCh: UInt8 = 0
  var y = 0
  while y < h {
    let row = ptr + y * stride
    var x = 0
    while x < w {
      let b = row[x * 4]
      let g = row[x * 4 + 1]
      let r = row[x * 4 + 2]
      let hi = max(r, max(g, b))
      if hi > maxCh { maxCh = hi }
      if hi > 14 { nonBlack += 1 }
      lumaSum += 0.299 * Double(r) + 0.587 * Double(g) + 0.114 * Double(b)
      sampled += 1
      x += step
    }
    y += step
  }
  guard sampled > 0 else { return PixelStats() }
  return PixelStats(
    meanLuma: lumaSum / Double(sampled),
    nonBlackPct: Double(nonBlack) * 100.0 / Double(sampled),
    maxChannel: maxCh
  )
}

private func saveBGRAPixelBufferPNG(_ pb: CVPixelBuffer, to path: String) -> Bool {
  CVPixelBufferLockBaseAddress(pb, .readOnly)
  defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
  guard let base = CVPixelBufferGetBaseAddress(pb) else { return false }
  let w = CVPixelBufferGetWidth(pb)
  let h = CVPixelBufferGetHeight(pb)
  let stride = CVPixelBufferGetBytesPerRow(pb)
  let data = Data(bytes: base, count: stride * h)
  guard let provider = CGDataProvider(data: data as CFData) else { return false }
  let bitmapInfo = CGBitmapInfo(
    rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
  guard
    let cgImg = CGImage(
      width: w,
      height: h,
      bitsPerComponent: 8,
      bitsPerPixel: 32,
      bytesPerRow: stride,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: bitmapInfo,
      provider: provider,
      decode: nil,
      shouldInterpolate: false,
      intent: .defaultIntent
    )
  else { return false }
  let url = URL(fileURLWithPath: path)
  guard
    let dest = CGImageDestinationCreateWithURL(
      url as CFURL, UTType.png.identifier as CFString, 1, nil)
  else {
    return false
  }
  CGImageDestinationAddImage(dest, cgImg, nil)
  return CGImageDestinationFinalize(dest)
}

/// Automated end-to-end verification mode:
/// `--host 192.168.5.11 --launch l4d2 --codec hevc --smoke-seconds 18 --dump-frame /tmp/kagami_l4d2.png`
/// Supports comma-separated multi-session switching on the SAME QUIC connection:
/// `--launch amatsutsumi,l4d2 --smoke-seconds 16`
func runHeadlessSmoke(cli: CliArgs, duration: Double) -> Never {
  let host = cli.host ?? "127.0.0.1"
  let targets = (cli.launchAppId ?? "test").split(separator: ",").map(String.init)
  let cfg = ConnectionConfig(
    host: host,
    port: cli.port,
    expectedFingerprint: cli.fingerprint,
    allowInsecure: cli.fingerprint == nil,
    clientName: "kagami-macos-smoke"
  )
  let session = KagamiSession(enableAudioPlayback: true)
  if cli.verifyGui {
    NSApplication.shared.setActivationPolicy(.accessory)
  }
  var guiWindow: NSWindow?
  let lock = NSLock()
  var decodedFrames = 0
  var nonBlackFrames = 0
  var lastStats = PixelStats()
  var peakStats = PixelStats()
  var lastPB: CVPixelBuffer?
  var firstNonBlackSec: Double?
  var stepStart = Date()

  let attachSmokeObserver = {
    let prevCallback = session.onDecodedPixelBuffer
    session.onDecodedPixelBuffer = { pb in
      prevCallback?(pb)
      lock.lock()
      decodedFrames += 1
      let idx = decodedFrames
      lastPB = pb
      let shouldSample = (idx <= 5) || (idx % 10 == 0)
      lock.unlock()

      if shouldSample {
        let st = analyzeBGRAPixelBuffer(pb)
        lock.lock()
        lastStats = st
        if st.nonBlackPct >= 1.0 {
          nonBlackFrames += 1
          if firstNonBlackSec == nil {
            firstNonBlackSec = Date().timeIntervalSince(stepStart)
          }
        }
        if st.nonBlackPct > peakStats.nonBlackPct {
          peakStats = st
        }
        lock.unlock()
      }
    }
  }
  attachSmokeObserver()

  print(
    "[smoke] Connecting to \(host):\(cli.port) -> targets=\(targets) (\(cli.codec)) verifyGui=\(cli.verifyGui)..."
  )
  session.connect(config: cfg)

  let connDeadline = Date().addingTimeInterval(8.0)
  while Date() < connDeadline && (!session.isConnected || session.apps.isEmpty) {
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
  }
  guard session.isConnected else {
    print("[smoke] FAILED: could not connect to \(host):\(cli.port)")
    exit(1)
  }
  let appIds = session.apps.map(\.id).joined(separator: ",")
  print(
    "[smoke] Catalog received from \(session.hostName) (headless=\(session.headlessCapable)): [\(appIds)]"
  )

  var allPassed = true
  for (idx, targetApp) in targets.enumerated() {
    let isLast = (idx == targets.count - 1)
    let stepDur = isLast ? duration : min(duration, 5.0)
    let appSpec = session.apps.first { $0.id == targetApp }
    let reqW = cli.explicitSize ? cli.width : (appSpec?.defaultWidth ?? cli.width)
    let reqH = cli.explicitSize ? cli.height : (appSpec?.defaultHeight ?? cli.height)

    lock.lock()
    decodedFrames = 0
    nonBlackFrames = 0
    lastStats = PixelStats()
    peakStats = PixelStats()
    lastPB = nil
    firstNonBlackSec = nil
    stepStart = Date()
    lock.unlock()
    session.resetDebugStats()

    print(
      "[smoke] Step \(idx + 1)/\(targets.count): launching '\(targetApp)' (\(reqW)×\(reqH)@\(cli.scale)x \(cli.codec)) for \(stepDur)s..."
    )
    session.launchAppById(
      targetApp, width: reqW, height: reqH, codec: cli.codec, audio: true, scale: cli.scale)

    var openedGuiForStep = false
    var sentLiveResize = false
    let resizeTriggerAt = Date().addingTimeInterval(min(2.2, stepDur * 0.4))
    let deadline = Date().addingTimeInterval(stepDur)
    while Date() < deadline {
      RunLoop.main.run(until: Date().addingTimeInterval(0.08))
      if isLast, let (rw, rh) = cli.resizeTo, !sentLiveResize, session.isStreaming,
        Date() >= resizeTriggerAt
      {
        sentLiveResize = true
        print("[smoke] Sending live ResizeSession -> \(rw)×\(rh)@\(cli.scale)x")
        session.resizeRemoteSession(width: rw, height: rh, scale: cli.scale)
      }
      // Mirror real GUI: open GamePlayerWindowView AFTER SessionStarted flips isStreaming=true!
      if cli.verifyGui && !openedGuiForStep && session.isStreaming {
        openedGuiForStep = true
        let hosting = NSHostingView(rootView: GamePlayerWindowView(session: session))
        let win = NSWindow(
          contentRect: NSRect(x: -2400, y: -2400, width: 1280, height: 720),
          styleMask: [.titled, .closable, .resizable],
          backing: .buffered,
          defer: false
        )
        win.contentView = hosting
        win.orderBack(nil)
        win.displayIfNeeded()
        guiWindow = win
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        if let v = KagamiMetalNSView.activeViewForDiag {
          v.diagReadbackEnabled = true
          if isLast, let path = cli.dumpFramePath {
            v.diagDumpRenderedPngPath = path
          }
        }
        attachSmokeObserver()
      }
    }

    lock.lock()
    let total = decodedFrames
    let finalPB = lastPB
    let peak = peakStats
    let _ = nonBlackFrames
    let firstVis = firstNonBlackSec
    lock.unlock()

    let finalStats = finalPB.map { analyzeBGRAPixelBuffer($0) } ?? lastStats
    var dumped = "none"
    if isLast, let path = cli.dumpFramePath {
      if cli.verifyGui, FileManager.default.fileExists(atPath: path) {
        dumped = path
      } else if let pb = finalPB {
        dumped = saveBGRAPixelBufferPNG(pb, to: path) ? path : "save_failed"
      }
    }

    var guiDiag = ""
    var metalOk = true
    if cli.verifyGui {
      if let v = KagamiMetalNSView.activeViewForDiag {
        guiDiag = String(
          format:
            " metal(upd=%d draw=%d nilDrw=%d texOk=%d texSt=%d gpuNonBlack=%.1f%% gpuLuma=%.1f bounds=%.0fx%.0f)",
          v.diagUpdateCount,
          v.diagDrawCount,
          v.diagDrawableNilCount,
          v.diagTexOkCount,
          v.diagLastTexStatus,
          v.diagLastRenderedNonBlackPct,
          v.diagLastRenderedLuma,
          v.bounds.width,
          v.bounds.height
        )
        if v.diagDrawCount == 0 || v.diagTexOkCount == 0 || v.diagLastRenderedNonBlackPct < 1.0 {
          metalOk = false
        }
      } else {
        guiDiag = " metal(NO_VIEW)"
        metalOk = false
      }
    }

    let t = session.telemetry
    let dbg = session.debugStats
    let firstVisStr = firstVis.map { String(format: "%.1fs", $0) } ?? "never"
    let visualStatus = (finalStats.nonBlackPct >= 1.0 && metalOk) ? "VISIBLE" : "BLACK_SCREEN"
    print(
      String(
        format:
          "[smoke] STEP %d (%@) visual=%@ streaming=%@ decoded=%d rx=%llu kf=%llu dropOld=%llu dropIdr=%llu decFail=%llu fps=%.1f bitrate=%.2fMbps rtt=%.2fms dec=%.2fms res=%@ luma=%.1f nonBlack=%.1f%% peak=%.1f%% firstVis=%@ dump=%@%@",
        idx + 1,
        targetApp,
        visualStatus,
        session.isStreaming ? "true" : "false",
        total,
        dbg.videoReceived,
        dbg.keyframesReceived,
        dbg.droppedOldId,
        dbg.droppedAwaitIdr,
        dbg.decodeFailed,
        t.fps,
        t.bitrateMbps,
        t.rttMs,
        t.clientDecodeMs,
        t.resolution,
        finalStats.meanLuma,
        finalStats.nonBlackPct,
        peak.nonBlackPct,
        firstVisStr,
        dumped,
        guiDiag
      ))
    if total == 0 || finalStats.nonBlackPct < 1.0 || !metalOk {
      allPassed = false
    }

    if let win = guiWindow {
      win.orderOut(nil)
      win.contentView = nil
      guiWindow = nil
    }

    if !isLast {
      session.detachToLibrary()
      RunLoop.main.run(until: Date().addingTimeInterval(0.6))
      session.stopRemoteApp()
      RunLoop.main.run(until: Date().addingTimeInterval(0.8))
    } else {
      session.stopRemoteApp()
      RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    }
  }

  session.disconnect()
  exit(allPassed ? 0 : 2)
}
