import Metal
import QuartzCore
import SecantCore

/// Outcome of presenting a guest scanout texture through `CAMetalLayer`.
enum MetalScanoutPresentOutcome: Equatable, Sendable {
    /// The texture was rendered into a drawable and committed.
    case presented
    /// Presentation was transiently unavailable (for example, no drawable in the pool);
    /// the caller should keep the previous Metal frame and retry later rather than fall back to CPU copy.
    case skipped
    /// The texture, size, or pixel format cannot be presented by `CAMetalLayer`;
    /// the caller should fall back to the CPU copy.
    case unsupported
}

/// Shows the guest's scanout texture through a CAMetalLayer, with no copy of the
/// pixels on the CPU.
///
/// The pump's capture queue calls `present(texture:)`; the window's main thread shows
/// the layer. The layer follows the texture: its device, its pixel format and its
/// size are the texture's.
final class MetalScanoutPresenter: @unchecked Sendable {
    /// The layer the texture is shown in. The window puts it below the cursor layer.
    let layer = CAMetalLayer()

    /// The queue the render pass is recorded on. Made from the texture's own device, and made
    /// again when a texture of another device arrives.
    private var commandQueue: MTLCommandQueue?
    /// The device the command queue and cached pipelines belong to.
    private var device: MTLDevice?
    /// Compiled vertex shader function for the current `device`.
    private var vertexFunction: MTLFunction?
    /// Compiled fragment shader function for the current `device`.
    private var fragmentFunction: MTLFunction?
    /// Cached render pipeline states keyed by destination `MTLPixelFormat`.
    private var pipelineStates: [MTLPixelFormat: MTLRenderPipelineState] = [:]
    /// True after the first texture was shown: the line is printed once.
    private var didLogShown = false
    /// True after the first refusal: the line is printed once.
    private var didLogRefused = false
    /// Acquires the next drawable from `layer`. Overridable in tests to simulate transient exhaustion.
    private let acquireDrawable: (CAMetalLayer) -> CAMetalDrawable?

    init(acquireDrawable: @escaping (CAMetalLayer) -> CAMetalDrawable? = { $0.nextDrawable() }) {
        self.acquireDrawable = acquireDrawable
        layer.framebufferOnly = true
        layer.displaySyncEnabled = false
        layer.isOpaque = true
        layer.maximumDrawableCount = 3
        layer.allowsNextDrawableTimeout = true
        layer.magnificationFilter = .linear
        // The implicit animations are off, as `DisplayImageLayer.make()` does it.
        layer.actions = DisplayImageLayer.make().actions
        // Nothing is shown until the first texture arrives.
        layer.isHidden = true
    }

    /// The pixel formats a CAMetalLayer takes.
    private static let presentableFormats: Set<MTLPixelFormat> = [
        .bgra8Unorm, .bgra8Unorm_srgb, .rgba16Float, .rgb10a2Unorm, .bgr10a2Unorm,
    ]

    /// Fullscreen-triangle pass that reads texels 1:1 without Y-flip or filtering.
    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct ScanoutVertexOut {
        float4 position [[position]];
    };

    vertex ScanoutVertexOut scanoutVertex(uint vid [[vertex_id]]) {
        float2 pos = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);
        ScanoutVertexOut out;
        out.position = float4(pos, 0.0, 1.0);
        return out;
    }

    fragment float4 scanoutFragment(ScanoutVertexOut in [[stage_in]],
                                    texture2d<float, access::read> src [[texture(0)]]) {
        uint2 maxCoord = uint2(src.get_width() - 1, src.get_height() - 1);
        uint2 coord = min(uint2(in.position.xy), maxCoord);
        return src.read(coord);
    }
    """

    /// Shows the texture in the layer: one fullscreen-triangle render pass writes the
    /// part of the texture that fits the scanout into the framebuffer-only drawable,
    /// and the drawable is presented. The call never waits for the command buffer to finish.
    ///
    /// `width` and `height` are the size of the scanout: the layer takes that size,
    /// and only the region of the texture that fits it is rendered.
    ///
    /// Returns `.presented` when committed, `.skipped` when presentation was transiently
    /// unavailable (no drawable, command buffer, or pipeline), or `.unsupported` when the
    /// caller should fall back to the CPU copy.
    func present(texture: AnyObject, width: Int, height: Int) -> MetalScanoutPresentOutcome {
        guard width > 0, height > 0 else {
            refuse("the scanout has no size")
            return .unsupported
        }
        guard let metalTexture = texture as? MTLTexture else {
            refuse("the object is not a Metal texture")
            return .unsupported
        }
        guard Self.presentableFormats.contains(metalTexture.pixelFormat) else {
            refuse("pixel format \(metalTexture.pixelFormat.rawValue) is not accepted by CAMetalLayer")
            return .unsupported
        }
        guard metalTexture.usage.contains(.shaderRead) else {
            refuse("the texture lacks shaderRead usage")
            return .unsupported
        }
        let textureDevice = metalTexture.device
        if device !== textureDevice || commandQueue == nil {
            if device !== textureDevice {
                resetDeviceCache(for: textureDevice)
            }
            guard let queue = textureDevice.makeCommandQueue() else {
                refuse("the device makes no command queue")
                return .unsupported
            }
            commandQueue = queue
        }
        guard let queue = commandQueue else {
            refuse("the device makes no command queue")
            return .unsupported
        }

        // The layer follows the scanout: the drawable has the scanout's size.
        if layer.device !== textureDevice { layer.device = textureDevice }
        if layer.pixelFormat != metalTexture.pixelFormat { layer.pixelFormat = metalTexture.pixelFormat }
        let size = CGSize(width: width, height: height)
        if layer.drawableSize != size { layer.drawableSize = size }

        guard let drawable = acquireDrawable(layer) else {
            return .skipped
        }
        // Only the part of the texture that fits the scanout and the drawable is rendered.
        let copyWidth = min(width, metalTexture.width, drawable.texture.width)
        let copyHeight = min(height, metalTexture.height, drawable.texture.height)
        guard copyWidth > 0, copyHeight > 0 else {
            refuse("the texture and the drawable have no common pixels")
            return .unsupported
        }
        guard let commandBuffer = queue.makeCommandBuffer(),
              encodePresent(from: metalTexture,
                            to: drawable.texture,
                            copyWidth: copyWidth,
                            copyHeight: copyHeight,
                            on: commandBuffer) else {
            return .skipped
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
        logShown(metalTexture, width: copyWidth, height: copyHeight)
        return .presented
    }

    /// Encodes a fullscreen-triangle render pass copying `copyWidth x copyHeight` pixels
    /// 1:1 from `sourceTexture` into `destinationTexture`.
    func encodePresent(
        from sourceTexture: MTLTexture,
        to destinationTexture: MTLTexture,
        copyWidth: Int,
        copyHeight: Int,
        on commandBuffer: MTLCommandBuffer
    ) -> Bool {
        guard copyWidth > 0, copyHeight > 0,
              sourceTexture.width > 0, sourceTexture.height > 0,
              destinationTexture.width > 0, destinationTexture.height > 0 else {
            return false
        }
        guard let pipeline = pipelineState(for: destinationTexture.pixelFormat,
                                           on: commandBuffer.device) else {
            return false
        }
        let renderPass = MTLRenderPassDescriptor()
        renderPass.colorAttachments[0].texture = destinationTexture
        renderPass.colorAttachments[0].loadAction = .dontCare
        renderPass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPass) else {
            return false
        }
        let clampedWidth = min(copyWidth, destinationTexture.width)
        let clampedHeight = min(copyHeight, destinationTexture.height)
        encoder.setRenderPipelineState(pipeline)
        encoder.setScissorRect(MTLScissorRect(x: 0, y: 0, width: clampedWidth, height: clampedHeight))
        encoder.setFragmentTexture(sourceTexture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return true
    }

    /// Clears cached queue, shader functions, and pipeline states when the device changes.
    private func resetDeviceCache(for newDevice: MTLDevice) {
        device = newDevice
        commandQueue = nil
        vertexFunction = nil
        fragmentFunction = nil
        pipelineStates.removeAll()
    }

    /// Returns cached vertex and fragment functions for `targetDevice`, compiling once per device.
    private func shaderFunctions(for targetDevice: MTLDevice) -> (MTLFunction, MTLFunction)? {
        if device !== targetDevice {
            resetDeviceCache(for: targetDevice)
        }
        if let vertex = vertexFunction, let fragment = fragmentFunction {
            return (vertex, fragment)
        }
        guard let library = try? targetDevice.makeLibrary(source: Self.shaderSource, options: nil),
              let vertex = library.makeFunction(name: "scanoutVertex"),
              let fragment = library.makeFunction(name: "scanoutFragment") else {
            return nil
        }
        vertexFunction = vertex
        fragmentFunction = fragment
        return (vertex, fragment)
    }

    /// Returns a cached render pipeline state for `pixelFormat` on `targetDevice`.
    private func pipelineState(
        for pixelFormat: MTLPixelFormat,
        on targetDevice: MTLDevice
    ) -> MTLRenderPipelineState? {
        guard let (vertex, fragment) = shaderFunctions(for: targetDevice) else {
            return nil
        }
        if let cached = pipelineStates[pixelFormat] {
            return cached
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        guard let state = try? targetDevice.makeRenderPipelineState(descriptor: descriptor) else {
            return nil
        }
        pipelineStates[pixelFormat] = state
        return state
    }

    /// Prints the line that says the scanout is shown through the Metal layer, once.
    private func logShown(_ texture: MTLTexture, width: Int, height: Int) {
        guard !didLogShown else { return }
        didLogShown = true
        print("[ui] scanout shown through CAMetalLayer (\(texture.pixelFormat.rawValue),"
              + " \(width)x\(height))")
    }

    /// Prints the line that says the texture cannot be shown, once.
    private func refuse(_ reason: String) {
        guard !didLogRefused else { return }
        didLogRefused = true
        print("[ui] scanout texture not presentable (\(reason)); using the CPU copy")
    }
}
