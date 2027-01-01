// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Single decoded `64×64` (or edge-clamped) BT.709 `(Cb, Cr)` chroma tile for ST-444 GPU fusion.
public struct St444DecodedTile: Sendable {
  public let x: Int
  public let y: Int
  public let width: Int
  public let height: Int
  /// Tightly packed `width * height * 2` bytes (`[Cb, Cr, ...]`) matching `MTLPixelFormat.rg8Unorm`.
  public let cbCrBytes: [UInt8]

  public init(x: Int, y: Int, width: Int, height: Int, cbCrBytes: [UInt8]) {
    self.x = x
    self.y = y
    self.width = width
    self.height = height
    self.cbCrBytes = cbCrBytes
  }
}

/// Decoded ST-444 Selective 4:4:4 Chroma-Boost frame update for single-pass Metal shader fusion.
public struct St444OverlayFrame: Sendable {
  public let fullWidth: Int
  public let fullHeight: Int
  public let resetMask: Bool
  /// Optional vertical scroll shift in pixels (positive = scrolled up) for GPU chroma reuse.
  public let scrollDy: Int
  public let tiles: [St444DecodedTile]

  public init(
    fullWidth: Int,
    fullHeight: Int,
    resetMask: Bool,
    scrollDy: Int = 0,
    tiles: [St444DecodedTile]
  ) {
    self.fullWidth = fullWidth
    self.fullHeight = fullHeight
    self.resetMask = resetMask
    self.scrollDy = scrollDy
    self.tiles = tiles
  }
}

/// Zero-dependency QOI-style Palette/RLE/Delta decoder for Kagami `FRAME_KIND_ST444_CHROMA` (`4`).
/// Symmetric with `host-rs/src/algo/st444.rs`.
public enum St444Decoder {
  public static func decodePacket(
    payload: Data,
    fullWidth: Int,
    fullHeight: Int
  ) -> St444OverlayFrame? {
    let bytes = [UInt8](payload)
    guard bytes.count >= 4 else { return nil }
    let tileCount = Int((UInt16(bytes[0]) << 8) | UInt16(bytes[1]))
    let flags = bytes[2]
    let resetMask = (flags & 0x01) != 0
    let hasScroll = (flags & 0x02) != 0
    var offset = 4
    var scrollDy = 0
    if hasScroll {
      guard bytes.count >= 6 else { return nil }
      let rawU16 = (UInt16(bytes[4]) << 8) | UInt16(bytes[5])
      scrollDy = Int(Int16(bitPattern: rawU16))
      offset = 6
    }
    guard tileCount <= 1024 && (tileCount > 0 || hasScroll) else { return nil }

    var tiles: [St444DecodedTile] = []
    tiles.reserveCapacity(tileCount)

    for _ in 0..<tileCount {
      guard offset + 12 <= bytes.count else { break }
      let x = Int((UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1]))
      let y = Int((UInt16(bytes[offset + 2]) << 8) | UInt16(bytes[offset + 3]))
      let w = Int((UInt16(bytes[offset + 4]) << 8) | UInt16(bytes[offset + 5]))
      let h = Int((UInt16(bytes[offset + 6]) << 8) | UInt16(bytes[offset + 7]))
      let encLen =
        (Int(bytes[offset + 8]) << 24)
        | (Int(bytes[offset + 9]) << 16)
        | (Int(bytes[offset + 10]) << 8)
        | Int(bytes[offset + 11])
      offset += 12

      guard w > 0, h > 0, w <= 64, h <= 256,
        x + w <= fullWidth, y + h <= fullHeight,
        encLen > 0, offset + encLen <= bytes.count
      else {
        return nil
      }

      guard let cbCr = decodeTileCbCr(bytes[offset..<(offset + encLen)], width: w, height: h) else {
        return nil
      }
      offset += encLen
      tiles.append(St444DecodedTile(x: x, y: y, width: w, height: h, cbCrBytes: cbCr))
    }

    guard !tiles.isEmpty || hasScroll else { return nil }
    return St444OverlayFrame(
      fullWidth: fullWidth,
      fullHeight: fullHeight,
      resetMask: resetMask,
      scrollDy: scrollDy,
      tiles: tiles
    )
  }

  public static func decodeTileCbCr(
    _ encoded: ArraySlice<UInt8>,
    width: Int,
    height: Int
  ) -> [UInt8]? {
    let targetBytes = width * height * 2
    var out = [UInt8]()
    out.reserveCapacity(targetBytes)
    var index = [(UInt8, UInt8)](repeating: (0, 0), count: 64)
    var prev: (UInt8, UInt8) = (128, 128)
    var i = encoded.startIndex
    let end = encoded.endIndex

    while i < end && out.count < targetBytes {
      let op = encoded[i]
      i += 1
      if op == 0xFE {
        guard i + 2 <= end else { return nil }
        prev = (encoded[i], encoded[i + 1])
        i += 2
        let hIdx = (Int(prev.0) * 3 + Int(prev.1) * 5) & 63
        index[hIdx] = prev
        out.append(prev.0)
        out.append(prev.1)
      } else if (op & 0xC0) == 0x00 {
        let count = Int(op & 0x3F) + 1
        for _ in 0..<count {
          if out.count >= targetBytes { break }
          out.append(prev.0)
          out.append(prev.1)
        }
      } else if (op & 0xC0) == 0x40 {
        prev = index[Int(op & 0x3F)]
        out.append(prev.0)
        out.append(prev.1)
      } else if (op & 0xC0) == 0x80 {
        let dcb = Int((op >> 3) & 0x07) - 4
        let dcr = Int(op & 0x07) - 4
        let cb = UInt8(max(0, min(255, Int(prev.0) + dcb)))
        let cr = UInt8(max(0, min(255, Int(prev.1) + dcr)))
        prev = (cb, cr)
        let hIdx = (Int(prev.0) * 3 + Int(prev.1) * 5) & 63
        index[hIdx] = prev
        out.append(prev.0)
        out.append(prev.1)
      } else {
        return nil
      }
    }

    guard out.count == targetBytes else { return nil }
    return out
  }
}
