import Foundation
import Metal
import QuartzCore
import Testing

@testable import SecantDisplay

/// The Metal presenter: it shows the guest's scanout texture through a CAMetalLayer,
/// with no copy of the pixels on the CPU.
@Suite("Metal scanout presenter")
struct MetalScanoutPresenterTests {
    /// Makes a texture of the given format, or nil when the device cannot make it.
    private func makeTexture(_ device: MTLDevice, _ format: MTLPixelFormat,
                             width: Int, height: Int,
                             usage: MTLTextureUsage = [.shaderRead]) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = usage
        descriptor.storageMode = .private
        return device.makeTexture(descriptor: descriptor)
    }

    /// Makes a CPU-accessible shared texture for pixel verification in tests.
    private func makeSharedTexture(_ device: MTLDevice, _ format: MTLPixelFormat,
                                   width: Int, height: Int,
                                   usage: MTLTextureUsage) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = usage
        descriptor.storageMode = .shared
        return device.makeTexture(descriptor: descriptor)
    }

    @Test("A BGRA texture is shown in the layer")
    func presentsBGRA() throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "no Metal device on this host")
        let texture = try #require(makeTexture(device, .bgra8Unorm, width: 64, height: 32))
        let presenter = MetalScanoutPresenter()

        #expect(presenter.present(texture: texture, width: 64, height: 32) == .presented)
        #expect(presenter.layer.drawableSize == CGSize(width: 64, height: 32))
        #expect(presenter.layer.pixelFormat == .bgra8Unorm)
    }

    @Test("A texture bigger than the scanout is shown at the scanout's size")
    func presentsAtTheScanoutSize() throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "no Metal device on this host")
        let texture = try #require(makeTexture(device, .bgra8Unorm, width: 64, height: 32))
        let presenter = MetalScanoutPresenter()

        #expect(presenter.present(texture: texture, width: 48, height: 16) == .presented)
        #expect(presenter.layer.drawableSize == CGSize(width: 48, height: 16))
    }

    @Test("A scanout of no width is refused")
    func refusesZeroWidth() throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "no Metal device on this host")
        let texture = try #require(makeTexture(device, .bgra8Unorm, width: 64, height: 32))
        let presenter = MetalScanoutPresenter()

        #expect(presenter.present(texture: texture, width: 0, height: 32) == .unsupported)
    }

    @Test("A scanout of no height is refused")
    func refusesZeroHeight() throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "no Metal device on this host")
        let texture = try #require(makeTexture(device, .bgra8Unorm, width: 64, height: 32))
        let presenter = MetalScanoutPresenter()

        #expect(presenter.present(texture: texture, width: 64, height: 0) == .unsupported)
    }

    @Test("A texture of a format the layer does not take is refused")
    func refusesUnsupportedFormat() throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "no Metal device on this host")
        let texture = try #require(makeTexture(device, .r8Unorm, width: 64, height: 32))
        let presenter = MetalScanoutPresenter()

        #expect(presenter.present(texture: texture, width: 64, height: 32) == .unsupported)
    }

    @Test("An object that is not a texture is refused")
    func refusesNonTexture() {
        let presenter = MetalScanoutPresenter()

        #expect(presenter.present(texture: NSObject(), width: 64, height: 32) == .unsupported)
    }

    @Test("Static layer properties are configured once and not overwritten on every present")
    func preservesLayerConfigurationAcrossPresents() throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "no Metal device on this host")
        let texture = try #require(makeTexture(device, .bgra8Unorm, width: 64, height: 32))
        let presenter = MetalScanoutPresenter()

        presenter.layer.allowsNextDrawableTimeout = false
        #expect(presenter.present(texture: texture, width: 64, height: 32) == .presented)
        #expect(presenter.layer.allowsNextDrawableTimeout == false)
    }

    @Test("Transient drawable exhaustion returns skipped rather than unsupported")
    func returnsSkippedWhenDrawablesAreTemporarilyExhausted() throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "no Metal device on this host")
        let texture = try #require(makeTexture(device, .bgra8Unorm, width: 64, height: 32))
        var simulateExhausted = false
        let presenter = MetalScanoutPresenter { layer in
            simulateExhausted ? nil : layer.nextDrawable()
        }

        // First present configures layer and succeeds.
        #expect(presenter.present(texture: texture, width: 64, height: 32) == .presented)

        // When nextDrawable() returns nil transiently, outcome is .skipped (not .unsupported).
        simulateExhausted = true
        #expect(presenter.present(texture: texture, width: 64, height: 32) == .skipped)

        // Once drawables become available again, presentation resumes.
        simulateExhausted = false
        #expect(presenter.present(texture: texture, width: 64, height: 32) == .presented)
    }

    @Test("Layer is configured with framebufferOnly enabled and displaySyncEnabled disabled")
    func configuresLayerForFramebufferOnlyWithoutDisplaySync() {
        let presenter = MetalScanoutPresenter()

        #expect(presenter.layer.framebufferOnly == true)
        #expect(presenter.layer.displaySyncEnabled == false)
    }

    @Test("Render pass copies scanout pixels 1:1 without vertical flip or channel swap")
    func rendersScanoutPixelsWithoutFlipOrChannelSwap() throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "no Metal device on this host")
        let queue = try #require(device.makeCommandQueue())
        let source = try #require(makeSharedTexture(
            device, .bgra8Unorm, width: 4, height: 4, usage: [.shaderRead]))
        let destination = try #require(makeSharedTexture(
            device, .bgra8Unorm, width: 4, height: 4, usage: [.renderTarget]))

        // 4 quadrants in BGRA8: top-left red, top-right green, bottom-left blue, bottom-right white.
        let red: [UInt8] = [0, 0, 255, 255]
        let green: [UInt8] = [0, 255, 0, 255]
        let blue: [UInt8] = [255, 0, 0, 255]
        let white: [UInt8] = [255, 255, 255, 255]
        var sourceBytes = [UInt8](repeating: 0, count: 4 * 4 * 4)
        for y in 0..<4 {
            for x in 0..<4 {
                let pixel: [UInt8]
                switch (x < 2, y < 2) {
                case (true, true): pixel = red
                case (false, true): pixel = green
                case (true, false): pixel = blue
                case (false, false): pixel = white
                }
                let offset = (y * 4 + x) * 4
                sourceBytes.replaceSubrange(offset..<(offset + 4), with: pixel)
            }
        }
        source.replace(
            region: MTLRegionMake2D(0, 0, 4, 4),
            mipmapLevel: 0,
            withBytes: sourceBytes,
            bytesPerRow: 4 * 4)

        let presenter = MetalScanoutPresenter()
        let commandBuffer = try #require(queue.makeCommandBuffer())
        let encoded = presenter.encodePresent(
            from: source, to: destination, copyWidth: 4, copyHeight: 4, on: commandBuffer)
        #expect(encoded == true)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        var destinationBytes = [UInt8](repeating: 0, count: 4 * 4 * 4)
        destination.getBytes(
            &destinationBytes,
            bytesPerRow: 4 * 4,
            from: MTLRegionMake2D(0, 0, 4, 4),
            mipmapLevel: 0)
        #expect(destinationBytes == sourceBytes)
    }

    @Test("Render pass crops to the scanout region without scaling when source is larger")
    func cropsRenderToScanoutRegionWhenSourceIsLarger() throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "no Metal device on this host")
        let queue = try #require(device.makeCommandQueue())
        let source = try #require(makeSharedTexture(
            device, .bgra8Unorm, width: 64, height: 32, usage: [.shaderRead]))
        let destination = try #require(makeSharedTexture(
            device, .bgra8Unorm, width: 48, height: 16, usage: [.renderTarget]))

        var sourceBytes = [UInt8](repeating: 0, count: 64 * 32 * 4)
        // Fill outside region with a bright marker so scaling would leak it into (47, 15).
        for y in 0..<32 {
            for x in 0..<64 {
                let offset = (y * 64 + x) * 4
                if x >= 48 || y >= 16 {
                    sourceBytes.replaceSubrange(offset..<(offset + 4), with: [12, 34, 56, 255])
                } else {
                    sourceBytes.replaceSubrange(offset..<(offset + 4), with: [0, 0, 0, 255])
                }
            }
        }
        let topLeftMarker: [UInt8] = [10, 20, 200, 255]
        let bottomRightMarker: [UInt8] = [210, 120, 30, 255]
        sourceBytes.replaceSubrange(0..<4, with: topLeftMarker)
        let brOffset = (15 * 64 + 47) * 4
        sourceBytes.replaceSubrange(brOffset..<(brOffset + 4), with: bottomRightMarker)

        source.replace(
            region: MTLRegionMake2D(0, 0, 64, 32),
            mipmapLevel: 0,
            withBytes: sourceBytes,
            bytesPerRow: 64 * 4)

        let presenter = MetalScanoutPresenter()
        let commandBuffer = try #require(queue.makeCommandBuffer())
        let encoded = presenter.encodePresent(
            from: source, to: destination, copyWidth: 48, copyHeight: 16, on: commandBuffer)
        #expect(encoded == true)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        var destinationBytes = [UInt8](repeating: 0, count: 48 * 16 * 4)
        destination.getBytes(
            &destinationBytes,
            bytesPerRow: 48 * 4,
            from: MTLRegionMake2D(0, 0, 48, 16),
            mipmapLevel: 0)
        #expect(Array(destinationBytes[0..<4]) == topLeftMarker)
        let destBrOffset = (15 * 48 + 47) * 4
        #expect(Array(destinationBytes[destBrOffset..<(destBrOffset + 4)]) == bottomRightMarker)
    }

    @Test("An RGBA16Float texture is presented and reuses the cached pipeline")
    func presentsRGBA16FloatFormat() throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "no Metal device on this host")
        let texture = try #require(makeTexture(device, .rgba16Float, width: 64, height: 32))
        let presenter = MetalScanoutPresenter()

        #expect(presenter.present(texture: texture, width: 64, height: 32) == .presented)
        #expect(presenter.layer.pixelFormat == .rgba16Float)
        #expect(presenter.present(texture: texture, width: 64, height: 32) == .presented)
    }

    @Test("A texture without shaderRead usage is refused")
    func refusesTextureWithoutShaderReadUsage() throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "no Metal device on this host")
        let texture = try #require(makeTexture(
            device, .bgra8Unorm, width: 64, height: 32, usage: [.renderTarget]))
        let presenter = MetalScanoutPresenter()

        #expect(presenter.present(texture: texture, width: 64, height: 32) == .unsupported)
    }
}
