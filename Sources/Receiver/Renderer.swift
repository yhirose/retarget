import Foundation
import Metal
import QuartzCore
import Wire

/// Keeps the remote screen in two GPU textures (Y, and interleaved CbCr at
/// half size) and draws them converted to RGB. A frame's payload is received
/// straight into GPU-readable memory, and the GPU copies each batch of rows
/// into the textures while the rest is still arriving, so nothing is copied
/// on the CPU and little is left to do once the last byte is in.
/// Used from the network thread only.
final class Renderer: @unchecked Sendable {
    let layer: CAMetalLayer
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private var luma: MTLTexture?
    private var chroma: MTLTexture?
    /// Payloads alternate between two buffers, so one can be received into
    /// while the GPU may still be copying out of the other.
    private var payloads: [MTLBuffer?] = [nil, nil]
    /// The last command buffer reading each payload buffer.
    private var readers: [MTLCommandBuffer?] = [nil, nil]
    private var current = 0
    private var cursor = PayloadCursor(rects: [])
    private var lastCommands: MTLCommandBuffer?
    private let presentLock = NSLock()
    private var presentDelays: (sum: Double, max: Double, count: Int) = (0, 0, 0)
    /// Set when a draw does not reach the screen, as while the lock screen
    /// covers the window; cleared by the next draw. An older draw reported
    /// late can set it too, at the cost of one redraw. Under presentLock.
    private var lost = false

    init(layer: CAMetalLayer) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw WireError(message: "no Metal device")
        }
        self.layer = layer
        self.device = device
        self.queue = queue
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        // Three, the default. With two, after a quiet spell (the pointer
        // resting on another screen) two frames in quick succession could
        // find both drawables still held by the window server, and
        // nextDrawable() then blocked for its full one second timeout,
        // freezing the stream: 3 of 20 such bursts did, against 0 of 40 with
        // three. The cost is queueing under full-screen changes at the
        // display's own rate: about 16 to 29 ms (35 to 41 ms at worst) to the
        // screen with three, against 12 to 14 ms (16 to 19 ms) with two.
        // Display sync stays on: without it presenting took 2 ms but moving
        // windows tore.
        layer.maximumDrawableCount = 3
        let library = try device.makeLibrary(source: shaderSource, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "fullscreen")
        descriptor.fragmentFunction = library.makeFunction(name: "ycbcrToRGB")
        descriptor.colorAttachments[0].pixelFormat = layer.pixelFormat
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    func configure(width: Int, height: Int) {
        lastCommands?.waitUntilCompleted()
        luma = texture(.r8Unorm, width, height)
        chroma = texture(.rg8Unorm, width / 2, height / 2)
    }

    private func texture(_ format: MTLPixelFormat, _ width: Int, _ height: Int) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height,
                                                         mipmapped: false)
        d.usage = .shaderRead
        d.storageMode = .private  // written by GPU copies only
        return device.makeTexture(descriptor: d)
    }

    /// Forgets the remote screen and shows black, so nothing stale shows up
    /// the next time the window comes to the front.
    func clear() {
        lastCommands?.waitUntilCompleted()
        luma = nil
        chroma = nil
        draw()
    }

    /// Where to receive the frame's payload. Call `received(_:)` as it
    /// arrives and `draw()` once it is complete.
    func beginFrame(_ frame: FrameHeader) -> UnsafeMutableRawPointer {
        current = 1 - current
        readers[current]?.waitUntilCompleted()  // the GPU is done with this buffer
        readers[current] = nil
        if (payloads[current]?.length ?? 0) < max(frame.payloadBytes, 1) {
            payloads[current] = device.makeBuffer(length: max(frame.payloadBytes, 1), options: [.storageModeShared])
        }
        cursor = PayloadCursor(rects: frame.rects)
        return payloads[current]!.contents()
    }

    /// The first `count` bytes of the payload are in: have the GPU copy the
    /// rows they complete into the textures.
    func received(_ count: Int) {
        let runs = cursor.advance(to: count)
        guard !runs.isEmpty, let luma, let chroma, let payload = payloads[current],
              let commands = queue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else { return }
        for run in runs {
            let r = run.rect
            let (texture, x, y, width) = run.chroma ? (chroma, r.x / 2, r.y / 2, r.width / 2) : (luma, r.x, r.y, r.width)
            blit.copy(from: payload, sourceOffset: run.payloadOffset, sourceBytesPerRow: run.bytesPerRow,
                      sourceBytesPerImage: run.bytesPerRow * run.rows,
                      sourceSize: MTLSize(width: width, height: run.rows, depth: 1),
                      to: texture, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: x, y: y + run.firstRow, z: 0))
        }
        blit.endEncoding()
        commands.commit()
        readers[current] = commands
        lastCommands = commands
    }

    /// From committing a draw to the frame being on screen, averaged since
    /// the last call: how long frames wait for the display.
    func takePresentDelays() -> String {
        presentLock.lock(); defer { presentLock.unlock() }
        defer { presentDelays = (0, 0, 0) }
        guard presentDelays.count > 0 else { return "present -" }
        return String(format: "present %.2f/%.2f ms", presentDelays.sum / Double(presentDelays.count) * 1000,
                      presentDelays.max * 1000)
    }

    private func setLost(_ value: Bool) {
        presentLock.lock(); defer { presentLock.unlock() }
        lost = value
    }

    /// For when nothing has changed: shows the picture if it is not on screen.
    func redrawIfLost() {
        presentLock.lock()
        let needed = lost
        presentLock.unlock()
        if needed { draw() }
    }

    /// Draws the textures. Commands run in order on one queue, so this sees
    /// every copy committed before it, and later copies wait for it.
    func draw() {
        setLost(false)
        let asked = now()
        let next = layer.nextDrawable()
        let waited = Double(now() - asked) / 1e6
        // The stream stops while this waits, so a long wait is worth a line.
        if waited > 50 || next == nil {
            log(String(format: "waited %.0f ms for a drawable%@", waited, next == nil ? " and got none" : ""))
        }
        guard let drawable = next, let commands = queue.makeCommandBuffer() else { return setLost(true) }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return setLost(true) }
        defer {
            encoder.endEncoding()
            let committed = CACurrentMediaTime()
            drawable.addPresentedHandler { [weak self] drawable in
                guard let self else { return }
                guard drawable.presentedTime > 0 else { return setLost(true) }  // 0: dropped
                presentLock.lock(); defer { presentLock.unlock() }
                let delay = drawable.presentedTime - committed
                presentDelays = (presentDelays.sum + delay, max(presentDelays.max, delay), presentDelays.count + 1)
            }
            commands.present(drawable)
            commands.commit()
            lastCommands = commands
        }
        guard let luma, let chroma else { return }  // nothing to show: black
        // Fit the remote screen, keeping its aspect ratio; 1:1 when sizes match.
        let shown = fittedRect(content: CGSize(width: luma.width, height: luma.height),
                               in: CGSize(width: drawable.texture.width, height: drawable.texture.height))
        encoder.setViewport(MTLViewport(originX: shown.minX, originY: shown.minY,
                                        width: shown.width, height: shown.height, znear: 0, zfar: 1))
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(luma, index: 0)
        encoder.setFragmentTexture(chroma, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }
}

private let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct Varyings { float4 position [[position]]; float2 uv; };

vertex Varyings fullscreen(uint id [[vertex_id]]) {
    float2 uv = float2(id & 1, id >> 1);
    Varyings out;
    out.position = float4(uv.x * 2 - 1, 1 - uv.y * 2, 0, 1);
    out.uv = uv;
    return out;
}

// Full-range BT.709 YCbCr to (still gamma-encoded) RGB.
fragment float4 ycbcrToRGB(Varyings in [[stage_in]],
                           texture2d<float> luma [[texture(0)]],
                           texture2d<float> chroma [[texture(1)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float y = luma.sample(s, in.uv).r;
    float2 c = chroma.sample(s, in.uv).rg - 0.5;
    return float4(y + 1.5748 * c.y,
                  y - 0.1873 * c.x - 0.4681 * c.y,
                  y + 1.8556 * c.x,
                  1);
}
"""
