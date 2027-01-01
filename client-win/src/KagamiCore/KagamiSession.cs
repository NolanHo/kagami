// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using System.Diagnostics;
using System.Text.Json;

namespace KagamiCore;

/// <summary>
/// High-level Kagami client session coordinating QUIC v1 transport, Zero-Copy D3D11VA + HLSL ST-444
/// GPU rendering, isolated Opus audio, telemetry, and input forwarding.
/// </summary>
public sealed class KagamiSession : IAsyncDisposable
{
    private readonly QuicTransport _transport = new();
    private readonly VideoDecoder _decoder;
    private readonly OpusAudioPlayer _audio = new();
    private readonly bool _enableAudioPlayback;

    private readonly Stopwatch _clock = Stopwatch.StartNew();
    private CancellationTokenSource? _timersCts;
    private long _lastPingSentUs;
    private long _framesInWindow;
    private long _bytesInWindow;
    private double _lastWindowSec;

    public D3D11VideoRenderer Renderer { get; } = new();
    public bool IsConnected { get; private set; }
    public bool IsStreaming { get; private set; }
    public bool LosslessRefinementEnabled { get; private set; } = true;
    public string HostName { get; private set; } = "";
    public string EncoderName { get; private set; } = "";
    public string DecoderName => _decoder.ActiveDecoderName;
    public string ActiveAppId { get; private set; } = "";
    public string WindowTitle { get; private set; } = "Kagami";
    public string PeerFingerprint => _transport.PeerFingerprint;
    public bool HeadlessCapable { get; private set; }
    public List<AppEntry> Apps { get; private set; } = [];
    public ActiveSessionInfo? RunningSessionOnHost { get; private set; }
    public TelemetrySnapshot Telemetry { get; } = new();

    public bool AudioMuted
    {
        get => _audio.IsMuted;
        set => _audio.IsMuted = value;
    }

    public event Action? StateChanged;
    public event Action<DecodedFrameMetrics>? FrameRendered;
    public event Action<CursorShapeMessage>? CursorShapeChanged;
    public event Action<string>? RemoteClipboardReceived;
    public event Action<string>? SessionStopped;
    public event Action<string>? ErrorOccurred;

    public KagamiSession(bool enableAudioPlayback = true)
    {
        _enableAudioPlayback = enableAudioPlayback;
        _decoder = new VideoDecoder(Renderer);
        _transport.ControlMessageReceived += OnControlMessage;
        _transport.VideoFrameReceived += OnVideoFrame;
        _transport.AudioHeaderReceived += OnAudioHeader;
        _transport.AudioPacketReceived += OnAudioPacket;
        _transport.Disconnected += OnDisconnected;
    }

    public async Task ConnectAsync(ConnectionConfig config, CancellationToken ct = default)
    {
        await DisconnectAsync().ConfigureAwait(false);
        await _transport.ConnectAsync(config, ct).ConfigureAwait(false);
        await _transport.SendControlAsync(new HelloMessage { ClientName = config.ClientName }, ct)
            .ConfigureAwait(false);

        _timersCts = new CancellationTokenSource();
        _ = Task.Run(() => PingLoopAsync(_timersCts.Token));
    }

    public async Task RefreshAppsAsync()
    {
        await _transport.SendControlAsync(new { type = "list_apps" }).ConfigureAwait(false);
    }

    public async Task LaunchAppAsync(
        AppEntry app,
        ushort? width = null,
        ushort? height = null,
        uint fps = 60,
        string codec = "hevc",
        bool audio = true,
        float scale = 1.0f)
    {
        _decoder.Reset();
        Renderer.ClearSt444();
        Renderer.St444Enabled = LosslessRefinementEnabled;
        Telemetry.VideoFramesReceived = 0;
        Telemetry.VideoFramesDecoded = 0;
        Telemetry.VideoDecodeFailed = 0;
        Telemetry.St444TilesApplied = 0;
        Telemetry.AudioPacketsReceived = 0;
        Telemetry.St444Active = false;

        var msg = new LaunchAppMessage
        {
            AppId = app.Id,
            Width = width ?? app.DefaultWidth,
            Height = height ?? app.DefaultHeight,
            Fps = fps,
            Codec = codec,
            Audio = audio,
            Scale = scale,
        };
        await _transport.SendControlAsync(msg).ConfigureAwait(false);
    }

    public async Task ResizeSessionAsync(ushort width, ushort height, float scale)
    {
        if (!IsStreaming)
        {
            return;
        }
        await _transport.SendControlAsync(new ResizeSessionMessage
        {
            Width = width,
            Height = height,
            Scale = scale,
        }).ConfigureAwait(false);
    }

    public async Task ToggleLosslessRefinementAsync()
    {
        LosslessRefinementEnabled = !LosslessRefinementEnabled;
        Renderer.St444Enabled = LosslessRefinementEnabled;
        if (!LosslessRefinementEnabled)
        {
            Telemetry.St444Active = false;
        }
        await _transport.SendControlAsync(new
        {
            type = "set_lossless_refinement",
            enabled = LosslessRefinementEnabled,
        }).ConfigureAwait(false);
        StateChanged?.Invoke();
    }

    public async Task SetCursorOverlayAsync(bool visible)
    {
        await _transport.SendControlAsync(new
        {
            type = "set_cursor_overlay",
            visible,
        }).ConfigureAwait(false);
    }

    public async Task RequestKeyframeAsync(string reason = "user_refresh")
    {
        await _transport.SendControlAsync(new { type = "request_keyframe", reason }).ConfigureAwait(false);
    }

    public async Task SendClipboardAsync(string text)
    {
        if (!IsConnected || string.IsNullOrEmpty(text))
        {
            return;
        }
        await _transport.SendControlAsync(new ClipboardSyncMessage { Text = text }).ConfigureAwait(false);
    }

    public async Task DetachSessionAsync()
    {
        IsStreaming = false;
        Renderer.ClearSt444();
        await _transport.SendControlAsync(new { type = "detach_session" }).ConfigureAwait(false);
        await RefreshAppsAsync().ConfigureAwait(false);
        StateChanged?.Invoke();
    }

    public async Task StopRemoteSessionAsync()
    {
        IsStreaming = false;
        RunningSessionOnHost = null;
        Renderer.ClearSt444();
        await _transport.SendControlAsync(new { type = "stop_session" }).ConfigureAwait(false);
        await RefreshAppsAsync().ConfigureAwait(false);
        StateChanged?.Invoke();
    }

    public void SendInput(byte[] packet)
    {
        if (!IsStreaming)
        {
            return;
        }
        _ = _transport.SendInputAsync(packet);
    }

    private void OnControlMessage(string type, JsonElement root)
    {
        switch (type)
        {
            case "welcome":
                var w = root.Deserialize<WelcomeMessage>();
                if (w is not null)
                {
                    IsConnected = true;
                    HostName = w.HostName;
                    EncoderName = w.EncoderName;
                    HeadlessCapable = w.HeadlessCapable;
                    Apps = w.Apps;
                    RunningSessionOnHost = w.ActiveSession;
                    StateChanged?.Invoke();
                }
                break;

            case "apps_list":
                var al = root.Deserialize<AppsListMessage>();
                if (al is not null)
                {
                    Apps = al.Apps;
                    RunningSessionOnHost = al.ActiveSession;
                    StateChanged?.Invoke();
                }
                break;

            case "session_started":
                var ss = root.Deserialize<SessionStartedMessage>();
                if (ss is not null)
                {
                    IsStreaming = true;
                    ActiveAppId = ss.AppId;
                    WindowTitle = ss.WindowTitle;
                    LosslessRefinementEnabled = ss.LosslessRefinement;
                    Renderer.St444Enabled = ss.LosslessRefinement;
                    Telemetry.AudioEnabled = ss.AudioEnabled;
                    Telemetry.Resolution = $"{ss.Width}×{ss.Height}";
                    Telemetry.ActiveMode = ss.Codec.ToUpperInvariant();
                    RunningSessionOnHost = new ActiveSessionInfo
                    {
                        SessionId = ss.SessionId,
                        AppId = ss.AppId,
                        WindowTitle = ss.WindowTitle,
                        Width = ss.Width,
                        Height = ss.Height,
                        Fps = ss.Fps,
                        Codec = ss.Codec,
                        AudioEnabled = ss.AudioEnabled,
                        LosslessRefinement = ss.LosslessRefinement,
                        EncoderName = ss.EncoderName,
                    };
                    StateChanged?.Invoke();
                }
                break;

            case "session_stopped":
                string reason = root.TryGetProperty("reason", out var rp) ? (rp.GetString() ?? "stopped") : "stopped";
                IsStreaming = false;
                if (reason != "detached")
                {
                    RunningSessionOnHost = null;
                }
                Renderer.ClearSt444();
                SessionStopped?.Invoke(reason);
                StateChanged?.Invoke();
                break;

            case "session_error":
                string err = root.TryGetProperty("message", out var mp) ? (mp.GetString() ?? "Session error") : "Session error";
                ErrorOccurred?.Invoke(err);
                StateChanged?.Invoke();
                break;

            case "pong":
                if (root.TryGetProperty("client_ts_us", out var tsProp))
                {
                    long sentUs = tsProp.GetInt64();
                    long nowUs = _clock.ElapsedTicks * 1_000_000L / Stopwatch.Frequency;
                    double rtt = Math.Max(0.05, (nowUs - sentUs) / 1000.0);
                    Telemetry.RttMs = Telemetry.RttMs <= 0 ? rtt : (Telemetry.RttMs * 0.7 + rtt * 0.3);
                    StateChanged?.Invoke();
                }
                break;

            case "rate_update":
                var ru = root.Deserialize<RateUpdateMessage>();
                if (ru is not null)
                {
                    Telemetry.GccTargetKbps = ru.TargetBitrateKbps;
                    Telemetry.CongestionState = ru.CongestionState;
                    StateChanged?.Invoke();
                }
                break;

            case "cursor_shape":
                var cur = root.Deserialize<CursorShapeMessage>();
                if (cur is not null)
                {
                    CursorShapeChanged?.Invoke(cur);
                }
                break;

            case "clipboard_sync":
                if (root.TryGetProperty("text", out var txtProp))
                {
                    string txt = txtProp.GetString() ?? "";
                    if (!string.IsNullOrEmpty(txt))
                    {
                        RemoteClipboardReceived?.Invoke(txt);
                    }
                }
                break;
        }
    }

    private void OnVideoFrame(VideoFrameHeader hdr, byte[] payload)
    {
        Interlocked.Add(ref _bytesInWindow, payload.Length);

        if (hdr.FrameKind == FrameKind.St444Chroma)
        {
            if (LosslessRefinementEnabled)
            {
                var overlay = St444Decoder.DecodePacket(payload, hdr.Width, hdr.Height);
                if (overlay is not null)
                {
                    Renderer.ApplySt444Overlay(overlay);
                    Telemetry.St444Active = true;
                    Telemetry.St444TilesApplied += overlay.Tiles.Count;
                }
            }
            return;
        }

        if (hdr.FrameKind == FrameKind.LosslessPng)
        {
            return;
        }

        Telemetry.VideoFramesReceived++;
        Telemetry.HostEncodeMs = hdr.EncodeUs / 1000.0;
        Telemetry.Resolution = $"{hdr.Width}×{hdr.Height}";
        Telemetry.ActiveMode = hdr.FrameKind switch
        {
            FrameKind.Av1Obu => "AV1",
            FrameKind.HevcAnnexB => "HEVC",
            FrameKind.H264AnnexB => "H.264",
            _ => Telemetry.ActiveMode,
        };

        var metrics = _decoder.DecodeAndRender(hdr.FrameKind, payload, out bool needsMoreData);
        if (metrics is null)
        {
            if (!needsMoreData)
            {
                Telemetry.VideoDecodeFailed++;
            }
            return;
        }

        Telemetry.VideoFramesDecoded++;
        Telemetry.ClientDecodeMs = Telemetry.ClientDecodeMs <= 0
            ? metrics.DecodeAndRenderMs
            : (Telemetry.ClientDecodeMs * 0.8 + metrics.DecodeAndRenderMs * 0.2);

        Interlocked.Increment(ref _framesInWindow);
        double nowSec = _clock.Elapsed.TotalSeconds;
        double dt = nowSec - _lastWindowSec;
        if (dt >= 0.5)
        {
            long fCount = Interlocked.Exchange(ref _framesInWindow, 0);
            long bCount = Interlocked.Exchange(ref _bytesInWindow, 0);
            _lastWindowSec = nowSec;
            Telemetry.Fps = fCount / dt;
            Telemetry.BitrateMbps = (bCount * 8.0) / (dt * 1_000_000.0);
            StateChanged?.Invoke();
        }

        FrameRendered?.Invoke(metrics);
    }

    private void OnAudioHeader(AudioStreamHeader hdr)
    {
        if (_enableAudioPlayback)
        {
            _audio.Start(hdr.SampleRate, hdr.Channels);
        }
    }

    private void OnAudioPacket(ulong ptsUs, byte[] opus)
    {
        Telemetry.AudioPacketsReceived++;
        if (_enableAudioPlayback)
        {
            _audio.DecodeAndPlay(opus);
        }
    }

    private void OnDisconnected(string reason)
    {
        IsConnected = false;
        IsStreaming = false;
        StateChanged?.Invoke();
    }

    private async Task PingLoopAsync(CancellationToken ct)
    {
        try
        {
            while (!ct.IsCancellationRequested)
            {
                await Task.Delay(500, ct).ConfigureAwait(false);
                if (!IsConnected)
                {
                    continue;
                }
                _lastPingSentUs = _clock.ElapsedTicks * 1_000_000L / Stopwatch.Frequency;
                await _transport.SendControlAsync(new { type = "ping", client_ts_us = _lastPingSentUs }, ct)
                    .ConfigureAwait(false);
            }
        }
        catch (OperationCanceledException) { }
        catch { }
    }

    public async Task DisconnectAsync()
    {
        var cts = Interlocked.Exchange(ref _timersCts, null);
        if (cts is not null)
        {
            try { cts.Cancel(); } catch { }
            cts.Dispose();
        }
        IsConnected = false;
        IsStreaming = false;
        await _transport.DisconnectAsync().ConfigureAwait(false);
        _decoder.Reset();
        Renderer.ClearSt444();
    }

    public async ValueTask DisposeAsync()
    {
        await DisconnectAsync().ConfigureAwait(false);
        await _transport.DisposeAsync().ConfigureAwait(false);
        _decoder.Dispose();
        _audio.Dispose();
        Renderer.Dispose();
    }
}
