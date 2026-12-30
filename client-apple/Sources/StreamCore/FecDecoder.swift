// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Wire representation of a single RFC 9221 QUIC Datagram (`0x20`) Reed-Solomon shard.
public struct FecShard: Equatable, Sendable {
  public static let datagramType: UInt8 = 0x20
  public static let headerLength = 19

  public let frameId: UInt64
  public let shardIdx: UInt16
  public let dataShards: UInt16
  public let parityShards: UInt16
  public let frameLen: UInt32
  public let payload: Data

  public init(
    frameId: UInt64,
    shardIdx: UInt16,
    dataShards: UInt16,
    parityShards: UInt16,
    frameLen: UInt32,
    payload: Data
  ) {
    self.frameId = frameId
    self.shardIdx = shardIdx
    self.dataShards = dataShards
    self.parityShards = parityShards
    self.frameLen = frameLen
    self.payload = payload
  }

  /// Serializes this shard into the big-endian `0x20` datagram wire format.
  public func encodeDatagram() -> Data {
    var out = Data(capacity: Self.headerLength + payload.count)
    out.append(Self.datagramType)
    var fid = frameId.bigEndian
    withUnsafeBytes(of: &fid) { out.append(contentsOf: $0) }
    var idx = shardIdx.bigEndian
    withUnsafeBytes(of: &idx) { out.append(contentsOf: $0) }
    var k = dataShards.bigEndian
    withUnsafeBytes(of: &k) { out.append(contentsOf: $0) }
    var m = parityShards.bigEndian
    withUnsafeBytes(of: &m) { out.append(contentsOf: $0) }
    var flen = frameLen.bigEndian
    withUnsafeBytes(of: &flen) { out.append(contentsOf: $0) }
    out.append(payload)
    return out
  }

  /// Parses a big-endian `0x20` datagram payload into an `FecShard`.
  public static func decodeDatagram(_ raw: Data) -> FecShard? {
    guard raw.count >= headerLength else { return nil }
    let b = [UInt8](raw.prefix(headerLength))
    guard b[0] == datagramType else { return nil }
    func u16(_ o: Int) -> UInt16 { (UInt16(b[o]) << 8) | UInt16(b[o + 1]) }
    func u32(_ o: Int) -> UInt32 {
      (UInt32(b[o]) << 24) | (UInt32(b[o + 1]) << 16) | (UInt32(b[o + 2]) << 8) | UInt32(b[o + 3])
    }
    let fid = (UInt64(u32(1)) << 32) | UInt64(u32(5))
    let idx = u16(9)
    let k = u16(11)
    let m = u16(13)
    let flen = u32(15)
    guard k > 0, Int(k) + Int(m) <= 255 else { return nil }
    return FecShard(
      frameId: fid,
      shardIdx: idx,
      dataShards: k,
      parityShards: m,
      frameLen: flen,
      payload: raw.dropFirst(headerLength)
    )
  }
}

/// Pure-Swift systematic Reed-Solomon GF(2^8) Cauchy encoder & erasure decoder
/// matching `host-rs/src/algo/fec.rs` (primitive polynomial `0x11d`).
public enum KagamiFecCodec {
  private static let tables: (exp: [UInt8], log: [UInt8]) = {
    var exp = [UInt8](repeating: 0, count: 512)
    var log = [UInt8](repeating: 0, count: 256)
    var x: UInt16 = 1
    for i in 0..<255 {
      exp[i] = UInt8(x)
      exp[i + 255] = UInt8(x)
      log[Int(x)] = UInt8(i)
      x <<= 1
      if (x & 0x100) != 0 { x ^= 0x11d }
    }
    exp[510] = exp[0]
    exp[511] = exp[1]
    return (exp, log)
  }()

  @inline(__always)
  private static func gfMul(_ a: UInt8, _ b: UInt8) -> UInt8 {
    if a == 0 || b == 0 { return 0 }
    return tables.exp[Int(tables.log[Int(a)]) + Int(tables.log[Int(b)])]
  }

  @inline(__always)
  private static func gfInv(_ a: UInt8) -> UInt8 {
    tables.exp[255 - Int(tables.log[Int(a)])]
  }

  @inline(__always)
  private static func cauchyEntry(parityRow: Int, dataCol: Int, dataShards: Int) -> UInt8 {
    gfInv(UInt8((dataShards + parityRow) ^ dataCol))
  }

  /// Encodes a frame payload into `k` systematic data shards and `m` Cauchy parity shards.
  public static func encodeFrame(
    frameId: UInt64,
    frameBytes: Data,
    maxShardBytes: Int = 1100,
    parityOverheadPct: UInt8 = 15
  ) -> [FecShard] {
    guard !frameBytes.isEmpty else { return [] }
    let bytes = [UInt8](frameBytes)
    let cap = max(maxShardBytes, 64)
    let k = min(200, (bytes.count + cap - 1) / cap)
    let m: Int
    if parityOverheadPct == 0 {
      m = 0
    } else {
      m = min(255 - k, max(1, (k * Int(parityOverheadPct) + 99) / 100))
    }
    let shardLen = (bytes.count + k - 1) / k

    var dataBufs: [[UInt8]] = []
    dataBufs.reserveCapacity(k)
    for i in 0..<k {
      let start = i * shardLen
      let end = min(start + shardLen, bytes.count)
      var shard = [UInt8](repeating: 0, count: shardLen)
      if start < bytes.count {
        shard.replaceSubrange(0..<(end - start), with: bytes[start..<end])
      }
      dataBufs.append(shard)
    }

    var out: [FecShard] = []
    out.reserveCapacity(k + m)
    for i in 0..<k {
      out.append(
        FecShard(
          frameId: frameId,
          shardIdx: UInt16(i),
          dataShards: UInt16(k),
          parityShards: UInt16(m),
          frameLen: UInt32(bytes.count),
          payload: Data(dataBufs[i])
        ))
    }

    for p in 0..<m {
      var parity = [UInt8](repeating: 0, count: shardLen)
      for j in 0..<k {
        let coeff = cauchyEntry(parityRow: p, dataCol: j, dataShards: k)
        let src = dataBufs[j]
        for b in 0..<shardLen {
          parity[b] ^= gfMul(coeff, src[b])
        }
      }
      out.append(
        FecShard(
          frameId: frameId,
          shardIdx: UInt16(k + p),
          dataShards: UInt16(k),
          parityShards: UInt16(m),
          frameLen: UInt32(bytes.count),
          payload: Data(parity)
        ))
    }
    return out
  }

  /// Reconstructs the original frame payload from any `k` received shards (`data` or `parity`).
  public static func decodeFrame(_ shards: [FecShard]) -> Data? {
    guard let first = shards.first else { return nil }
    let k = Int(first.dataShards)
    let m = Int(first.parityShards)
    let frameLen = Int(first.frameLen)
    let shardLen = first.payload.count
    guard k > 0, shardLen > 0, shards.count >= k else { return nil }

    var byIdx: [Int: [UInt8]] = [:]
    for s in shards {
      let idx = Int(s.shardIdx)
      if idx < k + m, s.payload.count == shardLen, byIdx[idx] == nil {
        byIdx[idx] = [UInt8](s.payload)
      }
    }
    guard byIdx.count >= k else { return nil }

    // Fast path: all k systematic data shards arrived intact.
    if (0..<k).allSatisfy({ byIdx[$0] != nil }) {
      var out = Data(capacity: frameLen)
      for i in 0..<k { out.append(contentsOf: byIdx[i]!) }
      return out.prefix(frameLen)
    }

    let selected = byIdx.sorted(by: { $0.key < $1.key }).prefix(k)
    let selArr = Array(selected)

    var mat = Array(repeating: [UInt8](repeating: 0, count: k), count: k)
    var inv = Array(repeating: [UInt8](repeating: 0, count: k), count: k)
    for row in 0..<k {
      inv[row][row] = 1
      let sIdx = selArr[row].key
      if sIdx < k {
        mat[row][sIdx] = 1
      } else {
        let pRow = sIdx - k
        for col in 0..<k {
          mat[row][col] = cauchyEntry(parityRow: pRow, dataCol: col, dataShards: k)
        }
      }
    }

    for col in 0..<k {
      guard let pivot = (col..<k).first(where: { mat[$0][col] != 0 }) else { return nil }
      if pivot != col {
        mat.swapAt(col, pivot)
        inv.swapAt(col, pivot)
      }
      let invDiag = gfInv(mat[col][col])
      for j in 0..<k {
        mat[col][j] = gfMul(mat[col][j], invDiag)
        inv[col][j] = gfMul(inv[col][j], invDiag)
      }
      for row in 0..<k where row != col {
        let factor = mat[row][col]
        if factor != 0 {
          for j in 0..<k {
            mat[row][j] ^= gfMul(factor, mat[col][j])
            inv[row][j] ^= gfMul(factor, inv[col][j])
          }
        }
      }
    }

    var recovered = [UInt8](repeating: 0, count: k * shardLen)
    for row in 0..<k {
      let base = row * shardLen
      for col in 0..<k {
        let coeff = inv[row][col]
        if coeff == 0 { continue }
        let src = selArr[col].value
        for b in 0..<shardLen {
          recovered[base + b] ^= gfMul(coeff, src[b])
        }
      }
    }
    return Data(recovered.prefix(frameLen))
  }
}
