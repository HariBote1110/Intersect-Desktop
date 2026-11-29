import Foundation
import SecantCore
import SecantVirgl

/// Opens the 3D renderer from `prefix` the way the device does, on the device's GPU thread,
/// and returns the capsets it offers. Starts no guest. `secant --probe-gpu` uses it to check
/// that the built binary can load the gpu-deps libraries.
public func probeGPU3DRenderer(prefix: URL) throws -> [GPUCapset] {
    final class Capture: @unchecked Sendable {
        var capsets: [GPUCapset] = []
    }
    let capture = Capture()
    let scratch = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 16)
    defer { scratch.deallocate() }
    let memory = GuestMemory(base: 0x4000_0000, pointer: scratch, size: 4096)

    let device = try VirtioGPU(
        width: 640,
        height: 480,
        memory: memory,
        threeD: GPU3DConfiguration(
            capsets: [],
            makeBackend: {
                let backend = try VirglRendererBackend.open(prefix: prefix)
                capture.capsets = backend.capsets
                return backend
            }
        )
    )
    device.stop()
    return capture.capsets
}
