import Metal
import QuartzCore
import SecantCore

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

    init() {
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
    /// Returns false when the texture cannot be shown: the caller falls back to the
    /// CPU copy.
    func present(texture: AnyObject, width: Int, height: Int) -> Bool {
        guard width > 0, height > 0 else {
            refuse("the scanout has no size")
            return false
        }
        guard let metalTexture = texture as? MTLTexture else {
            refuse("the object is not a Metal texture")
            return false
        }
        guard Self.presentableFormats.contains(metalTexture.pixelFormat) else {
            refuse("pixel format \(metalTexture.pixelFormat.rawValue) is not accepted by CAMetalLayer")
            return false
        }
        let textureDevice = metalTexture.device
        if device !== textureDevice || commandQueue == nil {
            guard let queue = textureDevice.makeCommandQueue() else {
                refuse("the device makes no command queue")
                return false
            }
            device = textureDevice
            commandQueue = queue
        }
        guard let queue = commandQueue else {
            refuse("the device makes no command queue")
            return false
        }

        // The layer follows the scanout: the drawable has the scanout's size.
        if layer.device !== textureDevice { layer.device = textureDevice }
        if layer.pixelFormat != metalTexture.pixelFormat { layer.pixelFormat = metalTexture.pixelFormat }
        let size = CGSize(width: width, height: height)
        if layer.drawableSize != size { layer.drawableSize = size }
        layer.framebufferOnly = false
        layer.isOpaque = true
        layer.maximumDrawableCount = 3
        layer.allowsNextDrawableTimeout = true

        guard let drawable = layer.nextDrawable() else {
            refuse("the layer has no drawable")
            return false
        }
        guard let commandBuffer = queue.makeCommandBuffer(),
              let blit = commandBuffer.makeBlitCommandEncoder() else {
            refuse("the command buffer cannot be made")
            return false
        }
        // Only the part of the texture that fits the scanout and the drawable is copied.
        let copyWidth = min(width, metalTexture.width, drawable.texture.width)
        let copyHeight = min(height, metalTexture.height, drawable.texture.height)
        guard copyWidth > 0, copyHeight > 0 else {
            refuse("the texture and the drawable have no common pixels")
            return false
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
        return true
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
