import Foundation
import Testing
@testable import SecantVirgl
import SecantCore

/// The prefix that `scripts/build-gpu-deps.sh` fills (gitignored), located from this file.
private let cwdTestPrefix: URL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()   // SecantVirglTests
    .deletingLastPathComponent()   // Tests
    .deletingLastPathComponent()   // package root
    .appendingPathComponent("vmm_research/external/gpu-deps/prefix-p3", isDirectory: true)

/// The process's current directory, read with getcwd(3).
private func processCurrentDirectory() -> String? {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
    guard getcwd(&buffer, buffer.count) != nil else { return nil }
    return String(cString: buffer)
}

/// Samples the process's current directory from a background thread until stopped.
/// Every sample that differs from `expected` is counted; the first one is kept for the report.
private final class CwdSampler: @unchecked Sendable {
    private let expected: String
    private let lock = NSLock()
    private var stopRequested = false
    private var sampleCount = 0
    private var mismatchCount = 0
    private var firstMismatch: String?
    private let finished = DispatchSemaphore(value: 0)

    init(expected: String) {
        self.expected = expected
    }

    func start() {
        let thread = Thread { [self] in
            while !isStopRequested() {
                let seen = processCurrentDirectory() ?? "<getcwd failed>"
                record(seen)
            }
            finished.signal()
        }
        thread.start()
    }

    /// Asks the thread to stop and waits until it has left its loop.
    func stop() {
        lock.lock()
        stopRequested = true
        lock.unlock()
        finished.wait()
    }

    var summary: (samples: Int, mismatches: Int, first: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (sampleCount, mismatchCount, firstMismatch)
    }

    private func isStopRequested() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopRequested
    }

    private func record(_ seen: String) {
        lock.lock()
        defer { lock.unlock() }
        sampleCount += 1
        if seen != expected {
            mismatchCount += 1
            if firstMismatch == nil {
                firstMismatch = seen
            }
        }
    }
}

/// Changes the process's current directory for the duration of one test and restores it after.
private func withCurrentDirectory<T>(_ directory: URL, _ body: () throws -> T) throws -> T {
    let original = FileManager.default.currentDirectoryPath
    #expect(FileManager.default.changeCurrentDirectoryPath(directory.path))
    defer { _ = FileManager.default.changeCurrentDirectoryPath(original) }
    return try body()
}

// These share the renderer with the other integration tests: virglrenderer is process-wide, so
// this extension lives in the serialized VirglRendererIntegrationTests suite and never overlaps
// another renderer.
extension VirglRendererIntegrationTests {

    @Test("the process's current directory never changes while the renderer opens and initialises")
    func currentDirectoryUnchangedDuringOpen() throws {
        let original = try #require(processCurrentDirectory())
        let sampler = CwdSampler(expected: original)
        sampler.start()
        // Let the sampler run for a moment before the renderer starts, so the first samples are
        // taken with the original directory in place.
        Thread.sleep(forTimeInterval: 0.01)

        let backend: VirglRendererBackend
        do {
            backend = try VirglRendererBackend.open(prefix: cwdTestPrefix)
        } catch {
            sampler.stop()
            throw error
        }
        let contextCreated = backend.createContext(id: 3, capsetID: 7, name: "secant-test-cwd-sampler")
        backend.destroyContext(id: 3)
        backend.close()
        sampler.stop()

        let result = sampler.summary
        #expect(result.samples > 0)
        #expect(contextCreated == 0)
        #expect(result.mismatches == 0, "cwd differed from \(original) in \(result.mismatches) of \(result.samples) samples, first: \(result.first ?? "-")")
        #expect(processCurrentDirectory() == original)
    }

    @Test("the renderer opens and does a 2D round trip while the process is in a directory unrelated to the prefix")
    func openAndRoundTripFromUnrelatedDirectory() throws {
        let unrelated = FileManager.default.temporaryDirectory
            .appendingPathComponent("secant-virgl-cwd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: unrelated) }

        try withCurrentDirectory(unrelated) {
            let before = processCurrentDirectory()
            let backend = try VirglRendererBackend.open(prefix: cwdTestPrefix)
            defer { backend.close() }
            #expect(processCurrentDirectory() == before)

            let width: UInt32 = 32, height: UInt32 = 32
            let stride = Int(width) * 4
            let byteCount = stride * Int(height)
            let source = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
            let readback = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
            defer {
                source.deallocate()
                readback.deallocate()
            }
            let pattern = source.bindMemory(to: UInt8.self, capacity: byteCount)
            for index in 0..<byteCount {
                pattern[index] = UInt8(truncatingIfNeeded: index &* 17 &+ 3)
            }
            readback.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)

            let resource: UInt32 = 6
            #expect(backend.createResource2D(resourceID: resource, format: 1, width: width, height: height) == 0)
            #expect(backend.attachBacking(resourceID: resource,
                                          iovecs: [GPUHostIOVec(base: source, length: byteCount)]) == 0)
            let box = GPUBox(x: 0, y: 0, z: 0, width: width, height: height, depth: 1)
            #expect(backend.transferToHost3D(GPUTransfer3D(context: 0, resourceID: resource, box: box,
                                                           offset: 0, level: 0, stride: UInt32(stride),
                                                           layerStride: 0)) == 0)
            #expect(backend.readPixels(resourceID: resource, width: width, height: height,
                                       stride: stride, destination: readback))
            #expect(memcmp(source, readback, byteCount) == 0)
            backend.detachBacking(resourceID: resource)
            backend.unrefResource(resource)
        }
    }
}
