import Foundation
import Metal
import Testing

@testable import SecantDisplay

/// The Metal presenter: it shows the guest's scanout texture through a CAMetalLayer,
/// with no copy of the pixels on the CPU.
@Suite("Metal scanout presenter")
struct MetalScanoutPresenterTests {
    /// Makes a texture of the given format, or nil when the device cannot make it.
    private func makeTexture(_ device: MTLDevice, _ format: MTLPixelFormat,
                             width: Int, height: Int) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .private
        return device.makeTexture(descriptor: descriptor)
    }

    @Test("A BGRA texture is shown in the layer")
    func presentsBGRA() throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "no Metal device on this host")
        let texture = try #require(makeTexture(device, .bgra8Unorm, width: 64, height: 32))
        let presenter = MetalScanoutPresenter()

        #expect(presenter.present(texture: texture, width: 64, height: 32))
        #expect(presenter.layer.drawableSize == CGSize(width: 64, height: 32))
        #expect(presenter.layer.pixelFormat == .bgra8Unorm)
    }

    @Test("A texture bigger than the scanout is shown at the scanout's size")
    func presentsAtTheScanoutSize() throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "no Metal device on this host")
        let texture = try #require(makeTexture(device, .bgra8Unorm, width: 64, height: 32))
        let presenter = MetalScanoutPresenter()

        #expect(presenter.present(texture: texture, width: 48, height: 16))
        #expect(presenter.layer.drawableSize == CGSize(width: 48, height: 16))
    }

    @Test("A scanout of no width is refused")
    func refusesZeroWidth() throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "no Metal device on this host")
        let texture = try #require(makeTexture(device, .bgra8Unorm, width: 64, height: 32))
        let presenter = MetalScanoutPresenter()

        #expect(!presenter.present(texture: texture, width: 0, height: 32))
    }

    @Test("A scanout of no height is refused")
    func refusesZeroHeight() throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "no Metal device on this host")
        let texture = try #require(makeTexture(device, .bgra8Unorm, width: 64, height: 32))
        let presenter = MetalScanoutPresenter()

        #expect(!presenter.present(texture: texture, width: 64, height: 0))
    }

    @Test("A texture of a format the layer does not take is refused")
    func refusesUnsupportedFormat() throws {
        let device = try #require(MTLCreateSystemDefaultDevice(), "no Metal device on this host")
        let texture = try #require(makeTexture(device, .r8Unorm, width: 64, height: 32))
        let presenter = MetalScanoutPresenter()

        #expect(!presenter.present(texture: texture, width: 64, height: 32))
    }

    @Test("An object that is not a texture is refused")
    func refusesNonTexture() {
        let presenter = MetalScanoutPresenter()

        #expect(!presenter.present(texture: NSObject(), width: 64, height: 32))
    }
}
