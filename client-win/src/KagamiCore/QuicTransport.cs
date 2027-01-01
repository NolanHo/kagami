// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using System.Buffers.Binary;
using System.Net;
using System.Net.Quic;
using System.Net.Security;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace KagamiCore;

public sealed record ConnectionConfig(
    string Host,
    ushort Port = 48910,
    string? ExpectedFingerprint = null,
    bool AllowInsecure = true,
    string ClientName = "kagami-windows");

/// <summary>
/// Native IETF QUIC v1 transport built on Windows 11's `System.Net.Quic` (`msquic.dll`).
/// Implements the exact `kagami/1` stream layout (`0x01` Control, `0x02` Input, `0x10` Video/ST-444, `0x11` Audio).
/// </summary>
public sealed class QuicTransport : IAsyncDisposable
{
    private QuicConnection? _conn;
    private QuicStream? _controlStream;
    private QuicStream? _inputStream;
    private readonly SemaphoreSlim _ctrlWriteLock = new(1, 1);
    private readonly SemaphoreSlim _inputWriteLock = new(1, 1);
    private CancellationTokenSource? _cts;

    public string PeerFingerprint { get; private set; } = "";
    public bool IsConnected => _conn is not null && !(_cts?.IsCancellationRequested ?? true);

    public event Action<string, JsonElement>? ControlMessageReceived;
    public event Action<VideoFrameHeader, byte[]>? VideoFrameReceived;
    public event Action<AudioStreamHeader>? AudioHeaderReceived;
    public event Action<ulong, byte[]>? AudioPacketReceived;
    public event Action<string>? Disconnected;

    public async Task ConnectAsync(ConnectionConfig config, CancellationToken ct = default)
    {
        await DisconnectAsync().ConfigureAwait(false);
        _cts = CancellationTokenSource.CreateLinkedTokenSource(ct);

        IPAddress ip;
        if (!IPAddress.TryParse(config.Host, out ip!))
        {
            var addrs = await Dns.GetHostAddressesAsync(config.Host, _cts.Token).ConfigureAwait(false);
            ip = addrs.FirstOrDefault(a => a.AddressFamily == System.Net.Sockets.AddressFamily.InterNetwork)
                ?? addrs.First();
        }

        string expectedFp = (config.ExpectedFingerprint ?? "")
            .Replace(":", "", StringComparison.Ordinal)
            .Trim()
            .ToUpperInvariant();

        var options = new QuicClientConnectionOptions
        {
            RemoteEndPoint = new IPEndPoint(ip, config.Port),
            DefaultStreamErrorCode = 0,
            DefaultCloseErrorCode = 0,
            MaxInboundUnidirectionalStreams = 1024,
            MaxInboundBidirectionalStreams = 16,
            IdleTimeout = TimeSpan.FromSeconds(30),
            ClientAuthenticationOptions = new SslClientAuthenticationOptions
            {
                ApplicationProtocols = [new SslApplicationProtocol(KagamiProtocol.Alpn)],
                TargetHost = config.Host,
                RemoteCertificateValidationCallback = (_, cert, _, _) =>
                {
                    if (cert is null)
                    {
                        return config.AllowInsecure;
                    }
                    byte[] hash = SHA256.HashData(cert.GetRawCertData());
                    string fp = Convert.ToHexString(hash);
                    PeerFingerprint = string.Join(':', Enumerable.Range(0, fp.Length / 2).Select(i => fp.Substring(i * 2, 2)));
                    if (!string.IsNullOrEmpty(expectedFp))
                    {
                        return string.Equals(fp, expectedFp, StringComparison.OrdinalIgnoreCase);
                    }
                    return config.AllowInsecure;
                },
            },
        };

        _conn = await QuicConnection.ConnectAsync(options, _cts.Token).ConfigureAwait(false);

        _controlStream = await _conn.OpenOutboundStreamAsync(QuicStreamType.Bidirectional, _cts.Token)
            .ConfigureAwait(false);
        await _controlStream.WriteAsync(new[] { KagamiProtocol.StreamControl }, _cts.Token)
            .ConfigureAwait(false);

        _inputStream = await _conn.OpenOutboundStreamAsync(QuicStreamType.Bidirectional, _cts.Token)
            .ConfigureAwait(false);
        await _inputStream.WriteAsync(new[] { KagamiProtocol.StreamInput }, _cts.Token)
            .ConfigureAwait(false);

        _ = Task.Run(() => ControlReadLoopAsync(_controlStream, _cts.Token));
        _ = Task.Run(() => AcceptUniStreamsLoopAsync(_conn, _cts.Token));
    }

    public async Task SendControlAsync<T>(T message, CancellationToken ct = default)
    {
        var stream = _controlStream;
        if (stream is null)
        {
            return;
        }
        byte[] json = JsonSerializer.SerializeToUtf8Bytes(message);
        byte[] frame = new byte[4 + json.Length];
        BinaryPrimitives.WriteUInt32BigEndian(frame.AsSpan(0, 4), (uint)json.Length);
        Buffer.BlockCopy(json, 0, frame, 4, json.Length);

        await _ctrlWriteLock.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            await stream.WriteAsync(frame, ct).ConfigureAwait(false);
        }
        finally
        {
            _ctrlWriteLock.Release();
        }
    }

    public async Task SendInputAsync(byte[] packet, CancellationToken ct = default)
    {
        var stream = _inputStream;
        if (stream is null)
        {
            return;
        }
        await _inputWriteLock.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            await stream.WriteAsync(packet, ct).ConfigureAwait(false);
        }
        catch
        {
            // Swallow transient input write errors during teardown.
        }
        finally
        {
            _inputWriteLock.Release();
        }
    }

    private async Task ControlReadLoopAsync(QuicStream stream, CancellationToken ct)
    {
        var lenBuf = new byte[4];
        try
        {
            while (!ct.IsCancellationRequested)
            {
                if (!await ReadExactAsync(stream, lenBuf, ct).ConfigureAwait(false))
                {
                    break;
                }
                int len = (int)BinaryPrimitives.ReadUInt32BigEndian(lenBuf);
                if (len <= 0 || len > KagamiProtocol.MaxControlMessageBytes)
                {
                    break;
                }
                var payload = new byte[len];
                if (!await ReadExactAsync(stream, payload, ct).ConfigureAwait(false))
                {
                    break;
                }
                using var doc = JsonDocument.Parse(payload);
                if (doc.RootElement.TryGetProperty("type", out var tProp))
                {
                    string msgType = tProp.GetString() ?? "";
                    ControlMessageReceived?.Invoke(msgType, doc.RootElement.Clone());
                }
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            Disconnected?.Invoke(ex.Message);
            return;
        }
        Disconnected?.Invoke("Control stream closed");
    }

    private async Task AcceptUniStreamsLoopAsync(QuicConnection conn, CancellationToken ct)
    {
        try
        {
            while (!ct.IsCancellationRequested)
            {
                var stream = await conn.AcceptInboundStreamAsync(ct).ConfigureAwait(false);
                _ = Task.Run(() => HandleUniStreamAsync(stream, ct), ct);
            }
        }
        catch (OperationCanceledException) { }
        catch { }
    }

    private async Task HandleUniStreamAsync(QuicStream stream, CancellationToken ct)
    {
        await using (stream)
        {
            var disc = new byte[1];
            if (!await ReadExactAsync(stream, disc, ct).ConfigureAwait(false))
            {
                return;
            }
            if (disc[0] == KagamiProtocol.StreamVideo)
            {
                await ReadVideoStreamAsync(stream, ct).ConfigureAwait(false);
            }
            else if (disc[0] == KagamiProtocol.StreamAudio)
            {
                await ReadAudioStreamAsync(stream, ct).ConfigureAwait(false);
            }
        }
    }

    private async Task ReadVideoStreamAsync(QuicStream stream, CancellationToken ct)
    {
        var hdrBuf = new byte[KagamiProtocol.VideoHeaderLength];
        bool first = true;
        try
        {
            while (!ct.IsCancellationRequested)
            {
                if (first)
                {
                    first = false;
                    hdrBuf[0] = KagamiProtocol.StreamVideo;
                    if (!await ReadExactAsync(stream, hdrBuf.AsMemory(1), ct).ConfigureAwait(false))
                    {
                        break;
                    }
                }
                else
                {
                    if (!await ReadExactAsync(stream, hdrBuf, ct).ConfigureAwait(false))
                    {
                        break;
                    }
                }

                if (!VideoFrameHeader.TryParse(hdrBuf, out var hdr))
                {
                    break;
                }
                if (hdr.PayloadLen == 0 || hdr.PayloadLen > 16 * 1024 * 1024)
                {
                    break;
                }
                var payload = new byte[hdr.PayloadLen];
                if (!await ReadExactAsync(stream, payload, ct).ConfigureAwait(false))
                {
                    break;
                }
                VideoFrameReceived?.Invoke(hdr, payload);
            }
        }
        catch (OperationCanceledException) { }
        catch { }
    }

    private async Task ReadAudioStreamAsync(QuicStream stream, CancellationToken ct)
    {
        var hdrBuf = new byte[KagamiProtocol.AudioStreamHeaderLength];
        hdrBuf[0] = KagamiProtocol.StreamAudio;
        try
        {
            if (!await ReadExactAsync(stream, hdrBuf.AsMemory(1), ct).ConfigureAwait(false))
            {
                return;
            }
            if (AudioStreamHeader.TryParse(hdrBuf, out var audioHdr))
            {
                AudioHeaderReceived?.Invoke(audioHdr);
            }
            var prefix = new byte[10];
            while (!ct.IsCancellationRequested)
            {
                if (!await ReadExactAsync(stream, prefix, ct).ConfigureAwait(false))
                {
                    break;
                }
                ulong ptsUs = BinaryPrimitives.ReadUInt64BigEndian(prefix.AsSpan(0, 8));
                int len = BinaryPrimitives.ReadUInt16BigEndian(prefix.AsSpan(8, 2));
                if (len <= 0 || len > 8192)
                {
                    break;
                }
                var opus = new byte[len];
                if (!await ReadExactAsync(stream, opus, ct).ConfigureAwait(false))
                {
                    break;
                }
                AudioPacketReceived?.Invoke(ptsUs, opus);
            }
        }
        catch (OperationCanceledException) { }
        catch { }
    }

    private static async Task<bool> ReadExactAsync(QuicStream stream, Memory<byte> buffer, CancellationToken ct)
    {
        int readTotal = 0;
        while (readTotal < buffer.Length)
        {
            int n = await stream.ReadAsync(buffer[readTotal..], ct).ConfigureAwait(false);
            if (n <= 0)
            {
                return false;
            }
            readTotal += n;
        }
        return true;
    }

    public async Task DisconnectAsync()
    {
        var cts = Interlocked.Exchange(ref _cts, null);
        if (cts is not null)
        {
            try { cts.Cancel(); } catch { }
            cts.Dispose();
        }
        var cs = Interlocked.Exchange(ref _controlStream, null);
        if (cs is not null) { try { await cs.DisposeAsync().ConfigureAwait(false); } catch { } }
        var ins = Interlocked.Exchange(ref _inputStream, null);
        if (ins is not null) { try { await ins.DisposeAsync().ConfigureAwait(false); } catch { } }
        var conn = Interlocked.Exchange(ref _conn, null);
        if (conn is not null)
        {
            try { await conn.CloseAsync(0).ConfigureAwait(false); } catch { }
            try { await conn.DisposeAsync().ConfigureAwait(false); } catch { }
        }
    }

    public async ValueTask DisposeAsync()
    {
        await DisconnectAsync().ConfigureAwait(false);
        _ctrlWriteLock.Dispose();
        _inputWriteLock.Dispose();
    }
}
