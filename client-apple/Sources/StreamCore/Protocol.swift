// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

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
  case av1OBU = 3
  case st444Chroma = 4

  public var label: String {
    switch self {
    case .h264AnnexB: return "H.264"
    case .hevcAnnexB: return "HEVC"
    case .losslessPNG: return "LOSSLESS"
    case .av1OBU: return "AV1"
    case .st444Chroma: return "ST-444"
    }
  }
}

public struct FrameFlags: OptionSet, Sendable {
  public let rawValue: UInt8
  public init(rawValue: UInt8) { self.rawValue = rawValue }

  public static let keyframe = FrameFlags(rawValue: 0x01)
  public static let fullFrame = FrameFlags(rawValue: 0x02)
  public static let stillRefinement = FrameFlags(rawValue: 0x04)
  public static let temporalDisposable = FrameFlags(rawValue: 0x08)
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
      let kind = FrameKind(rawValue: bytes[1])
    else {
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
  public let defaultWidth: UInt16
  public let defaultHeight: UInt16

  private enum CodingKeys: String, CodingKey {
    case id
    case name
    case category
    case description
    case defaultWidth = "default_width"
    case defaultHeight = "default_height"
  }
}

public struct ActiveSessionInfo: Codable, Equatable, Sendable {
  public let sessionId: String
  public let appId: String
  public let windowTitle: String
  public let width: UInt16
  public let height: UInt16
  public let codec: String
  public let fps: UInt32
  public let audioEnabled: Bool
  public let losslessRefinement: Bool
  public let encoderName: String

  private enum CodingKeys: String, CodingKey {
    case sessionId = "session_id"
    case appId = "app_id"
    case windowTitle = "window_title"
    case width
    case height
    case codec
    case fps
    case audioEnabled = "audio_enabled"
    case losslessRefinement = "lossless_refinement"
    case encoderName = "encoder_name"
  }
}

public struct HelloMessage: Codable, Sendable {
  public let type: String
  public let protocolVersion: UInt32
  public let clientName: String
  public let supportedCodecs: [String]
  public let supportsLosslessPatch: Bool
  public let supportsAudioOpus: Bool
  public let preferredFps: UInt32

  private enum CodingKeys: String, CodingKey {
    case type
    case protocolVersion = "protocol_version"
    case clientName = "client_name"
    case supportedCodecs = "supported_codecs"
    case supportsLosslessPatch = "supports_lossless_patch"
    case supportsAudioOpus = "supports_audio_opus"
    case preferredFps = "preferred_fps"
  }

  public init(clientName: String = "kagami-apple", preferredFps: UInt32 = 60) {
    self.type = "hello"
    self.protocolVersion = KagamiProtocol.version
    self.clientName = clientName
    self.supportedCodecs = ["h264", "hevc", "av1"]
    self.supportsLosslessPatch = true
    self.supportsAudioOpus = true
    self.preferredFps = preferredFps
  }
}

public struct WelcomeMessage: Codable, Sendable {
  public let type: String
  public let protocolVersion: UInt32
  public let hostName: String
  public let encoderName: String
  public let headlessCapable: Bool
  public let apps: [AppEntry]
  public let activeSession: ActiveSessionInfo?

  private enum CodingKeys: String, CodingKey {
    case type
    case protocolVersion = "protocol_version"
    case hostName = "host_name"
    case encoderName = "encoder_name"
    case headlessCapable = "headless_capable"
    case apps
    case activeSession = "active_session"
  }
}

public struct AppsListMessage: Codable, Sendable {
  public let type: String
  public let apps: [AppEntry]
  public let activeSession: ActiveSessionInfo?

  private enum CodingKeys: String, CodingKey {
    case type
    case apps
    case activeSession = "active_session"
  }
}

public struct SessionStartedMessage: Codable, Sendable {
  public let type: String
  public let sessionId: String
  public let appId: String
  public let windowTitle: String
  public let width: UInt16
  public let height: UInt16
  public let codec: String
  public let fps: UInt32
  public let audioEnabled: Bool
  public let losslessRefinement: Bool
  public let encoderName: String

  private enum CodingKeys: String, CodingKey {
    case type
    case sessionId = "session_id"
    case appId = "app_id"
    case windowTitle = "window_title"
    case width
    case height
    case codec
    case fps
    case audioEnabled = "audio_enabled"
    case losslessRefinement = "lossless_refinement"
    case encoderName = "encoder_name"
  }

  public var asActiveInfo: ActiveSessionInfo {
    ActiveSessionInfo(
      sessionId: sessionId,
      appId: appId,
      windowTitle: windowTitle,
      width: width,
      height: height,
      codec: codec,
      fps: fps,
      audioEnabled: audioEnabled,
      losslessRefinement: losslessRefinement,
      encoderName: encoderName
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

public struct RateUpdateMessage: Codable, Sendable {
  public let type: String
  public let targetBitrateKbps: UInt32
  public let congestionState: String
  public let fecOverheadPct: UInt8

  private enum CodingKeys: String, CodingKey {
    case type
    case targetBitrateKbps = "target_bitrate_kbps"
    case congestionState = "congestion_state"
    case fecOverheadPct = "fec_overhead_pct"
  }
}

public struct ClipboardSyncMessage: Codable, Sendable {
  public let type: String
  public let text: String

  public init(text: String) {
    self.type = "clipboard_sync"
    self.text = text
  }
}

public struct CursorShapeMessage: Codable, Sendable {
  public let type: String
  public let visible: Bool
  public let hash: UInt64
  public let named: String
  public let width: UInt16
  public let height: UInt16
  public let hotspotX: UInt16
  public let hotspotY: UInt16
  public let rgbaBase64: String

  private enum CodingKeys: String, CodingKey {
    case type
    case visible
    case hash
    case named
    case width
    case height
    case hotspotX = "hotspot_x"
    case hotspotY = "hotspot_y"
    case rgbaBase64 = "rgba_base64"
  }
}

public struct RootlessWindowDescriptor: Codable, Equatable, Sendable {
  public let windowId: UInt32
  public let title: String
  public let appId: String
  public let x: Int32
  public let y: Int32
  public let width: UInt16
  public let height: UInt16

  private enum CodingKeys: String, CodingKey {
    case windowId = "window_id"
    case title
    case appId = "app_id"
    case x
    case y
    case width
    case height
  }

  public init(
    windowId: UInt32,
    title: String,
    appId: String = "",
    x: Int32,
    y: Int32,
    width: UInt16,
    height: UInt16
  ) {
    self.windowId = windowId
    self.title = title
    self.appId = appId
    self.x = x
    self.y = y
    self.width = width
    self.height = height
  }
}

public struct WindowClosedMessage: Codable, Sendable {
  public let type: String
  public let windowId: UInt32

  private enum CodingKeys: String, CodingKey {
    case type
    case windowId = "window_id"
  }
}

public struct ControlEnvelope: Codable, Sendable {
  public let type: String
  public let clientTsUs: UInt64?
  public let hostTsUs: UInt64?

  private enum CodingKeys: String, CodingKey {
    case type
    case clientTsUs = "client_ts_us"
    case hostTsUs = "host_ts_us"
  }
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
    case .mouseMove(let x, let y):
      data.append(0x01)
      appendFloatBE(&data, x)
      appendFloatBE(&data, y)
    case .mouseButton(let btn, let pressed, let x, let y):
      data.append(0x02)
      data.append(btn)
      data.append(pressed ? 1 : 0)
      appendFloatBE(&data, x)
      appendFloatBE(&data, y)
    case .mouseScroll(let dx, let dy):
      data.append(0x03)
      appendFloatBE(&data, dx)
      appendFloatBE(&data, dy)
    case .keyEvent(let code, let pressed):
      data.append(0x04)
      var be = code.bigEndian
      withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
      data.append(pressed ? 1 : 0)
    case .mouseMoveRelative(let dx, let dy):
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
