// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

using System.Numerics;
using System.Runtime.InteropServices;
using Vortice.D3DCompiler;
using Vortice.Direct3D;
using Vortice.Direct3D11;
using Vortice.DXGI;
using Vortice.Mathematics;

namespace KagamiCore;

/// <summary>
/// Direct3D 11 GPU Zero-Copy video compositor + Single-Pass HLSL 5.0 ST-444 4:4:4 Chroma Fusion engine.
/// Mirrors `client-apple/Sources/KagamiMac/MetalVideoView.swift`:
/// - Shares its `ID3D11Device` directly with FFmpeg `AV_HWDEVICE_TYPE_D3D11VA` (zero CPU readback for H.264/HEVC).
/// - Uploads `libdav1d` AV1 YUV420P planes directly to GPU dynamic textures (zero CPU `sws_scale`).
/// - Maintains persistent ST-444 CbCr & Mask textures in VRAM with `CopySubresourceRegion` scroll shifting.
/// - Presents directly into a WinUI 3 `SwapChainPanel` (`IDXGISwapChain1` FlipSequential) or an offscreen
///   GPU render target for headless `--smoke` verification.
/// </summary>
public sealed unsafe class D3D11VideoRenderer : IDisposable
{
    // WinUI 3 Microsoft.UI.Xaml.Controls.ISwapChainPanelNative IID
    private static readonly Guid IidSwapChainPanelNative = new("63aad0b8-7c24-40ff-85a8-640d944cc325");

    private const string HlslSource = """
        cbuffer RenderUniforms : register(b0)
        {
            float2 uScale;
            float2 uTexSize;
            float uMode;         // 0 = NV12 (t0=Y, t1=UV), 1 = YUV420P (t0=Y, t1=U, t2=V)
            float uIsFullRange;  // 0 = BT.709 studio (16..235), 1 = BT.709 full (0..255)
            float uSt444Active;  // 1 when ST-444 4:4:4 VRAM overlay is active
            float uPixelExact;   // 1 when 1:1 physical pixel match
        };

        struct VsOut
        {
            float4 pos : SV_Position;
            float2 uv  : TEXCOORD0;
        };

        VsOut VsMain(uint vid : SV_VertexID)
        {
            // Clockwise triangle strip covering full NDC quad (top-left, top-right, bottom-left, bottom-right)
            static const float2 kPos[4] = {
                float2(-1.0,  1.0),
                float2( 1.0,  1.0),
                float2(-1.0, -1.0),
                float2( 1.0, -1.0)
            };
            static const float2 kUv[4] = {
                float2(0.0, 0.0),
                float2(1.0, 0.0),
                float2(0.0, 1.0),
                float2(1.0, 1.0)
            };
            VsOut o;
            o.pos = float4(kPos[vid] * uScale, 0.0, 1.0);
            o.uv = kUv[vid];
            return o;
        }

        Texture2D<float>  tY          : register(t0);
        Texture2D<float2> tUvOrU      : register(t1);
        Texture2D<float>  tV          : register(t2);
        Texture2D<float2> tSt444CbCr  : register(t3);
        Texture2D<float>  tSt444Mask  : register(t4);

        SamplerState sLinear  : register(s0);
        SamplerState sNearest : register(s1);

        float3 YuvToRgb709(float yRaw, float2 uvRaw, float fullRange)
        {
            float y = lerp((yRaw - 0.0627451) * 1.16438356, yRaw, fullRange);
            float2 uv = lerp((uvRaw - 0.5019608) * 1.13839286, uvRaw - 0.5019608, fullRange);
            return saturate(float3(
                y + 1.5748   * uv.y,
                y - 0.187324 * uv.x - 0.468124 * uv.y,
                y + 1.8556   * uv.x
            ));
        }

        float4 PsMain(VsOut i) : SV_Target
        {
            float yRaw;
            float2 uvRaw;
            if (uMode < 0.5)
            {
                yRaw = (uPixelExact > 0.5) ? tY.Sample(sNearest, i.uv) : tY.Sample(sLinear, i.uv);
                uvRaw = tUvOrU.Sample(sLinear, i.uv);
            }
            else
            {
                yRaw = (uPixelExact > 0.5) ? tY.Sample(sNearest, i.uv) : tY.Sample(sLinear, i.uv);
                float u = tUvOrU.Sample(sLinear, i.uv).r;
                float v = tV.Sample(sLinear, i.uv);
                uvRaw = float2(u, v);
            }

            float3 rgb = YuvToRgb709(yRaw, uvRaw, uIsFullRange);

            // Subtle CAS-style sharpening when scaled non-1:1
            if (uPixelExact < 0.5)
            {
                float2 px = 1.0 / max(uTexSize, float2(1.0, 1.0));
                float yn = tY.Sample(sLinear, i.uv + float2(0.0, -px.y));
                float ys = tY.Sample(sLinear, i.uv + float2(0.0,  px.y));
                float yw = tY.Sample(sLinear, i.uv + float2(-px.x, 0.0));
                float ye = tY.Sample(sLinear, i.uv + float2( px.x, 0.0));
                float lumaDetail = (yRaw - 0.25 * (yn + ys + yw + ye)) * 0.24;
                rgb = saturate(rgb + lumaDetail);
            }

            if (uSt444Active > 0.5)
            {
                float mask = tSt444Mask.Sample(sNearest, i.uv);
                if (mask > 0.5)
                {
                    // Single-Pass BT.709 4:4:4 Fusion matching MetalVideoView.swift
                    float yFull = dot(rgb, float3(0.2126, 0.7152, 0.0722));
                    float2 cbcr444 = (tSt444CbCr.Sample(sNearest, i.uv) * 255.0 - 128.0) / 255.0;
                    rgb = saturate(float3(
                        yFull + 1.5748   * cbcr444.y,
                        yFull - 0.187324 * cbcr444.x - 0.468124 * cbcr444.y,
                        yFull + 1.8556   * cbcr444.x
                    ));
                }
            }

            return float4(rgb, 1.0);
        }
        """;

    [StructLayout(LayoutKind.Sequential, Pack = 16)]
    private struct RenderUniforms
    {
        public float ScaleX;
        public float ScaleY;
        public float TexW;
        public float TexH;
        public float Mode;
        public float IsFullRange;
        public float St444Active;
        public float PixelExact;
    }

    private readonly object _gpuLock = new();
    private ID3D11Device? _device;
    private ID3D11DeviceContext? _ctx;
    private ID3D11VertexShader? _vs;
    private ID3D11PixelShader? _ps;
    private ID3D11Buffer? _cbuf;
    private ID3D11RasterizerState? _rasterizerState;
    private ID3D11SamplerState? _linearSampler;
    private ID3D11SamplerState? _nearestSampler;

    // SwapChain (WinUI 3 SwapChainPanel) or Offscreen RT (--smoke headless)
    private IDXGISwapChain1? _swapChain;
    private ID3D11Texture2D? _offscreenRtTex;
    private ID3D11Texture2D? _stagingReadbackTex;
    private ID3D11RenderTargetView? _rtv;
    private int _rtWidth = 1280;
    private int _rtHeight = 720;
    private float _dpiScale = 1.0f;
    private bool _fillMode;

    // Zero-Copy D3D11VA NV12 single-slice texture + Y/UV SRVs
    private ID3D11Texture2D? _nv12Tex;
    private ID3D11ShaderResourceView? _nv12YSrv;
    private ID3D11ShaderResourceView? _nv12UvSrv;
    private int _nv12W;
    private int _nv12H;

    // YUV420P dynamic GPU textures (for libdav1d AV1 zero-sws_scale upload)
    private ID3D11Texture2D? _yTex;
    private ID3D11Texture2D? _uTex;
    private ID3D11Texture2D? _vTex;
    private ID3D11ShaderResourceView? _ySrv;
    private ID3D11ShaderResourceView? _uSrv;
    private ID3D11ShaderResourceView? _vSrv;
    private int _yuvW;
    private int _yuvH;

    // Persistent GPU VRAM ST-444 textures (CbCr R8G8_UNORM + Mask R8_UNORM + scroll scratch)
    private ID3D11Texture2D? _st444CbCrTex;
    private ID3D11Texture2D? _st444CbCrScratch;
    private ID3D11Texture2D? _st444MaskTex;
    private ID3D11Texture2D? _st444MaskScratch;
    private ID3D11ShaderResourceView? _st444CbCrSrv;
    private ID3D11ShaderResourceView? _st444MaskSrv;
    private ID3D11Texture2D? _dummyRgTex;
    private ID3D11ShaderResourceView? _dummyRgSrv;
    private ID3D11Texture2D? _dummyR8Tex;
    private ID3D11ShaderResourceView? _dummyR8Srv;
    private int _st444W;
    private int _st444H;
    private bool _st444HasOverlay;
    private bool _st444Enabled = true;

    private int _lastVideoW = 1280;
    private int _lastVideoH = 720;
    private bool _initialized;
    private bool _disposed;

    public bool IsInitialized => _initialized;
    public bool HasActiveSt444Overlay => _st444HasOverlay && _st444Enabled;
    public bool IsSwapChainAttached => _swapChain is not null;
    public nint SharedDeviceNativePtr => _device?.NativePointer ?? nint.Zero;
    public string AdapterName { get; private set; } = "uninitialized";
    public int VideoWidth => _lastVideoW;
    public int VideoHeight => _lastVideoH;

    public bool St444Enabled
    {
        get => _st444Enabled;
        set
        {
            lock (_gpuLock)
            {
                _st444Enabled = value;
                if (!value)
                {
                    _st444HasOverlay = false;
                }
            }
        }
    }

    public bool FillMode
    {
        get => _fillMode;
        set { lock (_gpuLock) { _fillMode = value; } }
    }

    public bool EnsureInitialized()
    {
        lock (_gpuLock)
        {
            if (_initialized)
            {
                return true;
            }
            if (_disposed)
            {
                return false;
            }

            try
            {
                var flags = DeviceCreationFlags.BgraSupport | DeviceCreationFlags.VideoSupport;
                FeatureLevel[] levels = [FeatureLevel.Level_11_1, FeatureLevel.Level_11_0];
                var hr = D3D11.D3D11CreateDevice(
                    null,
                    DriverType.Hardware,
                    flags,
                    levels,
                    out _device,
                    out _ctx);
                if (hr.Failure || _device is null || _ctx is null)
                {
                    // Fallback without VideoSupport flag (e.g. WARP software adapter on headless CI)
                    hr = D3D11.D3D11CreateDevice(
                        null,
                        DriverType.Hardware,
                        DeviceCreationFlags.BgraSupport,
                        levels,
                        out _device,
                        out _ctx);
                    if (hr.Failure || _device is null || _ctx is null)
                    {
                        hr = D3D11.D3D11CreateDevice(
                            null,
                            DriverType.Warp,
                            DeviceCreationFlags.BgraSupport,
                            levels,
                            out _device,
                            out _ctx);
                        if (hr.Failure || _device is null || _ctx is null)
                        {
                            return false;
                        }
                    }
                }

                // Enable D3D11 multithread lock so FFmpeg D3D11VA decode & WinUI SwapChain share safely
                using (var mt = _device.QueryInterfaceOrNull<ID3D11Multithread>())
                {
                    mt?.SetMultithreadProtected(true);
                }

                using (var dxgiDev = _device.QueryInterface<IDXGIDevice>())
                using (var adapter = dxgiDev.GetAdapter())
                {
                    AdapterName = adapter.Description.Description.Trim();
                }

                CompileShadersAndResources();
                _initialized = true;
                return true;
            }
            catch
            {
                return false;
            }
        }
    }

    private void CompileShadersAndResources()
    {
        var vsBlob = Compiler.Compile(HlslSource, "VsMain", "kagami.hlsl", "vs_5_0");
        var psBlob = Compiler.Compile(HlslSource, "PsMain", "kagami.hlsl", "ps_5_0");
        _vs = _device!.CreateVertexShader(vsBlob.Span);
        _ps = _device.CreatePixelShader(psBlob.Span);

        _cbuf = _device.CreateBuffer(new BufferDescription(
            (uint)Marshal.SizeOf<RenderUniforms>(),
            BindFlags.ConstantBuffer,
            ResourceUsage.Dynamic,
            CpuAccessFlags.Write));

        _rasterizerState = _device.CreateRasterizerState(new RasterizerDescription(CullMode.None, Vortice.Direct3D11.FillMode.Solid));

        _linearSampler = _device.CreateSamplerState(new SamplerDescription(
            Filter.MinMagMipLinear,
            TextureAddressMode.Clamp,
            TextureAddressMode.Clamp,
            TextureAddressMode.Clamp));
        _nearestSampler = _device.CreateSamplerState(new SamplerDescription(
            Filter.MinMagMipPoint,
            TextureAddressMode.Clamp,
            TextureAddressMode.Clamp,
            TextureAddressMode.Clamp));

        // 1x1 dummy textures so SRV slots are never null
        _dummyRgTex = _device.CreateTexture2D(new Texture2DDescription(
            Format.R8G8_UNorm, 1, 1, 1, 1, BindFlags.ShaderResource, ResourceUsage.Default));
        _dummyRgSrv = _device.CreateShaderResourceView(_dummyRgTex);

        _dummyR8Tex = _device.CreateTexture2D(new Texture2DDescription(
            Format.R8_UNorm, 1, 1, 1, 1, BindFlags.ShaderResource, ResourceUsage.Default));
        _dummyR8Srv = _device.CreateShaderResourceView(_dummyR8Tex);
    }

    /// <summary>
    /// Attaches a DirectComposition `FlipSequential` `IDXGISwapChain1` directly to a WinUI 3 `SwapChainPanel`.
    /// </summary>
    public bool AttachSwapChainPanel(nint swapChainPanelIUnknownPtr, int physWidth, int physHeight, float dpiScale)
    {
        if (swapChainPanelIUnknownPtr == nint.Zero || !EnsureInitialized())
        {
            return false;
        }

        lock (_gpuLock)
        {
            ReleaseRenderTarget();
            _swapChain?.Dispose();
            _swapChain = null;

            _rtWidth = Math.Max(64, physWidth);
            _rtHeight = Math.Max(64, physHeight);
            _dpiScale = Math.Clamp(dpiScale, 1.0f, 4.0f);

            using var dxgiDev = _device!.QueryInterface<IDXGIDevice>();
            using var adapter = dxgiDev.GetAdapter();
            using var factory2 = adapter.GetParent<IDXGIFactory2>();

            var desc = new SwapChainDescription1
            {
                Width = (uint)_rtWidth,
                Height = (uint)_rtHeight,
                Format = Format.B8G8R8A8_UNorm,
                Stereo = false,
                SampleDescription = new SampleDescription(1, 0),
                BufferUsage = Usage.RenderTargetOutput,
                BufferCount = 2,
                Scaling = Scaling.Stretch,
                SwapEffect = SwapEffect.FlipSequential,
                AlphaMode = AlphaMode.Ignore,
            };

            _swapChain = factory2.CreateSwapChainForComposition(_device, desc);
            ApplySwapChainInverseDpiScale(_dpiScale);
            BindSwapChainToPanelNative(swapChainPanelIUnknownPtr, _swapChain.NativePointer);
            CreateSwapChainRtv();
            return true;
        }
    }

    public void ResizeSwapChain(int physWidth, int physHeight, float dpiScale)
    {
        lock (_gpuLock)
        {
            if (_swapChain is null || _device is null)
            {
                return;
            }
            int w = Math.Max(64, physWidth);
            int h = Math.Max(64, physHeight);
            float dpi = Math.Clamp(dpiScale, 1.0f, 4.0f);
            if (w == _rtWidth && h == _rtHeight && Math.Abs(dpi - _dpiScale) < 0.01f)
            {
                return;
            }
            _rtWidth = w;
            _rtHeight = h;
            _dpiScale = dpi;

            _ctx?.UnsetRenderTargets();
            _rtv?.Dispose();
            _rtv = null;

            _swapChain.ResizeBuffers(2, (uint)_rtWidth, (uint)_rtHeight, Format.B8G8R8A8_UNorm, SwapChainFlags.None);
            ApplySwapChainInverseDpiScale(_dpiScale);
            CreateSwapChainRtv();
        }
    }

    public void DetachSwapChainPanel(nint swapChainPanelIUnknownPtr)
    {
        lock (_gpuLock)
        {
            if (swapChainPanelIUnknownPtr != nint.Zero)
            {
                try { BindSwapChainToPanelNative(swapChainPanelIUnknownPtr, nint.Zero); } catch { }
            }
            ReleaseRenderTarget();
            _swapChain?.Dispose();
            _swapChain = null;
        }
    }

    private void ApplySwapChainInverseDpiScale(float dpiScale)
    {
        using var sc2 = _swapChain?.QueryInterfaceOrNull<IDXGISwapChain2>();
        if (sc2 is not null)
        {
            float inv = 1.0f / Math.Max(dpiScale, 1.0f);
            sc2.MatrixTransform = new Matrix3x2(inv, 0, 0, inv, 0, 0);
        }
    }

    private static void BindSwapChainToPanelNative(nint panelUnknownPtr, nint swapChainPtr)
    {
        Guid iid = IidSwapChainPanelNative;
        int qiHr = Marshal.QueryInterface(panelUnknownPtr, ref iid, out nint nativePanelPtr);
        if (qiHr < 0 || nativePanelPtr == nint.Zero)
        {
            Marshal.ThrowExceptionForHR(qiHr);
        }
        try
        {
            // IUnknown (0:QI, 1:AddRef, 2:Release), ISwapChainPanelNative (3:SetSwapChain)
            nint* vtable = *(nint**)nativePanelPtr;
            var setSwapChain = (delegate* unmanaged[Stdcall]<nint, nint, int>)vtable[3];
            int hr = setSwapChain(nativePanelPtr, swapChainPtr);
            if (hr < 0)
            {
                Marshal.ThrowExceptionForHR(hr);
            }
        }
        finally
        {
            Marshal.Release(nativePanelPtr);
        }
    }

    private void CreateSwapChainRtv()
    {
        using var backBuffer = _swapChain!.GetBuffer<ID3D11Texture2D>(0);
        _rtv = _device!.CreateRenderTargetView(backBuffer);
    }

    private void EnsureOffscreenTarget(int width, int height)
    {
        if (_swapChain is not null)
        {
            return;
        }
        if (_offscreenRtTex is not null && _rtWidth == width && _rtHeight == height && _rtv is not null)
        {
            return;
        }
        ReleaseRenderTarget();
        _rtWidth = width;
        _rtHeight = height;
        _offscreenRtTex = _device!.CreateTexture2D(new Texture2DDescription(
            Format.B8G8R8A8_UNorm,
            (uint)width,
            (uint)height,
            1,
            1,
            BindFlags.RenderTarget | BindFlags.ShaderResource,
            ResourceUsage.Default));
        _rtv = _device.CreateRenderTargetView(_offscreenRtTex);
    }

    private void ReleaseRenderTarget()
    {
        _ctx?.UnsetRenderTargets();
        _rtv?.Dispose();
        _rtv = null;
        _offscreenRtTex?.Dispose();
        _offscreenRtTex = null;
        _stagingReadbackTex?.Dispose();
        _stagingReadbackTex = null;
    }

    /// <summary>
    /// Applies a decoded ST-444 chroma overlay directly in GPU VRAM (scroll via CopySubresourceRegion + dirty tiles).
    /// </summary>
    public void ApplySt444Overlay(St444OverlayFrame frame)
    {
        if (!EnsureInitialized())
        {
            return;
        }
        lock (_gpuLock)
        {
            if (!_st444Enabled || _device is null || _ctx is null)
            {
                return;
            }
            EnsureSt444Textures(frame.FullWidth, frame.FullHeight);

            if (frame.ResetMask)
            {
                byte[] zeros = new byte[frame.FullWidth * frame.FullHeight];
                fixed (byte* zp = zeros)
                {
                    _ctx.UpdateSubresource(_st444MaskTex!, 0, null, (nint)zp, (uint)frame.FullWidth, 0);
                }
            }

            // Scroll-Aware VRAM Blit (exact Windows D3D11 equivalent of macOS MTLBlitCommandEncoder)
            int dy = frame.ScrollDy;
            if (dy != 0 && Math.Abs(dy) < _st444H)
            {
                int copyH = _st444H - Math.Abs(dy);
                int srcY = dy > 0 ? dy : 0;
                int dstY = dy > 0 ? 0 : -dy;
                var srcBox = new Box(0, srcY, 0, _st444W, srcY + copyH, 1);

                _ctx.CopySubresourceRegion(_st444CbCrScratch!, 0, 0, (uint)dstY, 0, _st444CbCrTex!, 0, srcBox);
                _ctx.CopyResource(_st444CbCrTex!, _st444CbCrScratch!);

                _ctx.CopySubresourceRegion(_st444MaskScratch!, 0, 0, (uint)dstY, 0, _st444MaskTex!, 0, srcBox);
                _ctx.CopyResource(_st444MaskTex!, _st444MaskScratch!);
            }

            // Upload only dirty active tiles directly to GPU VRAM
            byte[] onesScratch = new byte[64 * 256];
            Array.Fill(onesScratch, (byte)255);
            fixed (byte* onesPtr = onesScratch)
            {
                foreach (var tile in frame.Tiles)
                {
                    if (tile.X + tile.Width > _st444W || tile.Y + tile.Height > _st444H)
                    {
                        continue;
                    }
                    var box = new Box(tile.X, tile.Y, 0, tile.X + tile.Width, tile.Y + tile.Height, 1);
                    fixed (byte* cbCrPtr = tile.CbCrBytes)
                    {
                        _ctx.UpdateSubresource(_st444CbCrTex!, 0, box, (nint)cbCrPtr, (uint)(tile.Width * 2), 0);
                    }
                    _ctx.UpdateSubresource(_st444MaskTex!, 0, box, (nint)onesPtr, (uint)tile.Width, 0);
                }
            }
            _st444HasOverlay = true;
        }
    }

    public void ClearSt444()
    {
        lock (_gpuLock)
        {
            _st444HasOverlay = false;
        }
    }

    private void EnsureSt444Textures(int width, int height)
    {
        if (_st444CbCrTex is not null && _st444W == width && _st444H == height)
        {
            return;
        }
        _st444CbCrSrv?.Dispose();
        _st444MaskSrv?.Dispose();
        _st444CbCrTex?.Dispose();
        _st444CbCrScratch?.Dispose();
        _st444MaskTex?.Dispose();
        _st444MaskScratch?.Dispose();

        _st444W = width;
        _st444H = height;

        var cbCrDesc = new Texture2DDescription(
            Format.R8G8_UNorm, (uint)width, (uint)height, 1, 1, BindFlags.ShaderResource, ResourceUsage.Default);
        _st444CbCrTex = _device!.CreateTexture2D(cbCrDesc);
        _st444CbCrScratch = _device.CreateTexture2D(cbCrDesc);
        _st444CbCrSrv = _device.CreateShaderResourceView(_st444CbCrTex);

        var maskDesc = new Texture2DDescription(
            Format.R8_UNorm, (uint)width, (uint)height, 1, 1, BindFlags.ShaderResource, ResourceUsage.Default);
        _st444MaskTex = _device.CreateTexture2D(maskDesc);
        _st444MaskScratch = _device.CreateTexture2D(maskDesc);
        _st444MaskSrv = _device.CreateShaderResourceView(_st444MaskTex);
        _st444HasOverlay = false;
    }

    /// <summary>
    /// ZERO-COPY GPU path for D3D11VA hardware-decoded H.264 / HEVC frames.
    /// Copies the decoded array slice VRAM->VRAM and runs single-pass HLSL BT.709 + ST-444 fusion.
    /// </summary>
    public bool PresentD3D11Nv12(nint ffmpegTexPtr, int arraySlice, int width, int height, bool isFullRange)
    {
        if (ffmpegTexPtr == nint.Zero || !EnsureInitialized())
        {
            return false;
        }
        lock (_gpuLock)
        {
            if (_disposed || _device is null || _ctx is null)
            {
                return false;
            }
            EnsureNv12Texture(width, height);
            EnsureOffscreenTarget(width, height);

            // Borrow FFmpeg's D3D11VA texture safely by adding a ref before wrapping
            Marshal.AddRef(ffmpegTexPtr);
            using (var srcTex = new ID3D11Texture2D(ffmpegTexPtr))
            {
                var srcBox = new Box(0, 0, 0, width, height, 1);
                _ctx.CopySubresourceRegion(_nv12Tex!, 0, 0, 0, 0, srcTex, (uint)arraySlice, srcBox);
            }

            _lastVideoW = width;
            _lastVideoH = height;
            DrawAndPresent(mode: 0f, isFullRange, _nv12YSrv!, _nv12UvSrv!, _dummyR8Srv!, width, height);
            return true;
        }
    }

    /// <summary>
    /// Direct GPU YUV420P upload path for `libdav1d` AV1 frames (zero CPU `sws_scale`, HLSL BT.709 + ST-444).
    /// </summary>
    public bool PresentYuv420p(
        byte* yPtr, int yStride,
        byte* uPtr, int uStride,
        byte* vPtr, int vStride,
        int width, int height, bool isFullRange)
    {
        if (yPtr is null || uPtr is null || vPtr is null || !EnsureInitialized())
        {
            return false;
        }
        lock (_gpuLock)
        {
            if (_disposed || _device is null || _ctx is null)
            {
                return false;
            }
            EnsureYuv420pTextures(width, height);
            EnsureOffscreenTarget(width, height);

            UploadPlane(_yTex!, yPtr, yStride, width, height);
            UploadPlane(_uTex!, uPtr, uStride, width / 2, height / 2);
            UploadPlane(_vTex!, vPtr, vStride, width / 2, height / 2);

            _lastVideoW = width;
            _lastVideoH = height;
            DrawAndPresent(mode: 1f, isFullRange, _ySrv!, _uSrv!, _vSrv!, width, height);
            return true;
        }
    }

    /// <summary>
    /// Direct GPU NV12 upload path when CPU fallback outputs NV12 frames.
    /// </summary>
    public bool PresentCpuNv12(
        byte* yPtr, int yStride,
        byte* uvPtr, int uvStride,
        int width, int height, bool isFullRange)
    {
        if (yPtr is null || uvPtr is null || !EnsureInitialized())
        {
            return false;
        }
        lock (_gpuLock)
        {
            if (_disposed || _device is null || _ctx is null)
            {
                return false;
            }
            EnsureYuv420pTextures(width, height);
            EnsureOffscreenTarget(width, height);

            // Upload Y into _yTex, and deinterleave/copy UV directly into dynamic _uTex/_vTex
            UploadPlane(_yTex!, yPtr, yStride, width, height);
            int cw = width / 2;
            int ch = height / 2;
            var mapU = _ctx.Map(_uTex!, 0, MapMode.WriteDiscard);
            var mapV = _ctx.Map(_vTex!, 0, MapMode.WriteDiscard);
            try
            {
                for (int r = 0; r < ch; r++)
                {
                    byte* src = uvPtr + r * uvStride;
                    byte* du = (byte*)mapU.DataPointer + r * mapU.RowPitch;
                    byte* dv = (byte*)mapV.DataPointer + r * mapV.RowPitch;
                    for (int c = 0; c < cw; c++)
                    {
                        du[c] = src[c * 2];
                        dv[c] = src[c * 2 + 1];
                    }
                }
            }
            finally
            {
                _ctx.Unmap(_uTex!, 0);
                _ctx.Unmap(_vTex!, 0);
            }

            _lastVideoW = width;
            _lastVideoH = height;
            DrawAndPresent(mode: 1f, isFullRange, _ySrv!, _uSrv!, _vSrv!, width, height);
            return true;
        }
    }

    private void UploadPlane(ID3D11Texture2D tex, byte* src, int srcStride, int width, int height)
    {
        var mapped = _ctx!.Map(tex, 0, MapMode.WriteDiscard);
        try
        {
            if (srcStride == mapped.RowPitch)
            {
                Buffer.MemoryCopy(src, (void*)mapped.DataPointer, (long)mapped.RowPitch * height, (long)srcStride * height);
            }
            else
            {
                for (int r = 0; r < height; r++)
                {
                    Buffer.MemoryCopy(src + r * srcStride, (byte*)mapped.DataPointer + r * mapped.RowPitch, width, width);
                }
            }
        }
        finally
        {
            _ctx.Unmap(tex, 0);
        }
    }

    private void EnsureNv12Texture(int width, int height)
    {
        if (_nv12Tex is not null && _nv12W == width && _nv12H == height)
        {
            return;
        }
        _nv12YSrv?.Dispose();
        _nv12UvSrv?.Dispose();
        _nv12Tex?.Dispose();

        _nv12W = width;
        _nv12H = height;

        _nv12Tex = _device!.CreateTexture2D(new Texture2DDescription(
            Format.NV12,
            (uint)width,
            (uint)height,
            1,
            1,
            BindFlags.ShaderResource,
            ResourceUsage.Default));

        _nv12YSrv = _device.CreateShaderResourceView(_nv12Tex, new ShaderResourceViewDescription(
            _nv12Tex, ShaderResourceViewDimension.Texture2D, Format.R8_UNorm, 0, 1));
        _nv12UvSrv = _device.CreateShaderResourceView(_nv12Tex, new ShaderResourceViewDescription(
            _nv12Tex, ShaderResourceViewDimension.Texture2D, Format.R8G8_UNorm, 0, 1));
    }

    private void EnsureYuv420pTextures(int width, int height)
    {
        if (_yTex is not null && _yuvW == width && _yuvH == height)
        {
            return;
        }
        _ySrv?.Dispose();
        _uSrv?.Dispose();
        _vSrv?.Dispose();
        _yTex?.Dispose();
        _uTex?.Dispose();
        _vTex?.Dispose();

        _yuvW = width;
        _yuvH = height;

        _yTex = _device!.CreateTexture2D(new Texture2DDescription(
            Format.R8_UNorm, (uint)width, (uint)height, 1, 1, BindFlags.ShaderResource, ResourceUsage.Dynamic, CpuAccessFlags.Write));
        _uTex = _device.CreateTexture2D(new Texture2DDescription(
            Format.R8_UNorm, (uint)(width / 2), (uint)(height / 2), 1, 1, BindFlags.ShaderResource, ResourceUsage.Dynamic, CpuAccessFlags.Write));
        _vTex = _device.CreateTexture2D(new Texture2DDescription(
            Format.R8_UNorm, (uint)(width / 2), (uint)(height / 2), 1, 1, BindFlags.ShaderResource, ResourceUsage.Dynamic, CpuAccessFlags.Write));

        _ySrv = _device.CreateShaderResourceView(_yTex);
        _uSrv = _device.CreateShaderResourceView(_uTex);
        _vSrv = _device.CreateShaderResourceView(_vTex);
    }

    private void DrawAndPresent(
        float mode,
        bool isFullRange,
        ID3D11ShaderResourceView srv0,
        ID3D11ShaderResourceView srv1,
        ID3D11ShaderResourceView srv2,
        int videoW,
        int videoH)
    {
        if (_rtv is null || _ctx is null)
        {
            return;
        }

        // Compute Aspect-Fit vs Aspect-Fill scale
        float videoAspect = (float)videoW / Math.Max(videoH, 1);
        float targetAspect = (float)_rtWidth / Math.Max(_rtHeight, 1);
        float sx = 1.0f;
        float sy = 1.0f;
        if (_fillMode)
        {
            if (videoAspect > targetAspect) sx = videoAspect / targetAspect;
            else sy = targetAspect / videoAspect;
        }
        else
        {
            if (videoAspect > targetAspect) sy = targetAspect / videoAspect;
            else sx = videoAspect / targetAspect;
        }

        bool st444Valid = _st444Enabled && _st444HasOverlay && _st444W == videoW && _st444H == videoH;
        bool pixelExact = (_rtWidth == videoW && _rtHeight == videoH);

        var mapped = _ctx.Map(_cbuf!, 0, MapMode.WriteDiscard);
        try
        {
            *(RenderUniforms*)mapped.DataPointer = new RenderUniforms
            {
                ScaleX = sx,
                ScaleY = sy,
                TexW = videoW,
                TexH = videoH,
                Mode = mode,
                IsFullRange = isFullRange ? 1f : 0f,
                St444Active = st444Valid ? 1f : 0f,
                PixelExact = pixelExact ? 1f : 0f,
            };
        }
        finally
        {
            _ctx.Unmap(_cbuf!, 0);
        }

        _ctx.OMSetRenderTargets(_rtv);
        _ctx.RSSetState(_rasterizerState);
        _ctx.RSSetViewport(new Viewport(0, 0, _rtWidth, _rtHeight));
        _ctx.ClearRenderTargetView(_rtv, new Color4(0.01f, 0.015f, 0.025f, 1.0f));

        _ctx.IASetPrimitiveTopology(PrimitiveTopology.TriangleStrip);
        _ctx.IASetInputLayout(null);
        _ctx.VSSetShader(_vs);
        _ctx.VSSetConstantBuffer(0, _cbuf);
        _ctx.PSSetShader(_ps);
        _ctx.PSSetConstantBuffer(0, _cbuf);
        _ctx.PSSetSamplers(0, [_linearSampler!, _nearestSampler!]);
        _ctx.PSSetShaderResources(0, [
            srv0,
            srv1,
            srv2,
            st444Valid ? _st444CbCrSrv! : _dummyRgSrv!,
            st444Valid ? _st444MaskSrv! : _dummyR8Srv!,
        ]);

        _ctx.Draw(4, 0);

        // Bind dummy SRVs cleanly so FFmpeg or subsequent UpdateSubresource calls have zero hazard warnings
        _ctx.PSSetShaderResources(0, [_dummyR8Srv!, _dummyRgSrv!, _dummyR8Srv!, _dummyRgSrv!, _dummyR8Srv!]);

        _swapChain?.Present(0, PresentFlags.None);
    }

    /// <summary>
    /// Computes normalized video coordinates inside a panel accounting for Aspect-Fit letterboxing.
    /// </summary>
    public (float Nx, float Ny) MapPanelPointToNormalized(double x, double y, double panelW, double panelH)
    {
        if (panelW <= 1 || panelH <= 1)
        {
            return (0f, 0f);
        }
        if (_fillMode)
        {
            return ((float)Math.Clamp(x / panelW, 0, 1), (float)Math.Clamp(y / panelH, 0, 1));
        }

        double videoAspect = (double)_lastVideoW / Math.Max(_lastVideoH, 1);
        double panelAspect = panelW / panelH;
        double drawW = panelW;
        double drawH = panelH;
        if (videoAspect > panelAspect)
        {
            drawH = panelW / videoAspect;
        }
        else
        {
            drawW = panelH * videoAspect;
        }
        double ox = (panelW - drawW) * 0.5;
        double oy = (panelH - drawH) * 0.5;
        return ((float)Math.Clamp((x - ox) / drawW, 0, 1), (float)Math.Clamp((y - oy) / drawH, 0, 1));
    }

    /// <summary>
    /// Headless `--smoke` pixel verifier: reads back the GPU HLSL render target strictly on demand
    /// (called only twice during smoke test, never during real 60/120fps streaming!).
    /// </summary>
    public bool TryProbeOffscreenPixels(out double nonBlackPct, out long checksum)
    {
        nonBlackPct = 0;
        checksum = 0;
        lock (_gpuLock)
        {
            if (_offscreenRtTex is null || _device is null || _ctx is null)
            {
                return false;
            }
            if (_stagingReadbackTex is null
                || _stagingReadbackTex.Description.Width != (uint)_rtWidth
                || _stagingReadbackTex.Description.Height != (uint)_rtHeight)
            {
                _stagingReadbackTex?.Dispose();
                _stagingReadbackTex = _device.CreateTexture2D(new Texture2DDescription(
                    Format.B8G8R8A8_UNorm,
                    (uint)_rtWidth,
                    (uint)_rtHeight,
                    1,
                    1,
                    BindFlags.None,
                    ResourceUsage.Staging,
                    CpuAccessFlags.Read));
            }

            _ctx.CopyResource(_stagingReadbackTex, _offscreenRtTex);
            var mapped = _ctx.Map(_stagingReadbackTex, 0, MapMode.Read);
            try
            {
                int nonBlack = 0;
                int sampled = 0;
                long csum = 0;
                for (int y = 0; y < _rtHeight; y += 4)
                {
                    byte* row = (byte*)mapped.DataPointer + y * mapped.RowPitch;
                    for (int x = 0; x < _rtWidth; x += 4)
                    {
                        byte b = row[x * 4];
                        byte g = row[x * 4 + 1];
                        byte r = row[x * 4 + 2];
                        if (Math.Max(r, Math.Max(g, b)) > 14)
                        {
                            nonBlack++;
                        }
                        csum = unchecked(csum + r + g * 3L + b * 7L);
                        sampled++;
                    }
                }
                nonBlackPct = sampled > 0 ? (nonBlack * 100.0 / sampled) : 0.0;
                checksum = csum;
                return true;
            }
            finally
            {
                _ctx.Unmap(_stagingReadbackTex, 0);
            }
        }
    }

    public void Dispose()
    {
        lock (_gpuLock)
        {
            if (_disposed)
            {
                return;
            }
            _disposed = true;
            ReleaseRenderTarget();
            _swapChain?.Dispose();
            _nv12YSrv?.Dispose();
            _nv12UvSrv?.Dispose();
            _nv12Tex?.Dispose();
            _ySrv?.Dispose();
            _uSrv?.Dispose();
            _vSrv?.Dispose();
            _yTex?.Dispose();
            _uTex?.Dispose();
            _vTex?.Dispose();
            _st444CbCrSrv?.Dispose();
            _st444MaskSrv?.Dispose();
            _st444CbCrTex?.Dispose();
            _st444CbCrScratch?.Dispose();
            _st444MaskTex?.Dispose();
            _st444MaskScratch?.Dispose();
            _dummyRgSrv?.Dispose();
            _dummyRgTex?.Dispose();
            _dummyR8Srv?.Dispose();
            _dummyR8Tex?.Dispose();
            _linearSampler?.Dispose();
            _nearestSampler?.Dispose();
            _rasterizerState?.Dispose();
            _cbuf?.Dispose();
            _vs?.Dispose();
            _ps?.Dispose();
            _ctx?.Dispose();
            _device?.Dispose();
        }
    }
}
