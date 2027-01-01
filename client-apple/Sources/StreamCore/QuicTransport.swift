// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import CryptoKit
import Foundation
import Network
import Security

public struct ConnectionConfig: Sendable {
  public let host: String
  public let port: UInt16
  public let expectedFingerprint: String?
  public let allowInsecure: Bool
  public let clientName: String

  public init(
    host: String,
    port: UInt16 = 48910,
    expectedFingerprint: String? = nil,
    allowInsecure: Bool = true,
    clientName: String = "kagami-macos"
  ) {
    self.host = host
    self.port = port
    self.expectedFingerprint = expectedFingerprint
    self.allowInsecure = allowInsecure
    self.clientName = clientName
  }
}

/// Pure-Apple QUIC transport using `Network.framework` (`NWConnectionGroup` + `NWMultiplexGroup`).
/// Supports Control (`0x01`), Input (`0x02`), Video/Lossless (`0x10`), and Opus Audio (`0x11`).
public final class QuicTransport {
  private let config: ConnectionConfig
  private let queue = DispatchQueue(label: "dev.kagami.quic", qos: .userInteractive)

  private var group: NWConnectionGroup?
  private var controlConn: NWConnection?
  private var inputConn: NWConnection?
  private var videoConn: NWConnection?
  private var audioConn: NWConnection?
  private var pingTimer: DispatchSourceTimer?

  // Zero-initial-latency 250 Hz mouse motion coalescer (prevents 1000Hz move floods from choking QUIC)
  private var lastMotionSendTime: CFAbsoluteTime = 0
  private var pendingAbsMove: (Float, Float)?
  private var pendingRelDx: Float = 0
  private var pendingRelDy: Float = 0
  private var hasPendingRel: Bool = false
  private var motionFlushScheduled: Bool = false

  public var onStateChange: ((String, Bool) -> Void)?
  public var onPeerFingerprint: ((String) -> Void)?
  public var onWelcome: ((WelcomeMessage) -> Void)?
  public var onAppsList: ((AppsListMessage) -> Void)?
  public var onSessionStarted: ((SessionStartedMessage) -> Void)?
  public var onSessionStopped: ((SessionStoppedMessage) -> Void)?
  public var onSessionError: ((SessionErrorMessage) -> Void)?
  public var onRateUpdate: ((RateUpdateMessage) -> Void)?
  public var onClipboardSync: ((String) -> Void)?
  public var onCursorShape: ((CursorShapeMessage) -> Void)?
  public var onWindowOpened: ((RootlessWindowDescriptor) -> Void)?
  public var onWindowUpdated: ((RootlessWindowDescriptor) -> Void)?
  public var onWindowClosed: ((UInt32) -> Void)?
  public var onVideoStreamClosed: ((String) -> Void)?
  public var onRttSampleMs: ((Double) -> Void)?
  public var onVideoFrame: ((VideoFrameHeader, Data) -> Void)?
  public var onAudioHeader: ((AudioStreamHeader) -> Void)?
  public var onAudioPacket: ((UInt64, Data) -> Void)?

  public init(config: ConnectionConfig) {
    self.config = config
  }

  public func connect() {
    let quicOptions = NWProtocolQUIC.Options(alpn: [KagamiProtocol.alpn])
    quicOptions.direction = .bidirectional
    quicOptions.initialMaxStreamsBidirectional = 64
    quicOptions.initialMaxStreamsUnidirectional = 65535
    quicOptions.initialMaxData = 64 * 1024 * 1024
    quicOptions.initialMaxStreamDataUnidirectional = 16 * 1024 * 1024
    quicOptions.initialMaxStreamDataBidirectionalLocal = 1 * 1024 * 1024
    quicOptions.initialMaxStreamDataBidirectionalRemote = 1 * 1024 * 1024

    let expectedFp = config.expectedFingerprint?.uppercased()
    let allowInsecure = config.allowInsecure
    sec_protocol_options_set_verify_block(
      quicOptions.securityProtocolOptions,
      { [weak self] _, secTrust, completion in
        let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
        var peerFp = ""
        if let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
          let leaf = chain.first
        {
          let der = SecCertificateCopyData(leaf) as Data
          let digest = SHA256.hash(data: der)
          peerFp = digest.map { String(format: "%02X", $0) }.joined(separator: ":")
          self?.onPeerFingerprint?(peerFp)
        }

        if let expected = expectedFp, !expected.isEmpty {
          completion(peerFp == expected)
        } else {
          completion(allowInsecure)
        }
      },
      queue
    )

    let params = NWParameters(quic: quicOptions)
    // Enable Wi-Fi WMM hardware QoS (AC_VI) to jump ahead of best-effort LAN traffic
    params.serviceClass = .interactiveVideo
    let endpoint = NWEndpoint.hostPort(
      host: NWEndpoint.Host(config.host),
      port: NWEndpoint.Port(rawValue: config.port) ?? 48910
    )

    let multiplex = NWMultiplexGroup(to: endpoint)
    let grp = NWConnectionGroup(with: multiplex, using: params)
    self.group = grp

    grp.stateUpdateHandler = { [weak self] state in
      guard let self else { return }
      switch state {
      case .waiting(let err):
        self.onStateChange?("Waiting: \(err.localizedDescription)", false)
      case .ready:
        self.onStateChange?("Connected", true)
        self.openControlAndInputStreams()
      case .failed(let err):
        self.onStateChange?("Failed: \(err.localizedDescription)", false)
      case .cancelled:
        self.onStateChange?("Disconnected", false)
      default:
        break
      }
    }

    // Accept Host-initiated unidirectional streams: 0x10 (Video/Lossless) or 0x11 (Opus Audio)
    grp.newConnectionHandler = { [weak self] incoming in
      guard let self else { return }
      incoming.start(queue: self.queue)
      self.dispatchIncomingUniStream(incoming)
    }

    onStateChange?("Connecting to \(config.host):\(config.port)...", false)
    grp.start(queue: queue)
  }

  public func disconnect() {
    pingTimer?.cancel()
    pingTimer = nil
    videoConn?.cancel()
    audioConn?.cancel()
    controlConn?.cancel()
    inputConn?.cancel()
    group?.cancel()
    videoConn = nil
    audioConn = nil
    controlConn = nil
    inputConn = nil
    group = nil
  }

  public func listApps() {
    struct Msg: Encodable { let type = "list_apps" }
    sendControl(Msg())
  }

  public func launchApp(
    appId: String,
    width: UInt16,
    height: UInt16,
    fps: UInt32 = 60,
    codec: String = "hevc",
    audio: Bool = true,
    scale: Float = 1.0
  ) {
    struct Msg: Encodable {
      let type = "launch_app"
      let appId: String
      let width: UInt16
      let height: UInt16
      let fps: UInt32
      let codec: String
      let audio: Bool
      let scale: Float

      private enum CodingKeys: String, CodingKey {
        case type
        case appId = "app_id"
        case width
        case height
        case fps
        case codec
        case audio
        case scale
      }
    }
    sendControl(
      Msg(
        appId: appId, width: width, height: height, fps: fps, codec: codec, audio: audio,
        scale: scale
      ))
  }

  public func stopSession() {
    struct Msg: Encodable { let type = "stop_session" }
    sendControl(Msg())
  }

  public func detachSession() {
    struct Msg: Encodable { let type = "detach_session" }
    sendControl(Msg())
  }

  public func sendInput(_ packet: InputPacket) {
    queue.async { [weak self] in
      guard let self, let conn = self.inputConn else { return }
      switch packet {
      case .mouseMove(let xNorm, let yNorm):
        let now = CFAbsoluteTimeGetCurrent()
        if now - self.lastMotionSendTime >= 0.004 && !self.motionFlushScheduled {
          self.lastMotionSendTime = now
          conn.send(content: packet.encode(), completion: .idempotent)
        } else {
          self.pendingAbsMove = (xNorm, yNorm)
          self.scheduleMotionFlush()
        }
      case .mouseMoveRelative(let dx, let dy):
        let now = CFAbsoluteTimeGetCurrent()
        if now - self.lastMotionSendTime >= 0.004 && !self.motionFlushScheduled {
          self.lastMotionSendTime = now
          conn.send(content: packet.encode(), completion: .idempotent)
        } else {
          self.pendingRelDx += dx
          self.pendingRelDy += dy
          self.hasPendingRel = true
          self.scheduleMotionFlush()
        }
      default:
        // Flush any coalesced pointer move + button/key/scroll atomically in ONE QUIC write (0ms lag!)
        var batch = self.drainPendingMotionBytes()
        batch.append(packet.encode())
        conn.send(content: batch, completion: .idempotent)
      }
    }
  }

  private func drainPendingMotionBytes() -> Data {
    var out = Data()
    if let (x, y) = pendingAbsMove {
      pendingAbsMove = nil
      out.append(InputPacket.mouseMove(xNorm: x, yNorm: y).encode())
      lastMotionSendTime = CFAbsoluteTimeGetCurrent()
    }
    if hasPendingRel {
      let dx = pendingRelDx
      let dy = pendingRelDy
      pendingRelDx = 0
      pendingRelDy = 0
      hasPendingRel = false
      if dx != 0 || dy != 0 {
        out.append(InputPacket.mouseMoveRelative(dx: dx, dy: dy).encode())
        lastMotionSendTime = CFAbsoluteTimeGetCurrent()
      }
    }
    return out
  }

  private func scheduleMotionFlush() {
    guard !motionFlushScheduled else { return }
    motionFlushScheduled = true
    queue.asyncAfter(deadline: .now() + .milliseconds(4)) { [weak self] in
      guard let self else { return }
      self.motionFlushScheduled = false
      let payload = self.drainPendingMotionBytes()
      if !payload.isEmpty {
        self.inputConn?.send(content: payload, completion: .idempotent)
      }
    }
  }

  public func requestKeyframe(reason: String = "client_request") {
    struct Msg: Encodable {
      let type = "request_keyframe"
      let reason: String
    }
    sendControl(Msg(reason: reason))
  }

  public func setLosslessRefinement(enabled: Bool) {
    struct Msg: Encodable {
      let type = "set_lossless_refinement"
      let enabled: Bool
    }
    sendControl(Msg(enabled: enabled))
  }

  public func setCursorOverlay(visible: Bool) {
    struct Msg: Encodable {
      let type = "set_cursor_overlay"
      let visible: Bool
    }
    sendControl(Msg(visible: visible))
  }

  public func sendNetworkFeedback(
    rttMs: Double,
    delayGradientMs: Double,
    packetLossPct: Double,
    meanBurstLen: Double = 1.0,
    recvFps: Double,
    vsyncPhaseErrorMs: Double = 0,
    displayHz: Double = 60.0
  ) {
    struct Msg: Encodable {
      let type = "network_feedback"
      let rttMs: Double
      let delayGradientMs: Double
      let packetLossPct: Double
      let meanBurstLen: Double
      let recvFps: Double
      let vsyncPhaseErrorMs: Double
      let displayHz: Double

      private enum CodingKeys: String, CodingKey {
        case type
        case rttMs = "rtt_ms"
        case delayGradientMs = "delay_gradient_ms"
        case packetLossPct = "packet_loss_pct"
        case meanBurstLen = "mean_burst_len"
        case recvFps = "recv_fps"
        case vsyncPhaseErrorMs = "vsync_phase_error_ms"
        case displayHz = "display_hz"
      }
    }
    sendControl(
      Msg(
        rttMs: rttMs,
        delayGradientMs: delayGradientMs,
        packetLossPct: packetLossPct,
        meanBurstLen: meanBurstLen,
        recvFps: recvFps,
        vsyncPhaseErrorMs: vsyncPhaseErrorMs,
        displayHz: displayHz
      )
    )
  }

  public func resizeSession(width: UInt16, height: UInt16, scale: Float = 1.0) {
    struct Msg: Encodable {
      let type = "resize_session"
      let width: UInt16
      let height: UInt16
      let scale: Float
    }
    sendControl(Msg(width: width, height: height, scale: scale))
  }

  public func setTransportMode(useDatagramFec: Bool, fecOverheadPct: UInt8 = 15) {
    struct Msg: Encodable {
      let type = "set_transport_mode"
      let useDatagramFec: Bool
      let fecOverheadPct: UInt8

      private enum CodingKeys: String, CodingKey {
        case type
        case useDatagramFec = "use_datagram_fec"
        case fecOverheadPct = "fec_overhead_pct"
      }
    }
    sendControl(Msg(useDatagramFec: useDatagramFec, fecOverheadPct: fecOverheadPct))
  }

  public func sendClipboard(text: String) {
    sendControl(ClipboardSyncMessage(text: text))
  }

  public func resizeRootlessWindow(windowId: UInt32, width: UInt16, height: UInt16) {
    struct Msg: Encodable {
      let type = "resize_window"
      let windowId: UInt32
      let width: UInt16
      let height: UInt16

      private enum CodingKeys: String, CodingKey {
        case type
        case windowId = "window_id"
        case width
        case height
      }
    }
    sendControl(Msg(windowId: windowId, width: width, height: height))
  }

  public func closeRootlessWindow(windowId: UInt32) {
    struct Msg: Encodable {
      let type = "close_window"
      let windowId: UInt32

      private enum CodingKeys: String, CodingKey {
        case type
        case windowId = "window_id"
      }
    }
    sendControl(Msg(windowId: windowId))
  }

  public func focusRootlessWindow(windowId: UInt32) {
    struct Msg: Encodable {
      let type = "focus_window"
      let windowId: UInt32

      private enum CodingKeys: String, CodingKey {
        case type
        case windowId = "window_id"
      }
    }
    sendControl(Msg(windowId: windowId))
  }

  private func sendControl<T: Encodable>(_ msg: T) {
    guard let framed = try? frameControlJSON(msg) else { return }
    queue.async { [weak self] in
      self?.controlConn?.send(content: framed, completion: .idempotent)
    }
  }

  private func openControlAndInputStreams() {
    guard let grp = group else { return }

    let ctrlOpts = NWProtocolQUIC.Options(alpn: [KagamiProtocol.alpn])
    ctrlOpts.direction = .bidirectional
    if let ctrl = NWConnection(from: grp, using: ctrlOpts) {
      self.controlConn = ctrl
      ctrl.start(queue: queue)
      var initPayload = Data([KagamiProtocol.streamControl])
      if let hello = try? frameControlJSON(HelloMessage(clientName: config.clientName)) {
        initPayload.append(hello)
      }
      ctrl.send(content: initPayload, completion: .idempotent)
      readNextControlMessage(on: ctrl)
      startPingLoop()
    }

    let inpOpts = NWProtocolQUIC.Options(alpn: [KagamiProtocol.alpn])
    inpOpts.direction = .bidirectional
    if let inp = NWConnection(from: grp, using: inpOpts) {
      self.inputConn = inp
      inp.start(queue: queue)
      inp.send(content: Data([KagamiProtocol.streamInput]), completion: .idempotent)
    }
  }

  private func startPingLoop() {
    pingTimer?.cancel()
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + .milliseconds(400), repeating: .seconds(1))
    timer.setEventHandler { [weak self] in
      struct Ping: Encodable {
        let type = "ping"
        let clientTsUs: UInt64

        private enum CodingKeys: String, CodingKey {
          case type
          case clientTsUs = "client_ts_us"
        }
      }
      let nowUs = UInt64(Date().timeIntervalSince1970 * 1_000_000.0)
      self?.sendControl(Ping(clientTsUs: nowUs))
    }
    timer.resume()
    self.pingTimer = timer
  }

  private func readNextControlMessage(on conn: NWConnection) {
    readExact(on: conn, count: 4) { [weak self] lenData in
      guard let self, let lenData else { return }
      let len = lenData.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
      guard len > 0 && len <= 1024 * 1024 else { return }
      self.readExact(on: conn, count: Int(len)) { [weak self] body in
        guard let self, let body else { return }
        self.handleControlBody(body)
        self.readNextControlMessage(on: conn)
      }
    }
  }

  private func handleControlBody(_ body: Data) {
    let decoder = JSONDecoder()
    guard let env = try? decoder.decode(ControlEnvelope.self, from: body) else { return }
    switch env.type {
    case "welcome":
      if let w = try? decoder.decode(WelcomeMessage.self, from: body) {
        onWelcome?(w)
      }
    case "apps_list":
      if let list = try? decoder.decode(AppsListMessage.self, from: body) {
        onAppsList?(list)
      }
    case "session_started":
      if let s = try? decoder.decode(SessionStartedMessage.self, from: body) {
        onSessionStarted?(s)
      }
    case "session_stopped":
      if let s = try? decoder.decode(SessionStoppedMessage.self, from: body) {
        onSessionStopped?(s)
      }
    case "session_error":
      if let e = try? decoder.decode(SessionErrorMessage.self, from: body) {
        onSessionError?(e)
      }
    case "rate_update":
      if let u = try? decoder.decode(RateUpdateMessage.self, from: body) {
        onRateUpdate?(u)
      }
    case "clipboard_sync":
      if let clip = try? decoder.decode(ClipboardSyncMessage.self, from: body) {
        onClipboardSync?(clip.text)
      }
    case "cursor_shape":
      if let cur = try? decoder.decode(CursorShapeMessage.self, from: body) {
        onCursorShape?(cur)
      }
    case "window_opened":
      if let win = try? decoder.decode(RootlessWindowDescriptor.self, from: body) {
        onWindowOpened?(win)
      }
    case "window_updated":
      if let win = try? decoder.decode(RootlessWindowDescriptor.self, from: body) {
        onWindowUpdated?(win)
      }
    case "window_closed":
      if let msg = try? decoder.decode(WindowClosedMessage.self, from: body) {
        onWindowClosed?(msg.windowId)
      }
    case "pong":
      if let sentUs = env.clientTsUs {
        let nowUs = UInt64(Date().timeIntervalSince1970 * 1_000_000.0)
        if nowUs >= sentUs {
          onRttSampleMs?(Double(nowUs - sentUs) / 1000.0)
        }
      }
    default:
      break
    }
  }

  private func dispatchIncomingUniStream(_ conn: NWConnection) {
    readExact(on: conn, count: 1) { [weak self] first in
      guard let self, let first, let kind = first.first else {
        conn.cancel()
        return
      }
      switch kind {
      case KagamiProtocol.streamVideo:
        self.videoConn?.cancel()
        self.videoConn = conn
        self.readVideoUniStream(conn, prefix: first)
      case KagamiProtocol.streamAudio:
        self.audioConn?.cancel()
        self.audioConn = conn
        self.readAudioUniStream(conn, prefix: first)
      default:
        conn.cancel()
      }
    }
  }

  private func readVideoUniStream(_ conn: NWConnection, prefix: Data) {
    readExact(on: conn, count: KagamiProtocol.videoHeaderLen - 1) { [weak self] restHdr in
      guard let self, let restHdr else {
        conn.cancel()
        if self?.videoConn === conn {
          self?.onVideoStreamClosed?("视频流首帧头读取中断")
        }
        return
      }
      var fullHdr = prefix
      fullHdr.append(restHdr)
      guard let header = VideoFrameHeader.parse(fullHdr),
        header.payloadLen > 0,
        header.payloadLen <= 16 * 1024 * 1024
      else {
        conn.cancel()
        if self.videoConn === conn {
          self.onVideoStreamClosed?("视频流帧头异常")
        }
        return
      }
      self.readExact(on: conn, count: Int(header.payloadLen)) { [weak self] payload in
        guard let self, let payload else {
          conn.cancel()
          if self?.videoConn === conn {
            self?.onVideoStreamClosed?("视频帧载荷读取中断")
          }
          return
        }
        self.onVideoFrame?(header, payload)
        // Continue reading subsequent P-frames on this persistent uni-stream until FIN
        self.readNextVideoFrameOnStream(conn)
      }
    }
  }

  private func readNextVideoFrameOnStream(_ conn: NWConnection) {
    readExact(on: conn, count: KagamiProtocol.videoHeaderLen) { [weak self] fullHdr in
      guard let self, let fullHdr,
        let header = VideoFrameHeader.parse(fullHdr),
        header.payloadLen > 0,
        header.payloadLen <= 16 * 1024 * 1024
      else {
        conn.cancel()
        if self?.videoConn === conn {
          self?.onVideoStreamClosed?("视频流意外关闭，正在请求恢复")
        }
        return
      }
      self.readExact(on: conn, count: Int(header.payloadLen)) { [weak self] payload in
        guard let self, let payload else {
          conn.cancel()
          if self?.videoConn === conn {
            self?.onVideoStreamClosed?("视频流传输中断，正在请求恢复")
          }
          return
        }
        self.onVideoFrame?(header, payload)
        self.readNextVideoFrameOnStream(conn)
      }
    }
  }

  private func readAudioUniStream(_ conn: NWConnection, prefix: Data) {
    readExact(on: conn, count: KagamiProtocol.audioHeaderLen - 1) { [weak self] restHdr in
      guard let self, let restHdr else {
        conn.cancel()
        return
      }
      var fullHdr = prefix
      fullHdr.append(restHdr)
      guard let hdr = AudioStreamHeader.parse(fullHdr) else {
        conn.cancel()
        return
      }
      self.onAudioHeader?(hdr)
      self.readNextAudioPacket(on: conn)
    }
  }

  private func readNextAudioPacket(on conn: NWConnection) {
    readExact(on: conn, count: 10) { [weak self] pktHdr in
      guard let self, let pktHdr else { return }
      let b = [UInt8](pktHdr)
      var pts: UInt64 = 0
      for i in 0..<8 { pts = (pts << 8) | UInt64(b[i]) }
      let len = Int((UInt16(b[8]) << 8) | UInt16(b[9]))
      guard len > 0 && len <= 4096 else { return }
      self.readExact(on: conn, count: len) { [weak self] opus in
        guard let self, let opus else { return }
        self.onAudioPacket?(pts, opus)
        self.readNextAudioPacket(on: conn)
      }
    }
  }

  private func readExact(
    on conn: NWConnection,
    count: Int,
    accumulated: Data = Data(),
    completion: @escaping (Data?) -> Void
  ) {
    let remaining = count - accumulated.count
    if remaining <= 0 {
      completion(accumulated)
      return
    }
    conn.receive(minimumIncompleteLength: 1, maximumLength: remaining) {
      [weak self] data, _, isComplete, error in
      if error != nil {
        completion(nil)
        return
      }
      var next = accumulated
      if let data {
        next.append(data)
      }
      if next.count >= count {
        completion(next)
      } else if isComplete {
        completion(nil)
      } else {
        self?.readExact(on: conn, count: count, accumulated: next, completion: completion)
      }
    }
  }
}
