// Tests that a definition's display size overrides the launch options' frame size.

import Foundation
import Testing
import IntersectCore
import SecantMachine
@testable import IntersectSecant

private func makeBundle(in base: URL, display: DisplayDefinition?) throws -> VMBundle {
    var definition = VMDefinition(
        name: "win11",
        guest: .windowsARM,
        backend: .intersect,
        cpuCount: 4,
        memoryMiB: 8192,
        disks: [DiskDefinition(path: "disks/system.img", sizeGiB: 64)]
    )
    definition.display = display
    let store = VMStore(rootDirectory: base.appendingPathComponent("root", isDirectory: true))
    let bundle = try store.create(definition)
    let secant = bundle.url.appendingPathComponent("secant", isDirectory: true)
    try FileManager.default.createDirectory(at: secant, withIntermediateDirectories: true)
    try Data("firmware".utf8).write(to: secant.appendingPathComponent("SECANT_EFI.fd"))
    return bundle
}

@Suite("SecantLaunchPlanner display")
struct SecantLaunchPlannerDisplayTests {

    @Test("the definition's display overrides the options' frame size for virtio-gpu")
    func displayOverridesOptionsForVirtioGPU() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SecantLaunchPlannerDisplayTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base, display: DisplayDefinition(width: 2560, height: 1440))

        let plan = try SecantLaunchPlanner.makePlan(bundle: bundle, options: SecantLaunchOptions())

        #expect(plan.configuration.virtioGPUSize == SecantDisplaySize(width: 2560, height: 1440))
        #expect(plan.configuration.displaySize == SecantDisplaySize(width: 2560, height: 1440))
    }

    @Test("the definition's display overrides the options' frame size for ramfb")
    func displayOverridesOptionsForRamFB() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SecantLaunchPlannerDisplayTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base, display: DisplayDefinition(width: 1280, height: 720))

        var options = SecantLaunchOptions(graphics: .ramfb)
        options.displaySize = SecantDisplaySize(width: 1024, height: 768)
        let plan = try SecantLaunchPlanner.makePlan(bundle: bundle, options: options)

        #expect(plan.configuration.displaySize == SecantDisplaySize(width: 1280, height: 720))
        #expect(plan.configuration.virtioGPUSize == nil)
    }

    @Test("without a definition display the options' frame size is used")
    func absentDisplayKeepsOptions() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SecantLaunchPlannerDisplayTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let bundle = try makeBundle(in: base, display: nil)

        var options = SecantLaunchOptions()
        options.displaySize = SecantDisplaySize(width: 1280, height: 720)
        let plan = try SecantLaunchPlanner.makePlan(bundle: bundle, options: options)

        #expect(plan.configuration.displaySize == SecantDisplaySize(width: 1280, height: 720))
    }
}
