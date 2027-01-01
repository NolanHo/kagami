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

public sealed record DecodedFrameMetrics(
    int Width,
    int Height,
    double DecodeAndRenderMs,
    bool St444Fused,
    bool ZeroCopyGpu);

/// <summary>
/// Ultra-low-latency Windows H.264 / HEVC / AV1 decoder via FFmpeg 7.x (`avcodec-61.dll`)
/// sharing the exact `ID3D11Device` with `D3D11VideoRenderer` for true Zero-Copy D3D11VA
/// VRAM-to-HLSL presentation (zero CPU readback, zero `sws_scale`).
/// </summary>
public sealed unsafe class VideoDecoder : IDisposable
{
    private readonly D3D11VideoRenderer _renderer;
    private readonly object _lock = new();
    private AVCodecContext* _ctx;
    private AVPacket* _pkt;
    private AVFrame* _frame;
    private AVFrame* _swFrame;
    private AVBufferRef* _hwDeviceCtx;
    private FrameKind? _activeKind;
    private bool _useHw;
    private bool _disposed;

    public bool IsHardwareAccelerated => _useHw;
    public string ActiveDecoderName { get; private set; } = "uninitialized";

    public VideoDecoder(D3D11VideoRenderer renderer)
    {
        _renderer = renderer;
    }

    public DecodedFrameMetrics? DecodeAndRender(
        FrameKind kind,
        ReadOnlySpan<byte> payload,
        out bool needsMoreData)
    {
        needsMoreData = false;
        if (payload.Length == 0 || !FfmpegBootstrap.EnsureInitialized() || !_renderer.EnsureInitialized())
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

            int w = _frame->width;
            int h = _frame->height;
            if (w <= 0 || h <= 0)
            {
                return null;
            }

            bool isFullRange = _frame->color_range == AVColorRange.AVCOL_RANGE_JPEG;
            bool ok;
            bool zeroCopy = false;

            if (_useHw && _frame->format == (int)AVPixelFormat.AV_PIX_FMT_D3D11)
            {
                // TRUE ZERO-COPY VRAM PATH: data[0] = ID3D11Texture2D*, data[1] = array slice index
                nint texPtr = (nint)_frame->data[0];
                int sliceIdx = (int)(nint)_frame->data[1];
                ok = _renderer.PresentD3D11Nv12(texPtr, sliceIdx, w, h, isFullRange);
                zeroCopy = ok;
            }
            else if (_frame->format == (int)AVPixelFormat.AV_PIX_FMT_YUV420P)
            {
                // Direct GPU Y/U/V upload (e.g., libdav1d AV1 -> HLSL shader, zero CPU sws_scale)
                ok = _renderer.PresentYuv420p(
                    _frame->data[0], _frame->linesize[0],
                    _frame->data[1], _frame->linesize[1],
                    _frame->data[2], _frame->linesize[2],
                    w, h, isFullRange);
            }
            else if (_frame->format == (int)AVPixelFormat.AV_PIX_FMT_NV12)
            {
                ok = _renderer.PresentCpuNv12(
                    _frame->data[0], _frame->linesize[0],
                    _frame->data[1], _frame->linesize[1],
                    w, h, isFullRange);
            }
            else
            {
                // Unexpected HW format fallback
                ffmpeg.av_frame_unref(_swFrame);
                if (ffmpeg.av_hwframe_transfer_data(_swFrame, _frame, 0) == 0
                    && _swFrame->format == (int)AVPixelFormat.AV_PIX_FMT_NV12)
                {
                    ok = _renderer.PresentCpuNv12(
                        _swFrame->data[0], _swFrame->linesize[0],
                        _swFrame->data[1], _swFrame->linesize[1],
                        w, h, isFullRange);
                }
                else
                {
                    ok = false;
                }
            }

            sw.Stop();
            return ok
                ? new DecodedFrameMetrics(w, h, sw.Elapsed.TotalMilliseconds, _renderer.HasActiveSt444Overlay, zeroCopy)
                : null;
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

        // Bind FFmpeg's D3D11VA hardware decoder directly to our renderer's shared ID3D11Device
        _useHw = false;
        if (kind is FrameKind.H264AnnexB or FrameKind.HevcAnnexB && _renderer.SharedDeviceNativePtr != nint.Zero)
        {
            AVBufferRef* devRef = ffmpeg.av_hwdevice_ctx_alloc(AVHWDeviceType.AV_HWDEVICE_TYPE_D3D11VA);
            if (devRef is not null)
            {
                AVHWDeviceContext* devCtx = (AVHWDeviceContext*)devRef->data;
                // Offset 0 of AVD3D11VADeviceContext is ID3D11Device* (verified against FFmpeg 7.1.1 hwcontext_d3d11va.h)
                Marshal.AddRef(_renderer.SharedDeviceNativePtr);
                *(nint*)devCtx->hwctx = _renderer.SharedDeviceNativePtr;
                if (ffmpeg.av_hwdevice_ctx_init(devRef) == 0)
                {
                    _hwDeviceCtx = devRef;
                    _ctx->hw_device_ctx = ffmpeg.av_buffer_ref(devRef);
                    _useHw = true;
                }
                else
                {
                    ffmpeg.av_buffer_unref(&devRef);
                }
            }
        }

        if (ffmpeg.avcodec_open2(_ctx, codec, null) < 0)
        {
            if (_useHw)
            {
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
        ActiveDecoderName = $"{Marshal.PtrToStringAnsi((nint)codec->name)}{(_useHw ? "-d3d11va-zerocopy" : "-hlsl")}";
        return true;
    }

    private void FreeNative()
    {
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
