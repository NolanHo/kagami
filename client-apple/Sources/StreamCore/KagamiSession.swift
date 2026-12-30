import Foundation
import CoreVideo
import Combine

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
    @Published public private(set) var audioPacketsReceived: UInt64 = 0
    @Published public var losslessRefinementEnabled: Bool = true
    @Published public var showHud: Bool = false
    @Published public var fpsPointerLock: Bool = false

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
                self.hostName = welcome.host_name
                self.headlessCapable = welcome.headless_capable
                self.apps = welcome.apps
                self.runningSessionOnHost = welcome.active_session
                self.windowTitle = "Kagami (鏡) — \(welcome.host_name)"
                self.errorBanner = nil
            }
        }

        t.onAppsList = { [weak self] msg in
            DispatchQueue.main.async {
                self?.apps = msg.apps
                self?.runningSessionOnHost = msg.active_session
            }
        }

        t.onSessionStarted = { [weak self] started in
            guard let self else { return }
            self.decodeQueue.async {
                self.decoder.reset()
                self.lastFrameId = 0
                self.waitingForKeyframe = true
                self.bufferLock.lock()
                self._latestPixelBuffer = nil
                self.bufferLock.unlock()
                self.tracker.setSession(started)
                let snap = self.tracker.snapshot
                DispatchQueue.main.async {
                    self.runningSessionOnHost = started.asActiveInfo
                    self.windowTitle = started.window_title
                    self.losslessRefinementEnabled = started.lossless_refinement
                    self.isLaunching = false
                    self.isStreaming = true
                    self.errorBanner = nil
                    self.telemetry = snap
                }
            }
        }

        t.onSessionStopped = { [weak self] msg in
            guard let self else { return }
            self.audioPlayer.stop()
            DispatchQueue.main.async {
                self.isStreaming = false
                self.isLaunching = false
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
            DispatchQueue.main.async {
                self.audioPacketsReceived += 1
            }
        }

        t.onVideoFrame = { [weak self] header, payload in
            guard let self else { return }
            self.decodeQueue.async {
                let isKeyframe = header.flags.contains(.keyframe)
                let isLossless = (header.frameKind == .losslessPNG)

                // Drop frames from an older GOP once a newer GOP keyframe has arrived
                if header.frameId < self.lastFrameId && !isLossless {
                    return
                }

                // Never feed an orphaned P-frame before an IDR keyframe initializes VideoToolbox
                if !isLossless && self.waitingForKeyframe && !isKeyframe {
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - self.lastPliTime >= 0.25 {
                        self.lastPliTime = now
                        self.transport?.requestKeyframe(reason: "awaiting_idr")
                    }
                    return
                }

                self.lastFrameId = max(self.lastFrameId, header.frameId)

                if let (pixelBuffer, decodeMs) = self.decoder.decode(header: header, payload: payload) {
                    if isKeyframe && !isLossless {
                        self.waitingForKeyframe = false
                    }
                    self.bufferLock.lock()
                    self._latestPixelBuffer = pixelBuffer
                    self.bufferLock.unlock()

                    self.tracker.recordFrame(header: header, payloadBytes: payload.count, decodeMs: decodeMs)
                    self.onDecodedPixelBuffer?(pixelBuffer)

                    let now = CFAbsoluteTimeGetCurrent()
                    if now - self.lastUiUpdate >= 0.15 || isLossless {
                        self.lastUiUpdate = now
                        let snap = self.tracker.snapshot
                        DispatchQueue.main.async {
                            self.telemetry = snap
                        }
                    }
                } else if !isLossless {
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
            width: width ?? app.default_width,
            height: height ?? app.default_height,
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
}
