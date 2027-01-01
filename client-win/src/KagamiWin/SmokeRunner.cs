// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using System.Diagnostics;
using System.Text;
using KagamiCore;

namespace KagamiWin;

/// <summary>
/// Zero-human Windows E2E smoke verifier (`KagamiWin.exe --smoke --host 192.168.5.11 --codec hevc`).
/// Connects over real Windows MsQuic (`kagami/1`), hardware-decodes video + ST-444 chroma fusion,
/// verifies non-black pixels, injects `0x02` input, and verifies pixel checksum mutation.
/// </summary>
public static class SmokeRunner
{
    public static async Task<int> RunAsync(string host, ushort port, string appId, string codec, double seconds)
    {
        if (!Console.IsOutputRedirected)
        {
            Win32Interop.AttachConsole(-1);
        }
        try { Console.OutputEncoding = Encoding.UTF8; } catch { }
        Console.WriteLine($"[kagami-win smoke] Connecting to {host}:{port} -> app={appId} codec={codec} ({seconds:F1}s)...");
        if (!FfmpegBootstrap.EnsureInitialized())
        {
            Console.Error.WriteLine("[kagami-win smoke] ERROR: FFmpeg 7.x shared DLLs (avcodec-61.dll) not found.");
            return 2;
        }
        Console.WriteLine($"[kagami-win smoke] FFmpeg 7.x loaded from: {FfmpegBootstrap.ResolvedRoot}");

        await using var session = new KagamiSession(enableAudioPlayback: false);
        long firstChecksum = 0;
        long lastChecksum = 0;
        double lastNonBlackPct = 0;
        int st444FusedFrames = 0;
        double firstVisSec = -1;
        double peakFps = 0;
        var sw = Stopwatch.StartNew();

        session.StateChanged += () =>
        {
            if (session.Telemetry.Fps > peakFps)
            {
                peakFps = session.Telemetry.Fps;
            }
        };

        session.FrameDecoded += frame =>
        {
            if (frame.St444Fused)
            {
                Interlocked.Increment(ref st444FusedFrames);
            }
            var (nonBlackPct, csum) = AnalyzeFrame(frame.BgraBytes);
            lastNonBlackPct = nonBlackPct;
            if (firstChecksum == 0 && nonBlackPct > 50.0)
            {
                firstChecksum = csum;
                firstVisSec = sw.Elapsed.TotalSeconds;
            }
            lastChecksum = csum;
        };

        await session.ConnectAsync(new ConnectionConfig(host, port, ClientName: "kagami-win-smoke"));
        // Wait up to 3s for Welcome catalog
        var waitStart = Stopwatch.StartNew();
        while (!session.IsConnected && waitStart.Elapsed.TotalSeconds < 3.0)
        {
            await Task.Delay(40);
        }
        if (!session.IsConnected)
        {
            Console.Error.WriteLine("[kagami-win smoke] FAIL: QUIC handshake / Welcome timeout.");
            return 3;
        }

        Console.WriteLine($"[kagami-win smoke] Connected to {session.HostName} (apps={session.Apps.Count}, fp={session.PeerFingerprint[..Math.Min(17, session.PeerFingerprint.Length)]}...)");
        var target = session.Apps.FirstOrDefault(a => a.Id == appId)
            ?? new AppEntry { Id = appId, Name = appId, DefaultWidth = 1280, DefaultHeight = 720 };

        sw.Restart();
        await session.LaunchAppAsync(target, 1280, 720, 60, codec, audio: false, scale: 1.0f);

        await Task.Delay(TimeSpan.FromSeconds(Math.Max(0.8, seconds * 0.4)));
        session.SendInput(InputPacketEncoder.MouseMove(0.55f, 0.45f));
        session.SendInput(InputPacketEncoder.MouseButton(1, true, 0.55f, 0.45f));
        await Task.Delay(40);
        session.SendInput(InputPacketEncoder.MouseButton(1, false, 0.55f, 0.45f));
        await Task.Delay(TimeSpan.FromSeconds(Math.Max(0.8, seconds * 0.6)));

        var t = session.Telemetry;
        Console.WriteLine(
            $"[kagami-win smoke] RESULT codec={t.ActiveMode} decoder={session.DecoderName} res={t.Resolution.Replace('×', 'x')} rx={t.VideoFramesReceived} " +
            $"dec={t.VideoFramesDecoded} fail={t.VideoDecodeFailed} peakFps={peakFps:F1} curFps={t.Fps:F1} rtt={t.RttMs:F2}ms " +
            $"decMs={t.ClientDecodeMs:F2}ms st444Frames={st444FusedFrames} st444Tiles={t.St444TilesApplied} " +
            $"nonBlack={lastNonBlackPct:F1}% firstVis={firstVisSec:F2}s csum={firstChecksum}->{lastChecksum}");

        await session.StopRemoteSessionAsync();
        await Task.Delay(250);

        bool ok = t.VideoFramesDecoded >= 20
            && t.VideoDecodeFailed == 0
            && lastNonBlackPct >= 80.0
            && firstChecksum != 0
            && firstChecksum != lastChecksum;
        Console.WriteLine(ok ? "[kagami-win smoke] PASS" : "[kagami-win smoke] FAIL");
        return ok ? 0 : 1;
    }

    private static (double NonBlackPct, long Checksum) AnalyzeFrame(byte[] bgra)
    {
        int nonBlack = 0;
        int sampled = 0;
        long csum = 0;
        for (int i = 0; i + 3 < bgra.Length; i += 68) // sample every 17th pixel
        {
            byte b = bgra[i];
            byte g = bgra[i + 1];
            byte r = bgra[i + 2];
            if (Math.Max(r, Math.Max(g, b)) > 14)
            {
                nonBlack++;
            }
            csum = unchecked(csum + r + g * 3L + b * 7L);
            sampled++;
        }
        return (sampled > 0 ? (nonBlack * 100.0 / sampled) : 0.0, csum);
    }
}
