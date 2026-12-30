import AppKit
import Metal
import MetalKit
import CoreVideo
import SwiftUI
import StreamCore

private let metalShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 texCoord;
};

struct Uniforms {
    float2 scale;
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
    out.texCoord = uv[vid];
    return out;
}

fragment float4 kagamiFragment(VertexOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    return tex.sample(s, in.texCoord);
}
"""

private struct Uniforms {
    var scale: SIMD2<Float>
}

/// Zero-copy Metal video view supporting BOTH:
/// - Non-capturing absolute pointer mode (default, ideal for Visual Novels & Strategy games)
/// - Optional FPS relative pointer lock mode (⌘G, ideal for 3D FPS games like Left 4 Dead 2)
public final class KagamiMetalNSView: MTKView, MTKViewDelegate {
    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?

    private let frameLock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?
    private var videoWidth: CGFloat = 1280
    private var videoHeight: CGFloat = 720
    private var lastModifierFlags: NSEvent.ModifierFlags = []
    private var cursorHiddenForLock = false

    public var fpsPointerLock: Bool = false {
        didSet {
            guard fpsPointerLock != oldValue else { return }
            applyPointerLock(fpsPointerLock)
        }
    }

    public var onInput: ((InputPacket) -> Void)?
    public var onToggleHud: (() -> Void)?
    public var onToggleLossless: (() -> Void)?
    public var onTogglePointerLock: (() -> Void)?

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
        }
    }

    deinit {
        if cursorHiddenForLock {
            CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
            NSCursor.unhide()
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func applyPointerLock(_ locked: Bool) {
        if locked {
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

    public func updatePixelBuffer(_ pb: CVPixelBuffer) {
        frameLock.lock()
        latestPixelBuffer = pb
        videoWidth = CGFloat(CVPixelBufferGetWidth(pb))
        videoHeight = CGFloat(CVPixelBufferGetHeight(pb))
        frameLock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.setNeedsDisplay(self?.bounds ?? .zero)
        }
    }

    // MARK: - MTKViewDelegate

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    public func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let cmdBuf = commandQueue?.makeCommandBuffer(),
              let pipelineState else {
            return
        }

        frameLock.lock()
        let pb = latestPixelBuffer
        let vw = videoWidth
        let vh = videoHeight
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
            if st == kCVReturnSuccess, let cvTex, let metalTex = CVMetalTextureGetTexture(cvTex) {
                let viewW = max(Float(view.drawableSize.width), 1)
                let viewH = max(Float(view.drawableSize.height), 1)
                let videoAspect = Float(vw / max(vh, 1))
                let viewAspect = viewW / viewH
                var scale = SIMD2<Float>(1, 1)
                if viewAspect > videoAspect {
                    scale.x = videoAspect / viewAspect
                } else {
                    scale.y = viewAspect / videoAspect
                }
                var uniforms = Uniforms(scale: scale)

                encoder.setRenderPipelineState(pipelineState)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
                encoder.setFragmentTexture(metalTex, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }

        encoder.endEncoding()
        cmdBuf.present(drawable)
        cmdBuf.commit()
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
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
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
        if viewAspect > videoAspect {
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
    public override func rightMouseDown(with event: NSEvent) { sendButton(2, pressed: true, event: event) }
    public override func rightMouseUp(with event: NSEvent) { sendButton(2, pressed: false, event: event) }
    public override func otherMouseDown(with event: NSEvent) { sendButton(3, pressed: true, event: event) }
    public override func otherMouseUp(with event: NSEvent) { sendButton(3, pressed: false, event: event) }

    public override func scrollWheel(with event: NSEvent) {
        let dx = Float(-event.scrollingDeltaX)
        let dy = Float(-event.scrollingDeltaY)
        onInput?(.mouseScroll(dx: dx, dy: dy))
    }

    public override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "i":
                onToggleHud?()
                return
            case "l":
                onToggleLossless?()
                return
            case "g":
                onTogglePointerLock?()
                return
            default:
                super.keyDown(with: event)
                return
            }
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

    public func makeNSView(context: Context) -> KagamiMetalNSView {
        let view = KagamiMetalNSView()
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
        session.onDecodedPixelBuffer = { [weak view] pb in
            view?.updatePixelBuffer(pb)
        }
        // Immediately render any already-decoded first frame (prevents initial black window!)
        if let existing = session.latestPixelBuffer {
            view.updatePixelBuffer(existing)
        }
        return view
    }

    public func updateNSView(_ nsView: KagamiMetalNSView, context: Context) {
        nsView.fpsPointerLock = session.fpsPointerLock
    }
}
