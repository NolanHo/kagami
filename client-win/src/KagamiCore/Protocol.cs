// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using System.Buffers.Binary;
using System.Text.Json.Serialization;

namespace KagamiCore;

/// <summary>
/// Wire protocol constants matching `protocol/SPEC.md` (`kagami/1`) and `host-rs/src/protocol.rs`.
/// </summary>
public static class KagamiProtocol
{
    public const string Alpn = "kagami/1";
    public const uint Version = 1;

    public const byte StreamControl = 0x01;
    public const byte StreamInput = 0x02;
    public const byte StreamVideo = 0x10;
    public const byte StreamAudio = 0x11;
    public const byte DatagramFec = 0x20;

    public const int VideoHeaderLength = 40;
    public const int AudioStreamHeaderLength = 8;
    public const int MaxControlMessageBytes = 1024 * 1024;
}

public enum FrameKind : byte
{
    H264AnnexB = 0,
    HevcAnnexB = 1,
    LosslessPng = 2,
    Av1Obu = 3,
    St444Chroma = 4,
}

[Flags]
public enum FrameFlags : byte
{
    None = 0x00,
    Keyframe = 0x01,
    FullFrame = 0x02,
    StillRefinement = 0x04,
    TemporalDisposable = 0x08,
}

public readonly record struct VideoFrameHeader(
    FrameKind FrameKind,
    FrameFlags Flags,
    ulong FrameId,
    ulong CaptureTsUs,
    uint EncodeUs,
    ushort Width,
    ushort Height,
    ushort RectX,
    ushort RectY,
    ushort RectW,
    ushort RectH,
    uint PayloadLen)
{
    public bool IsKeyframe => (Flags & FrameFlags.Keyframe) != 0;
    public bool IsFullFrame => (Flags & FrameFlags.FullFrame) != 0;

    public static bool TryParse(ReadOnlySpan<byte> raw, out VideoFrameHeader header)
    {
        header = default;
        if (raw.Length < KagamiProtocol.VideoHeaderLength || raw[0] != KagamiProtocol.StreamVideo)
        {
            return false;
        }
        if (raw[1] > (byte)FrameKind.St444Chroma)
        {
            return false;
        }

        header = new VideoFrameHeader(
            FrameKind: (FrameKind)raw[1],
            Flags: (FrameFlags)raw[2],
            FrameId: BinaryPrimitives.ReadUInt64BigEndian(raw.Slice(4, 8)),
            CaptureTsUs: BinaryPrimitives.ReadUInt64BigEndian(raw.Slice(12, 8)),
            EncodeUs: BinaryPrimitives.ReadUInt32BigEndian(raw.Slice(20, 4)),
            Width: BinaryPrimitives.ReadUInt16BigEndian(raw.Slice(24, 2)),
            Height: BinaryPrimitives.ReadUInt16BigEndian(raw.Slice(26, 2)),
            RectX: BinaryPrimitives.ReadUInt16BigEndian(raw.Slice(28, 2)),
            RectY: BinaryPrimitives.ReadUInt16BigEndian(raw.Slice(30, 2)),
            RectW: BinaryPrimitives.ReadUInt16BigEndian(raw.Slice(32, 2)),
            RectH: BinaryPrimitives.ReadUInt16BigEndian(raw.Slice(34, 2)),
            PayloadLen: BinaryPrimitives.ReadUInt32BigEndian(raw.Slice(36, 4)));
        return true;
    }
}

public readonly record struct AudioStreamHeader(
    uint SampleRate,
    byte Channels,
    ushort FrameDurationMs)
{
    public static bool TryParse(ReadOnlySpan<byte> raw, out AudioStreamHeader header)
    {
        header = default;
        if (raw.Length < KagamiProtocol.AudioStreamHeaderLength || raw[0] != KagamiProtocol.StreamAudio)
        {
            return false;
        }
        header = new AudioStreamHeader(
            SampleRate: BinaryPrimitives.ReadUInt32BigEndian(raw.Slice(1, 4)),
            Channels: raw[5],
            FrameDurationMs: BinaryPrimitives.ReadUInt16BigEndian(raw.Slice(6, 2)));
        return true;
    }
}

/// <summary>
/// Binary input packet encoder matching `host-rs/src/protocol.rs` (4 to 11 bytes big-endian).
/// </summary>
public static class InputPacketEncoder
{
    public static byte[] MouseMove(float xNorm, float yNorm)
    {
        var buf = new byte[9];
        buf[0] = 0x01;
        BinaryPrimitives.WriteSingleBigEndian(buf.AsSpan(1, 4), Math.Clamp(xNorm, 0f, 1f));
        BinaryPrimitives.WriteSingleBigEndian(buf.AsSpan(5, 4), Math.Clamp(yNorm, 0f, 1f));
        return buf;
    }

    public static byte[] MouseButton(byte button, bool pressed, float xNorm, float yNorm)
    {
        var buf = new byte[11];
        buf[0] = 0x02;
        buf[1] = button;
        buf[2] = pressed ? (byte)1 : (byte)0;
        BinaryPrimitives.WriteSingleBigEndian(buf.AsSpan(3, 4), xNorm);
        BinaryPrimitives.WriteSingleBigEndian(buf.AsSpan(7, 4), yNorm);
        return buf;
    }

    public static byte[] MouseScroll(float dx, float dy)
    {
        var buf = new byte[9];
        buf[0] = 0x03;
        BinaryPrimitives.WriteSingleBigEndian(buf.AsSpan(1, 4), dx);
        BinaryPrimitives.WriteSingleBigEndian(buf.AsSpan(5, 4), dy);
        return buf;
    }

    public static byte[] KeyEvent(ushort evdevCode, bool pressed)
    {
        var buf = new byte[4];
        buf[0] = 0x04;
        BinaryPrimitives.WriteUInt16BigEndian(buf.AsSpan(1, 2), evdevCode);
        buf[3] = pressed ? (byte)1 : (byte)0;
        return buf;
    }

    public static byte[] MouseMoveRelative(float dx, float dy)
    {
        var buf = new byte[9];
        buf[0] = 0x05;
        BinaryPrimitives.WriteSingleBigEndian(buf.AsSpan(1, 4), dx);
        BinaryPrimitives.WriteSingleBigEndian(buf.AsSpan(5, 4), dy);
        return buf;
    }
}

// MARK: - Control Plane JSON DTOs (snake_case wire compatible with host-rs)

public sealed class AppEntry
{
    [JsonPropertyName("id")] public string Id { get; set; } = "";
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("category")] public string Category { get; set; } = "";
    [JsonPropertyName("description")] public string Description { get; set; } = "";
    [JsonPropertyName("default_width")] public ushort DefaultWidth { get; set; } = 1280;
    [JsonPropertyName("default_height")] public ushort DefaultHeight { get; set; } = 720;
}

public sealed class ActiveSessionInfo
{
    [JsonPropertyName("session_id")] public string SessionId { get; set; } = "";
    [JsonPropertyName("app_id")] public string AppId { get; set; } = "";
    [JsonPropertyName("window_title")] public string WindowTitle { get; set; } = "";
    [JsonPropertyName("width")] public ushort Width { get; set; }
    [JsonPropertyName("height")] public ushort Height { get; set; }
    [JsonPropertyName("fps")] public uint Fps { get; set; }
    [JsonPropertyName("codec")] public string Codec { get; set; } = "hevc";
    [JsonPropertyName("audio_enabled")] public bool AudioEnabled { get; set; }
    [JsonPropertyName("lossless_refinement")] public bool LosslessRefinement { get; set; }
    [JsonPropertyName("encoder_name")] public string EncoderName { get; set; } = "";
}

public sealed class HelloMessage
{
    [JsonPropertyName("type")] public string Type => "hello";
    [JsonPropertyName("protocol_version")] public uint ProtocolVersion { get; set; } = KagamiProtocol.Version;
    [JsonPropertyName("client_name")] public string ClientName { get; set; } = "kagami-windows";
    [JsonPropertyName("supported_codecs")] public string[] SupportedCodecs { get; set; } = ["h264", "hevc", "av1"];
    [JsonPropertyName("supports_lossless_patch")] public bool SupportsLosslessPatch { get; set; } = true;
    [JsonPropertyName("supports_audio_opus")] public bool SupportsAudioOpus { get; set; } = true;
    [JsonPropertyName("preferred_fps")] public uint PreferredFps { get; set; } = 60;
}

public sealed class WelcomeMessage
{
    [JsonPropertyName("protocol_version")] public uint ProtocolVersion { get; set; }
    [JsonPropertyName("host_name")] public string HostName { get; set; } = "";
    [JsonPropertyName("encoder_name")] public string EncoderName { get; set; } = "";
    [JsonPropertyName("headless_capable")] public bool HeadlessCapable { get; set; }
    [JsonPropertyName("apps")] public List<AppEntry> Apps { get; set; } = [];
    [JsonPropertyName("active_session")] public ActiveSessionInfo? ActiveSession { get; set; }
}

public sealed class AppsListMessage
{
    [JsonPropertyName("apps")] public List<AppEntry> Apps { get; set; } = [];
    [JsonPropertyName("active_session")] public ActiveSessionInfo? ActiveSession { get; set; }
}

public sealed class LaunchAppMessage
{
    [JsonPropertyName("type")] public string Type => "launch_app";
    [JsonPropertyName("app_id")] public string AppId { get; set; } = "";
    [JsonPropertyName("width")] public ushort Width { get; set; }
    [JsonPropertyName("height")] public ushort Height { get; set; }
    [JsonPropertyName("fps")] public uint Fps { get; set; } = 60;
    [JsonPropertyName("codec")] public string Codec { get; set; } = "hevc";
    [JsonPropertyName("audio")] public bool Audio { get; set; } = true;
    [JsonPropertyName("scale")] public float Scale { get; set; } = 1.0f;
}

public sealed class SessionStartedMessage
{
    [JsonPropertyName("session_id")] public string SessionId { get; set; } = "";
    [JsonPropertyName("app_id")] public string AppId { get; set; } = "";
    [JsonPropertyName("window_title")] public string WindowTitle { get; set; } = "";
    [JsonPropertyName("width")] public ushort Width { get; set; }
    [JsonPropertyName("height")] public ushort Height { get; set; }
    [JsonPropertyName("codec")] public string Codec { get; set; } = "hevc";
    [JsonPropertyName("fps")] public uint Fps { get; set; }
    [JsonPropertyName("audio_enabled")] public bool AudioEnabled { get; set; }
    [JsonPropertyName("lossless_refinement")] public bool LosslessRefinement { get; set; }
    [JsonPropertyName("encoder_name")] public string EncoderName { get; set; } = "";
}

public sealed class ResizeSessionMessage
{
    [JsonPropertyName("type")] public string Type => "resize_session";
    [JsonPropertyName("width")] public ushort Width { get; set; }
    [JsonPropertyName("height")] public ushort Height { get; set; }
    [JsonPropertyName("scale")] public float Scale { get; set; } = 1.0f;
}

public sealed class NetworkFeedbackMessage
{
    [JsonPropertyName("type")] public string Type => "network_feedback";
    [JsonPropertyName("rtt_ms")] public float RttMs { get; set; }
    [JsonPropertyName("delay_gradient_ms")] public float DelayGradientMs { get; set; }
    [JsonPropertyName("packet_loss_pct")] public float PacketLossPct { get; set; }
    [JsonPropertyName("mean_burst_len")] public float MeanBurstLen { get; set; } = 1.0f;
    [JsonPropertyName("recv_fps")] public float RecvFps { get; set; }
    [JsonPropertyName("vsync_phase_error_ms")] public float VsyncPhaseErrorMs { get; set; }
    [JsonPropertyName("display_hz")] public float DisplayHz { get; set; } = 60.0f;
}

public sealed class RateUpdateMessage
{
    [JsonPropertyName("target_bitrate_kbps")] public uint TargetBitrateKbps { get; set; }
    [JsonPropertyName("congestion_state")] public string CongestionState { get; set; } = "normal";
    [JsonPropertyName("fec_overhead_pct")] public byte FecOverheadPct { get; set; }
}

public sealed class CursorShapeMessage
{
    [JsonPropertyName("visible")] public bool Visible { get; set; } = true;
    [JsonPropertyName("hash")] public ulong Hash { get; set; }
    [JsonPropertyName("named")] public string Named { get; set; } = "default";
    [JsonPropertyName("width")] public ushort Width { get; set; }
    [JsonPropertyName("height")] public ushort Height { get; set; }
    [JsonPropertyName("hotspot_x")] public short HotspotX { get; set; }
    [JsonPropertyName("hotspot_y")] public short HotspotY { get; set; }
    [JsonPropertyName("rgba_base64")] public string RgbaBase64 { get; set; } = "";
}

public sealed class ClipboardSyncMessage
{
    [JsonPropertyName("type")] public string Type => "clipboard_sync";
    [JsonPropertyName("text")] public string Text { get; set; } = "";
}

public sealed class TelemetrySnapshot
{
    public double Fps { get; set; }
    public double RttMs { get; set; }
    public double BitrateMbps { get; set; }
    public double HostEncodeMs { get; set; }
    public double ClientDecodeMs { get; set; }
    public uint GccTargetKbps { get; set; }
    public string CongestionState { get; set; } = "normal";
    public string ActiveMode { get; set; } = "HEVC";
    public string Resolution { get; set; } = "";
    public bool AudioEnabled { get; set; }
    public bool St444Active { get; set; }
    public long VideoFramesReceived { get; set; }
    public long VideoFramesDecoded { get; set; }
    public long VideoDecodeFailed { get; set; }
    public long St444TilesApplied { get; set; }
    public long AudioPacketsReceived { get; set; }
}
