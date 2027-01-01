// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using System.Diagnostics;
using System.Runtime.InteropServices;
using FFmpeg.AutoGen;

namespace KagamiCore;

/// <summary>
/// Locates FFmpeg 7.x shared DLLs (`avcodec-61.dll`, `avutil-59.dll`, `swscale-8.dll`)
/// from local app folder, WinGet Gyan.FFmpeg.Shared, Scoop, or PATH.
/// </summary>
public static class FfmpegBootstrap
{
    private static bool _initialized;
    private static readonly object InitLock = new();
    public static string? ResolvedRoot { get; private set; }

    public static bool EnsureInitialized()
    {
        lock (InitLock)
        {
            if (_initialized)
            {
                return ResolvedRoot is not null;
            }
            _initialized = true;

            var candidates = new List<string>
            {
                AppContext.BaseDirectory,
                Path.Combine(AppContext.BaseDirectory, "ffmpeg"),
            };

            string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            string wingetPkgs = Path.Combine(localAppData, "Microsoft", "WinGet", "Packages");
            if (Directory.Exists(wingetPkgs))
            {
                try
                {
                    foreach (var dir in Directory.GetDirectories(wingetPkgs, "Gyan.FFmpeg.Shared*"))
                    {
                        foreach (var bin in Directory.GetDirectories(dir, "bin", SearchOption.AllDirectories))
                        {
                            candidates.Add(bin);
                        }
                    }
                }
                catch { }
            }

            string userProfile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            candidates.Add(Path.Combine(userProfile, "scoop", "apps", "ffmpeg-shared", "current", "bin"));
            candidates.Add(@"C:\ffmpeg\bin");

            string? pathEnv = Environment.GetEnvironmentVariable("PATH");
            if (!string.IsNullOrEmpty(pathEnv))
            {
                candidates.AddRange(pathEnv.Split(';', StringSplitOptions.RemoveEmptyEntries));
            }

            foreach (string dir in candidates)
            {
                if (string.IsNullOrWhiteSpace(dir) || !Directory.Exists(dir))
                {
                    continue;
                }
                if (File.Exists(Path.Combine(dir, "avcodec-61.dll")))
                {
                    ffmpeg.RootPath = dir;
                    ResolvedRoot = dir;
                    return true;
                }
            }
            return false;
        }
    }
}

public sealed record DecodedBgraFrame(
    int Width,
    int Height,
    byte[] BgraBytes,
    double DecodeMs,
    bool St444Fused);

/// <summary>
/// Ultra-low-latency Windows H.264 / HEVC / AV1 decoder via FFmpeg 7.x (`avcodec-61.dll` + `swscale-8.dll`)
/// with automatic D3D11VA hardware acceleration (fallback to AVX2 multi-threaded CPU) and inline
/// ST-444 Selective 4:4:4 BT.709 Chroma Fusion.
/// </summary>
public sealed unsafe class VideoDecoder : IDisposable
{
    private readonly object _lock = new();
    private AVCodecContext* _ctx;
    private AVPacket* _pkt;
    private AVFrame* _frame;
    private AVFrame* _swFrame;
    private AVBufferRef* _hwDeviceCtx;
    private SwsContext* _sws;
    private FrameKind? _activeKind;
    private int _swsW;
    private int _swsH;
    private int _swsFmt = -1;
    private bool _useHw;
    private bool _disposed;

    public bool IsHardwareAccelerated => _useHw;
    public string ActiveDecoderName { get; private set; } = "uninitialized";

    public DecodedBgraFrame? Decode(
        FrameKind kind,
        ReadOnlySpan<byte> payload,
        St444Compositor? st444,
        out bool needsMoreData)
    {
        needsMoreData = false;
        if (payload.Length == 0 || !FfmpegBootstrap.EnsureInitialized())
        {
            return null;
        }

        lock (_lock)
        {
            if (_disposed)
            {
                return null;
            }
            if (_activeKind != kind || _ctx is null)
            {
                if (!InitCodec(kind))
                {
                    return null;
                }
            }

            var sw = Stopwatch.StartNew();
            ffmpeg.av_packet_unref(_pkt);
            if (ffmpeg.av_new_packet(_pkt, payload.Length) < 0)
            {
                return null;
            }
            fixed (byte* src = payload)
            {
                Buffer.MemoryCopy(src, _pkt->data, payload.Length, payload.Length);
            }

            int sendRc = ffmpeg.avcodec_send_packet(_ctx, _pkt);
            ffmpeg.av_packet_unref(_pkt);
            if (sendRc < 0)
            {
                return null;
            }

            int recvRc = ffmpeg.avcodec_receive_frame(_ctx, _frame);
            if (recvRc == ffmpeg.AVERROR(ffmpeg.EAGAIN))
            {
                needsMoreData = true;
                return null;
            }
            if (recvRc < 0)
            {
                return null;
            }

            AVFrame* usable = _frame;
            if (_useHw && _frame->format == (int)AVPixelFormat.AV_PIX_FMT_D3D11)
            {
                ffmpeg.av_frame_unref(_swFrame);
                if (ffmpeg.av_hwframe_transfer_data(_swFrame, _frame, 0) == 0)
                {
                    usable = _swFrame;
                }
                else
                {
                    return null;
                }
            }

            int w = usable->width;
            int h = usable->height;
            int pixFmt = usable->format;
            if (w <= 0 || h <= 0)
            {
                return null;
            }

            if (_sws is null || _swsW != w || _swsH != h || _swsFmt != pixFmt)
            {
                if (_sws is not null)
                {
                    ffmpeg.sws_freeContext(_sws);
                }
                _sws = ffmpeg.sws_getContext(
                    w, h, (AVPixelFormat)pixFmt,
                    w, h, AVPixelFormat.AV_PIX_FMT_BGRA,
                    ffmpeg.SWS_FAST_BILINEAR, null, null, null);
                _swsW = w;
                _swsH = h;
                _swsFmt = pixFmt;
            }
            if (_sws is null)
            {
                return null;
            }

            int stride = w * 4;
            var bgra = new byte[stride * h];
            bool fused = false;
            fixed (byte* dstPtr = bgra)
            {
                byte*[] dstData = [dstPtr, null, null, null];
                int[] dstLinesize = [stride, 0, 0, 0];
                ffmpeg.sws_scale(
                    _sws,
                    usable->data,
                    usable->linesize,
                    0,
                    h,
                    dstData,
                    dstLinesize);

                if (st444 is not null && st444.HasActiveOverlay)
                {
                    st444.FuseIntoBgra(dstPtr, w, h, stride);
                    fused = true;
                }
            }

            sw.Stop();
            return new DecodedBgraFrame(w, h, bgra, sw.Elapsed.TotalMilliseconds, fused);
        }
    }

    public void Reset()
    {
        lock (_lock)
        {
            FreeNative();
            _activeKind = null;
        }
    }

    private bool InitCodec(FrameKind kind)
    {
        FreeNative();
        AVCodecID codecId = kind switch
        {
            FrameKind.H264AnnexB => AVCodecID.AV_CODEC_ID_H264,
            FrameKind.HevcAnnexB => AVCodecID.AV_CODEC_ID_HEVC,
            FrameKind.Av1Obu => AVCodecID.AV_CODEC_ID_AV1,
            _ => AVCodecID.AV_CODEC_ID_NONE,
        };
        if (codecId == AVCodecID.AV_CODEC_ID_NONE)
        {
            return false;
        }

        // Prefer libdav1d for blazing low-latency AV1 decode on Windows CPU/iGPU
        AVCodec* codec = codecId == AVCodecID.AV_CODEC_ID_AV1
            ? ffmpeg.avcodec_find_decoder_by_name("libdav1d")
            : null;
        if (codec is null)
        {
            codec = ffmpeg.avcodec_find_decoder(codecId);
        }
        if (codec is null)
        {
            return false;
        }

        _ctx = ffmpeg.avcodec_alloc_context3(codec);
        if (_ctx is null)
        {
            return false;
        }
        _ctx->flags |= ffmpeg.AV_CODEC_FLAG_LOW_DELAY;
        _ctx->flags2 |= ffmpeg.AV_CODEC_FLAG2_FAST;
        _ctx->thread_count = Math.Clamp(Environment.ProcessorCount / 2, 2, 8);
        _ctx->thread_type = ffmpeg.FF_THREAD_SLICE;

        // Try D3D11VA hardware acceleration for H.264 / HEVC on Windows AMD/Intel/NVIDIA GPUs
        _useHw = false;
        if (kind is FrameKind.H264AnnexB or FrameKind.HevcAnnexB)
        {
            AVBufferRef* hwDev = null;
            if (ffmpeg.av_hwdevice_ctx_create(&hwDev, AVHWDeviceType.AV_HWDEVICE_TYPE_D3D11VA, null, null, 0) == 0)
            {
                _hwDeviceCtx = hwDev;
                _ctx->hw_device_ctx = ffmpeg.av_buffer_ref(hwDev);
                _useHw = true;
            }
        }

        if (ffmpeg.avcodec_open2(_ctx, codec, null) < 0)
        {
            if (_useHw)
            {
                // Graceful fallback to CPU decoding if D3D11VA cannot open in current session
                FreeNative();
                _ctx = ffmpeg.avcodec_alloc_context3(codec);
                if (_ctx is null)
                {
                    return false;
                }
                _ctx->flags |= ffmpeg.AV_CODEC_FLAG_LOW_DELAY;
                _ctx->flags2 |= ffmpeg.AV_CODEC_FLAG2_FAST;
                _ctx->thread_count = Math.Clamp(Environment.ProcessorCount / 2, 2, 8);
                _ctx->thread_type = ffmpeg.FF_THREAD_SLICE;
                if (ffmpeg.avcodec_open2(_ctx, codec, null) < 0)
                {
                    FreeNative();
                    return false;
                }
            }
            else
            {
                FreeNative();
                return false;
            }
        }

        _pkt = ffmpeg.av_packet_alloc();
        _frame = ffmpeg.av_frame_alloc();
        _swFrame = ffmpeg.av_frame_alloc();
        _activeKind = kind;
        ActiveDecoderName = $"{Marshal.PtrToStringAnsi((IntPtr)codec->name)}{(_useHw ? "-d3d11va" : "-sw")}";
        return true;
    }

    private void FreeNative()
    {
        if (_sws is not null) { ffmpeg.sws_freeContext(_sws); _sws = null; }
        if (_pkt is not null) { var p = _pkt; ffmpeg.av_packet_free(&p); _pkt = null; }
        if (_frame is not null) { var f = _frame; ffmpeg.av_frame_free(&f); _frame = null; }
        if (_swFrame is not null) { var sf = _swFrame; ffmpeg.av_frame_free(&sf); _swFrame = null; }
        if (_ctx is not null) { var c = _ctx; ffmpeg.avcodec_free_context(&c); _ctx = null; }
        if (_hwDeviceCtx is not null) { var h = _hwDeviceCtx; ffmpeg.av_buffer_unref(&h); _hwDeviceCtx = null; }
        _useHw = false;
    }

    public void Dispose()
    {
        lock (_lock)
        {
            _disposed = true;
            FreeNative();
        }
    }
}
