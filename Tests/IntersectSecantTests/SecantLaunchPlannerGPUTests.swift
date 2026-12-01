// Tests that a definition's virtio-gpu 3D flag maps to the 3D configuration the CLI uses.

import Foundation
import Testing
import IntersectCore
import SecantMachine
@testable import IntersectSecant

private let gpuResources = URL(fileURLWithPath: "/Applications/Intersect Desktop.app/Contents/Resources", isDirectory: true)
private let gpuBundlePrefix = "/Applications/Intersect Desktop.app/Contents/Resources/gpu-deps"
private let gpuEnvPrefix = "/opt/secant/gpu-deps"

private func makeGPUBundle(in base: URL, virtioGPU3D: Bool?) throws -> VMBundle {
    var definition = VMDefinition(
        name: "win11",
        guest: .windowsARM,
        backend: .intersect,
        cpuCount: 4,
        memoryMiB: 8192,
        disks: [DiskDefinition(path: "disks/system.img", sizeGiB: 64)]
    )
    definition.virtioGPU3D = virtioGPU3D
    let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
    let bundle = try store.create(definition)
    let secant = bundle.url.appendingPathComponent("secant", isDirectory: true)
    try FileManager.default.createDirectory(at: secant, withIntermediateDirectories: true)
    try Data("firmware".utf8).write(to: secant.appendingPathComponent("SECANT_EFI.fd"))
    return bundle
}

/// A file-exists check that reports the renderer library present only under the listed prefixes.
private func rendererPresent(under prefixes: [String]) -> (String) -> Bool {
    let sentinels = Set(prefixes.map { $0 + "/lib/libvirglrenderer.dylib" })
    return { sentinels.contains($0) }
}

private func withBundle<T>(_ body: (URL) throws -> T) rethrows -> T {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("SecantLaunchPlannerGPUTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: base) }
    return try body(base)
}

@Suite("SecantLaunchPlanner virtio-gpu 3D")
struct SecantLaunchPlannerGPUTests {

    @Test("3D off with virtio-gpu gives today's configuration and never looks for gpu-deps")
    func threeDOffKeepsToday() throws {
        try withBundle { base in
            let bundle = try makeGPUBundle(in: base, virtioGPU3D: nil)

            let plan = try SecantLaunchPlanner.makePlan(
                bundle: bundle,
                options: SecantLaunchOptions(graphics: .virtioGPU),
                environment: ["INTERSECT_GPU_DEPS": gpuEnvPrefix],
                resourcesURL: gpuResources,
                fileExists: { _ in
                    Issue.record("the file-exists check must not run when 3D is off")
                    return false
                }
            )

            #expect(plan.configuration.virtioGPUSize != nil)
            #expect(plan.configuration.gpuBootFramebuffer == true)
            #expect(plan.configuration.virtioGPU3D == false)
            #expect(plan.configuration.gpuDepsPrefix == nil)
        }
    }

    @Test("an explicit false is the same as absent")
    func explicitFalseIsOff() throws {
        try withBundle { base in
            let bundle = try makeGPUBundle(in: base, virtioGPU3D: false)

            let plan = try SecantLaunchPlanner.makePlan(
                bundle: bundle,
                options: SecantLaunchOptions(graphics: .virtioGPU),
                environment: [:],
                resourcesURL: nil,
                fileExists: { _ in false }
            )

            #expect(plan.configuration.virtioGPU3D == false)
            #expect(plan.configuration.gpuDepsPrefix == nil)
        }
    }

    @Test("3D on with virtio-gpu sets the 3D flags and the resolved prefix")
    func threeDOnSetsPrefix() throws {
        try withBundle { base in
            let bundle = try makeGPUBundle(in: base, virtioGPU3D: true)

            let plan = try SecantLaunchPlanner.makePlan(
                bundle: bundle,
                options: SecantLaunchOptions(graphics: .virtioGPU),
                environment: ["INTERSECT_GPU_DEPS": gpuEnvPrefix],
                resourcesURL: gpuResources,
                fileExists: rendererPresent(under: [gpuEnvPrefix])
            )

            #expect(plan.configuration.virtioGPU3D == true)
            #expect(plan.configuration.gpuBootFramebuffer == true)
            #expect(plan.configuration.gpuDepsPrefix?.path == gpuEnvPrefix)
            #expect(plan.configuration.virtioGPUSize != nil)
        }
    }

    @Test("3D on falls back to the app bundle's gpu-deps")
    func threeDOnUsesBundlePrefix() throws {
        try withBundle { base in
            let bundle = try makeGPUBundle(in: base, virtioGPU3D: true)

            let plan = try SecantLaunchPlanner.makePlan(
                bundle: bundle,
                options: SecantLaunchOptions(graphics: .virtioGPU),
                environment: [:],
                resourcesURL: gpuResources,
                fileExists: rendererPresent(under: [gpuBundlePrefix])
            )

            #expect(plan.configuration.gpuDepsPrefix?.path == gpuBundlePrefix)
        }
    }

    @Test("3D on with ramfb is a planner error")
    func threeDOnRamFBIsError() throws {
        try withBundle { base in
            let bundle = try makeGPUBundle(in: base, virtioGPU3D: true)

            #expect(throws: SecantBackendError.virtioGPU3DNeedsVirtioGPU) {
                try SecantLaunchPlanner.makePlan(
                    bundle: bundle,
                    options: SecantLaunchOptions(graphics: .ramfb),
                    environment: ["INTERSECT_GPU_DEPS": gpuEnvPrefix],
                    resourcesURL: gpuResources,
                    fileExists: rendererPresent(under: [gpuEnvPrefix])
                )
            }
        }
    }

    @Test("3D on with no gpu-deps prefix is a planner error that lists the paths tried")
    func threeDOnWithoutPrefixIsError() throws {
        try withBundle { base in
            let bundle = try makeGPUBundle(in: base, virtioGPU3D: true)

            #expect(throws: SecantBackendError.gpuDepsNotFound(searched: [gpuEnvPrefix, gpuBundlePrefix])) {
                try SecantLaunchPlanner.makePlan(
                    bundle: bundle,
                    options: SecantLaunchOptions(graphics: .virtioGPU),
                    environment: ["INTERSECT_GPU_DEPS": gpuEnvPrefix],
                    resourcesURL: gpuResources,
                    fileExists: rendererPresent(under: [])
                )
            }
        }
    }
}
