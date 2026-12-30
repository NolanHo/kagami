// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import VideoToolbox

/// Hardware H.264 / HEVC decoder using Apple VideoToolbox plus pixel-perfect
/// Progressive Lossless PNG decoder — both output Metal-compatible `32BGRA` `CVPixelBuffer`s
/// so the renderer switches seamlessly between 60fps video and lossless text refinement.
public final class KagamiVideoDecoder {
  private var session: VTDecompressionSession?
  private var formatDesc: CMVideoFormatDescription?
  private var activeCodec: FrameKind?

  private var sps: Data?
  private var pps: Data?
  private var vps: Data?
  private var lastBaseBuffer: CVPixelBuffer?
  public private(set) var lastErrorStatus: OSStatus = noErr
  public private(set) var lastErrorReason: String = ""

  public init() {}

  deinit {
    reset()
  }

  public func reset() {
    if let s = session {
      VTDecompressionSessionInvalidate(s)
    }
    session = nil
    formatDesc = nil
    activeCodec = nil
    sps = nil
    pps = nil
    vps = nil
    lastBaseBuffer = nil
    lastErrorStatus = noErr
    lastErrorReason = ""
  }

  /// Decodes a received video frame or 64×64 hybrid lossless PNG patch into a Metal-ready BGRA `CVPixelBuffer`.
  public func decode(header: VideoFrameHeader, payload: Data) -> (CVPixelBuffer, Double)? {
    let t0 = CFAbsoluteTimeGetCurrent()
    let pixelBuffer: CVPixelBuffer?
    switch header.frameKind {
    case .losslessPNG:
      let isPartial =
        !header.flags.contains(.fullFrame)
        && header.rectW > 0
        && header.rectH > 0
        && (header.rectW < header.width || header.rectH < header.height)
      if isPartial {
        guard let base = lastBaseBuffer else { return nil }
        pixelBuffer = compositePatchPNG(payload, onto: base, header: header)
      } else {
        pixelBuffer = decodePNGToPixelBuffer(payload)
      }
    case .h264AnnexB:
      pixelBuffer = decodeH264(annexB: payload, ptsUs: header.captureTsUs)
    case .hevcAnnexB:
      pixelBuffer = decodeHEVC(annexB: payload, ptsUs: header.captureTsUs)
    }
    guard let pb = pixelBuffer else { return nil }
    lastBaseBuffer = pb
    lastErrorStatus = noErr
    lastErrorReason = ""
    let decodeMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
    return (pb, decodeMs)
  }

  // MARK: - H.264 Annex-B -> VideoToolbox

  private func decodeH264(annexB: Data, ptsUs: UInt64) -> CVPixelBuffer? {
    let nalus = splitAnnexBNALUs(annexB)
    var vclNalus: [Data] = []
    var paramsChanged = false

    for nalu in nalus {
      guard let first = nalu.first else { continue }
      let nalType = first & 0x1F
      switch nalType {
      case 7:  // SPS
        if sps != nalu {
          sps = nalu
          paramsChanged = true
        }
      case 8:  // PPS
        if pps != nalu {
          pps = nalu
          paramsChanged = true
        }
      case 9, 6:  // AUD / SEI
        continue
      default:
        vclNalus.append(nalu)
      }
    }

    if paramsChanged || session == nil || activeCodec != .h264AnnexB,
      let sps, let pps
    {
      if !configureH264Session(sps: sps, pps: pps) {
        return nil
      }
    }

    guard !vclNalus.isEmpty, let session, let formatDesc else { return nil }
    return decodeLengthPrefixedNALUs(
      vclNalus, session: session, formatDesc: formatDesc, ptsUs: ptsUs)
  }

  private func configureH264Session(sps: Data, pps: Data) -> Bool {
    if let s = session { VTDecompressionSessionInvalidate(s) }
    session = nil
    formatDesc = nil

    var desc: CMVideoFormatDescription?
    let status: OSStatus = sps.withUnsafeBytes { spsBuf in
      pps.withUnsafeBytes { ppsBuf in
        guard let spsPtr = spsBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
          let ppsPtr = ppsBuf.baseAddress?.assumingMemoryBound(to: UInt8.self)
        else {
          return -1
        }
        var ptrs: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
        var sizes: [Int] = [sps.count, pps.count]
        return CMVideoFormatDescriptionCreateFromH264ParameterSets(
          allocator: kCFAllocatorDefault,
          parameterSetCount: 2,
          parameterSetPointers: &ptrs,
          parameterSetSizes: &sizes,
          nalUnitHeaderLength: 4,
          formatDescriptionOut: &desc
        )
      }
    }
    guard status == noErr, let desc else { return false }
    return createVTSession(formatDesc: desc, codec: .h264AnnexB)
  }

  // MARK: - HEVC Annex-B -> VideoToolbox

  private func decodeHEVC(annexB: Data, ptsUs: UInt64) -> CVPixelBuffer? {
    let nalus = splitAnnexBNALUs(annexB)
    var vclNalus: [Data] = []
    var paramsChanged = false

    for nalu in nalus {
      guard let first = nalu.first else { continue }
      let nalType = (first >> 1) & 0x3F
      switch nalType {
      case 32:  // VPS
        if vps != nalu {
          vps = nalu
          paramsChanged = true
        }
      case 33:  // SPS
        if sps != nalu {
          sps = nalu
          paramsChanged = true
        }
      case 34:  // PPS
        if pps != nalu {
          pps = nalu
          paramsChanged = true
        }
      case 35, 39, 40:  // AUD / SEI
        continue
      default:
        vclNalus.append(nalu)
      }
    }

    if paramsChanged || session == nil || activeCodec != .hevcAnnexB,
      let vps, let sps, let pps
    {
      if !configureHEVCSession(vps: vps, sps: sps, pps: pps) {
        return nil
      }
    }

    guard !vclNalus.isEmpty, let session, let formatDesc else { return nil }
    return decodeLengthPrefixedNALUs(
      vclNalus, session: session, formatDesc: formatDesc, ptsUs: ptsUs)
  }

  private func configureHEVCSession(vps: Data, sps: Data, pps: Data) -> Bool {
    if let s = session { VTDecompressionSessionInvalidate(s) }
    session = nil
    formatDesc = nil

    var desc: CMVideoFormatDescription?
    let status: OSStatus = vps.withUnsafeBytes { vpsBuf in
      sps.withUnsafeBytes { spsBuf in
        pps.withUnsafeBytes { ppsBuf in
          guard let vpsPtr = vpsBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
            let spsPtr = spsBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
            let ppsPtr = ppsBuf.baseAddress?.assumingMemoryBound(to: UInt8.self)
          else {
            return -1
          }
          var ptrs: [UnsafePointer<UInt8>] = [vpsPtr, spsPtr, ppsPtr]
          var sizes: [Int] = [vps.count, sps.count, pps.count]
          return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault,
            parameterSetCount: 3,
            parameterSetPointers: &ptrs,
            parameterSetSizes: &sizes,
            nalUnitHeaderLength: 4,
            extensions: nil,
            formatDescriptionOut: &desc
          )
        }
      }
    }
    guard status == noErr, let desc else { return false }
    return createVTSession(formatDesc: desc, codec: .hevcAnnexB)
  }

  private func createVTSession(formatDesc: CMVideoFormatDescription, codec: FrameKind) -> Bool {
    let destAttrs: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    var sess: VTDecompressionSession?
    let st = VTDecompressionSessionCreate(
      allocator: kCFAllocatorDefault,
      formatDescription: formatDesc,
      decoderSpecification: nil,
      imageBufferAttributes: destAttrs as CFDictionary,
      outputCallback: nil,
      decompressionSessionOut: &sess
    )
    guard st == noErr, let sess else { return false }
    VTSessionSetProperty(sess, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    self.formatDesc = formatDesc
    self.session = sess
    self.activeCodec = codec
    return true
  }

  private func decodeLengthPrefixedNALUs(
    _ nalus: [Data],
    session: VTDecompressionSession,
    formatDesc: CMVideoFormatDescription,
    ptsUs: UInt64
  ) -> CVPixelBuffer? {
    var totalSize = 0
    for n in nalus { totalSize += 4 + n.count }
    var avcc = Data(capacity: totalSize)
    for n in nalus {
      var beLen = UInt32(n.count).bigEndian
      withUnsafeBytes(of: &beLen) { avcc.append(contentsOf: $0) }
      avcc.append(n)
    }

    var blockBuf: CMBlockBuffer?
    let allocStatus = CMBlockBufferCreateWithMemoryBlock(
      allocator: kCFAllocatorDefault,
      memoryBlock: nil,
      blockLength: avcc.count,
      blockAllocator: kCFAllocatorDefault,
      customBlockSource: nil,
      offsetToData: 0,
      dataLength: avcc.count,
      flags: 0,
      blockBufferOut: &blockBuf
    )
    guard allocStatus == kCMBlockBufferNoErr, let blockBuf else { return nil }

    let copyStatus = avcc.withUnsafeBytes { raw in
      CMBlockBufferReplaceDataBytes(
        with: raw.baseAddress!,
        blockBuffer: blockBuf,
        offsetIntoDestination: 0,
        dataLength: avcc.count
      )
    }
    guard copyStatus == kCMBlockBufferNoErr else { return nil }

    var sampleBuf: CMSampleBuffer?
    var timing = CMSampleTimingInfo(
      duration: .invalid,
      presentationTimeStamp: CMTime(value: Int64(ptsUs), timescale: 1_000_000),
      decodeTimeStamp: .invalid
    )
    var sampleSize = avcc.count
    let sbStatus = CMSampleBufferCreateReady(
      allocator: kCFAllocatorDefault,
      dataBuffer: blockBuf,
      formatDescription: formatDesc,
      sampleCount: 1,
      sampleTimingEntryCount: 1,
      sampleTimingArray: &timing,
      sampleSizeEntryCount: 1,
      sampleSizeArray: &sampleSize,
      sampleBufferOut: &sampleBuf
    )
    guard sbStatus == noErr, let sampleBuf else { return nil }

    var decoded: CVPixelBuffer?
    var callbackStatus: OSStatus = noErr
    var infoFlags = VTDecodeInfoFlags()
    let decodeStatus = VTDecompressionSessionDecodeFrame(
      session,
      sampleBuffer: sampleBuf,
      flags: [],
      infoFlagsOut: &infoFlags
    ) { status, _, imageBuffer, _, _ in
      callbackStatus = status
      if status == noErr, let img = imageBuffer {
        decoded = img
      }
    }
    if decodeStatus != noErr {
      lastErrorStatus = decodeStatus
      lastErrorReason = "VTDecompressionSessionDecodeFrame failed (\(decodeStatus))"
      return nil
    }
    if callbackStatus != noErr {
      lastErrorStatus = callbackStatus
      lastErrorReason = "VideoToolbox callback error (\(callbackStatus))"
      return nil
    }
    return decoded
  }

  // MARK: - Progressive Lossless PNG & 64×64 Hybrid Tile Patch Compositing

  private func compositePatchPNG(
    _ pngData: Data,
    onto baseBuffer: CVPixelBuffer,
    header: VideoFrameHeader
  ) -> CVPixelBuffer? {
    guard let src = CGImageSourceCreateWithData(pngData as CFData, nil),
      let patchImg = CGImageSourceCreateImageAtIndex(src, 0, nil)
    else {
      return nil
    }

    let fullW = CVPixelBufferGetWidth(baseBuffer)
    let fullH = CVPixelBufferGetHeight(baseBuffer)
    guard fullW > 0, fullH > 0 else { return nil }

    let attrs: [String: Any] = [
      kCVPixelBufferCGImageCompatibilityKey as String: true,
      kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
      kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    var outOpt: CVPixelBuffer?
    guard
      CVPixelBufferCreate(
        kCFAllocatorDefault,
        fullW,
        fullH,
        kCVPixelFormatType_32BGRA,
        attrs as CFDictionary,
        &outOpt
      ) == kCVReturnSuccess, let outPB = outOpt
    else {
      return nil
    }

    CVPixelBufferLockBaseAddress(baseBuffer, .readOnly)
    CVPixelBufferLockBaseAddress(outPB, [])
    defer {
      CVPixelBufferUnlockBaseAddress(outPB, [])
      CVPixelBufferUnlockBaseAddress(baseBuffer, .readOnly)
    }

    guard let srcBase = CVPixelBufferGetBaseAddress(baseBuffer),
      let dstBase = CVPixelBufferGetBaseAddress(outPB)
    else {
      return nil
    }
    let srcStride = CVPixelBufferGetBytesPerRow(baseBuffer)
    let dstStride = CVPixelBufferGetBytesPerRow(outPB)
    let copyBytes = min(srcStride, dstStride)
    for row in 0..<fullH {
      memcpy(dstBase + row * dstStride, srcBase + row * srcStride, copyBytes)
    }

    let bitmapInfo =
      CGBitmapInfo.byteOrder32Little.rawValue
      | CGImageAlphaInfo.premultipliedFirst.rawValue
    guard
      let ctx = CGContext(
        data: dstBase,
        width: fullW,
        height: fullH,
        bitsPerComponent: 8,
        bytesPerRow: dstStride,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: bitmapInfo
      )
    else {
      return outPB
    }

    // CoreGraphics origin is bottom-left; header rectY is top-down pixels.
    let cgY = CGFloat(fullH) - CGFloat(header.rectY) - CGFloat(header.rectH)
    let patchRect = CGRect(
      x: CGFloat(header.rectX),
      y: cgY,
      width: CGFloat(header.rectW),
      height: CGFloat(header.rectH)
    )
    ctx.draw(patchImg, in: patchRect)
    return outPB
  }

  private func decodePNGToPixelBuffer(_ pngData: Data) -> CVPixelBuffer? {
    guard let src = CGImageSourceCreateWithData(pngData as CFData, nil),
      let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil)
    else {
      return nil
    }

    let width = cgImage.width
    let height = cgImage.height
    let attrs: [String: Any] = [
      kCVPixelBufferCGImageCompatibilityKey as String: true,
      kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
      kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    var pb: CVPixelBuffer?
    let status = CVPixelBufferCreate(
      kCFAllocatorDefault,
      width,
      height,
      kCVPixelFormatType_32BGRA,
      attrs as CFDictionary,
      &pb
    )
    guard status == kCVReturnSuccess, let pixelBuffer = pb else { return nil }

    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

    guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
    let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo =
      CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

    guard
      let ctx = CGContext(
        data: base,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: colorSpace,
        bitmapInfo: bitmapInfo
      )
    else {
      return nil
    }
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
    return pixelBuffer
  }

  // MARK: - Annex-B Start Code Splitter

  private func splitAnnexBNALUs(_ data: Data) -> [Data] {
    let bytes = [UInt8](data)
    let n = bytes.count
    var starts: [(offset: Int, codeLen: Int)] = []
    var i = 0
    while i + 3 < n {
      if bytes[i] == 0 && bytes[i + 1] == 0 {
        if bytes[i + 2] == 1 {
          starts.append((i, 3))
          i += 3
          continue
        } else if i + 3 < n && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
          starts.append((i, 4))
          i += 4
          continue
        }
      }
      i += 1
    }
    guard !starts.isEmpty else { return [] }

    var result: [Data] = []
    result.reserveCapacity(starts.count)
    for idx in 0..<starts.count {
      let payloadStart = starts[idx].offset + starts[idx].codeLen
      let payloadEnd = (idx + 1 < starts.count) ? starts[idx + 1].offset : n
      if payloadEnd > payloadStart {
        result.append(Data(bytes[payloadStart..<payloadEnd]))
      }
    }
    return result
  }
}
