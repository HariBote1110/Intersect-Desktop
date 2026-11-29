import Testing

@testable import SecantMachine

@Suite("64 bit PCI window plan")
struct HighMemoryWindowPlanTests {
    @Test("With a 40 bit or larger IPA the window is 256 GiB at 512 GiB and the IPA is 40 bits")
    func fortyBitIPA() throws {
        for maximum: UInt32 in [40, 42, 48] {
            let plan = try pciHighWindowPlan(maximumIPABits: maximum, ramEnd: 0x8000_0000).get()
            #expect(plan.ipaBits == 40)
            #expect(plan.window == 0x80_0000_0000..<0xC0_0000_0000)
        }
    }

    @Test("With a 36 bit IPA the window is 32 GiB at 32 GiB and the IPA is the maximum")
    func thirtySixBitIPA() throws {
        let plan = try pciHighWindowPlan(maximumIPABits: 36, ramEnd: 0x8000_0000).get()
        #expect(plan.ipaBits == 36)
        #expect(plan.window == 0x8_0000_0000..<0x10_0000_0000)
    }

    @Test("Guest RAM that reaches the 36 bit window is refused with a clear error")
    func ramOverlapsWindow() {
        let result = pciHighWindowPlan(maximumIPABits: 36, ramEnd: 0x9_0000_0000)
        #expect(result == .failure(.ramOverlapsWindow(ramEnd: 0x9_0000_0000, windowBase: 0x8_0000_0000)))
    }

    @Test("An IPA smaller than 36 bits cannot hold the window")
    func ipaTooSmall() {
        let result = pciHighWindowPlan(maximumIPABits: 35, ramEnd: 0x8000_0000)
        #expect(result == .failure(.ipaTooSmall(maximumIPABits: 35)))
    }

    @Test("The CLI size of the host visible memory accepts powers of two from 64 MiB to 64 GiB")
    func hostMemoryParsing() {
        #expect(parseVirtioGPUHostMemory("8G") == 8 << 30)
        #expect(parseVirtioGPUHostMemory("8g") == 8 << 30)
        #expect(parseVirtioGPUHostMemory("1G") == 1 << 30)
        #expect(parseVirtioGPUHostMemory("512M") == 512 << 20)
        #expect(parseVirtioGPUHostMemory("64M") == 64 << 20)
        #expect(parseVirtioGPUHostMemory("64G") == 64 << 30)
        #expect(parseVirtioGPUHostMemory("32M") == nil)
        #expect(parseVirtioGPUHostMemory("128G") == nil)
        #expect(parseVirtioGPUHostMemory("3G") == nil)
        #expect(parseVirtioGPUHostMemory("") == nil)
        #expect(parseVirtioGPUHostMemory("abc") == nil)
    }

    @Test("--virtio-gpu-hostmem needs --virtio-gpu-3d")
    func hostMemoryNeeds3D() {
        var configuration = SecantMachineConfiguration()
        configuration.virtioGPUSize = SecantDisplaySize(width: 1920, height: 1080)
        configuration.virtioGPUHostMemory = 1 << 30
        #expect(gpuFlagError(configuration) == .virtioGPUHostMemoryNeeds3D)

        configuration.virtioGPU3D = true
        #expect(gpuFlagError(configuration) == nil)
    }

    private func gpuFlagError(_ configuration: SecantMachineConfiguration) -> SecantConfigurationError? {
        do {
            try configuration.validateGPUFlags()
            return nil
        } catch {
            return error
        }
    }
}
