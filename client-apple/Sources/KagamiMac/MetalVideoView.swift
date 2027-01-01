// Copyright 2026 NolanHo
// SPDX-License-Identifier: Apache-2.0

import AppKit
import CoreVideo
import Darwin
import Metal
import MetalKit
import StreamCore
import SwiftUI

private let metalShaderSource = """
  #include <metal_stdlib>
  using namespace metal;

  struct VertexOut {
      float4 position [[position]];
      float2 texCoord;
  };

  struct Uniforms {
      float2 scale;
      float2 texSize;
      float2 uvOrigin;
      float2 uvSize;
      float pixelExact;
      float st444Active;
  };

  vertex VertexOut kagamiVertex(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
      const float2 pos[4] = {
          float2(-1.0, -1.0),
          float2( 1.0, -1.0),
          float2(-1.0,  1.0),
          float2( 1.0,  1.0),
      };
      const float2 uv[4] = {
          float2(0.0, 1.0),
          float2(1.0, 1.0),
          float2(0.0, 0.0),
          float2(1.0, 0.0),
      };
      VertexOut out;
      out.position = float4(pos[vid] * u.scale, 0.0, 1.0);
      out.texCoord = u.uvOrigin + uv[vid] * u.uvSize;
      return out;
  }

  fragment float4 kagamiFragment(
      VertexOut in [[stage_in]],
      texture2d<float> tex [[texture(0)]],
      texture2d<float> st444Chroma [[texture(1)]],
      texture2d<float> st444Mask [[texture(2)]],
      constant Uniforms &u [[buffer(0)]]
  ) {
      constexpr sampler sn(mag_filter::nearest, min_filter::nearest, address::clamp_to_edge);
      float3 baseRgb;
      if (u.pixelExact > 0.5) {
          // True 1:1 physical Retina alignment: zero bilinear softening!
          baseRgb = tex.sample(sn, in.texCoord).rgb;
      } else {
          // Subtle contrast-adaptive sharpening (CAS-style) over bilinear for crisp scaled text.
          constexpr sampler sl(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
          float2 px = 1.0 / max(u.texSize, float2(1.0, 1.0));
          float3 c = tex.sample(sl, in.texCoord).rgb;
          float3 n = tex.sample(sl, in.texCoord + float2(0.0, -px.y)).rgb;
          float3 s = tex.sample(sl, in.texCoord + float2(0.0,  px.y)).rgb;
          float3 w = tex.sample(sl, in.texCoord + float2(-px.x, 0.0)).rgb;
          float3 e = tex.sample(sl, in.texCoord + float2( px.x, 0.0)).rgb;
          float3 blur = 0.25 * (n + s + w + e);
          baseRgb = clamp(c + (c - blur) * 0.28, 0.0, 1.0);
      }

      if (u.st444Active > 0.5) {
          float mask = st444Mask.sample(sn, in.texCoord).r;
          if (mask > 0.5) {
              // Single-Pass BT.709 4:4:4 Fusion: full-res ROI Luma Y + full-res ST-444 (Cb, Cr)
              float y = dot(baseRgb, float3(0.2126, 0.7152, 0.0722));
              float2 cbcr = (st444Chroma.sample(sn, in.texCoord).rg * 255.0 - 128.0) / 255.0;
              float r = clamp(y + 1.5748 * cbcr.y, 0.0, 1.0);
              float g = clamp(y - 0.187324 * cbcr.x - 0.468124 * cbcr.y, 0.0, 1.0);
              float b = clamp(y + 1.8556 * cbcr.x, 0.0, 1.0);
              return float4(r, g, b, 1.0);
          }
      }
      return float4(baseRgb, 1.0);
  }
  """

private struct Uniforms {
  var scale: SIMD2<Float>
  var texSize: SIMD2<Float>
  var uvOrigin: SIMD2<Float>
  var uvSize: SIMD2<Float>
  var pixelExact: Float
  var st444Active: Float
}

private let machTimebaseInfo: mach_timebase_info_data_t = {
  var info = mach_timebase_info_data_t()
  mach_timebase_info(&info)
  return info
}()

private func machHostDeltaMs(from start: UInt64, to end: UInt64) -> Double {
  guard end >= start, machTimebaseInfo.denom > 0 else { return 0 }
  let nanos = Double(end - start) * Double(machTimebaseInfo.numer) / Double(machTimebaseInfo.denom)
  return nanos / 1_000_000.0
}

/// Zero-copy Metal video view supporting BOTH:
/// - Non-capturing absolute pointer mode (default, ideal for Visual Novels & Strategy games)
/// - Optional FPS relative pointer lock mode (⌘G, ideal for 3D FPS games like Left 4 Dead 2)
public final class KagamiMetalNSView: MTKView, MTKViewDelegate {
  private var commandQueue: MTLCommandQueue?
  private var pipelineState: MTLRenderPipelineState?
  private var textureCache: CVMetalTextureCache?
  private var st444ChromaTex: MTLTexture?
  private var st444MaskTex: MTLTexture?
  private var dummyRgTex: MTLTexture?
  private var dummyR8Tex: MTLTexture?
  private var st444TexDims: (Int, Int) = (0, 0)
  private var hasSt444Overlay: Bool = false

  private let frameLock = NSLock()
  private var latestPixelBuffer: CVPixelBuffer?
  private var videoWidth: CGFloat = 1280
  private var videoHeight: CGFloat = 720
  private var frameDirty: Bool = false
  private var lastFrameArrivalHostTime: UInt64 = 0
  private var pendingVSyncDraw: Bool = false
  private var displayLink: CVDisplayLink?
  private var currentDisplayId: CGDirectDisplayID = 0
  private var resizeDebounceWorkItem: DispatchWorkItem?
  private var lastSentResize: (Int, Int, Int) = (0, 0, 0)
  private var cursorCache: [UInt64: NSCursor] = [:]
  private var activeRemoteCursor: NSCursor = .arrow
  private var lastModifierFlags: NSEvent.ModifierFlags = []
  private var cursorHiddenForLock = false
  private var localCursorHidden = false
  private var isPointerInView = false

  public private(set) var diagUpdateCount: Int = 0
  public private(set) var diagDrawCount: Int = 0
  public private(set) var diagDrawableNilCount: Int = 0
  public private(set) var diagTexOkCount: Int = 0
  public private(set) var diagLastTexStatus: CVReturn = 0
  public var diagReadbackEnabled: Bool = false {
    didSet { self.framebufferOnly = !diagReadbackEnabled }
  }
  public private(set) var diagLastRenderedNonBlackPct: Double = 0
  public private(set) var diagLastRenderedLuma: Double = 0
  public var diagDumpRenderedPngPath: String?
  public static weak var activeViewForDiag: KagamiMetalNSView?

  public var fpsPointerLock: Bool = false {
    didSet {
      guard fpsPointerLock != oldValue else { return }
      applyPointerLock(fpsPointerLock)
      syncLocalCursorVisibility()
    }
  }
  public var fillScreenMode: Bool = false {
    didSet {
      guard fillScreenMode != oldValue else { return }
      forceRedraw()
    }
  }
  public var suppressLocalCursor: Bool = false {
    didSet {
      guard suppressLocalCursor != oldValue else { return }
      syncLocalCursorVisibility()
    }
  }
  public var isHoveringOverlayControls: Bool = false {
    didSet {
      guard isHoveringOverlayControls != oldValue else { return }
      syncLocalCursorVisibility()
    }
  }
  public var isDesktopSession: Bool = false
  /// Normalized atlas crop region for Rootless Multi-Window projection (full frame = 0..1).
  public var uvOrigin: SIMD2<Float> = SIMD2<Float>(0, 0)
  public var uvSize: SIMD2<Float> = SIMD2<Float>(1, 1)

  public var onInput: ((InputPacket) -> Void)?
  public var onToggleHud: (() -> Void)?
  public var onToggleLossless: (() -> Void)?
  public var onTogglePointerLock: (() -> Void)?
  public var onToggleFullScreen: (() -> Void)?
  public var onToggleFillMode: (() -> Void)?
  public var onRefreshRequested: (() -> Void)?
  public var onFullScreenChanged: ((Bool) -> Void)?
  public var onWindowResized: ((CGSize, CGFloat) -> Void)?
  public var onVSyncMetrics: ((Double, Double) -> Void)?

  private var windowObservers: [NSObjectProtocol] = []

  public init() {
    let dev = MTLCreateSystemDefaultDevice()
    super.init(frame: .zero, device: dev)
    self.colorPixelFormat = .bgra8Unorm
    self.clearColor = MTLClearColor(red: 0.05, green: 0.05, blue: 0.08, alpha: 1.0)
    self.framebufferOnly = true
    self.isPaused = true
    self.enableSetNeedsDisplay = true
    self.delegate = self

    if let dev {
      self.commandQueue = dev.makeCommandQueue()
      CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &textureCache)
      setupPipeline(device: dev)
      setupDummySt444Textures(device: dev)
    }
    // Double-buffering + displaySyncEnabled cuts 1 full frame of lag while staying tear-free
    if let metalLayer = self.layer as? CAMetalLayer {
      metalLayer.maximumDrawableCount = 2
      metalLayer.displaySyncEnabled = true
    }
    Self.activeViewForDiag = self
  }

  deinit {
    stopDisplayLink()
    resizeDebounceWorkItem?.cancel()
    for obs in windowObservers {
      NotificationCenter.default.removeObserver(obs)
    }
    if localCursorHidden {
      NSCursor.unhide()
      localCursorHidden = false
    }
    if cursorHiddenForLock {
      CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
      NSCursor.unhide()
      cursorHiddenForLock = false
    }
  }

  private func unhideLocalCursorIfNeeded() {
    if localCursorHidden {
      NSCursor.unhide()
      localCursorHidden = false
    }
  }

  private func syncLocalCursorVisibility() {
    let shouldHide =
      !fpsPointerLock
      && suppressLocalCursor
      && isPointerInView
      && !isHoveringOverlayControls
      && (window?.isKeyWindow ?? false)
    if shouldHide && !localCursorHidden {
      NSCursor.hide()
      localCursorHidden = true
    } else if !shouldHide && localCursorHidden {
      NSCursor.unhide()
      localCursorHidden = false
    }
  }

  @available(*, unavailable)
  required init(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private func applyPointerLock(_ locked: Bool) {
    if locked {
      // Center cursor inside THIS window using Primary Screen height for Cocoa -> Quartz Y flip!
      // (Using `win.screen.frame.maxY` on a secondary/external monitor warps to the wrong display
      // so the next click hits another app and immediately kicks the user out of the game!)
      if let win = self.window, let primaryH = NSScreen.screens.first?.frame.height {
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        win.acceptsMouseMovedEvents = true
        win.makeFirstResponder(self)
        let winRect = win.convertToScreen(self.convert(self.bounds, to: nil))
        let centerCocoa = CGPoint(x: winRect.midX, y: winRect.midY)
        let cgPoint = CGPoint(x: centerCocoa.x, y: primaryH - centerCocoa.y)
        CGWarpMouseCursorPosition(cgPoint)
      }
      CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
      if !cursorHiddenForLock {
        NSCursor.hide()
        cursorHiddenForLock = true
      }
    } else {
      CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
      if cursorHiddenForLock {
        NSCursor.unhide()
        cursorHiddenForLock = false
      }
    }
  }

  private func setupPipeline(device: MTLDevice) {
    do {
      let library = try device.makeLibrary(source: metalShaderSource, options: nil)
      let desc = MTLRenderPipelineDescriptor()
      desc.vertexFunction = library.makeFunction(name: "kagamiVertex")
      desc.fragmentFunction = library.makeFunction(name: "kagamiFragment")
      desc.colorAttachments[0].pixelFormat = self.colorPixelFormat
      self.pipelineState = try device.makeRenderPipelineState(descriptor: desc)
    } catch {
      NSLog("Kagami Metal pipeline setup failed: \(error)")
    }
  }

  public var hasPixelBuffer: Bool {
    frameLock.lock()
    defer { frameLock.unlock() }
    return latestPixelBuffer != nil
  }

  private func setupDummySt444Textures(device: MTLDevice) {
    let rgDesc = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rg8Unorm, width: 1, height: 1, mipmapped: false
    )
    rgDesc.usage = .shaderRead
    if let rg = device.makeTexture(descriptor: rgDesc) {
      let neutral: [UInt8] = [128, 128]
      rg.replace(
        region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: neutral, bytesPerRow: 2
      )
      self.dummyRgTex = rg
    }
    let r8Desc = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .r8Unorm, width: 1, height: 1, mipmapped: false
    )
    r8Desc.usage = .shaderRead
    if let r8 = device.makeTexture(descriptor: r8Desc) {
      let zero: [UInt8] = [0]
      r8.replace(
        region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: zero, bytesPerRow: 1
      )
      self.dummyR8Tex = r8
    }
  }

  /// Uploads only the changed ST-444 `64×64` `(Cb, Cr)` chroma tiles into Metal GPU textures
  /// for single-pass BT.709 4:4:4 fusion with zero CPU framebuffer copying.
  public func applySt444Overlay(_ frame: St444OverlayFrame) {
    guard let dev = self.device, frame.fullWidth > 0, frame.fullHeight > 0 else { return }
    let cols = (frame.fullWidth + 63) / 64
    let rows = (frame.fullHeight + 63) / 64

    frameLock.lock()
    defer { frameLock.unlock() }

    if st444ChromaTex == nil || st444TexDims != (frame.fullWidth, frame.fullHeight) {
      let cDesc = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rg8Unorm, width: frame.fullWidth, height: frame.fullHeight, mipmapped: false
      )
      cDesc.usage = .shaderRead
      st444ChromaTex = dev.makeTexture(descriptor: cDesc)

      let mDesc = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .r8Unorm, width: max(cols, 1), height: max(rows, 1), mipmapped: false
      )
      mDesc.usage = .shaderRead
      st444MaskTex = dev.makeTexture(descriptor: mDesc)
      st444TexDims = (frame.fullWidth, frame.fullHeight)
      if let mTex = st444MaskTex {
        let zeros = [UInt8](repeating: 0, count: max(cols, 1) * max(rows, 1))
        mTex.replace(
          region: MTLRegionMake2D(0, 0, max(cols, 1), max(rows, 1)),
          mipmapLevel: 0,
          withBytes: zeros,
          bytesPerRow: max(cols, 1)
        )
      }
    } else if frame.resetMask, let mTex = st444MaskTex {
      let zeros = [UInt8](repeating: 0, count: max(cols, 1) * max(rows, 1))
      mTex.replace(
        region: MTLRegionMake2D(0, 0, max(cols, 1), max(rows, 1)),
        mipmapLevel: 0,
        withBytes: zeros,
        bytesPerRow: max(cols, 1)
      )
    }

    guard let chromaTex = st444ChromaTex, let maskTex = st444MaskTex else { return }

    // Scroll-Aware GPU Chroma Reuse: shift existing chroma texture vertically on GPU when
    // host detects uniform scrolling, avoiding 90%+ redundant chroma traffic!
    if frame.scrollDy != 0, abs(frame.scrollDy) < frame.fullHeight,
      let queue = commandQueue,
      let cmd = queue.makeCommandBuffer(),
      let blit = cmd.makeBlitCommandEncoder()
    {
      let dy = frame.scrollDy
      let copyH = frame.fullHeight - abs(dy)
      let srcY = dy > 0 ? dy : 0
      let dstY = dy > 0 ? 0 : -dy
      let tmpDesc = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rg8Unorm, width: frame.fullWidth, height: copyH, mipmapped: false
      )
      tmpDesc.storageMode = .private
      if let tmp = dev.makeTexture(descriptor: tmpDesc) {
        blit.copy(
          from: chromaTex,
          sourceSlice: 0,
          sourceLevel: 0,
          sourceOrigin: MTLOrigin(x: 0, y: srcY, z: 0),
          sourceSize: MTLSize(width: frame.fullWidth, height: copyH, depth: 1),
          to: tmp,
          destinationSlice: 0,
          destinationLevel: 0,
          destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        blit.copy(
          from: tmp,
          sourceSlice: 0,
          sourceLevel: 0,
          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
          sourceSize: MTLSize(width: frame.fullWidth, height: copyH, depth: 1),
          to: chromaTex,
          destinationSlice: 0,
          destinationLevel: 0,
          destinationOrigin: MTLOrigin(x: 0, y: dstY, z: 0)
        )
      }
      blit.endEncoding()
      cmd.commit()
      cmd.waitUntilCompleted()
    }

    let onByte: [UInt8] = [255]
    for tile in frame.tiles {
      guard tile.x + tile.width <= frame.fullWidth,
        tile.y + tile.height <= frame.fullHeight
      else {
        continue
      }
      tile.cbCrBytes.withUnsafeBytes { ptr in
        if let base = ptr.baseAddress {
          chromaTex.replace(
            region: MTLRegionMake2D(tile.x, tile.y, tile.width, tile.height),
            mipmapLevel: 0,
            withBytes: base,
            bytesPerRow: tile.width * 2
          )
        }
      }
      let tx = tile.x / 64
      let ty0 = tile.y / 64
      let ty1 = (tile.y + max(tile.height, 1) - 1) / 64
      if tx < cols {
        for ty in ty0...min(ty1, rows - 1) {
          maskTex.replace(
            region: MTLRegionMake2D(tx, ty, 1, 1),
            mipmapLevel: 0,
            withBytes: onByte,
            bytesPerRow: 1
          )
        }
      }
    }
    hasSt444Overlay = true
    frameDirty = true
  }

  public func clearPixelBuffer() {
    frameLock.lock()
    latestPixelBuffer = nil
    hasSt444Overlay = false
    frameLock.unlock()

    DispatchQueue.main.async { [weak self] in
      self?.needsDisplay = true
    }
  }

  public func forceRedraw() {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.needsDisplay = true
      if self.bounds.width > 0 && self.bounds.height > 0 {
        self.draw()
      }
    }
  }

  private func startOrUpdateDisplayLink() {
    let screenId: CGDirectDisplayID = {
      if let num = window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
        as? NSNumber
      {
        return CGDirectDisplayID(num.uint32Value)
      }
      return CGMainDisplayID()
    }()

    if let existing = displayLink {
      if screenId != currentDisplayId {
        CVDisplayLinkSetCurrentCGDisplay(existing, screenId)
        currentDisplayId = screenId
      }
      if !CVDisplayLinkIsRunning(existing) {
        CVDisplayLinkStart(existing)
      }
      return
    }

    var link: CVDisplayLink?
    guard CVDisplayLinkCreateWithCGDisplay(screenId, &link) == kCVReturnSuccess,
      let link
    else {
      return
    }
    currentDisplayId = screenId
    let unmanagedSelf = Unmanaged.passUnretained(self).toOpaque()
    CVDisplayLinkSetOutputCallback(
      link,
      { _, _, inOutputTime, _, _, userInfo -> CVReturn in
        guard let userInfo else { return kCVReturnSuccess }
        let view = Unmanaged<KagamiMetalNSView>.fromOpaque(userInfo).takeUnretainedValue()
        view.handleDisplayLinkTick(outputTime: inOutputTime.pointee)
        return kCVReturnSuccess
      },
      unmanagedSelf
    )
    CVDisplayLinkStart(link)
    self.displayLink = link
  }

  private func stopDisplayLink() {
    if let link = displayLink {
      CVDisplayLinkStop(link)
      displayLink = nil
    }
  }

  private func handleDisplayLinkTick(outputTime: CVTimeStamp) {
    frameLock.lock()
    let dirty = frameDirty
    let arrival = lastFrameArrivalHostTime
    let alreadyQueued = pendingVSyncDraw
    if dirty && !alreadyQueued {
      frameDirty = false
      pendingVSyncDraw = true
    }
    frameLock.unlock()

    guard dirty && !alreadyQueued else { return }

    let period = max(outputTime.videoRefreshPeriod, 1)
    let displayHz = Double(outputTime.videoTimeScale) / Double(period)
    let waitMs =
      arrival > 0 ? min(33.0, max(0.0, machHostDeltaMs(from: arrival, to: outputTime.hostTime))) : 0
    onVSyncMetrics?(waitMs, displayHz)

    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.frameLock.lock()
      self.pendingVSyncDraw = false
      self.frameLock.unlock()
      if self.window != nil && self.bounds.width > 0 && self.bounds.height > 0 {
        self.draw()
      }
    }
  }

  /// Applies a zero-latency remote cursor shape (`NSCursor`) cached by hash so the macOS
  /// hardware cursor reflects I-beam, hand, resize arrows, or custom app pointers instantly.
  public func applyRemoteCursorShape(_ msg: CursorShapeMessage) {
    if !msg.visible {
      return
    }
    if let cached = cursorCache[msg.hash] {
      activeRemoteCursor = cached
      if isPointerInView && !fpsPointerLock && !localCursorHidden {
        cached.set()
      }
      return
    }
    var resolved: NSCursor?
    if !msg.rgbaBase64.isEmpty, let rgba = Data(base64Encoded: msg.rgbaBase64),
      msg.width > 0, msg.height > 0,
      rgba.count >= Int(msg.width) * Int(msg.height) * 4
    {
      let w = Int(msg.width)
      let h = Int(msg.height)
      if let prov = CGDataProvider(data: rgba as CFData),
        let cg = CGImage(
          width: w,
          height: h,
          bitsPerComponent: 8,
          bitsPerPixel: 32,
          bytesPerRow: w * 4,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGBitmapInfo(
            rawValue: CGBitmapInfo.byteOrder32Big.rawValue
              | CGImageAlphaInfo.premultipliedLast.rawValue),
          provider: prov,
          decode: nil,
          shouldInterpolate: true,
          intent: .defaultIntent
        )
      {
        let scale = window?.backingScaleFactor ?? 2.0
        let img = NSImage(
          cgImage: cg,
          size: NSSize(width: CGFloat(w) / scale, height: CGFloat(h) / scale)
        )
        let hot = NSPoint(
          x: CGFloat(msg.hotspotX) / scale,
          y: CGFloat(msg.hotspotY) / scale
        )
        resolved = NSCursor(image: img, hotSpot: hot)
      }
    }
    if resolved == nil {
      switch msg.named.lowercased() {
      case "text", "ibeam", "xterm": resolved = .iBeam
      case "pointer", "hand", "hand2": resolved = .pointingHand
      case "crosshair": resolved = .crosshair
      case "grab", "openhand": resolved = .openHand
      case "grabbing", "closedhand": resolved = .closedHand
      case "ew-resize", "col-resize": resolved = .resizeLeftRight
      case "ns-resize", "row-resize": resolved = .resizeUpDown
      default: resolved = .arrow
      }
    }
    if let cursor = resolved {
      if cursorCache.count > 64 {
        cursorCache.removeAll(keepingCapacity: true)
      }
      cursorCache[msg.hash] = cursor
      activeRemoteCursor = cursor
      if isPointerInView && !fpsPointerLock && !localCursorHidden {
        cursor.set()
      }
    }
  }

  public func updatePixelBuffer(_ pb: CVPixelBuffer) {
    let arrival = mach_absolute_time()
    frameLock.lock()
    latestPixelBuffer = pb
    videoWidth = CGFloat(CVPixelBufferGetWidth(pb))
    videoHeight = CGFloat(CVPixelBufferGetHeight(pb))
    diagUpdateCount += 1
    frameDirty = true
    lastFrameArrivalHostTime = arrival
    let hasLink = (displayLink != nil)
    frameLock.unlock()

    // When a CVDisplayLink is active on a live screen, let the VSync callback pace draw()
    // cleanly at 120Hz/60Hz ProMotion cadence; otherwise draw immediately (e.g. headless verify).
    if !hasLink {
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        if self.window != nil && self.bounds.width > 0 && self.bounds.height > 0 {
          self.draw()
        } else {
          self.needsDisplay = true
        }
      }
    }
  }

  private func ensureFullScreenCapable(_ win: NSWindow) {
    win.styleMask.insert(.resizable)
    win.maxSize = NSSize(
      width: CGFloat.greatestFiniteMagnitude,
      height: CGFloat.greatestFiniteMagnitude
    )
    var behavior = win.collectionBehavior
    let needsFix =
      behavior.contains(.fullScreenNone)
      || behavior.contains(.fullScreenAuxiliary)
      || !behavior.contains(.fullScreenPrimary)
    if needsFix {
      behavior.remove(.fullScreenNone)
      behavior.remove(.fullScreenAuxiliary)
      behavior.insert(.fullScreenPrimary)
      win.collectionBehavior = behavior
    }
    win.standardWindowButton(.zoomButton)?.isEnabled = true
  }

  public override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    for obs in windowObservers {
      NotificationCenter.default.removeObserver(obs)
    }
    windowObservers.removeAll()

    if let win = window {
      ensureFullScreenCapable(win)
      // Re-apply after SwiftUI's NSHostingWindow finishes its initial scene setup.
      DispatchQueue.main.async { [weak self, weak win] in
        guard let self, let win else { return }
        self.ensureFullScreenCapable(win)
        KagamiDiagLog.write(
          "PlayerWindowReady styleMask=\(win.styleMask.rawValue) collectionBehavior=\(win.collectionBehavior.rawValue) zoomEnabled=\(win.standardWindowButton(.zoomButton)?.isEnabled ?? false)"
        )
      }
      win.acceptsMouseMovedEvents = true
      win.makeFirstResponder(self)
      let nc = NotificationCenter.default
      let names: [Notification.Name] = [
        NSWindow.didEnterFullScreenNotification,
        NSWindow.didExitFullScreenNotification,
        NSWindow.didBecomeKeyNotification,
        NSWindow.didResignKeyNotification,
        NSWindow.didResizeNotification,
        NSWindow.didEndLiveResizeNotification,
        NSWindow.didChangeScreenNotification,
        NSWindow.didChangeBackingPropertiesNotification,
      ]
      for name in names {
        let obs = nc.addObserver(forName: name, object: win, queue: .main) {
          [weak self, weak win] n in
          guard let self else { return }
          if let win {
            self.ensureFullScreenCapable(win)
            if n.name == NSWindow.didEnterFullScreenNotification
              || n.name == NSWindow.didExitFullScreenNotification
            {
              self.onFullScreenChanged?(win.styleMask.contains(.fullScreen))
            }
          }
          self.startOrUpdateDisplayLink()
          self.syncLocalCursorVisibility()
          self.forceRedraw()
          self.scheduleRetinaResizeReport()
        }
        windowObservers.append(obs)
      }
      let appResign = nc.addObserver(
        forName: NSApplication.didResignActiveNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        self?.unhideLocalCursorIfNeeded()
      }
      windowObservers.append(appResign)
      startOrUpdateDisplayLink()
      onFullScreenChanged?(win.styleMask.contains(.fullScreen))
      forceRedraw()
      scheduleRetinaResizeReport()
    } else {
      stopDisplayLink()
      unhideLocalCursorIfNeeded()
    }
  }

  private func scheduleRetinaResizeReport() {
    resizeDebounceWorkItem?.cancel()
    let item = DispatchWorkItem { [weak self] in
      guard let self, let win = self.window else { return }
      let scale = max(win.backingScaleFactor, 1.0)
      let physSize = CGSize(
        width: self.bounds.width * scale,
        height: self.bounds.height * scale
      )
      guard physSize.width >= 640, physSize.height >= 400 else { return }
      let key = (
        Int(physSize.width.rounded()), Int(physSize.height.rounded()), Int((scale * 100).rounded())
      )
      guard key != self.lastSentResize else { return }
      self.lastSentResize = key
      self.onWindowResized?(physSize, scale)
    }
    resizeDebounceWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.32, execute: item)
  }

  public override func layout() {
    super.layout()
    if hasPixelBuffer {
      needsDisplay = true
    }
  }

  // MARK: - MTKViewDelegate

  public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
    if hasPixelBuffer {
      needsDisplay = true
    }
  }

  public func draw(in view: MTKView) {
    diagDrawCount += 1
    guard let drawable = view.currentDrawable,
      let rpd = view.currentRenderPassDescriptor,
      let cmdBuf = commandQueue?.makeCommandBuffer(),
      let pipelineState
    else {
      diagDrawableNilCount += 1
      return
    }

    frameLock.lock()
    let pb = latestPixelBuffer
    let vw = videoWidth
    let vh = videoHeight
    let useSt444 =
      hasSt444Overlay && st444TexDims == (Int(vw), Int(vh))
      && st444ChromaTex != nil && st444MaskTex != nil
    let chromaTex = useSt444 ? st444ChromaTex : dummyRgTex
    let maskTex = useSt444 ? st444MaskTex : dummyR8Tex
    frameLock.unlock()

    guard let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else { return }

    if let pb, let cache = textureCache {
      let width = CVPixelBufferGetWidth(pb)
      let height = CVPixelBufferGetHeight(pb)
      var cvTex: CVMetalTexture?
      let st = CVMetalTextureCacheCreateTextureFromImage(
        kCFAllocatorDefault,
        cache,
        pb,
        nil,
        .bgra8Unorm,
        width,
        height,
        0,
        &cvTex
      )
      diagLastTexStatus = st
      if st == kCVReturnSuccess, let cvTex, let metalTex = CVMetalTextureGetTexture(cvTex) {
        diagTexOkCount += 1
        let viewW = max(Float(view.drawableSize.width), 1)
        let viewH = max(Float(view.drawableSize.height), 1)
        let videoAspect = Float(vw / max(vh, 1))
        let viewAspect = viewW / viewH
        var scale = SIMD2<Float>(1, 1)
        if !fillScreenMode {
          if viewAspect > videoAspect {
            scale.x = videoAspect / viewAspect
          } else {
            scale.y = viewAspect / videoAspect
          }
        }
        let isExact =
          abs(viewW - Float(vw) * uvSize.x) <= 1.5 && abs(viewH - Float(vh) * uvSize.y) <= 1.5
        var uniforms = Uniforms(
          scale: scale,
          texSize: SIMD2<Float>(Float(max(vw, 1)), Float(max(vh, 1))),
          uvOrigin: uvOrigin,
          uvSize: uvSize,
          pixelExact: isExact ? 1.0 : 0.0,
          st444Active: useSt444 ? 1.0 : 0.0
        )

        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(metalTex, index: 0)
        encoder.setFragmentTexture(chromaTex, index: 1)
        encoder.setFragmentTexture(maskTex, index: 2)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
      }
    }

    encoder.endEncoding()
    cmdBuf.present(drawable)
    cmdBuf.commit()

    if diagDrawCount == 1 {
      KagamiDiagLog.write(
        "FirstMetalDraw texOk=\(diagTexOkCount) texSt=\(diagLastTexStatus) bounds=\(Int(bounds.width))x\(Int(bounds.height)) drw=\(Int(drawableSize.width))x\(Int(drawableSize.height))"
      )
    }

    if diagReadbackEnabled && diagTexOkCount > 0 && (diagDrawCount <= 3 || diagDrawCount % 15 == 0)
    {
      cmdBuf.waitUntilCompleted()
      let tex = drawable.texture
      let tw = tex.width
      let th = tex.height
      if tw > 0 && th > 0 {
        let bpr = tw * 4
        var buf = [UInt8](repeating: 0, count: bpr * th)
        tex.getBytes(&buf, bytesPerRow: bpr, from: MTLRegionMake2D(0, 0, tw, th), mipmapLevel: 0)
        var sampled = 0
        var nonBlack = 0
        var lumaSum: Double = 0
        var y = 0
        while y < th {
          let rowOff = y * bpr
          var x = 0
          while x < tw {
            let off = rowOff + x * 4
            let b = buf[off]
            let g = buf[off + 1]
            let r = buf[off + 2]
            if max(r, max(g, b)) > 14 { nonBlack += 1 }
            lumaSum += 0.299 * Double(r) + 0.587 * Double(g) + 0.114 * Double(b)
            sampled += 1
            x += 16
          }
          y += 16
        }
        if sampled > 0 {
          diagLastRenderedNonBlackPct = Double(nonBlack) * 100.0 / Double(sampled)
          diagLastRenderedLuma = lumaSum / Double(sampled)
        }
        if let dumpPath = diagDumpRenderedPngPath, diagLastRenderedNonBlackPct >= 1.0 {
          let data = Data(buf)
          if let prov = CGDataProvider(data: data as CFData),
            let cg = CGImage(
              width: tw,
              height: th,
              bitsPerComponent: 8,
              bitsPerPixel: 32,
              bytesPerRow: bpr,
              space: CGColorSpaceCreateDeviceRGB(),
              bitmapInfo: CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder32Little.rawValue
                  | CGImageAlphaInfo.noneSkipFirst.rawValue),
              provider: prov,
              decode: nil,
              shouldInterpolate: false,
              intent: .defaultIntent
            )
          {
            let rep = NSBitmapImageRep(cgImage: cg)
            if let png = rep.representation(using: .png, properties: [:]) {
              try? png.write(to: URL(fileURLWithPath: dumpPath))
            }
          }
        }
      }
    }

    if let cache = textureCache {
      CVMetalTextureCacheFlush(cache, 0)
    }
  }

  // MARK: - Pointer & Keyboard Input

  public override var acceptsFirstResponder: Bool { true }
  public override var mouseDownCanMoveWindow: Bool { false }
  public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  public override func updateTrackingAreas() {
    super.updateTrackingAreas()
    for area in trackingAreas {
      removeTrackingArea(area)
    }
    let area = NSTrackingArea(
      rect: bounds,
      options: [
        .mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect,
        .enabledDuringMouseDrag,
      ],
      owner: self,
      userInfo: nil
    )
    addTrackingArea(area)
  }

  public override func mouseEntered(with event: NSEvent) {
    isPointerInView = true
    syncLocalCursorVisibility()
  }

  public override func mouseExited(with event: NSEvent) {
    isPointerInView = false
    unhideLocalCursorIfNeeded()
  }

  private func normalizedPoint(for event: NSEvent) -> (Float, Float)? {
    let pt = convert(event.locationInWindow, from: nil)
    let bw = max(bounds.width, 1)
    let bh = max(bounds.height, 1)

    frameLock.lock()
    let vw = max(videoWidth, 1)
    let vh = max(videoHeight, 1)
    frameLock.unlock()

    let videoAspect = vw / vh
    let viewAspect = bw / bh
    let contentRect: CGRect
    if fillScreenMode {
      contentRect = CGRect(x: 0, y: 0, width: bw, height: bh)
    } else if viewAspect > videoAspect {
      let drawW = bh * videoAspect
      contentRect = CGRect(x: (bw - drawW) * 0.5, y: 0, width: drawW, height: bh)
    } else {
      let drawH = bw / videoAspect
      contentRect = CGRect(x: 0, y: (bh - drawH) * 0.5, width: bw, height: drawH)
    }

    guard contentRect.width > 0, contentRect.height > 0 else { return nil }
    let nx = Float((pt.x - contentRect.minX) / contentRect.width)
    let ny = Float(1.0 - (pt.y - contentRect.minY) / contentRect.height)
    guard nx >= 0 && nx <= 1 && ny >= 0 && ny <= 1 else { return nil }
    return (nx, ny)
  }

  private func sendPointerMotion(_ event: NSEvent) {
    if fpsPointerLock {
      let dx = Float(event.deltaX)
      let dy = Float(event.deltaY)
      if dx != 0 || dy != 0 {
        onInput?(.mouseMoveRelative(dx: dx, dy: dy))
      }
    } else if let (x, y) = normalizedPoint(for: event) {
      onInput?(.mouseMove(xNorm: x, yNorm: y))
    }
  }

  private func sendButton(_ button: UInt8, pressed: Bool, event: NSEvent) {
    if fpsPointerLock {
      onInput?(.mouseButton(button: button, pressed: pressed, xNorm: -1, yNorm: -1))
    } else if let (x, y) = normalizedPoint(for: event) {
      onInput?(.mouseButton(button: button, pressed: pressed, xNorm: x, yNorm: y))
    } else if !pressed {
      // Never drop mouseUp if the user released slightly outside the letterboxed rect
      onInput?(.mouseButton(button: button, pressed: false, xNorm: -1, yNorm: -1))
    }
  }

  public override func mouseMoved(with event: NSEvent) { sendPointerMotion(event) }
  public override func mouseDragged(with event: NSEvent) { sendPointerMotion(event) }
  public override func rightMouseDragged(with event: NSEvent) { sendPointerMotion(event) }
  public override func otherMouseDragged(with event: NSEvent) { sendPointerMotion(event) }

  public override func mouseDown(with event: NSEvent) {
    window?.makeFirstResponder(self)
    sendButton(1, pressed: true, event: event)
  }
  public override func mouseUp(with event: NSEvent) { sendButton(1, pressed: false, event: event) }
  public override func rightMouseDown(with event: NSEvent) {
    sendButton(2, pressed: true, event: event)
  }
  public override func rightMouseUp(with event: NSEvent) {
    sendButton(2, pressed: false, event: event)
  }
  public override func otherMouseDown(with event: NSEvent) {
    sendButton(3, pressed: true, event: event)
  }
  public override func otherMouseUp(with event: NSEvent) {
    sendButton(3, pressed: false, event: event)
  }

  public override func scrollWheel(with event: NSEvent) {
    // Distinguish MacBook smooth pixel trackpad vs discrete mouse wheel notches for native RDP feel.
    let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1.15 : 18.0
    let dx = Float(-event.scrollingDeltaX * scale)
    let dy = Float(-event.scrollingDeltaY * scale)
    if dx != 0 || dy != 0 {
      onInput?(.mouseScroll(dx: dx, dy: dy))
    }
  }

  public override func keyDown(with event: NSEvent) {
    let flags = event.modifierFlags
    if flags.contains(.command) {
      let ch = event.charactersIgnoringModifiers?.lowercased()
      if flags.contains(.control) {
        switch ch {
        case "f":
          onToggleFullScreen?()
          return
        case "g":
          onTogglePointerLock?()
          return
        case "i":
          onToggleHud?()
          return
        default:
          break
        }
      }
      if flags.contains(.option), ch == "r" {
        onRefreshRequested?()
        return
      }
      if ch == "0" {
        onToggleFillMode?()
        return
      }

      // When FPS pointer lock is active, always let Cmd+I / Cmd+G work directly regardless of
      // desktop vs game mode so players can toggle the telemetry HUD independently of pointer lock!
      if fpsPointerLock {
        switch ch {
        case "i":
          onToggleHud?()
          return
        case "g":
          onTogglePointerLock?()
          return
        case "l":
          onToggleLossless?()
          return
        case "f":
          onToggleFullScreen?()
          return
        default:
          break
        }
      }

      // In desktop modes, map common macOS Cmd+<key> editing/browser shortcuts directly to Linux
      // Ctrl+<key> (preserving Shift for Cmd+Shift+Z Redo / Cmd+Shift+T Reopen Tab), matching
      // Microsoft Windows App (RDP) ergonomics without colliding with Cmd+F in-app Find.
      if isDesktopSession && !fpsPointerLock {
        let desktopMapped: Set<String> = [
          "c", "v", "x", "a", "z", "s", "w", "t", "l", "p", "n", "f", "r",
        ]
        if let ch, desktopMapped.contains(ch), let evdev = KeycodeMap.macToEvdev(event.keyCode) {
          let withShift = flags.contains(.shift)
          onInput?(.keyEvent(evdevCode: 29, pressed: true))
          if withShift { onInput?(.keyEvent(evdevCode: 42, pressed: true)) }
          onInput?(.keyEvent(evdevCode: evdev, pressed: true))
          onInput?(.keyEvent(evdevCode: evdev, pressed: false))
          if withShift { onInput?(.keyEvent(evdevCode: 42, pressed: false)) }
          onInput?(.keyEvent(evdevCode: 29, pressed: false))
          return
        }
      } else {
        switch ch {
        case "i":
          onToggleHud?()
          return
        case "l":
          onToggleLossless?()
          return
        case "g":
          onTogglePointerLock?()
          return
        case "f":
          onToggleFullScreen?()
          return
        case "c", "v", "x", "a", "z":
          if !fpsPointerLock, let evdev = KeycodeMap.macToEvdev(event.keyCode) {
            onInput?(.keyEvent(evdevCode: 29, pressed: true))
            onInput?(.keyEvent(evdevCode: evdev, pressed: true))
            onInput?(.keyEvent(evdevCode: evdev, pressed: false))
            onInput?(.keyEvent(evdevCode: 29, pressed: false))
            return
          }
        default:
          break
        }
      }
      super.keyDown(with: event)
      return
    }
    // Ignore macOS auto-repeat ticks so holding WASD in FPS games never stutters
    if event.isARepeat { return }
    if let code = KeycodeMap.macToEvdev(event.keyCode) {
      onInput?(.keyEvent(evdevCode: code, pressed: true))
    }
  }

  public override func keyUp(with event: NSEvent) {
    if event.modifierFlags.contains(.command) { return }
    if let code = KeycodeMap.macToEvdev(event.keyCode) {
      onInput?(.keyEvent(evdevCode: code, pressed: false))
    }
  }

  public override func flagsChanged(with event: NSEvent) {
    let mods: [(NSEvent.ModifierFlags, UInt16)] = [
      (.shift, 42),
      (.control, 29),
      (.option, 56),
    ]
    for (flag, evdev) in mods {
      let wasOn = lastModifierFlags.contains(flag)
      let isOn = event.modifierFlags.contains(flag)
      if wasOn != isOn {
        onInput?(.keyEvent(evdevCode: evdev, pressed: isOn))
      }
    }
    lastModifierFlags = event.modifierFlags
  }
}

public struct MetalVideoRepresentable: NSViewRepresentable {
  @ObservedObject var session: KagamiSession
  var isHoveringOverlayControls: Bool = false

  private func bindView(_ view: KagamiMetalNSView) {
    KagamiMetalNSView.activeViewForDiag = view
    view.onInput = { [weak session] pkt in
      session?.sendInput(pkt)
    }
    view.onToggleHud = { [weak session] in
      DispatchQueue.main.async { session?.showHud.toggle() }
    }
    view.onToggleLossless = { [weak session] in
      DispatchQueue.main.async { session?.toggleLosslessRefinement() }
    }
    view.onTogglePointerLock = { [weak session] in
      DispatchQueue.main.async { session?.fpsPointerLock.toggle() }
    }
    view.onToggleFullScreen = { [weak view] in
      DispatchQueue.main.async {
        guard let win = view?.window else { return }
        var behavior = win.collectionBehavior
        behavior.remove(.fullScreenNone)
        behavior.remove(.fullScreenAuxiliary)
        behavior.insert(.fullScreenPrimary)
        win.collectionBehavior = behavior
        win.toggleFullScreen(nil)
      }
    }
    view.onToggleFillMode = { [weak session] in
      DispatchQueue.main.async { session?.fillScreenMode.toggle() }
    }
    view.onRefreshRequested = { [weak session] in
      DispatchQueue.main.async { session?.requestKeyframe(reason: "shortcut_refresh") }
    }
    view.onFullScreenChanged = { [weak session] isFS in
      DispatchQueue.main.async { session?.isPlayerFullScreen = isFS }
    }
    view.onWindowResized = { [weak session] physSize, backingScale in
      guard let session,
        session.runningSessionOnHost?.appId == "desktop",
        physSize.width >= 640, physSize.height >= 400
      else {
        return
      }
      // Align headless Wayland desktop output 1:1 to exact Mac physical Retina pixels + scale!
      let w = UInt16(min(3840, max(640, (Int(physSize.width) / 2) * 2)))
      let h = UInt16(min(2160, max(400, (Int(physSize.height) / 2) * 2)))
      // Preserve logical UI density when clamping a 5K monitor down to 4K max output
      let clampRatio = Float(w) / Float(max(physSize.width, 1))
      let effScale = max(1.0, min(2.5, Float(backingScale) * clampRatio))
      session.resizeRemoteSession(width: w, height: h, scale: effScale)
    }
    view.onVSyncMetrics = { [weak session] waitMs, displayHz in
      session?.recordVSyncSample(waitMs: waitMs, displayHz: displayHz)
    }
    session.onDecodedPixelBuffer = { [weak view] pb in
      view?.updatePixelBuffer(pb)
    }
    session.onSt444Overlay = { [weak view] overlay in
      view?.applySt444Overlay(overlay)
    }
    session.onForceRedrawRequested = { [weak view] in
      view?.forceRedraw()
    }
    session.onCursorShape = { [weak view] msg in
      view?.applyRemoteCursorShape(msg)
    }
    if let existing = session.latestPixelBuffer {
      view.updatePixelBuffer(existing)
    }
  }

  public func makeNSView(context: Context) -> KagamiMetalNSView {
    let view = KagamiMetalNSView()
    KagamiDiagLog.write("MetalVideoRepresentable.makeNSView")
    bindView(view)
    return view
  }

  public func updateNSView(_ nsView: KagamiMetalNSView, context: Context) {
    let appId = session.activeAppId ?? ""
    nsView.fpsPointerLock = session.fpsPointerLock
    nsView.fillScreenMode = session.fillScreenMode
    nsView.isDesktopSession = (appId == "live-desktop" || appId == "desktop")
    nsView.suppressLocalCursor =
      (appId == "live-desktop") && session.hideLocalCursorInLiveDesktop
    nsView.isHoveringOverlayControls = isHoveringOverlayControls

    if let win = nsView.window {
      var behavior = win.collectionBehavior
      if behavior.contains(.fullScreenNone)
        || behavior.contains(.fullScreenAuxiliary)
        || !behavior.contains(.fullScreenPrimary)
      {
        behavior.remove(.fullScreenNone)
        behavior.remove(.fullScreenAuxiliary)
        behavior.insert(.fullScreenPrimary)
        win.collectionBehavior = behavior
      }
      if session.preferFullScreenOnLaunch {
        DispatchQueue.main.async {
          guard session.preferFullScreenOnLaunch else { return }
          session.preferFullScreenOnLaunch = false
          if !win.styleMask.contains(.fullScreen) {
            win.toggleFullScreen(nil)
          }
        }
      }
    }
    // Always ensure active view stays wired even if SwiftUI reuses/reopens the Window scene!
    if KagamiMetalNSView.activeViewForDiag !== nsView {
      KagamiDiagLog.write("MetalVideoRepresentable.rebindView")
      bindView(nsView)
    }
    if let existing = session.latestPixelBuffer {
      if !nsView.hasPixelBuffer {
        nsView.updatePixelBuffer(existing)
      }
    } else if nsView.hasPixelBuffer {
      nsView.clearPixelBuffer()
    }
  }
}
