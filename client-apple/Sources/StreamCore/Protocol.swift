import Foundation

public enum KagamiProtocol {
    public static let alpn = "kagami/1"
    public static let version: UInt32 = 1

    public static let streamControl: UInt8 = 0x01
    public static let streamInput: UInt8 = 0x02
    public static let streamVideo: UInt8 = 0x10
    public static let streamAudio: UInt8 = 0x11

    public static let videoHeaderLen = 40
    public static let audioHeaderLen = 8
}

public enum FrameKind: UInt8, Sendable {
    case h264AnnexB = 0
    case hevcAnnexB = 1
    case losslessPNG = 2

    public var label: String {
        switch self {
        case .h264AnnexB: return "H.264"
        case .hevcAnnexB: return "HEVC"
        case .losslessPNG: return "LOSSLESS"
        }
    }
}

public struct FrameFlags: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let keyframe = FrameFlags(rawValue: 0x01)
    public static let fullFrame = FrameFlags(rawValue: 0x02)
    public static let stillRefinement = FrameFlags(rawValue: 0x04)
}

public struct VideoFrameHeader: Sendable {
    public let frameKind: FrameKind
    public let flags: FrameFlags
    public let frameId: UInt64
    public let captureTsUs: UInt64
    public let encodeUs: UInt32
    public let width: UInt16
    public let height: UInt16
    public let rectX: UInt16
    public let rectY: UInt16
    public let rectW: UInt16
    public let rectH: UInt16
    public let payloadLen: UInt32

    public static func parse(_ data: Data) -> VideoFrameHeader? {
        guard data.count >= KagamiProtocol.videoHeaderLen else { return nil }
        let bytes = [UInt8](data.prefix(KagamiProtocol.videoHeaderLen))
        guard bytes[0] == KagamiProtocol.streamVideo,
              let kind = FrameKind(rawValue: bytes[1]) else {
            return nil
        }

        func u16(_ offset: Int) -> UInt16 {
            (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
        }
        func u32(_ offset: Int) -> UInt32 {
            (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
        }
        func u64(_ offset: Int) -> UInt64 {
            (UInt64(u32(offset)) << 32) | UInt64(u32(offset + 4))
        }

        return VideoFrameHeader(
            frameKind: kind,
            flags: FrameFlags(rawValue: bytes[2]),
            frameId: u64(4),
            captureTsUs: u64(12),
            encodeUs: u32(20),
            width: u16(24),
            height: u16(26),
            rectX: u16(28),
            rectY: u16(30),
            rectW: u16(32),
            rectH: u16(34),
            payloadLen: u32(36)
        )
    }
}

public struct AudioStreamHeader: Sendable {
    public let sampleRate: UInt32
    public let channels: UInt8
    public let frameMs: UInt16

    public static func parse(_ data: Data) -> AudioStreamHeader? {
        guard data.count >= KagamiProtocol.audioHeaderLen else { return nil }
        let b = [UInt8](data.prefix(KagamiProtocol.audioHeaderLen))
        guard b[0] == KagamiProtocol.streamAudio else { return nil }
        let sr = (UInt32(b[1]) << 24) | (UInt32(b[2]) << 16) | (UInt32(b[3]) << 8) | UInt32(b[4])
        let ch = b[5]
        let fm = (UInt16(b[6]) << 8) | UInt16(b[7])
        return AudioStreamHeader(sampleRate: sr, channels: ch, frameMs: fm)
    }
}

public struct AppEntry: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let category: String
    public let description: String
    public let default_width: UInt16
    public let default_height: UInt16
}

public struct ActiveSessionInfo: Codable, Equatable, Sendable {
    public let session_id: String
    public let app_id: String
    public let window_title: String
    public let width: UInt16
    public let height: UInt16
    public let codec: String
    public let fps: UInt32
    public let audio_enabled: Bool
    public let lossless_refinement: Bool
    public let encoder_name: String
}

public struct HelloMessage: Codable, Sendable {
    public let type: String
    public let protocol_version: UInt32
    public let client_name: String
    public let supported_codecs: [String]
    public let supports_lossless_patch: Bool
    public let supports_audio_opus: Bool
    public let preferred_fps: UInt32

    public init(clientName: String = "kagami-apple", preferredFps: UInt32 = 60) {
        self.type = "hello"
        self.protocol_version = KagamiProtocol.version
        self.client_name = clientName
        self.supported_codecs = ["h264", "hevc"]
        self.supports_lossless_patch = true
        self.supports_audio_opus = true
        self.preferred_fps = preferredFps
    }
}

public struct WelcomeMessage: Codable, Sendable {
    public let type: String
    public let protocol_version: UInt32
    public let host_name: String
    public let encoder_name: String
    public let headless_capable: Bool
    public let apps: [AppEntry]
    public let active_session: ActiveSessionInfo?
}

public struct AppsListMessage: Codable, Sendable {
    public let type: String
    public let apps: [AppEntry]
    public let active_session: ActiveSessionInfo?
}

public struct SessionStartedMessage: Codable, Sendable {
    public let type: String
    public let session_id: String
    public let app_id: String
    public let window_title: String
    public let width: UInt16
    public let height: UInt16
    public let codec: String
    public let fps: UInt32
    public let audio_enabled: Bool
    public let lossless_refinement: Bool
    public let encoder_name: String

    public var asActiveInfo: ActiveSessionInfo {
        ActiveSessionInfo(
            session_id: session_id,
            app_id: app_id,
            window_title: window_title,
            width: width,
            height: height,
            codec: codec,
            fps: fps,
            audio_enabled: audio_enabled,
            lossless_refinement: lossless_refinement,
            encoder_name: encoder_name
        )
    }
}

public struct SessionStoppedMessage: Codable, Sendable {
    public let type: String
    public let reason: String
}

public struct SessionErrorMessage: Codable, Sendable {
    public let type: String
    public let message: String
}

public struct ControlEnvelope: Codable, Sendable {
    public let type: String
    public let client_ts_us: UInt64?
    public let host_ts_us: UInt64?
}

public enum InputPacket {
    case mouseMove(xNorm: Float, yNorm: Float)
    case mouseButton(button: UInt8, pressed: Bool, xNorm: Float, yNorm: Float)
    case mouseScroll(dx: Float, dy: Float)
    case keyEvent(evdevCode: UInt16, pressed: Bool)
    case mouseMoveRelative(dx: Float, dy: Float)

    public func encode() -> Data {
        var data = Data()
        switch self {
        case let .mouseMove(x, y):
            data.append(0x01)
            appendFloatBE(&data, x)
            appendFloatBE(&data, y)
        case let .mouseButton(btn, pressed, x, y):
            data.append(0x02)
            data.append(btn)
            data.append(pressed ? 1 : 0)
            appendFloatBE(&data, x)
            appendFloatBE(&data, y)
        case let .mouseScroll(dx, dy):
            data.append(0x03)
            appendFloatBE(&data, dx)
            appendFloatBE(&data, dy)
        case let .keyEvent(code, pressed):
            data.append(0x04)
            var be = code.bigEndian
            withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
            data.append(pressed ? 1 : 0)
        case let .mouseMoveRelative(dx, dy):
            data.append(0x05)
            appendFloatBE(&data, dx)
            appendFloatBE(&data, dy)
        }
        return data
    }

    private func appendFloatBE(_ data: inout Data, _ val: Float) {
        var bits = val.bitPattern.bigEndian
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
    }
}

public func frameControlJSON<T: Encodable>(_ value: T) throws -> Data {
    let body = try JSONEncoder().encode(value)
    var out = Data(capacity: 4 + body.count)
    var len = UInt32(body.count).bigEndian
    withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
    out.append(body)
    return out
}
