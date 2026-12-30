// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import Combine
import CoreVideo
import Foundation

/// Lightweight rolling file logger (`~/Library/Logs/Kagami/client.log`) for diagnosing
/// live GUI streaming sessions without needing Console.app privileges.
public enum KagamiDiagLog {
  private static let lock = NSLock()
  private static let logURL: URL? = {
    guard let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
    else {
      return nil
    }
    let dir = lib.appendingPathComponent("Logs/Kagami", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("client.log")
    if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
      let sz = attrs[.size] as? NSNumber, sz.intValue > 1_000_000
    {
      try? Data().write(to: url)
    }
    return url
  }()

  public static func write(_ msg: String) {
    guard let url = logURL else { return }
    let df = ISO8601DateFormatter()
    let line = "[\(df.string(from: Date()))] \(msg)\n"
    guard let data = line.data(using: .utf8) else { return }
    lock.lock()
    defer { lock.unlock() }
    if FileManager.default.fileExists(atPath: url.path),
      let fh = try? FileHandle(forWritingTo: url)
    {
      fh.seekToEndOfFile()
      fh.write(data)
      try? fh.close()
    } else {
      try? data.write(to: url)
    }
  }
}

/// High-level observable Kagami streaming session shared across macOS, iOS, and iPadOS.
/// Manages connection to `kagami-host` daemon, App Library browsing, remote launch/stop,
/// hardware VideoToolbox decoding, Progressive Lossless refinement, and native Opus audio.
public final class KagamiSession: ObservableObject {
  @Published public private(set) var statusText: String = "Disconnected"
  @Published public private(set) var isConnected: Bool = false
  @Published public private(set) var hostName: String = ""
  @Published public private(set) var headlessCapable: Bool = false
  @Published public private(set) var peerFingerprint: String = ""

  @Published public private(set) var apps: [AppEntry] = []
  @Published public private(set) var runningSessionOnHost: ActiveSessionInfo?
  @Published public private(set) var isStreaming: Bool = false
  @Published public private(set) var isLaunching: Bool = false
  @Published public private(set) var errorBanner: String?
  @Published public private(set) var windowTitle: String = "Kagami (鏡)"

  @Published public private(set) var telemetry = TelemetrySnapshot()
  @Published public private(set) var hasVisibleFrame: Bool = false
  @Published public var losslessRefinementEnabled: Bool = true
  @Published public var showHud: Bool = false
  @Published public var fpsPointerLock: Bool = false {
    didSet {
      guard fpsPointerLock != oldValue else { return }
      // When Mac hides local cursor for FPS lock (⌘G), enable host software cursor so
      // in-game pause/Esc menus still render the game's cursor seamlessly!
      transport?.setCursorOverlay(visible: fpsPointerLock)
    }
  }

  private let audioCountLock = NSLock()
  private var _audioPacketsReceived: UInt64 = 0
  public var audioPacketsReceived: UInt64 {
    audioCountLock.lock()
    defer { audioCountLock.unlock() }
    return _audioPacketsReceived
  }

  public struct DebugStats {
    public var videoReceived: UInt64 = 0
    public var droppedOldId: UInt64 = 0
    public var droppedAwaitIdr: UInt64 = 0
    public var decodeFailed: UInt64 = 0
    public var decodedOk: UInt64 = 0
    public var keyframesReceived: UInt64 = 0
  }
  private let statsLock = NSLock()
  private var _debugStats = DebugStats()
  public var debugStats: DebugStats {
    statsLock.lock()
    defer { statsLock.unlock() }
    return _debugStats
  }
  public func resetDebugStats() {
    statsLock.lock()
    _debugStats = DebugStats()
    statsLock.unlock()
  }

  public var onDecodedPixelBuffer: ((CVPixelBuffer) -> Void)?

  private let bufferLock = NSLock()
  private var _latestPixelBuffer: CVPixelBuffer?
  public var latestPixelBuffer: CVPixelBuffer? {
    bufferLock.lock()
    defer { bufferLock.unlock() }
    return _latestPixelBuffer
  }

  private var transport: QuicTransport?
  private let decoder = KagamiVideoDecoder()
  private let audioPlayer = KagamiAudioPlayer()
  private let tracker = TelemetryTracker()
  private let decodeQueue = DispatchQueue(label: "dev.kagami.decode", qos: .userInteractive)
  private var lastFrameId: UInt64 = 0
  private var waitingForKeyframe: Bool = true
  private var lastPliTime: CFAbsoluteTime = 0
  private var lastUiUpdate: CFAbsoluteTime = 0
  private var prevCaptureTsUs: UInt64?
  private var prevRecvTimeSec: CFAbsoluteTime?
  private var ewmaDelayGradientMs: Double = 0
  private var lastFeedbackSent: CFAbsoluteTime = 0
  private var frameGapDropsInWindow: UInt64 = 0
  private var framesInFeedbackWindow: UInt64 = 0
  private var enableAudioPlayback: Bool

  public init(enableAudioPlayback: Bool = true) {
    self.enableAudioPlayback = enableAudioPlayback
  }

  public func connect(config: ConnectionConfig) {
    disconnect()
    decoder.reset()
    lastFrameId = 0

    let t = QuicTransport(config: config)
    self.transport = t

    t.onStateChange = { [weak self] text, connected in
      DispatchQueue.main.async {
        self?.statusText = text
        self?.isConnected = connected
        if !connected {
          self?.isStreaming = false
          self?.isLaunching = false
        }
      }
    }

    t.onPeerFingerprint = { [weak self] fp in
      DispatchQueue.main.async {
        self?.peerFingerprint = fp
      }
    }

    t.onWelcome = { [weak self] welcome in
      DispatchQueue.main.async {
        guard let self else { return }
        self.hostName = welcome.hostName
        self.headlessCapable = welcome.headlessCapable
        self.apps = welcome.apps
        self.runningSessionOnHost = welcome.activeSession
        self.windowTitle = "Kagami (鏡) — \(welcome.hostName)"
        self.errorBanner = nil
      }
    }

    t.onAppsList = { [weak self] msg in
      DispatchQueue.main.async {
        self?.apps = msg.apps
        self?.runningSessionOnHost = msg.activeSession
      }
    }

    t.onSessionStarted = { [weak self] started in
      guard let self else { return }
      KagamiDiagLog.write(
        "SessionStarted id=\(started.sessionId) app=\(started.appId) \(started.width)x\(started.height)@\(started.fps) enc=\(started.encoderName)"
      )
      self.decodeQueue.async {
        self.decoder.reset()
        self.lastFrameId = 0
        self.waitingForKeyframe = true
        self.prevCaptureTsUs = nil
        self.prevRecvTimeSec = nil
        self.ewmaDelayGradientMs = 0
        self.frameGapDropsInWindow = 0
        self.framesInFeedbackWindow = 0
        self.lastFeedbackSent = CFAbsoluteTimeGetCurrent()
        self.bufferLock.lock()
        self._latestPixelBuffer = nil
        self.bufferLock.unlock()
        self.resetDebugStats()
        self.tracker.setSession(started)
        let snap = self.tracker.snapshot
        DispatchQueue.main.async {
          self.runningSessionOnHost = started.asActiveInfo
          self.windowTitle = started.windowTitle
          self.losslessRefinementEnabled = started.losslessRefinement
          self.hasVisibleFrame = false
          self.isLaunching = false
          self.isStreaming = true
          self.errorBanner = nil
          self.telemetry = snap
        }
      }
    }

    t.onSessionStopped = { [weak self] msg in
      guard let self else { return }
      KagamiDiagLog.write("SessionStopped reason=\(msg.reason)")
      self.audioPlayer.stop()
      self.decodeQueue.async {
        self.decoder.reset()
        self.lastFrameId = 0
        self.waitingForKeyframe = true
        self.prevCaptureTsUs = nil
        self.prevRecvTimeSec = nil
        self.ewmaDelayGradientMs = 0
        self.frameGapDropsInWindow = 0
        self.framesInFeedbackWindow = 0
        self.lastFeedbackSent = CFAbsoluteTimeGetCurrent()
        self.bufferLock.lock()
        self._latestPixelBuffer = nil
        self.bufferLock.unlock()
      }
      DispatchQueue.main.async {
        self.isStreaming = false
        self.isLaunching = false
        self.hasVisibleFrame = false
        self.fpsPointerLock = false
        if msg.reason != "detached" {
          self.runningSessionOnHost = nil
        }
        self.windowTitle = "Kagami (鏡) — \(self.hostName)"
        self.transport?.listApps()
      }
    }

    t.onSessionError = { [weak self] err in
      DispatchQueue.main.async {
        self?.isLaunching = false
        self?.errorBanner = err.message
      }
    }

    t.onRateUpdate = { [weak self] upd in
      guard let self else { return }
      self.decodeQueue.async {
        self.tracker.recordRateUpdate(upd)
        let snap = self.tracker.snapshot
        DispatchQueue.main.async {
          self.telemetry = snap
        }
      }
    }

    t.onRttSampleMs = { [weak self] rtt in
      guard let self else { return }
      self.decodeQueue.async {
        self.tracker.recordRtt(rtt)
        let snap = self.tracker.snapshot
        DispatchQueue.main.async {
          self.telemetry = snap
        }
      }
    }

    t.onAudioHeader = { [weak self] hdr in
      guard let self, self.enableAudioPlayback else { return }
      self.audioPlayer.configure(
        sampleRate: hdr.sampleRate,
        channels: hdr.channels,
        frameMs: hdr.frameMs
      )
    }

    t.onAudioPacket = { [weak self] _, opus in
      guard let self else { return }
      if self.enableAudioPlayback {
        self.audioPlayer.enqueueOpusPacket(opus)
      }
      // Do NOT fire @Published 50x/sec — avoids forcing SwiftUI to re-diff the entire app at 50Hz!
      self.audioCountLock.lock()
      self._audioPacketsReceived += 1
      self.audioCountLock.unlock()
    }

    t.onVideoFrame = { [weak self] header, payload in
      guard let self else { return }
      self.decodeQueue.async {
        let recvNow = CFAbsoluteTimeGetCurrent()
        let isKeyframe = header.flags.contains(.keyframe)
        let isLossless = (header.frameKind == .losslessPNG)

        // Compute inter-arrival one-way delay gradient for host mini-GCC rate control
        if !isLossless {
          if let pSend = self.prevCaptureTsUs, let pRecv = self.prevRecvTimeSec,
            header.captureTsUs > pSend
          {
            let dSendMs = Double(header.captureTsUs - pSend) / 1000.0
            let dRecvMs = (recvNow - pRecv) * 1000.0
            let grad = max(-50.0, min(50.0, dRecvMs - dSendMs))
            self.ewmaDelayGradientMs = 0.25 * grad + 0.75 * self.ewmaDelayGradientMs
          }
          self.prevCaptureTsUs = header.captureTsUs
          self.prevRecvTimeSec = recvNow
          self.framesInFeedbackWindow += 1
          if self.lastFrameId > 0 && header.frameId > self.lastFrameId + 1 {
            self.frameGapDropsInWindow += (header.frameId - self.lastFrameId - 1)
          }
          if recvNow - self.lastFeedbackSent >= 0.5 {
            self.lastFeedbackSent = recvNow
            let totalExp = self.framesInFeedbackWindow + self.frameGapDropsInWindow
            let lossPct =
              totalExp > 0
              ? (Double(self.frameGapDropsInWindow) * 100.0 / Double(totalExp))
              : 0.0
            self.transport?.sendNetworkFeedback(
              rttMs: self.tracker.snapshot.rttMs,
              delayGradientMs: self.ewmaDelayGradientMs,
              packetLossPct: lossPct,
              recvFps: self.tracker.snapshot.fps
            )
            self.framesInFeedbackWindow = 0
            self.frameGapDropsInWindow = 0
          }
        }

        self.statsLock.lock()
        self._debugStats.videoReceived += 1
        if isKeyframe && !isLossless { self._debugStats.keyframesReceived += 1 }
        self.statsLock.unlock()

        // Drop frames from an older GOP once a newer GOP keyframe has arrived
        if header.frameId < self.lastFrameId && !isLossless {
          self.statsLock.lock()
          self._debugStats.droppedOldId += 1
          self.statsLock.unlock()
          return
        }

        // Never feed an orphaned P-frame before an IDR keyframe initializes VideoToolbox
        if !isLossless && self.waitingForKeyframe && !isKeyframe {
          self.statsLock.lock()
          self._debugStats.droppedAwaitIdr += 1
          self.statsLock.unlock()
          let now = CFAbsoluteTimeGetCurrent()
          if now - self.lastPliTime >= 0.25 {
            self.lastPliTime = now
            self.transport?.requestKeyframe(reason: "awaiting_idr")
          }
          return
        }

        self.lastFrameId = max(self.lastFrameId, header.frameId)

        if let (pixelBuffer, decodeMs) = self.decoder.decode(header: header, payload: payload) {
          self.statsLock.lock()
          self._debugStats.decodedOk += 1
          let decodedCount = self._debugStats.decodedOk
          self.statsLock.unlock()
          if isKeyframe && !isLossless {
            self.waitingForKeyframe = false
          }
          self.bufferLock.lock()
          self._latestPixelBuffer = pixelBuffer
          self.bufferLock.unlock()

          if decodedCount == 1 {
            KagamiDiagLog.write(
              "FirstFrameDecoded frameId=\(header.frameId) \(header.width)x\(header.height) decodeMs=\(String(format: "%.2f", decodeMs))"
            )
          }

          // Detect first non-black frame so the loading overlay hides the instant the game paints
          let shouldCheckVis = !self.hasVisibleFrame && (decodedCount <= 5 || decodedCount % 5 == 0)
          let becameVisible = shouldCheckVis && Self.pixelBufferHasVisibleContent(pixelBuffer)

          self.tracker.recordFrame(header: header, payloadBytes: payload.count, decodeMs: decodeMs)
          self.onDecodedPixelBuffer?(pixelBuffer)

          let now = CFAbsoluteTimeGetCurrent()
          if becameVisible || now - self.lastUiUpdate >= 0.15 || isLossless {
            self.lastUiUpdate = now
            let snap = self.tracker.snapshot
            DispatchQueue.main.async {
              if becameVisible && !self.hasVisibleFrame {
                self.hasVisibleFrame = true
                KagamiDiagLog.write(
                  "FirstVisibleContent decodedCount=\(decodedCount) fps=\(String(format: "%.1f", snap.fps))"
                )
              }
              self.telemetry = snap
            }
          }
        } else if !isLossless {
          self.statsLock.lock()
          self._debugStats.decodeFailed += 1
          let failCount = self._debugStats.decodeFailed
          self.statsLock.unlock()
          if failCount <= 3 || failCount % 30 == 0 {
            KagamiDiagLog.write(
              "DecodeFailed count=\(failCount) frameId=\(header.frameId) isKF=\(isKeyframe) bytes=\(payload.count)"
            )
          }
          self.waitingForKeyframe = true
          let now = CFAbsoluteTimeGetCurrent()
          if now - self.lastPliTime >= 0.25 {
            self.lastPliTime = now
            self.transport?.requestKeyframe(reason: "decode_error")
          }
        }
      }
    }

    t.connect()
  }

  public func disconnect() {
    audioPlayer.stop()
    transport?.disconnect()
    transport = nil
    DispatchQueue.main.async {
      self.isConnected = false
      self.isStreaming = false
      self.isLaunching = false
      self.fpsPointerLock = false
      self.statusText = "Disconnected"
    }
  }

  public func refreshApps() {
    transport?.listApps()
  }

  public func launchApp(
    _ app: AppEntry,
    width: UInt16? = nil,
    height: UInt16? = nil,
    codec: String = "hevc",
    audio: Bool = true
  ) {
    DispatchQueue.main.async {
      self.isLaunching = true
      self.errorBanner = nil
    }
    transport?.launchApp(
      appId: app.id,
      width: width ?? app.defaultWidth,
      height: height ?? app.defaultHeight,
      fps: 60,
      codec: codec,
      audio: audio
    )
  }

  public func launchAppById(
    _ appId: String,
    width: UInt16 = 1280,
    height: UInt16 = 720,
    codec: String = "hevc",
    audio: Bool = true
  ) {
    DispatchQueue.main.async {
      self.isLaunching = true
      self.errorBanner = nil
    }
    transport?.launchApp(
      appId: appId,
      width: width,
      height: height,
      fps: 60,
      codec: codec,
      audio: audio
    )
  }

  public func detachToLibrary() {
    audioPlayer.stop()
    fpsPointerLock = false
    transport?.detachSession()
  }

  public func stopRemoteApp() {
    audioPlayer.stop()
    fpsPointerLock = false
    transport?.stopSession()
  }

  public func toggleLosslessRefinement() {
    losslessRefinementEnabled.toggle()
    transport?.setLosslessRefinement(enabled: losslessRefinementEnabled)
  }

  public func sendInput(_ packet: InputPacket) {
    transport?.sendInput(packet)
  }

  public func requestKeyframe(reason: String = "manual") {
    transport?.requestKeyframe(reason: reason)
  }

  public func resizeRemoteSession(width: UInt16, height: UInt16) {
    transport?.resizeSession(width: width, height: height)
  }

  private static func pixelBufferHasVisibleContent(_ pb: CVPixelBuffer) -> Bool {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(pb) else { return false }
    let w = CVPixelBufferGetWidth(pb)
    let h = CVPixelBufferGetHeight(pb)
    let stride = CVPixelBufferGetBytesPerRow(pb)
    let ptr = base.assumingMemoryBound(to: UInt8.self)
    var nonBlack = 0
    var sampled = 0
    var y = 0
    while y < h {
      let row = ptr + y * stride
      var x = 0
      while x < w {
        let b = row[x * 4]
        let g = row[x * 4 + 1]
        let r = row[x * 4 + 2]
        if max(r, max(g, b)) > 14 { nonBlack += 1 }
        sampled += 1
        x += 32
      }
      y += 32
    }
    return sampled > 0 && (Double(nonBlack) * 100.0 / Double(sampled)) >= 0.5
  }
}
