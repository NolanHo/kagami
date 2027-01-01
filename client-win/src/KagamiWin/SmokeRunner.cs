// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using System.Diagnostics;
using System.Text;
using KagamiCore;

namespace KagamiWin;

/// <summary>
/// Zero-human Windows 11 E2E smoke verifier (`KagamiWin.exe --smoke --host 192.168.5.11 --codec hevc`).
/// Connects over Windows MsQuic (`kagami/1`), executes the REAL Zero-Copy D3D11VA + Single-Pass HLSL 5.0
/// ST-444 4:4:4 GPU pipeline on the system GPU, probes GPU render target pixels before & after `0x02` input,
/// and reports exact hardware decode+render latency with zero per-frame CPU readback overhead.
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
        if (!session.Renderer.EnsureInitialized())
        {
            Console.Error.WriteLine("[kagami-win smoke] ERROR: Direct3D 11 device / HLSL 5.0 shader init failed.");
            return 4;
        }
        Console.WriteLine($"[kagami-win smoke] Direct3D 11 GPU: {session.Renderer.AdapterName}");

        long firstChecksum = 0;
        long lastChecksum = 0;
        double lastNonBlackPct = 0;
        int st444FusedFrames = 0;
        int zeroCopyFrames = 0;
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

        session.FrameRendered += metrics =>
        {
            if (metrics.St444Fused)
            {
                Interlocked.Increment(ref st444FusedFrames);
            }
            if (metrics.ZeroCopyGpu)
            {
                Interlocked.Increment(ref zeroCopyFrames);
            }
            // Probe GPU render target ONLY on first frame to record initial checksum & firstVisSec
            if (firstChecksum == 0 && session.Renderer.TryProbeOffscreenPixels(out double pct, out long csum) && pct > 50.0)
            {
                firstChecksum = csum;
                lastNonBlackPct = pct;
                firstVisSec = sw.Elapsed.TotalSeconds;
            }
        };

        await session.ConnectAsync(new ConnectionConfig(host, port, ClientName: "kagami-winui3-smoke"));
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

        // Final GPU render target pixel probe (verifies live HLSL output mutated after 0x02 input)
        if (session.Renderer.TryProbeOffscreenPixels(out double endPct, out long endCsum))
        {
            lastNonBlackPct = endPct;
            lastChecksum = endCsum;
        }

        var t = session.Telemetry;
        Console.WriteLine(
            $"[kagami-win smoke] RESULT codec={t.ActiveMode} decoder={session.DecoderName} res={t.Resolution.Replace('×', 'x')} " +
            $"rx={t.VideoFramesReceived} dec={t.VideoFramesDecoded} fail={t.VideoDecodeFailed} zeroCopy={zeroCopyFrames} " +
            $"peakFps={peakFps:F1} curFps={t.Fps:F1} rtt={t.RttMs:F2}ms gpuDecRenderMs={t.ClientDecodeMs:F2}ms " +
            $"st444Frames={st444FusedFrames} st444Tiles={t.St444TilesApplied} " +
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
}
