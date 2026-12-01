// Tests for GPUDepsResolver: the gpu-deps prefix is the first candidate with lib/libvirglrenderer.dylib.
// No real filesystem is touched: the file-exists check is injected.

import Foundation
import Testing
@testable import IntersectSecant

private let bundleResources = URL(fileURLWithPath: "/Applications/Intersect Desktop.app/Contents/Resources", isDirectory: true)
private let bundlePrefixPath = "/Applications/Intersect Desktop.app/Contents/Resources/gpu-deps"
private let envPrefixPath = "/opt/secant/gpu-deps"

/// A file-exists check that reports the sentinel present only under the listed prefixes.
private func sentinelExists(under prefixes: [String]) -> (String) -> Bool {
    let sentinels = Set(prefixes.map { $0 + "/lib/libvirglrenderer.dylib" })
    return { sentinels.contains($0) }
}

@Suite("GPUDepsResolver")
struct GPUDepsResolverTests {

    @Test("INTERSECT_GPU_DEPS wins when its prefix holds the renderer library")
    func environmentWins() throws {
        let prefix = try GPUDepsResolver.resolve(
            environment: ["INTERSECT_GPU_DEPS": envPrefixPath],
            resourcesURL: bundleResources,
            fileExists: sentinelExists(under: [envPrefixPath, bundlePrefixPath])
        )

        #expect(prefix.path == envPrefixPath)
    }

    @Test("the app bundle's gpu-deps is used when the environment variable is unset")
    func bundleUsedWithoutEnvironment() throws {
        let prefix = try GPUDepsResolver.resolve(
            environment: [:],
            resourcesURL: bundleResources,
            fileExists: sentinelExists(under: [bundlePrefixPath])
        )

        #expect(prefix.path == bundlePrefixPath)
    }

    @Test("an empty INTERSECT_GPU_DEPS is ignored and the bundle is tried")
    func emptyEnvironmentIgnored() throws {
        let prefix = try GPUDepsResolver.resolve(
            environment: ["INTERSECT_GPU_DEPS": ""],
            resourcesURL: bundleResources,
            fileExists: sentinelExists(under: [bundlePrefixPath])
        )

        #expect(prefix.path == bundlePrefixPath)
    }

    @Test("an environment prefix without the renderer library falls through to the bundle")
    func environmentWithoutSentinelFallsThrough() throws {
        let prefix = try GPUDepsResolver.resolve(
            environment: ["INTERSECT_GPU_DEPS": envPrefixPath],
            resourcesURL: bundleResources,
            fileExists: sentinelExists(under: [bundlePrefixPath])
        )

        #expect(prefix.path == bundlePrefixPath)
    }

    @Test("when nothing is present the error lists every path tried, in order")
    func nothingPresentListsPaths() {
        #expect(throws: SecantBackendError.gpuDepsNotFound(searched: [envPrefixPath, bundlePrefixPath])) {
            try GPUDepsResolver.resolve(
                environment: ["INTERSECT_GPU_DEPS": envPrefixPath],
                resourcesURL: bundleResources,
                fileExists: sentinelExists(under: [])
            )
        }
    }

    @Test("without an app resources URL only the environment is tried")
    func noResourcesURL() {
        #expect(throws: SecantBackendError.gpuDepsNotFound(searched: [envPrefixPath])) {
            try GPUDepsResolver.resolve(
                environment: ["INTERSECT_GPU_DEPS": envPrefixPath],
                resourcesURL: nil,
                fileExists: sentinelExists(under: [])
            )
        }
    }

    @Test("with nothing to try the error lists no paths")
    func nothingToTry() {
        #expect(throws: SecantBackendError.gpuDepsNotFound(searched: [])) {
            try GPUDepsResolver.resolve(
                environment: [:],
                resourcesURL: nil,
                fileExists: sentinelExists(under: [])
            )
        }
    }

    @Test("the sentinel is lib/libvirglrenderer.dylib under the prefix, not the prefix itself")
    func sentinelPath() throws {
        var checked: [String] = []
        _ = try? GPUDepsResolver.resolve(
            environment: ["INTERSECT_GPU_DEPS": envPrefixPath],
            resourcesURL: nil,
            fileExists: { path in
                checked.append(path)
                return false
            }
        )

        #expect(checked == [envPrefixPath + "/lib/libvirglrenderer.dylib"])
    }
}
