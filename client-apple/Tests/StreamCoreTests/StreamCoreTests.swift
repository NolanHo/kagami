// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Testing

@testable import StreamCore

@Suite("StreamCore Protocol & Streaming Algorithms")
struct StreamCoreTests {
  @Test("VideoFrameHeader parses partial 64x64 dirty-tile PNG patches")
  func videoFrameHeaderParsesPartialTilePatch() throws {
    var raw = Data(count: 40)
    raw[0] = KagamiProtocol.streamVideo
    raw[1] = FrameKind.losslessPNG.rawValue
    raw[2] = FrameFlags([.keyframe, .stillRefinement]).rawValue
    raw[3] = 0
    // frameId = 99
    raw[11] = 99
    // captureTsUs = 2500 (0x09C4)
    raw[18] = 0x09
    raw[19] = 0xC4
    // encodeUs = 512 (0x0200)
    raw[22] = 0x02
    raw[23] = 0x00
    // width=1600 (0x0640), height=900 (0x0384)
    raw[24] = 0x06
    raw[25] = 0x40
    raw[26] = 0x03
    raw[27] = 0x84
    // rect=(128, 640, 640, 192)
    raw[28] = 0x00
    raw[29] = 0x80
    raw[30] = 0x02
    raw[31] = 0x80
    raw[32] = 0x02
    raw[33] = 0x80
    raw[34] = 0x00
    raw[35] = 0xC0
    // payloadLen = 4096 (0x1000)
    raw[38] = 0x10
    raw[39] = 0x00

    let hdr = try #require(VideoFrameHeader.parse(raw))
    #expect(hdr.frameKind == .losslessPNG)
    #expect(!hdr.flags.contains(.fullFrame))
    #expect(hdr.flags.contains(.stillRefinement))
    #expect(hdr.frameId == 99)
    #expect(hdr.width == 1600)
    #expect(hdr.height == 900)
    #expect(hdr.rectX == 128)
    #expect(hdr.rectY == 640)
    #expect(hdr.rectW == 640)
    #expect(hdr.rectH == 192)
    #expect(hdr.payloadLen == 4096)
  }

  @Test("AudioStreamHeader parses 48kHz stereo 20ms header")
  func audioHeaderParsing() throws {
    let raw = Data([0x11, 0x00, 0x00, 0xBB, 0x80, 0x02, 0x00, 0x14])
    let hdr = try #require(AudioStreamHeader.parse(raw))
    #expect(hdr.sampleRate == 48_000)
    #expect(hdr.channels == 2)
    #expect(hdr.frameMs == 20)
  }

  @Test("InputPacket binary framing matches host-rs wire sizes")
  func inputPacketEncodingLengths() {
    #expect(InputPacket.mouseMove(xNorm: 0.5, yNorm: 0.5).encode().count == 9)
    #expect(
      InputPacket.mouseButton(button: 1, pressed: true, xNorm: 0.25, yNorm: 0.75).encode().count
        == 11
    )
    #expect(InputPacket.mouseScroll(dx: 0, dy: -1).encode().count == 9)
    #expect(InputPacket.keyEvent(evdevCode: 17, pressed: true).encode().count == 4)
    #expect(InputPacket.mouseMoveRelative(dx: 12.5, dy: -4.0).encode().count == 9)
  }

  @Test("KeycodeMap covers WASD, Space, and Escape")
  func keycodeMapCoversFpsAndVisualNovelKeys() {
    #expect(KeycodeMap.macToEvdev(0x0D) == 17)  // W
    #expect(KeycodeMap.macToEvdev(0x00) == 30)  // A
    #expect(KeycodeMap.macToEvdev(0x01) == 31)  // S
    #expect(KeycodeMap.macToEvdev(0x02) == 32)  // D
    #expect(KeycodeMap.macToEvdev(0x31) == 57)  // Space
    #expect(KeycodeMap.macToEvdev(0x35) == 1)  // Escape
  }

  @Test("Control JSON CodingKeys preserve snake_case wire compatibility with host-rs")
  func controlJsonWireCompatibility() throws {
    let rawRate = Data(
      #"{"type":"rate_update","target_bitrate_kbps":24500,"congestion_state":"overusing","fec_overhead_pct":18}"#
        .utf8
    )
    let rate = try JSONDecoder().decode(RateUpdateMessage.self, from: rawRate)
    #expect(rate.targetBitrateKbps == 24_500)
    #expect(rate.congestionState == "overusing")
    #expect(rate.fecOverheadPct == 18)

    let helloData = try JSONEncoder().encode(HelloMessage(clientName: "test-mac", preferredFps: 60))
    let helloText = String(decoding: helloData, as: UTF8.self)
    #expect(helloText.contains("\"protocol_version\":1"))
    #expect(helloText.contains("\"supports_lossless_patch\":true"))

    let clipData = try JSONEncoder().encode(ClipboardSyncMessage(text: "hello kagami 鏡"))
    let clipDecoded = try JSONDecoder().decode(ClipboardSyncMessage.self, from: clipData)
    #expect(clipDecoded.type == "clipboard_sync")
    #expect(clipDecoded.text == "hello kagami 鏡")
  }

  @Test("Cauchy GF(2^8) Reed-Solomon FEC recovers lost systematic data shards byte-for-byte")
  func reedSolomonFecRecoversLostDataShardsByteForByte() {
    let original = Data((0..<12_345).map { UInt8(($0 * 73 + 9) & 0xFF) })
    let shards = KagamiFecCodec.encodeFrame(
      frameId: 77,
      frameBytes: original,
      maxShardBytes: 1100,
      parityOverheadPct: 25
    )
    #expect(!shards.isEmpty)
    let k = Int(shards[0].dataShards)
    let m = Int(shards[0].parityShards)
    #expect(m >= 3)

    // Wire datagram encode/decode roundtrip check.
    let wire = shards[0].encodeDatagram()
    #expect(FecShard.decodeDatagram(wire) == shards[0])

    // Drop the first m systematic data shards and recover solely via remaining data + parity.
    let surviving = Array(shards.dropFirst(m))
    #expect(surviving.count == k)
    let recovered = KagamiFecCodec.decodeFrame(surviving)
    #expect(recovered == original)

    // Dropping more than m shards must cleanly return nil.
    #expect(KagamiFecCodec.decodeFrame(Array(surviving.dropLast())) == nil)
  }

  @Test("AV1 FrameKind, CursorShapeMessage, and av1C Sequence Header builder")
  func av1AndCursorProtocolTests() throws {
    var raw = Data(count: 40)
    raw[0] = KagamiProtocol.streamVideo
    raw[1] = FrameKind.av1OBU.rawValue
    raw[2] = FrameFlags([.keyframe, .fullFrame]).rawValue
    raw[39] = 16
    let hdr = try #require(VideoFrameHeader.parse(raw))
    #expect(hdr.frameKind == .av1OBU)
    #expect(hdr.frameKind.label == "AV1")

    // Synthetic AV1 Temporal Delimiter (0x12 0x00) + Sequence Header OBU (0x0A len=4 ...)
    let obuStream = Data([0x12, 0x00, 0x0A, 0x04, 0x08, 0x00, 0x00, 0x00])
    let seqObu = try #require(KagamiVideoDecoder.extractAV1SequenceHeaderOBU(from: obuStream))
    #expect(seqObu.count == 6)
    let av1C = try #require(KagamiVideoDecoder.buildAV1ConfigurationRecord(seqHeaderObu: seqObu))
    #expect(av1C.count == 4 + seqObu.count)
    #expect(av1C[0] == 0x81)

    let curJson = Data(
      #"{"type":"cursor_shape","visible":true,"hash":1234,"named":"text","width":16,"height":16,"hotspot_x":8,"hotspot_y":8,"rgba_base64":""}"#
        .utf8
    )
    let cur = try JSONDecoder().decode(CursorShapeMessage.self, from: curJson)
    #expect(cur.visible)
    #expect(cur.named == "text")
    #expect(cur.hotspotX == 8)
  }

  @Test("ST-444 Selective 4:4:4 QOI-CbCr decoder roundtrips RUN, INDEX, DIFF, and LITERAL opcodes")
  func st444DecoderRoundtripsAllOpcodes() throws {
    // Construct a 4x2 tile (8 pixels):
    // px0: LITERAL (200, 90), px1..2: RUN(2), px3: SMALL_DIFF (+1, -2) -> (201, 88),
    // px4: INDEX(hash(200,90)), px5..7: RUN(3)
    let h0 = UInt8((200 * 3 + 90 * 5) & 63)
    let diffOp: UInt8 = 0x80 | (UInt8(1 + 4) << 3) | UInt8(-2 + 4)
    let tileBytes: [UInt8] = [
      0xFE, 200, 90,  // px0: (200, 90)
      0x01,  // px1..2: RUN 2 of (200, 90)
      diffOp,  // px3: (201, 88)
      0x40 | h0,  // px4: INDEX -> (200, 90)
      0x02,  // px5..7: RUN 3 of (200, 90)
    ]

    var pkt = Data()
    pkt.append(contentsOf: [0x00, 0x01, 0x01, 0x00])  // tileCount=1, resetMask=true
    pkt.append(contentsOf: [0x00, 0x40, 0x00, 0x80])  // x=64, y=128
    pkt.append(contentsOf: [0x00, 0x04, 0x00, 0x02])  // w=4, h=2
    pkt.append(contentsOf: [0x00, 0x00, 0x00, UInt8(tileBytes.count)])
    pkt.append(contentsOf: tileBytes)

    let overlay = try #require(
      St444Decoder.decodePacket(payload: pkt, fullWidth: 256, fullHeight: 256)
    )
    #expect(overlay.resetMask)
    #expect(overlay.scrollDy == 0)
    #expect(overlay.tiles.count == 1)
    let t = overlay.tiles[0]
    #expect(t.x == 64 && t.y == 128 && t.width == 4 && t.height == 2)
    let expectedCbCr: [UInt8] = [
      200, 90, 200, 90, 200, 90, 201, 88, 200, 90, 200, 90, 200, 90, 200, 90,
    ]
    #expect(t.cbCrBytes == expectedCbCr)

    // Verify backward-compatible 6-byte Scroll-Aware ST-444 header (scrollDy = -24).
    var scrollPkt = Data()
    scrollPkt.append(contentsOf: [0x00, 0x00, 0x02, 0x00])  // tileCount=0, flags=hasScroll
    scrollPkt.append(contentsOf: [0xFF, 0xE8])  // i16(-24) big-endian
    let scrollOverlay = try #require(
      St444Decoder.decodePacket(payload: scrollPkt, fullWidth: 256, fullHeight: 256)
    )
    #expect(!scrollOverlay.resetMask)
    #expect(scrollOverlay.scrollDy == -24)
    #expect(scrollOverlay.tiles.isEmpty)
  }
}
