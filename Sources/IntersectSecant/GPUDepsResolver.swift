// Finds the gpu-deps prefix that holds the 3D renderer libraries.

import Foundation

/// Resolves the prefix `scripts/build-gpu-deps.sh` filled, for a Secant VM with 3D graphics.
///
/// Candidates are tried in order and the first one holding `lib/libvirglrenderer.dylib` wins:
/// 1. `INTERSECT_GPU_DEPS`, when set and non-empty;
/// 2. `gpu-deps` inside the app bundle's resources.
public enum GPUDepsResolver {
    /// The environment variable naming a prefix.
    public static let environmentKey = "INTERSECT_GPU_DEPS"

    /// The folder name of the prefix inside the app's resources.
    public static let resourceFolderName = "gpu-deps"

    /// The file, relative to a prefix, that makes the prefix count as present.
    public static let sentinelPath = "lib/libvirglrenderer.dylib"

    /// Returns the first candidate prefix that holds the renderer library.
    ///
    /// - Parameters:
    ///   - environment: the process environment; only `INTERSECT_GPU_DEPS` is read.
    ///   - resourcesURL: the app bundle's resources folder, nil when there is none.
    ///   - fileExists: whether a path exists; injected so tests never touch the filesystem.
    /// - Throws: `SecantBackendError.gpuDepsNotFound` listing every path tried.
    public static func resolve(
        environment: [String: String],
        resourcesURL: URL?,
        fileExists: (String) -> Bool
    ) throws -> URL {
        var candidates: [URL] = []
        if let value = environment[environmentKey], !value.isEmpty {
            candidates.append(URL(fileURLWithPath: value, isDirectory: true))
        }
        if let resourcesURL {
            candidates.append(resourcesURL.appendingPathComponent(resourceFolderName, isDirectory: true))
        }

        for candidate in candidates where fileExists(candidate.appendingPathComponent(sentinelPath).path) {
            return candidate
        }
        throw SecantBackendError.gpuDepsNotFound(searched: candidates.map(\.path))
    }
}
