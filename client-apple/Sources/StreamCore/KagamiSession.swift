// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import Combine
import CoreVideo
import Foundation

#if os(macOS)
  import AppKit
#endif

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
/// Manages connection to `kagami-host` daemon, auto-reconnect, bidirectional clipboard sync,
/// App Library browsing, hardware VideoToolbox decoding, Progressive Lossless refinement,
/// video stall watchdog, and native Opus audio.
public final class KagamiSession: ObservableObject {
  @Published public private(set) var statusText: String = "Disconnected"
  @Published public private(set) var isConnected: Bool = false
  @Published public private(set) var isReconnecting: Bool = false
  @Published public private(set) var reconnectAttempt: Int = 0
  @Published public private(set) var hostName: String = ""
  @Published public private(set) var headlessCapable: Bool = false
  @Published public private(set) var peerFingerprint: String = ""

  @Published public private(set) var apps: [AppEntry] = []
  @Published public private(set) var runningSessionOnHost: ActiveSessionInfo?
  @Published public private(set) var isStreaming: Bool = false
  @Published public private(set) var isLaunching: Bool = false
  @Published public private(set) var sessionOpenNonce: UInt64 = 0
  @Published public private(set) var errorBanner: String?
  @Published public private(set) var stallMessage: String?
  @Published public private(set) var windowTitle: String = "Kagami (鏡)"

  @Published public private(set) var telemetry = TelemetrySnapshot()
  @Published public private(set) var hasVisibleFrame: Bool = false
  @Published public var losslessRefinementEnabled: Bool = true
  @Published public var clipboardSyncEnabled: Bool = true
  /// Live desktop now uses PipeWire `cursor_mode=1` (Hidden) so the client keeps its native
  /// 120Hz hardware cursor at 0ms latency; users can still hide it if connecting to legacy hosts.
  @Published public var hideLocalCursorInLiveDesktop: Bool = false
  @Published public var audioMuted: Bool = false
  @Published public var preferFullScreenOnLaunch: Bool = false
  @Published public var isPlayerFullScreen: Bool = false
  @Published public var fillScreenMode: Bool = false
  @Published public var showHud: Bool = false
  @Published public var fpsPointerLock: Bool = false {
    didSet {
      guard fpsPointerLock != oldValue else { return }
      transport?.setCursorOverlay(visible: fpsPointerLock)
    }
  }

  public var activeAppId: String? {
    runningSessionOnHost?.appId
  }

  public var connectedHostAddress: String {
    lastConfig?.host ?? ""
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
  public var onSt444Overlay: ((St444OverlayFrame) -> Void)?
  public var onForceRedrawRequested: (() -> Void)?
  public var onCursorShape: ((CursorShapeMessage) -> Void)?
  public var onWindowOpened: ((RootlessWindowDescriptor) -> Void)?
  public var onWindowUpdated: ((RootlessWindowDescriptor) -> Void)?
  public var onWindowClosed: ((UInt32) -> Void)?

  private let vsyncLock = NSLock()
  private var latestVSyncWaitMs: Double = 0
  private var latestDisplayHz: Double = 60.0

  public func recordVSyncSample(waitMs: Double, displayHz: Double) {
    vsyncLock.lock()
    if latestVSyncWaitMs == 0 {
      latestVSyncWaitMs = waitMs
    } else {
      latestVSyncWaitMs = latestVSyncWaitMs * 0.7 + waitMs * 0.3
    }
    if displayHz >= 24.0 && displayHz <= 360.0 {
      latestDisplayHz = displayHz
    }
    vsyncLock.unlock()
    decodeQueue.async {
      self.tracker.recordVSync(waitMs: waitMs, displayHz: displayHz)
    }
  }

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

  private var sessionGeneration: UInt64 = 0
  private var lastFrameId: UInt64 = 0
  private var waitingForKeyframe: Bool = true
  private var lastPliTime: CFAbsoluteTime = 0
  private var lastUiUpdate: CFAbsoluteTime = 0
  private var prevCaptureTsUs: UInt64?
  private var prevRecvTimeSec: CFAbsoluteTime?
  private var ewmaDelayGradientMs: Double = 0
  private var lastFeedbackSent: CFAbsoluteTime = 0
  private var frameGapDropsInWindow: UInt64 = 0
  private var burstEventsInWindow: UInt64 = 0
  private var framesInFeedbackWindow: UInt64 = 0
  private var enableAudioPlayback: Bool

  // Auto-reconnect & sleep/wake recovery state
  private var lastConfig: ConnectionConfig?
  private var userInitiatedDisconnect: Bool = false
  private var reconnectWorkItem: DispatchWorkItem?
  private var shouldAutoReattach: Bool = false
  private var lastLaunchedApp:
    (
      appId: String, width: UInt16, height: UInt16, fps: UInt32, codec: String, audio: Bool,
      scale: Float
    )?

  // Video stall & black-screen watchdog state
  private var watchdogTimer: DispatchSourceTimer?
  private var sessionStartTime: CFAbsoluteTime = 0
  private var lastDecodedTime: CFAbsoluteTime = 0
  private var videoStreamClosedReason: String?

  // Bidirectional clipboard sync state (macOS)
  #if os(macOS)
    private var clipboardTimer: DispatchSourceTimer?
    private var lastPasteboardChangeCount: Int = NSPasteboard.general.changeCount
    private var lastSyncedClipboard: String = ""
    private var wakeObserver: NSObjectProtocol?
  #endif

  public init(enableAudioPlayback: Bool = true) {
    self.enableAudioPlayback = enableAudioPlayback
    #if os(macOS)
      wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didWakeNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        guard let self, !self.userInitiatedDisconnect, self.lastConfig != nil else { return }
        KagamiDiagLog.write("System woke from sleep -> triggering QUIC reconnect")
        self.reconnectNow()
      }
      startClipboardTimer()
    #endif
    startWatchdogTimer()
  }

  deinit {
    reconnectWorkItem?.cancel()
    watchdogTimer?.cancel()
    #if os(macOS)
      clipboardTimer?.cancel()
      if let obs = wakeObserver {
        NSWorkspace.shared.notificationCenter.removeObserver(obs)
      }
    #endif
  }

  public func connect(config: ConnectionConfig) {
    reconnectWorkItem?.cancel()
    reconnectWorkItem = nil
    lastConfig = config
    userInitiatedDisconnect = false
    shouldAutoReattach = false
    reconnectAttempt = 0
    DispatchQueue.main.async {
      self.isReconnecting = false
      self.reconnectAttempt = 0
      self.stallMessage = nil
    }
    establishConnection(config: config, preserveStreamingWindow: false)
  }

  public func reconnectNow() {
    guard let cfg = lastConfig else { return }
    reconnectWorkItem?.cancel()
    reconnectWorkItem = nil
    userInitiatedDisconnect = false
    let keepWindow = isStreaming || shouldAutoReattach
    shouldAutoReattach = keepWindow
    establishConnection(config: cfg, preserveStreamingWindow: keepWindow)
  }

  private func establishConnection(config: ConnectionConfig, preserveStreamingWindow: Bool) {
    tearDownTransport(preserveStreamingWindow: preserveStreamingWindow)
    decodeQueue.async {
      self.sessionGeneration &+= 1
      self.decoder.reset()
      self.lastFrameId = 0
      self.waitingForKeyframe = true
    }

    let t = QuicTransport(config: config)
    self.transport = t

    t.onStateChange = { [weak self] text, connected in
      DispatchQueue.main.async {
        guard let self, self.transport === t else { return }
        self.statusText = text
        self.isConnected = connected
        if connected {
          self.reconnectWorkItem?.cancel()
          self.reconnectWorkItem = nil
          self.isReconnecting = false
          self.reconnectAttempt = 0
          if self.stallMessage?.contains("重连") == true {
            self.stallMessage = nil
          }
        } else {
          self.isLaunching = false
          if !self.userInitiatedDisconnect,
            text.hasPrefix("Failed:") || text.hasPrefix("Waiting:")
          {
            if self.isStreaming {
              self.shouldAutoReattach = true
            }
            self.scheduleReconnect(reason: text)
          } else if !self.shouldAutoReattach {
            self.isStreaming = false
          }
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
        guard let self, self.transport === t else { return }
        self.hostName = welcome.hostName
        self.headlessCapable = welcome.headlessCapable
        self.apps = welcome.apps
        self.runningSessionOnHost = welcome.activeSession
        if !self.isStreaming {
          self.windowTitle = "Kagami (鏡) — \(welcome.hostName)"
        }
        self.errorBanner = nil

        if self.shouldAutoReattach {
          self.shouldAutoReattach = false
          if let active = welcome.activeSession {
            KagamiDiagLog.write("Auto-reattaching to active host session app=\(active.appId)")
            self.launchAppById(
              active.appId,
              width: active.width,
              height: active.height,
              codec: active.codec,
              audio: active.audioEnabled
            )
          } else if let prev = self.lastLaunchedApp {
            KagamiDiagLog.write("Auto-relaunching previous app after reconnect app=\(prev.appId)")
            self.launchAppById(
              prev.appId,
              width: prev.width,
              height: prev.height,
              fps: prev.fps,
              codec: prev.codec,
              audio: prev.audio,
              scale: prev.scale
            )
          } else {
            self.isStreaming = false
          }
        }
      }
    }

    t.onAppsList = { [weak self] msg in
      DispatchQueue.main.async {
        self?.apps = msg.apps
        self?.runningSessionOnHost = msg.activeSession
      }
    }

    t.onClipboardSync = { [weak self] text in
      self?.applyRemoteClipboard(text)
    }

    t.onCursorShape = { [weak self] msg in
      DispatchQueue.main.async {
        self?.onCursorShape?(msg)
      }
    }

    t.onWindowOpened = { [weak self] desc in
      DispatchQueue.main.async {
        self?.onWindowOpened?(desc)
      }
    }

    t.onWindowUpdated = { [weak self] desc in
      DispatchQueue.main.async {
        self?.onWindowUpdated?(desc)
      }
    }

    t.onWindowClosed = { [weak self] winId in
      DispatchQueue.main.async {
        self?.onWindowClosed?(winId)
      }
    }

    t.onVideoStreamClosed = { [weak self] reason in
      guard let self else { return }
      KagamiDiagLog.write("VideoStreamClosed reason=\(reason)")
      self.decodeQueue.async {
        self.waitingForKeyframe = true
      }
      DispatchQueue.main.async {
        guard self.isStreaming else { return }
        self.videoStreamClosedReason = reason
        self.transport?.requestKeyframe(reason: "video_stream_closed")
      }
    }

    t.onSessionStarted = { [weak self] started in
      guard let self else { return }
      KagamiDiagLog.write(
        "SessionStarted id=\(started.sessionId) app=\(started.appId) \(started.width)x\(started.height)@\(started.fps) enc=\(started.encoderName)"
      )
      self.decodeQueue.async {
        self.sessionGeneration &+= 1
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
          let now = CFAbsoluteTimeGetCurrent()
          self.sessionStartTime = now
          self.lastDecodedTime = 0
          self.videoStreamClosedReason = nil
          self.stallMessage = nil
          self.runningSessionOnHost = started.asActiveInfo
          self.lastLaunchedApp = (
            started.appId, started.width, started.height, started.fps, started.codec,
            started.audioEnabled, self.lastLaunchedApp?.scale ?? 1.0
          )
          self.windowTitle = started.windowTitle
          self.losslessRefinementEnabled = started.losslessRefinement
          self.hasVisibleFrame = false
          self.isLaunching = false
          self.isStreaming = true
          self.sessionOpenNonce &+= 1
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
        self.sessionGeneration &+= 1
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
        self.shouldAutoReattach = false
        self.isStreaming = false
        self.isLaunching = false
        self.hasVisibleFrame = false
        self.stallMessage = nil
        self.videoStreamClosedReason = nil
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
        self?.stallMessage = err.message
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
      if self.enableAudioPlayback && !self.audioMuted {
        self.audioPlayer.enqueueOpusPacket(opus)
      }
      self.audioCountLock.lock()
      self._audioPacketsReceived += 1
      self.audioCountLock.unlock()
    }

    t.onVideoFrame = { [weak self] header, payload in
      guard let self else { return }
      self.decodeQueue.async {
        let gen = self.sessionGeneration
        let recvNow = CFAbsoluteTimeGetCurrent()
        let isKeyframe = header.flags.contains(.keyframe)
        let isSt444 = (header.frameKind == .st444Chroma)
        let isLossless = (header.frameKind == .losslessPNG)

        // Handle ST-444 Selective 4:4:4 Chroma-Boost sideband packets directly without touching VideoToolbox
        if isSt444 {
          if let overlay = St444Decoder.decodePacket(
            payload: payload,
            fullWidth: Int(header.width),
            fullHeight: Int(header.height)
          ) {
            guard gen == self.sessionGeneration else { return }
            self.tracker.recordSt444Tiles(overlay.tiles.count)
            self.onSt444Overlay?(overlay)
          }
          return
        }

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
            self.burstEventsInWindow += 1
          }
          if recvNow - self.lastFeedbackSent >= 0.20 {
            self.lastFeedbackSent = recvNow
            let totalExp = self.framesInFeedbackWindow + self.frameGapDropsInWindow
            let lossPct =
              totalExp > 0
              ? (Double(self.frameGapDropsInWindow) * 100.0 / Double(totalExp))
              : 0.0
            let meanBurst =
              self.burstEventsInWindow > 0
              ? max(1.0, Double(self.frameGapDropsInWindow) / Double(self.burstEventsInWindow))
              : 1.0
            self.vsyncLock.lock()
            let vsyncWait = self.latestVSyncWaitMs
            let dispHz = self.latestDisplayHz
            self.vsyncLock.unlock()
            self.transport?.sendNetworkFeedback(
              rttMs: self.tracker.snapshot.rttMs,
              delayGradientMs: self.ewmaDelayGradientMs,
              packetLossPct: lossPct,
              meanBurstLen: meanBurst,
              recvFps: self.tracker.snapshot.fps,
              vsyncPhaseErrorMs: vsyncWait,
              displayHz: dispHz
            )
            self.framesInFeedbackWindow = 0
            self.frameGapDropsInWindow = 0
            self.burstEventsInWindow = 0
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
          guard gen == self.sessionGeneration else { return }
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

          let shouldCheckVis = !self.hasVisibleFrame && (decodedCount <= 5 || decodedCount % 5 == 0)
          let becameVisible = shouldCheckVis && Self.pixelBufferHasVisibleContent(pixelBuffer)

          self.tracker.recordFrame(header: header, payloadBytes: payload.count, decodeMs: decodeMs)
          self.onDecodedPixelBuffer?(pixelBuffer)

          let now = CFAbsoluteTimeGetCurrent()
          if becameVisible || now - self.lastUiUpdate >= 0.15 || isLossless || decodedCount == 1 {
            self.lastUiUpdate = now
            let snap = self.tracker.snapshot
            DispatchQueue.main.async {
              guard gen == self.sessionGeneration else { return }
              self.lastDecodedTime = now
              self.videoStreamClosedReason = nil
              if self.stallMessage != nil {
                self.stallMessage = nil
              }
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
              "DecodeFailed count=\(failCount) frameId=\(header.frameId) isKF=\(isKeyframe) bytes=\(payload.count) err=\(self.decoder.lastErrorReason)"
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

  private func scheduleReconnect(reason: String) {
    guard !userInitiatedDisconnect, let cfg = lastConfig else { return }
    reconnectWorkItem?.cancel()
    reconnectAttempt += 1
    let attempt = reconnectAttempt
    let delaySec = min(5.0, 0.8 * pow(1.6, Double(min(attempt - 1, 5))))
    isReconnecting = true
    if isStreaming || shouldAutoReattach {
      stallMessage = "连接已断开，正在自动重连（第 \(attempt) 次）…"
    }
    KagamiDiagLog.write(
      "Scheduling auto-reconnect attempt=\(attempt) delay=\(String(format: "%.1f", delaySec))s reason=\(reason)"
    )

    let item = DispatchWorkItem { [weak self] in
      guard let self, !self.userInitiatedDisconnect else { return }
      self.establishConnection(
        config: cfg,
        preserveStreamingWindow: self.isStreaming || self.shouldAutoReattach
      )
    }
    reconnectWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + delaySec, execute: item)
  }

  private func tearDownTransport(preserveStreamingWindow: Bool) {
    audioPlayer.stop()
    transport?.disconnect()
    transport = nil
    DispatchQueue.main.async {
      self.isConnected = false
      self.isLaunching = false
      if !preserveStreamingWindow {
        self.isStreaming = false
        self.fpsPointerLock = false
      }
    }
  }

  public func disconnect() {
    userInitiatedDisconnect = true
    shouldAutoReattach = false
    reconnectWorkItem?.cancel()
    reconnectWorkItem = nil
    tearDownTransport(preserveStreamingWindow: false)
    DispatchQueue.main.async {
      self.isReconnecting = false
      self.reconnectAttempt = 0
      self.stallMessage = nil
      self.statusText = "Disconnected"
    }
  }

  // MARK: - Video Stall & Black-Screen Watchdog

  private func startWatchdogTimer() {
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
    timer.setEventHandler { [weak self] in
      self?.evaluateStreamHealth()
    }
    timer.resume()
    watchdogTimer = timer
  }

  private func evaluateStreamHealth() {
    guard isStreaming else { return }
    if isReconnecting {
      stallMessage = "网络中断，正在自动重连主机（第 \(max(reconnectAttempt, 1)) 次）…"
      return
    }
    guard isConnected else { return }

    let now = CFAbsoluteTimeGetCurrent()
    let sinceStart = sessionStartTime > 0 ? (now - sessionStartTime) : 0
    let dbg = debugStats

    if !hasVisibleFrame {
      if sinceStart >= 2.5 {
        transport?.requestKeyframe(reason: "watchdog_no_visible_frame")
        if latestPixelBuffer != nil {
          onForceRedrawRequested?()
        }
      }
      if sinceStart >= 5.0 {
        if dbg.videoReceived == 0 {
          stallMessage = "已等待 \(Int(sinceStart))s 尚未收到主机视频帧（若为实时桌面请检查主机是否息屏/锁屏）"
        } else if dbg.decodeFailed > 0 && dbg.decodedOk == 0 {
          let err = decoder.lastErrorReason.isEmpty ? "未知解码错误" : decoder.lastErrorReason
          stallMessage = "收到 \(dbg.videoReceived) 帧但解码失败（\(err)），正在请求新关键帧"
        } else if dbg.decodedOk > 0 {
          stallMessage = "已解码 \(dbg.decodedOk) 帧但画面仍为纯黑（应用可能正在初始化）"
        } else if let closed = videoStreamClosedReason {
          stallMessage = closed
        }
      }
      return
    }

    // Already visible previously, but video stream dropped unexpectedly
    if let closed = videoStreamClosedReason {
      let sinceDecode = lastDecodedTime > 0 ? (now - lastDecodedTime) : sinceStart
      if sinceDecode >= 3.0 {
        stallMessage = closed
        transport?.requestKeyframe(reason: "watchdog_stream_closed")
      }
    }
  }

  // MARK: - Bidirectional Clipboard Sync (macOS)

  #if os(macOS)
    private func startClipboardTimer() {
      let timer = DispatchSource.makeTimerSource(queue: .main)
      timer.schedule(deadline: .now() + 0.5, repeating: 0.45)
      timer.setEventHandler { [weak self] in
        self?.pollLocalClipboard()
      }
      timer.resume()
      clipboardTimer = timer
    }

    private func pollLocalClipboard() {
      guard isConnected, clipboardSyncEnabled else { return }
      let pb = NSPasteboard.general
      guard pb.changeCount != lastPasteboardChangeCount else { return }
      lastPasteboardChangeCount = pb.changeCount
      guard let text = pb.string(forType: .string), !text.isEmpty else { return }
      guard text.utf8.count <= 256 * 1024, text != lastSyncedClipboard else { return }
      lastSyncedClipboard = text
      transport?.sendClipboard(text: text)
    }

    private func applyRemoteClipboard(_ text: String) {
      DispatchQueue.main.async {
        guard self.clipboardSyncEnabled, !text.isEmpty, text != self.lastSyncedClipboard else {
          return
        }
        self.lastSyncedClipboard = text
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        self.lastPasteboardChangeCount = pb.changeCount
      }
    }
  #else
    private func applyRemoteClipboard(_ text: String) {}
  #endif

  // MARK: - Session Actions

  public func refreshApps() {
    transport?.listApps()
  }

  public func launchApp(
    _ app: AppEntry,
    width: UInt16? = nil,
    height: UInt16? = nil,
    fps: UInt32 = 60,
    codec: String = "hevc",
    audio: Bool = true,
    fullScreen: Bool = false,
    scale: Float = 1.0
  ) {
    let w = width ?? app.defaultWidth
    let h = height ?? app.defaultHeight
    lastLaunchedApp = (app.id, w, h, fps, codec, audio, scale)
    DispatchQueue.main.async {
      self.preferFullScreenOnLaunch = fullScreen
      self.isLaunching = true
      self.errorBanner = nil
      self.stallMessage = nil
    }
    transport?.launchApp(
      appId: app.id,
      width: w,
      height: h,
      fps: fps,
      codec: codec,
      audio: audio,
      scale: scale
    )
  }

  public func launchAppById(
    _ appId: String,
    width: UInt16 = 1280,
    height: UInt16 = 720,
    fps: UInt32 = 60,
    codec: String = "hevc",
    audio: Bool = true,
    fullScreen: Bool = false,
    scale: Float = 1.0
  ) {
    lastLaunchedApp = (appId, width, height, fps, codec, audio, scale)
    DispatchQueue.main.async {
      self.preferFullScreenOnLaunch = fullScreen
      self.isLaunching = true
      self.errorBanner = nil
      self.stallMessage = nil
    }
    transport?.launchApp(
      appId: appId,
      width: width,
      height: height,
      fps: fps,
      codec: codec,
      audio: audio,
      scale: scale
    )
  }

  public func detachToLibrary() {
    shouldAutoReattach = false
    audioPlayer.stop()
    fpsPointerLock = false
    transport?.detachSession()
  }

  public func stopRemoteApp() {
    shouldAutoReattach = false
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
    onForceRedrawRequested?()
  }

  public func resizeRemoteSession(width: UInt16, height: UInt16, scale: Float = 1.0) {
    transport?.resizeSession(width: width, height: height, scale: scale)
  }

  public func resizeRootlessWindow(windowId: UInt32, width: UInt16, height: UInt16) {
    transport?.resizeRootlessWindow(windowId: windowId, width: width, height: height)
  }

  public func closeRootlessWindow(windowId: UInt32) {
    transport?.closeRootlessWindow(windowId: windowId)
  }

  public func focusRootlessWindow(windowId: UInt32) {
    transport?.focusRootlessWindow(windowId: windowId)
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
