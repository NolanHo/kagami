import Foundation

public struct TelemetrySnapshot: Sendable {
    public var fps: Double = 0
    public var bitrateMbps: Double = 0
    public var rttMs: Double = 0
    public var hostEncodeMs: Double = 0
    public var clientDecodeMs: Double = 0
    public var activeMode: String = "—"
    public var resolution: String = "—"
    public var encoderName: String = "—"
    public var audioEnabled: Bool = false
    public var losslessCount: UInt64 = 0
    public var videoFramesCount: UInt64 = 0
    public var isLosslessActive: Bool = false

    public init() {}
}

public final class TelemetryTracker {
    private var windowStart = CFAbsoluteTimeGetCurrent()
    private var framesInWindow = 0
    private var bytesInWindow = 0
    public private(set) var snapshot = TelemetrySnapshot()

    public init() {}

    public func setSession(_ started: SessionStartedMessage) {
        snapshot.resolution = "\(started.width)×\(started.height)"
        snapshot.encoderName = started.encoder_name
        snapshot.audioEnabled = started.audio_enabled
        snapshot.losslessCount = 0
        snapshot.videoFramesCount = 0
        framesInWindow = 0
        bytesInWindow = 0
        windowStart = CFAbsoluteTimeGetCurrent()
    }

    public func recordRtt(_ rttMs: Double) {
        if snapshot.rttMs == 0 {
            snapshot.rttMs = rttMs
        } else {
            snapshot.rttMs = snapshot.rttMs * 0.7 + rttMs * 0.3
        }
    }

    public func recordFrame(header: VideoFrameHeader, payloadBytes: Int, decodeMs: Double) {
        framesInWindow += 1
        bytesInWindow += payloadBytes + KagamiProtocol.videoHeaderLen
        snapshot.resolution = "\(header.width)×\(header.height)"
        snapshot.activeMode = header.frameKind.label
        snapshot.hostEncodeMs = Double(header.encodeUs) / 1000.0
        snapshot.clientDecodeMs = decodeMs

        if header.frameKind == .losslessPNG {
            snapshot.losslessCount += 1
            snapshot.isLosslessActive = true
        } else {
            snapshot.videoFramesCount += 1
            snapshot.isLosslessActive = false
        }

        let now = CFAbsoluteTimeGetCurrent()
        let dt = now - windowStart
        if dt >= 0.5 {
            snapshot.fps = Double(framesInWindow) / dt
            snapshot.bitrateMbps = (Double(bytesInWindow) * 8.0) / (dt * 1_000_000.0)
            framesInWindow = 0
            bytesInWindow = 0
            windowStart = now
        }
    }
}
