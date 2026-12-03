#if !DEBUG
import Foundation
import Testing
@testable import SecantVirgl
import SecantCore

private let benchGPUDepsPrefix: URL = secantTestGPUDepsPrefix()
private let benchLibrariesPresent: Bool = FileManager.default.fileExists(
    atPath: benchGPUDepsPrefix.appendingPathComponent("lib/libvirglrenderer.dylib").path)

/// Release-mode benchmarks against the real virglrenderer + ANGLE/Metal libraries.
/// Run with:
/// `SECANT_TEST_GPU_DEPS="$PWD/build/Intersect Desktop.app/Contents/Resources/gpu-deps" swift test -c release --filter GamePerfVirglBenchmark`
@Suite("GamePerfVirglBenchmark", .serialized, .enabled(if: benchLibrariesPresent))
struct GamePerfVirglBenchmark {

    private static func report(_ label: String, nanos: [UInt64]) {
        guard !nanos.isEmpty else { return }
        let sorted = nanos.sorted()
        let p50 = Double(sorted[sorted.count / 2]) / 1_000.0
        let p95 = Double(sorted[(sorted.count * 95) / 100]) / 1_000.0
        let p99 = Double(sorted[(sorted.count * 99) / 100]) / 1_000.0
        let maxUs = Double(sorted.last ?? 0) / 1_000.0
        let sumMs = Double(sorted.reduce(0, +)) / 1_000_000.0
        print(String(format: "[perf] %-42@ p50=%7.2f us  p95=%7.2f us  p99=%7.2f us  max=%8.2f us  total=%7.2f ms",
                     label as NSString, p50, p95, p99, maxUs, sumMs))
    }

    @Test("Real virglrenderer scanoutTexture 2D resource lookup x1000")
    func realScanoutTextureLookup() throws {
        let backend = try VirglRendererBackend.open(prefix: benchGPUDepsPrefix)
        defer { backend.close() }

        let rc = backend.createResource2D(resourceID: 100, format: 1, width: 1920, height: 1080)
        #expect(rc == 0)
        defer { backend.unrefResource(100) }

        // Warm-up
        for _ in 0..<10 {
            _ = backend.scanoutTexture(resourceID: 100, layout: nil)
        }

        var samples: [UInt64] = []
        samples.reserveCapacity(1000)
        for _ in 0..<1000 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let tex = backend.scanoutTexture(resourceID: 100, layout: nil)
            samples.append(DispatchTime.now().uptimeNanoseconds &- t0)
            #expect(tex != nil)
        }
        Self.report("real virgl scanoutTexture(2D) x1000", nanos: samples)
    }
}
#endif
