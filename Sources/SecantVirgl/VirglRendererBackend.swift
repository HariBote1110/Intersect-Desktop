import Foundation
import SecantCore

/// One capset as virglrenderer reports it through `virgl_renderer_get_cap_set`.
struct CapsetQuery: Equatable {
    var id: UInt32
    var maxVersion: UInt32
    var size: UInt32
}

/// Red stub: not implemented yet.
func selectCapsets(_ queries: [CapsetQuery]) -> [CapsetQuery] {
    []
}

/// Red stub: not implemented yet.
public final class VirglRendererBackend: GPU3DBackend {
    /// Red stub: not implemented yet.
    static func initFlags(nativeShareTexture: Bool) -> UInt32 { 0 }

    public static func open(prefix: URL) throws -> VirglRendererBackend {
        throw VirglBackendError.eglFailure("unimplemented")
    }

    /// Red stub: close is not implemented yet.
    func close() {}

    public var capsets: [GPUCapset] { [] }
    public func capsetData(id: UInt32, version: UInt32) -> [UInt8]? { nil }
    public func createContext(id: UInt32, capsetID: UInt32, name: String) -> Int32 { -1 }
    public func destroyContext(id: UInt32) {}
    public func attachResource(context: UInt32, resource: UInt32) {}
    public func detachResource(context: UInt32, resource: UInt32) {}
    public func createResource3D(_ arguments: GPUResourceCreate3D) -> Int32 { -1 }
    public func createResource2D(resourceID: UInt32, format: UInt32, width: UInt32, height: UInt32) -> Int32 { -1 }
    public func unrefResource(_ resourceID: UInt32) {}
    public func attachBacking(resourceID: UInt32, iovecs: [GPUHostIOVec]) -> Int32 { -1 }
    public func detachBacking(resourceID: UInt32) {}
    public func transferToHost3D(_ arguments: GPUTransfer3D) -> Int32 { -1 }
    public func transferFromHost3D(_ arguments: GPUTransfer3D) -> Int32 { -1 }
    public func submit3D(context: UInt32, commands: [UInt8]) -> Int32 { -1 }
    public func createBlob(_ arguments: GPUBlobCreate, iovecs: [GPUHostIOVec]) -> Int32 { -1 }
    public func mapBlob(resourceID: UInt32) -> GPUBlobMapping? { nil }
    public func unmapBlob(resourceID: UInt32) -> Int32 { -1 }
    public func createFence(context: UInt32?, ringIndex: UInt8, fenceID: UInt64) -> Int32 { -1 }
    public func poll() {}
    public var fenceRetired: ((_ context: UInt32?, _ ringIndex: UInt8, _ fenceID: UInt64) -> Void)?
    public func readPixels(resourceID: UInt32, width: UInt32, height: UInt32,
                           stride: Int, destination: UnsafeMutableRawPointer) -> Bool { false }
}
