// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using System.Buffers.Binary;

namespace KagamiCore;

public sealed record St444DecodedTile(int X, int Y, int Width, int Height, byte[] CbCrBytes);

public sealed record St444OverlayFrame(
    int FullWidth,
    int FullHeight,
    bool ResetMask,
    int ScrollDy,
    IReadOnlyList<St444DecodedTile> Tiles);

/// <summary>
/// Zero-dependency QOI-CbCr decoder + persistent Scroll-Aware BT.709 4:4:4 chroma fusion engine.
/// Symmetric with `host-rs/src/algo/st444.rs` and `client-apple/Sources/StreamCore/St444Decoder.swift`.
/// </summary>
public static class St444Decoder
{
    public static St444OverlayFrame? DecodePacket(ReadOnlySpan<byte> payload, int fullWidth, int fullHeight)
    {
        if (payload.Length < 4)
        {
            return null;
        }
        int tileCount = BinaryPrimitives.ReadUInt16BigEndian(payload[..2]);
        byte flags = payload[2];
        bool resetMask = (flags & 0x01) != 0;
        bool hasScroll = (flags & 0x02) != 0;
        int offset = 4;
        int scrollDy = 0;
        if (hasScroll)
        {
            if (payload.Length < 6)
            {
                return null;
            }
            scrollDy = BinaryPrimitives.ReadInt16BigEndian(payload.Slice(4, 2));
            offset = 6;
        }
        if (tileCount > 1024 || (tileCount == 0 && !hasScroll))
        {
            return null;
        }

        var tiles = new List<St444DecodedTile>(tileCount);
        for (int t = 0; t < tileCount; t++)
        {
            if (offset + 12 > payload.Length)
            {
                break;
            }
            int x = BinaryPrimitives.ReadUInt16BigEndian(payload.Slice(offset, 2));
            int y = BinaryPrimitives.ReadUInt16BigEndian(payload.Slice(offset + 2, 2));
            int w = BinaryPrimitives.ReadUInt16BigEndian(payload.Slice(offset + 4, 2));
            int h = BinaryPrimitives.ReadUInt16BigEndian(payload.Slice(offset + 6, 2));
            int encLen = (int)BinaryPrimitives.ReadUInt32BigEndian(payload.Slice(offset + 8, 4));
            offset += 12;

            if (w <= 0 || h <= 0 || w > 64 || h > 256 || x + w > fullWidth || y + h > fullHeight
                || encLen <= 0 || offset + encLen > payload.Length)
            {
                return null;
            }

            var cbCr = DecodeTileCbCr(payload.Slice(offset, encLen), w, h);
            if (cbCr is null)
            {
                return null;
            }
            offset += encLen;
            tiles.Add(new St444DecodedTile(x, y, w, h, cbCr));
        }

        if (tiles.Count == 0 && !hasScroll)
        {
            return null;
        }
        return new St444OverlayFrame(fullWidth, fullHeight, resetMask, scrollDy, tiles);
    }

    public static byte[]? DecodeTileCbCr(ReadOnlySpan<byte> encoded, int width, int height)
    {
        int targetBytes = width * height * 2;
        var output = new byte[targetBytes];
        int outPos = 0;
        Span<byte> idxCb = stackalloc byte[64];
        Span<byte> idxCr = stackalloc byte[64];
        byte prevCb = 128;
        byte prevCr = 128;

        int i = 0;
        while (i < encoded.Length && outPos < targetBytes)
        {
            byte op = encoded[i++];
            if (op == 0xFE)
            {
                if (i + 2 > encoded.Length)
                {
                    return null;
                }
                prevCb = encoded[i++];
                prevCr = encoded[i++];
                int hIdx = (prevCb * 3 + prevCr * 5) & 63;
                idxCb[hIdx] = prevCb;
                idxCr[hIdx] = prevCr;
                output[outPos++] = prevCb;
                output[outPos++] = prevCr;
            }
            else if ((op & 0xC0) == 0x00)
            {
                int run = (op & 0x3F) + 1;
                for (int r = 0; r < run && outPos < targetBytes; r++)
                {
                    output[outPos++] = prevCb;
                    output[outPos++] = prevCr;
                }
            }
            else if ((op & 0xC0) == 0x40)
            {
                int hIdx = op & 0x3F;
                prevCb = idxCb[hIdx];
                prevCr = idxCr[hIdx];
                output[outPos++] = prevCb;
                output[outPos++] = prevCr;
            }
            else if ((op & 0xC0) == 0x80)
            {
                int dcb = ((op >> 3) & 0x07) - 4;
                int dcr = (op & 0x07) - 4;
                prevCb = (byte)Math.Clamp(prevCb + dcb, 0, 255);
                prevCr = (byte)Math.Clamp(prevCr + dcr, 0, 255);
                int hIdx = (prevCb * 3 + prevCr * 5) & 63;
                idxCb[hIdx] = prevCb;
                idxCr[hIdx] = prevCr;
                output[outPos++] = prevCb;
                output[outPos++] = prevCr;
            }
            else
            {
                return null;
            }
        }

        return outPos == targetBytes ? output : null;
    }
}

/// <summary>
/// Persistent full-resolution BT.709 (Cb, Cr) chroma cache with Scroll-Aware vertical shift
/// and fast in-place BGRA32 4:4:4 fusion matching `MetalVideoView.swift`.
/// </summary>
public sealed class St444Compositor
{
    private readonly object _lock = new();
    private int _width;
    private int _height;
    private int _cols;
    private int _rows;
    private byte[] _cbCr = [];
    private byte[] _tileMask = [];
    private bool _hasActiveTiles;

    public bool HasActiveOverlay
    {
        get { lock (_lock) { return _hasActiveTiles; } }
    }

    public void Clear()
    {
        lock (_lock)
        {
            _hasActiveTiles = false;
            Array.Clear(_tileMask);
        }
    }

    public void ApplyOverlay(St444OverlayFrame frame)
    {
        lock (_lock)
        {
            if (_width != frame.FullWidth || _height != frame.FullHeight)
            {
                _width = frame.FullWidth;
                _height = frame.FullHeight;
                _cols = (_width + 63) / 64;
                _rows = (_height + 63) / 64;
                _cbCr = new byte[_width * _height * 2];
                _tileMask = new byte[_cols * _rows];
                _hasActiveTiles = false;
            }

            if (frame.ResetMask)
            {
                Array.Clear(_tileMask);
            }

            // Scroll-Aware Chroma Reuse: shift persistent full-resolution CbCr buffer in RAM
            int dy = frame.ScrollDy;
            if (dy != 0 && Math.Abs(dy) < _height)
            {
                int rowBytes = _width * 2;
                int copyBytes = (_height - Math.Abs(dy)) * rowBytes;
                if (dy > 0)
                {
                    Buffer.BlockCopy(_cbCr, dy * rowBytes, _cbCr, 0, copyBytes);
                }
                else
                {
                    Buffer.BlockCopy(_cbCr, 0, _cbCr, (-dy) * rowBytes, copyBytes);
                }
            }

            foreach (var tile in frame.Tiles)
            {
                if (tile.X + tile.Width > _width || tile.Y + tile.Height > _height)
                {
                    continue;
                }
                int tileRowBytes = tile.Width * 2;
                int dstRowBytes = _width * 2;
                for (int r = 0; r < tile.Height; r++)
                {
                    int dstOff = ((tile.Y + r) * dstRowBytes) + (tile.X * 2);
                    Buffer.BlockCopy(tile.CbCrBytes, r * tileRowBytes, _cbCr, dstOff, tileRowBytes);
                }
                int tx = tile.X / 64;
                int ty0 = tile.Y / 64;
                int ty1 = Math.Min(_rows - 1, (tile.Y + Math.Max(tile.Height, 1) - 1) / 64);
                if (tx < _cols)
                {
                    for (int ty = ty0; ty <= ty1; ty++)
                    {
                        _tileMask[ty * _cols + tx] = 1;
                    }
                }
            }
            _hasActiveTiles = true;
        }
    }

    /// <summary>
    /// Fuses exact BT.709 (Cb, Cr) chroma strictly over active 64×64 text tiles in-place onto
    /// a decoded BGRA32 framebuffer (`stride` bytes/row).
    /// </summary>
    public unsafe void FuseIntoBgra(byte* bgraBase, int width, int height, int stride)
    {
        lock (_lock)
        {
            if (!_hasActiveTiles || width != _width || height != _height)
            {
                return;
            }
            fixed (byte* cbCrPtr = _cbCr)
            {
                for (int ty = 0; ty < _rows; ty++)
                {
                    int rowBase = ty * _cols;
                    int y0 = ty * 64;
                    int y1 = Math.Min(y0 + 64, height);
                    for (int tx = 0; tx < _cols; tx++)
                    {
                        if (_tileMask[rowBase + tx] == 0)
                        {
                            continue;
                        }
                        int x0 = tx * 64;
                        int x1 = Math.Min(x0 + 64, width);
                        for (int y = y0; y < y1; y++)
                        {
                            byte* pRow = bgraBase + y * stride + x0 * 4;
                            byte* cRow = cbCrPtr + (y * width + x0) * 2;
                            int count = x1 - x0;
                            for (int i = 0; i < count; i++)
                            {
                                float b = pRow[0];
                                float g = pRow[1];
                                float r = pRow[2];
                                float yLuma = 0.2126f * r + 0.7152f * g + 0.0722f * b;
                                float cbf = cRow[0] - 128.0f;
                                float crf = cRow[1] - 128.0f;

                                int nr = (int)MathF.Round(yLuma + 1.5748f * crf);
                                int ng = (int)MathF.Round(yLuma - 0.187324f * cbf - 0.468124f * crf);
                                int nb = (int)MathF.Round(yLuma + 1.8556f * cbf);

                                pRow[0] = (byte)Math.Clamp(nb, 0, 255);
                                pRow[1] = (byte)Math.Clamp(ng, 0, 255);
                                pRow[2] = (byte)Math.Clamp(nr, 0, 255);

                                pRow += 4;
                                cRow += 2;
                            }
                        }
                    }
                }
            }
        }
    }
}
