// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using System.Text.Json;
using KagamiCore;
using Xunit;

namespace KagamiCore.Tests;

public sealed class KagamiCoreTests
{
    [Fact]
    public void VideoFrameHeaderParses40ByteBigEndianFrame()
    {
        var raw = new byte[40];
        raw[0] = KagamiProtocol.StreamVideo;
        raw[1] = (byte)FrameKind.St444Chroma;
        raw[2] = (byte)(FrameFlags.Keyframe | FrameFlags.StillRefinement);
        raw[11] = 42;
        raw[24] = 0x07; raw[25] = 0x80; // 1920
        raw[26] = 0x04; raw[27] = 0x38; // 1080
        raw[38] = 0x04; raw[39] = 0x00; // 1024

        Assert.True(VideoFrameHeader.TryParse(raw, out var hdr));
        Assert.Equal(FrameKind.St444Chroma, hdr.FrameKind);
        Assert.True(hdr.IsKeyframe);
        Assert.False(hdr.IsFullFrame);
        Assert.Equal(42UL, hdr.FrameId);
        Assert.Equal(1920, hdr.Width);
        Assert.Equal(1080, hdr.Height);
        Assert.Equal(1024u, hdr.PayloadLen);
    }

    [Fact]
    public void AudioStreamHeaderParses48kHzStereo20ms()
    {
        byte[] raw = [0x11, 0x00, 0x00, 0xBB, 0x80, 0x02, 0x00, 0x14];
        Assert.True(AudioStreamHeader.TryParse(raw, out var hdr));
        Assert.Equal(48_000u, hdr.SampleRate);
        Assert.Equal(2, hdr.Channels);
        Assert.Equal(20, hdr.FrameDurationMs);
    }

    [Fact]
    public void InputPacketEncoderMatchesHostRsWireSizes()
    {
        Assert.Equal(9, InputPacketEncoder.MouseMove(0.5f, 0.5f).Length);
        Assert.Equal(11, InputPacketEncoder.MouseButton(1, true, 0.25f, 0.75f).Length);
        Assert.Equal(9, InputPacketEncoder.MouseScroll(0f, -1f).Length);
        Assert.Equal(4, InputPacketEncoder.KeyEvent(17, true).Length);
        Assert.Equal(9, InputPacketEncoder.MouseMoveRelative(8.5f, -3.0f).Length);
    }

    [Fact]
    public void KeycodeMapMapsWasdSpaceEscapeAndModifiers()
    {
        Assert.Equal((ushort)17, KeycodeMap.Win32VkToEvdev(0x57)); // W
        Assert.Equal((ushort)30, KeycodeMap.Win32VkToEvdev(0x41)); // A
        Assert.Equal((ushort)31, KeycodeMap.Win32VkToEvdev(0x53)); // S
        Assert.Equal((ushort)32, KeycodeMap.Win32VkToEvdev(0x44)); // D
        Assert.Equal((ushort)57, KeycodeMap.Win32VkToEvdev(0x20)); // Space
        Assert.Equal((ushort)1, KeycodeMap.Win32VkToEvdev(0x1B));  // Escape
        Assert.Equal((ushort)29, KeycodeMap.Win32VkToEvdev(0xA2)); // Left Ctrl
    }

    [Fact]
    public void ControlJsonPreservesSnakeCaseWireCompatibility()
    {
        string json = JsonSerializer.Serialize(new HelloMessage { ClientName = "win-test" });
        Assert.Contains("\"type\":\"hello\"", json);
        Assert.Contains("\"protocol_version\":1", json);
        Assert.Contains("\"supports_lossless_patch\":true", json);

        var rate = JsonSerializer.Deserialize<RateUpdateMessage>(
            """{"type":"rate_update","target_bitrate_kbps":24500,"congestion_state":"overusing","fec_overhead_pct":18}""");
        Assert.NotNull(rate);
        Assert.Equal(24_500u, rate!.TargetBitrateKbps);
        Assert.Equal("overusing", rate.CongestionState);
        Assert.Equal((byte)18, rate.FecOverheadPct);
    }

    [Fact]
    public unsafe void St444DecoderRoundtripsOpcodesScrollHeaderAndBt709Fusion()
    {
        byte h0 = (byte)((200 * 3 + 90 * 5) & 63);
        byte diffOp = (byte)(0x80 | ((1 + 4) << 3) | (-2 + 4));
        byte[] tileBytes = [0xFE, 200, 90, 0x01, diffOp, (byte)(0x40 | h0), 0x02];

        var pkt = new List<byte>
        {
            0x00, 0x01, 0x01, 0x00, // tileCount=1, resetMask=true
            0x00, 0x40, 0x00, 0x80, // x=64, y=128
            0x00, 0x04, 0x00, 0x02, // w=4, h=2
            0x00, 0x00, 0x00, (byte)tileBytes.Length,
        };
        pkt.AddRange(tileBytes);

        var overlay = St444Decoder.DecodePacket(pkt.ToArray(), 256, 256);
        Assert.NotNull(overlay);
        Assert.True(overlay!.ResetMask);
        Assert.Equal(0, overlay.ScrollDy);
        Assert.Single(overlay.Tiles);
        Assert.Equal(
            new byte[] { 200, 90, 200, 90, 200, 90, 201, 88, 200, 90, 200, 90, 200, 90, 200, 90 },
            overlay.Tiles[0].CbCrBytes);

        // Verify backward-compatible 6-byte Scroll-Aware ST-444 header (scrollDy = -24)
        byte[] scrollPkt = [0x00, 0x00, 0x02, 0x00, 0xFF, 0xE8];
        var scrollOverlay = St444Decoder.DecodePacket(scrollPkt, 256, 256);
        Assert.NotNull(scrollOverlay);
        Assert.Equal(-24, scrollOverlay!.ScrollDy);
        Assert.Empty(scrollOverlay.Tiles);

        // Verify BT.709 4:4:4 fusion restores vivid red/blue chroma on gray-chroma 4:2:0 pixels
        var comp = new St444Compositor();
        comp.ApplyOverlay(overlay);
        var bgra = new byte[256 * 256 * 4];
        for (int i = 0; i < bgra.Length; i += 4)
        {
            bgra[i] = 128; bgra[i + 1] = 128; bgra[i + 2] = 128; bgra[i + 3] = 255;
        }
        fixed (byte* ptr = bgra)
        {
            comp.FuseIntoBgra(ptr, 256, 256, 256 * 4);
        }
        int pxOff = (128 * 256 + 64) * 4;
        // Cb=200 (+72), Cr=90 (-38) over Y=128 -> B strongly boosted (>220), R suppressed (<80)
        Assert.True(bgra[pxOff + 0] > 220, $"Expected high blue after ST-444 fusion, got {bgra[pxOff]}");
        Assert.True(bgra[pxOff + 2] < 80, $"Expected low red after ST-444 fusion, got {bgra[pxOff + 2]}");
    }

    [Fact]
    public unsafe void D3D11RendererCompilesHlslAndRendersYuv420pWithSt444OnGpu()
    {
        using var renderer = new D3D11VideoRenderer();
        Assert.True(renderer.EnsureInitialized(), "D3D11 device + HLSL 5.0 shader init failed");
        Assert.NotEqual(nint.Zero, renderer.SharedDeviceNativePtr);

        const int w = 128;
        const int h = 128;
        var yPlane = new byte[w * h];
        var uPlane = new byte[(w / 2) * (h / 2)];
        var vPlane = new byte[(w / 2) * (h / 2)];
        Array.Fill(yPlane, (byte)160);
        Array.Fill(uPlane, (byte)128);
        Array.Fill(vPlane, (byte)128);

        fixed (byte* yp = yPlane)
        fixed (byte* up = uPlane)
        fixed (byte* vp = vPlane)
        {
            Assert.True(renderer.PresentYuv420p(yp, w, up, w / 2, vp, w / 2, w, h, isFullRange: false));
        }
        Assert.True(renderer.TryProbeOffscreenPixels(out double pct1, out long csum1));
        Assert.True(pct1 >= 99.0, $"Expected non-black GPU HLSL output, got {pct1:F1}%");

        // Apply ST-444 full-res vivid chroma tile onto VRAM and verify GPU shader output mutates
        var tileCbCr = new byte[64 * 64 * 2];
        for (int i = 0; i < tileCbCr.Length; i += 2)
        {
            tileCbCr[i] = 210;     // high Cb (blue)
            tileCbCr[i + 1] = 80;  // low Cr
        }
        renderer.ApplySt444Overlay(new St444OverlayFrame(
            w, h, ResetMask: true, ScrollDy: 0,
            Tiles: [new St444DecodedTile(0, 0, 64, 64, tileCbCr)]));

        fixed (byte* yp = yPlane)
        fixed (byte* up = uPlane)
        fixed (byte* vp = vPlane)
        {
            Assert.True(renderer.PresentYuv420p(yp, w, up, w / 2, vp, w / 2, w, h, isFullRange: false));
        }
        Assert.True(renderer.TryProbeOffscreenPixels(out double pct2, out long csum2));
        Assert.True(pct2 >= 99.0);
        Assert.NotEqual(csum1, csum2);
    }
}
