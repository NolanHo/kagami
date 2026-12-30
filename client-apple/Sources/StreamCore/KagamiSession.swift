import Foundation
import CoreVideo
import Combine

/// High-level observable Kagami streaming session shared across macOS, iOS, and iPadOS.
public final class KagamiSession: ObservableObject {
    @Published public private(set) var statusText: String = "Disconnected"
    @Published public private(set) var isConnected: Bool = false
    @Published public private(set) var windowTitle: String = "Kagami (鏡)"
    @Published public private(set) var peerFingerprint: String = ""
    @Published public private(set) var telemetry = TelemetrySnapshot()
    @Published public var losslessRefinementEnabled: Bool = true
    @Published public var showHud: Bool = true

    public var onDecodedPixelBuffer: ((CVPixelBuffer) -> Void)?

    private var transport: QuicTransport?
    private let decoder = KagamiVideoDecoder()
    private let tracker = TelemetryTracker()
    private let decodeQueue = DispatchQueue(label: "dev.kagami.decode", qos: .userInteractive)
    private var lastFrameId: UInt64 = 0
    private var lastUiUpdate: CFAbsoluteTime = 0

    public init() {}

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
            }
        }

        t.onPeerFingerprint = { [weak self] fp in
            DispatchQueue.main.async {
                self?.peerFingerprint = fp
            }
        }

        t.onWelcome = { [weak self] welcome in
            guard let self else { return }
            self.decodeQueue.async {
                self.tracker.setWelcome(welcome)
                let snap = self.tracker.snapshot
                DispatchQueue.main.async {
                    self.windowTitle = "Kagami — \(welcome.window_title)"
                    self.losslessRefinementEnabled = welcome.lossless_refinement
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

        t.onVideoFrame = { [weak self] header, payload in
            guard let self else { return }
            self.decodeQueue.async {
                // Drop out-of-order stale frames (preserve latest-frame low latency)
                if header.frameId < self.lastFrameId && !header.flags.contains(.stillRefinement) {
                    return
                }
                self.lastFrameId = max(self.lastFrameId, header.frameId)

                if let (pixelBuffer, decodeMs) = self.decoder.decode(header: header, payload: payload) {
                    self.tracker.recordFrame(header: header, payloadBytes: payload.count, decodeMs: decodeMs)
                    self.onDecodedPixelBuffer?(pixelBuffer)

                    let now = CFAbsoluteTimeGetCurrent()
                    if now - self.lastUiUpdate >= 0.12 || header.frameKind == .losslessPNG {
                        self.lastUiUpdate = now
                        let snap = self.tracker.snapshot
                        DispatchQueue.main.async {
                            self.telemetry = snap
                        }
                    }
                } else if header.frameKind != .losslessPNG {
                    // Missing SPS/PPS or reference frame -> request immediate IDR (PLI)
                    self.transport?.requestKeyframe(reason: "decode_miss")
                }
            }
        }

        t.connect()
    }

    public func disconnect() {
        transport?.disconnect()
        transport = nil
        DispatchQueue.main.async {
            self.isConnected = false
            self.statusText = "Disconnected"
        }
    }

    public func toggleLosslessRefinement() {
        losslessRefinementEnabled.toggle()
        transport?.setLosslessRefinement(enabled: losslessRefinementEnabled)
    }

    public func sendInput(_ packet: InputPacket) {
        transport?.sendInput(packet)
    }
}
