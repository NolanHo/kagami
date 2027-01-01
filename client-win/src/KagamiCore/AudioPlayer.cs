// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using System.Runtime.InteropServices;
using FFmpeg.AutoGen;

namespace KagamiCore;

/// <summary>
/// Low-latency 48 kHz stereo Opus decoder (`avcodec-61.dll`) + native Win32 `winmm.dll` waveOut
/// player with zero extra NuGet audio dependencies.
/// </summary>
public sealed unsafe class OpusAudioPlayer : IDisposable
{
    private readonly object _lock = new();
    private AVCodecContext* _ctx;
    private AVPacket* _pkt;
    private AVFrame* _frame;
    private IntPtr _hWaveOut;
    private readonly List<(GCHandle BufHandle, GCHandle HdrHandle)> _inFlight = [];
    private bool _muted;
    private bool _disposed;

    public bool IsMuted
    {
        get => _muted;
        set => _muted = value;
    }

    public bool Start(uint sampleRate = 48_000, byte channels = 2)
    {
        lock (_lock)
        {
            StopLocked();
            if (!FfmpegBootstrap.EnsureInitialized())
            {
                return false;
            }

            AVCodec* codec = ffmpeg.avcodec_find_decoder(AVCodecID.AV_CODEC_ID_OPUS);
            if (codec is null)
            {
                return false;
            }
            _ctx = ffmpeg.avcodec_alloc_context3(codec);
            if (_ctx is null)
            {
                return false;
            }
            _ctx->sample_rate = (int)sampleRate;
            ffmpeg.av_channel_layout_default(&_ctx->ch_layout, channels);

            if (ffmpeg.avcodec_open2(_ctx, codec, null) < 0)
            {
                StopLocked();
                return false;
            }

            _pkt = ffmpeg.av_packet_alloc();
            _frame = ffmpeg.av_frame_alloc();

            var fmt = new WaveFormatEx
            {
                FormatTag = 1, // WAVE_FORMAT_PCM
                Channels = channels,
                SamplesPerSec = sampleRate,
                BitsPerSample = 16,
                BlockAlign = (ushort)(channels * 2),
                AvgBytesPerSec = sampleRate * channels * 2,
                ExtraSize = 0,
            };
            if (waveOutOpen(out _hWaveOut, unchecked((uint)-1), ref fmt, IntPtr.Zero, IntPtr.Zero, 0) != 0)
            {
                _hWaveOut = IntPtr.Zero;
            }
            return true;
        }
    }

    public void DecodeAndPlay(ReadOnlySpan<byte> opusBytes)
    {
        if (opusBytes.Length == 0 || _muted)
        {
            return;
        }
        lock (_lock)
        {
            if (_disposed || _ctx is null || _hWaveOut == IntPtr.Zero)
            {
                return;
            }
            ReclaimDoneBuffersLocked();

            ffmpeg.av_packet_unref(_pkt);
            if (ffmpeg.av_new_packet(_pkt, opusBytes.Length) < 0)
            {
                return;
            }
            fixed (byte* src = opusBytes)
            {
                Buffer.MemoryCopy(src, _pkt->data, opusBytes.Length, opusBytes.Length);
            }
            if (ffmpeg.avcodec_send_packet(_ctx, _pkt) < 0)
            {
                ffmpeg.av_packet_unref(_pkt);
                return;
            }
            ffmpeg.av_packet_unref(_pkt);

            while (ffmpeg.avcodec_receive_frame(_ctx, _frame) == 0)
            {
                int samples = _frame->nb_samples;
                int ch = _frame->ch_layout.nb_channels;
                if (samples <= 0 || ch <= 0)
                {
                    continue;
                }
                var pcm = new byte[samples * ch * 2];
                var fmt = (AVSampleFormat)_frame->format;
                if (fmt == AVSampleFormat.AV_SAMPLE_FMT_FLTP)
                {
                    int outPos = 0;
                    for (int s = 0; s < samples; s++)
                    {
                        for (int c = 0; c < ch; c++)
                        {
                            float* chPtr = (float*)_frame->data[(uint)c];
                            float v = Math.Clamp(chPtr[s], -1.0f, 1.0f);
                            short i16 = (short)(v * 32767.0f);
                            pcm[outPos++] = (byte)(i16 & 0xFF);
                            pcm[outPos++] = (byte)((i16 >> 8) & 0xFF);
                        }
                    }
                }
                else if (fmt == AVSampleFormat.AV_SAMPLE_FMT_S16)
                {
                    Marshal.Copy((IntPtr)_frame->data[0], pcm, 0, pcm.Length);
                }
                else
                {
                    continue;
                }

                // Keep queue bounded (< 8 buffers = 160ms max) to guarantee low audio latency
                if (_inFlight.Count < 8)
                {
                    EnqueuePcmLocked(pcm);
                }
            }
        }
    }

    private void EnqueuePcmLocked(byte[] pcm)
    {
        var bufHandle = GCHandle.Alloc(pcm, GCHandleType.Pinned);
        var hdr = new WaveHdr
        {
            Data = bufHandle.AddrOfPinnedObject(),
            BufferLength = (uint)pcm.Length,
        };
        var hdrHandle = GCHandle.Alloc(hdr, GCHandleType.Pinned);
        IntPtr hdrPtr = hdrHandle.AddrOfPinnedObject();
        if (waveOutPrepareHeader(_hWaveOut, hdrPtr, (uint)Marshal.SizeOf<WaveHdr>()) == 0
            && waveOutWrite(_hWaveOut, hdrPtr, (uint)Marshal.SizeOf<WaveHdr>()) == 0)
        {
            _inFlight.Add((bufHandle, hdrHandle));
        }
        else
        {
            hdrHandle.Free();
            bufHandle.Free();
        }
    }

    private void ReclaimDoneBuffersLocked()
    {
        for (int i = _inFlight.Count - 1; i >= 0; i--)
        {
            var (bufH, hdrH) = _inFlight[i];
            IntPtr hdrPtr = hdrH.AddrOfPinnedObject();
            var hdr = Marshal.PtrToStructure<WaveHdr>(hdrPtr);
            if ((hdr.Flags & 0x00000001) != 0) // WHDR_DONE
            {
                waveOutUnprepareHeader(_hWaveOut, hdrPtr, (uint)Marshal.SizeOf<WaveHdr>());
                hdrH.Free();
                bufH.Free();
                _inFlight.RemoveAt(i);
            }
        }
    }

    private void StopLocked()
    {
        if (_hWaveOut != IntPtr.Zero)
        {
            waveOutReset(_hWaveOut);
            foreach (var (bufH, hdrH) in _inFlight)
            {
                waveOutUnprepareHeader(_hWaveOut, hdrH.AddrOfPinnedObject(), (uint)Marshal.SizeOf<WaveHdr>());
                hdrH.Free();
                bufH.Free();
            }
            _inFlight.Clear();
            waveOutClose(_hWaveOut);
            _hWaveOut = IntPtr.Zero;
        }
        if (_pkt is not null) { var p = _pkt; ffmpeg.av_packet_free(&p); _pkt = null; }
        if (_frame is not null) { var f = _frame; ffmpeg.av_frame_free(&f); _frame = null; }
        if (_ctx is not null) { var c = _ctx; ffmpeg.avcodec_free_context(&c); _ctx = null; }
    }

    public void Dispose()
    {
        lock (_lock)
        {
            _disposed = true;
            StopLocked();
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WaveFormatEx
    {
        public ushort FormatTag;
        public ushort Channels;
        public uint SamplesPerSec;
        public uint AvgBytesPerSec;
        public ushort BlockAlign;
        public ushort BitsPerSample;
        public ushort ExtraSize;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WaveHdr
    {
        public IntPtr Data;
        public uint BufferLength;
        public uint BytesRecorded;
        public IntPtr User;
        public uint Flags;
        public uint Loops;
        public IntPtr Next;
        public IntPtr Reserved;
    }

    [DllImport("winmm.dll")]
    private static extern int waveOutOpen(out IntPtr hWaveOut, uint deviceId, ref WaveFormatEx format, IntPtr callback, IntPtr instance, uint flags);
    [DllImport("winmm.dll")]
    private static extern int waveOutPrepareHeader(IntPtr hWaveOut, IntPtr waveHdr, uint size);
    [DllImport("winmm.dll")]
    private static extern int waveOutWrite(IntPtr hWaveOut, IntPtr waveHdr, uint size);
    [DllImport("winmm.dll")]
    private static extern int waveOutUnprepareHeader(IntPtr hWaveOut, IntPtr waveHdr, uint size);
    [DllImport("winmm.dll")]
    private static extern int waveOutReset(IntPtr hWaveOut);
    [DllImport("winmm.dll")]
    private static extern int waveOutClose(IntPtr hWaveOut);
}
