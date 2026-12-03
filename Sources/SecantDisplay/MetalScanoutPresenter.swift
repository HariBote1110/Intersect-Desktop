import Metal
import QuartzCore
import SecantCore

/// Outcome of presenting a guest scanout texture through `CAMetalLayer`.
enum MetalScanoutPresentOutcome: Equatable, Sendable {
    /// The texture was blitted into a drawable and committed.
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

    /// The queue the blit is recorded on. Made from the texture's own device, and made
    /// again when a texture of another device arrives.
    private var commandQueue: MTLCommandQueue?
    /// The device the command queue belongs to.
    private var device: MTLDevice?
    /// True after the first texture was shown: the line is printed once.
    private var didLogShown = false
    /// True after the first refusal: the line is printed once.
    private var didLogRefused = false
    /// Acquires the next drawable from `layer`. Overridable in tests to simulate transient exhaustion.
    private let acquireDrawable: (CAMetalLayer) -> CAMetalDrawable?

    init(acquireDrawable: @escaping (CAMetalLayer) -> CAMetalDrawable? = { $0.nextDrawable() }) {
        self.acquireDrawable = acquireDrawable
        layer.framebufferOnly = false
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

    /// Shows the texture in the layer: one blit copies the part of the texture that
    /// fits the scanout into the drawable, and the drawable is presented. The call
    /// never waits for the command buffer to finish.
    ///
    /// `width` and `height` are the size of the scanout: the layer takes that size,
    /// and only the region of the texture that fits it is copied.
    ///
    /// Returns `.presented` when committed, `.skipped` when presentation was transiently
    /// unavailable (no drawable or command buffer), or `.unsupported` when the caller
    /// should fall back to the CPU copy.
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
        let textureDevice = metalTexture.device
        if device !== textureDevice || commandQueue == nil {
            guard let queue = textureDevice.makeCommandQueue() else {
                refuse("the device makes no command queue")
                return .unsupported
            }
            device = textureDevice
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
        guard let commandBuffer = queue.makeCommandBuffer(),
              let blit = commandBuffer.makeBlitCommandEncoder() else {
            return .skipped
        }
        // Only the part of the texture that fits the scanout and the drawable is copied.
        let copyWidth = min(width, metalTexture.width, drawable.texture.width)
        let copyHeight = min(height, metalTexture.height, drawable.texture.height)
        guard copyWidth > 0, copyHeight > 0 else {
            refuse("the texture and the drawable have no common pixels")
            return .unsupported
        }
        blit.copy(from: metalTexture,
                  sourceSlice: 0,
                  sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: copyWidth, height: copyHeight, depth: 1),
                  to: drawable.texture,
                  destinationSlice: 0,
                  destinationLevel: 0,
                  destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
        logShown(metalTexture, width: copyWidth, height: copyHeight)
        return .presented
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
