// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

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
  public var hybridPatchCount: UInt64 = 0
  public var st444TileCount: UInt64 = 0
  public var st444Active: Bool = false
  public var videoFramesCount: UInt64 = 0
  public var isLosslessActive: Bool = false
  public var gccTargetKbps: UInt32 = 0
  public var gccState: String = "normal"
  public var fecOverheadPct: UInt8 = 0
  public var vsyncWaitMs: Double = 0
  public var displayHz: Double = 60.0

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
    snapshot.encoderName = started.encoderName
    snapshot.audioEnabled = started.audioEnabled
    snapshot.losslessCount = 0
    snapshot.st444TileCount = 0
    snapshot.st444Active = false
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

  public func recordRateUpdate(_ upd: RateUpdateMessage) {
    snapshot.gccTargetKbps = upd.targetBitrateKbps
    snapshot.gccState = upd.congestionState
    snapshot.fecOverheadPct = upd.fecOverheadPct
  }

  public func recordSt444Tiles(_ count: Int) {
    snapshot.st444TileCount += UInt64(count)
    snapshot.st444Active = count > 0 || snapshot.st444TileCount > 0
  }

  public func recordVSync(waitMs: Double, displayHz: Double) {
    if snapshot.vsyncWaitMs == 0 {
      snapshot.vsyncWaitMs = waitMs
    } else {
      snapshot.vsyncWaitMs = snapshot.vsyncWaitMs * 0.75 + waitMs * 0.25
    }
    if displayHz >= 24.0 && displayHz <= 360.0 {
      snapshot.displayHz = displayHz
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
      if !header.flags.contains(.fullFrame) {
        snapshot.hybridPatchCount += 1
      }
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
