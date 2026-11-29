import Foundation
import Testing

@testable import SecantMachine

@Suite("SecantMachineConfiguration")
struct SecantMachineConfigurationTests {

    // MARK: - Helpers

    /// The error `validate()` throws for a configuration, or nil when it passes.
    private func validationError(_ configuration: SecantMachineConfiguration) -> SecantConfigurationError? {
        do {
            try configuration.validate()
            return nil
        } catch {
            return error
        }
    }

    private func firmwareConfiguration() -> SecantMachineConfiguration {
        var configuration = SecantMachineConfiguration()
        configuration.firmwarePath = "code.fd"
        configuration.varsPath = "vars.fd"
        return configuration
    }

    private func kernelConfiguration() -> SecantMachineConfiguration {
        var configuration = SecantMachineConfiguration()
        configuration.kernelPath = "Image"
        return configuration
    }

    // MARK: - Defaults

    @Test("defaults match the CLI defaults")
    func defaults() {
        let configuration = SecantMachineConfiguration()
        #expect(configuration.kernelPath == nil)
        #expect(configuration.initrdPath == nil)
        #expect(configuration.append == "console=ttyAMA0 earlycon=pl011,0x9000000")
        #expect(configuration.appendGiven == false)
        #expect(configuration.firmwarePath == nil)
        #expect(configuration.varsPath == nil)
        #expect(configuration.memoryMiB == 4096)
        #expect(configuration.cpuCount == 1)
        #expect(configuration.diskPath == nil)
        #expect(configuration.diskReadOnly == false)
        #expect(configuration.noACPI == false)
        #expect(configuration.noReboot == false)
        #expect(configuration.nvmePath == nil)
        #expect(configuration.nvmeReadOnly == false)
        #expect(configuration.usbCDROMPath == nil)
        #expect(configuration.usbAnswerMediaPath == nil)
        #expect(configuration.usbInput == false)
        #expect(configuration.usbNet == false)
        #expect(configuration.virtioGPUSize == nil)
        #expect(configuration.gpuBootFramebuffer == false)
        #expect(configuration.virtioGPU3D == false)
        #expect(configuration.displaySize == nil)
        #expect(configuration.clipboard == false)
        #expect(configuration.sharePath == nil)
        #expect(configuration.shareReadOnly == false)
        #expect(configuration.bootMenuWaitMs == 0)
    }

    @Test("the CPU cap is 8")
    func maximumCPUCount() {
        #expect(SecantMachineConfiguration.maximumCPUCount == 8)
    }

    // MARK: - Valid configurations

    @Test("a firmware configuration passes")
    func validFirmware() {
        #expect(validationError(firmwareConfiguration()) == nil)
    }

    @Test("a kernel configuration passes")
    func validKernel() {
        #expect(validationError(kernelConfiguration()) == nil)
    }

    @Test("firmware with no-ACPI passes")
    func validFirmwareNoACPI() {
        var configuration = firmwareConfiguration()
        configuration.noACPI = true
        #expect(validationError(configuration) == nil)
    }

    @Test("boundary values pass: 64 MiB of RAM and 8 vCPUs")
    func validBoundaries() {
        var configuration = kernelConfiguration()
        configuration.memoryMiB = 64
        configuration.cpuCount = 8
        #expect(validationError(configuration) == nil)
    }

    @Test("gpu boot framebuffer passes with virtio-gpu")
    func validGPUBootFramebuffer() {
        var configuration = firmwareConfiguration()
        configuration.gpuBootFramebuffer = true
        configuration.virtioGPUSize = SecantDisplaySize(width: 1920, height: 1080)
        #expect(validationError(configuration) == nil)
    }

    // MARK: - Boot source

    @Test("an empty configuration needs a kernel or firmware, with no message")
    func kernelOrFirmwareRequired() {
        let error = validationError(SecantMachineConfiguration())
        #expect(error == .kernelOrFirmwareRequired)
        #expect(error?.description == "")
    }

    @Test("firmware refuses a kernel")
    func firmwareWithKernel() {
        var configuration = firmwareConfiguration()
        configuration.kernelPath = "Image"
        #expect(validationError(configuration) == .firmwareWithKernelOptions)
    }

    @Test("firmware refuses an initrd")
    func firmwareWithInitrd() {
        var configuration = firmwareConfiguration()
        configuration.initrdPath = "initrd"
        #expect(validationError(configuration) == .firmwareWithKernelOptions)
    }

    @Test("firmware refuses an explicit append")
    func firmwareWithAppend() {
        var configuration = firmwareConfiguration()
        configuration.appendGiven = true
        #expect(validationError(configuration) == .firmwareWithKernelOptions)
    }

    @Test("firmware requires vars")
    func firmwareRequiresVars() {
        var configuration = SecantMachineConfiguration()
        configuration.firmwarePath = "code.fd"
        #expect(validationError(configuration) == .firmwareRequiresVars)
    }

    @Test("vars are refused without firmware")
    func varsOnlyWithFirmware() {
        var configuration = kernelConfiguration()
        configuration.varsPath = "vars.fd"
        #expect(validationError(configuration) == .varsOnlyWithFirmware)
    }

    @Test("no-ACPI is refused without firmware")
    func noACPIOnlyWithFirmware() {
        var configuration = kernelConfiguration()
        configuration.noACPI = true
        #expect(validationError(configuration) == .noACPIOnlyWithFirmware)
    }

    // MARK: - Graphics

    @Test("gpu boot framebuffer needs virtio-gpu")
    func gpuBootFramebufferNeedsVirtioGPU() {
        var configuration = firmwareConfiguration()
        configuration.gpuBootFramebuffer = true
        #expect(validationError(configuration) == .gpuBootFramebufferNeedsVirtioGPU)
    }

    @Test("virtio-gpu 3D needs virtio-gpu")
    func virtioGPU3DNeedsVirtioGPU() {
        var configuration = firmwareConfiguration()
        configuration.virtioGPU3D = true
        #expect(validationError(configuration) == .virtioGPU3DNeedsVirtioGPU)
    }

    @Test("virtio-gpu 3D passes with virtio-gpu")
    func validVirtioGPU3D() {
        var configuration = firmwareConfiguration()
        configuration.virtioGPU3D = true
        configuration.virtioGPUSize = SecantDisplaySize(width: 1920, height: 1080)
        #expect(validationError(configuration) == nil)
    }

    @Test("--gpu-deps needs --virtio-gpu-3d")
    func gpuDepsNeeds3D() {
        var configuration = firmwareConfiguration()
        configuration.virtioGPUSize = SecantDisplaySize(width: 1920, height: 1080)
        configuration.gpuDepsPrefix = URL(fileURLWithPath: "/opt/gpu-deps", isDirectory: true)
        #expect(validationError(configuration) == .gpuDepsNeeds3D)
        #expect(SecantConfigurationError.gpuDepsNeeds3D.description == "--gpu-deps needs --virtio-gpu-3d")
    }

    @Test("--gpu-deps passes with virtio-gpu 3D")
    func validGPUDeps() {
        var configuration = firmwareConfiguration()
        configuration.virtioGPU3D = true
        configuration.virtioGPUSize = SecantDisplaySize(width: 1920, height: 1080)
        configuration.gpuDepsPrefix = URL(fileURLWithPath: "/opt/gpu-deps", isDirectory: true)
        #expect(validationError(configuration) == nil)
    }

    @Test("SECANT_GPU_DEPS fills the prefix only for 3D, and an explicit prefix wins")
    func gpuDepsEnvironmentFallback() {
        var threeD = kernelConfiguration()
        threeD.virtioGPUSize = SecantDisplaySize(width: 1920, height: 1080)
        threeD.virtioGPU3D = true
        let environment = ["SECANT_GPU_DEPS": "/opt/from-env"]

        #expect(threeD.resolvingGPUDeps(environment: environment).gpuDepsPrefix?.path == "/opt/from-env")
        #expect(threeD.resolvingGPUDeps(environment: [:]).gpuDepsPrefix == nil)
        #expect(threeD.resolvingGPUDeps(environment: ["SECANT_GPU_DEPS": ""]).gpuDepsPrefix == nil)

        var explicit = threeD
        explicit.gpuDepsPrefix = URL(fileURLWithPath: "/opt/explicit", isDirectory: true)
        #expect(explicit.resolvingGPUDeps(environment: environment).gpuDepsPrefix?.path == "/opt/explicit")

        var twoD = kernelConfiguration()
        twoD.virtioGPUSize = SecantDisplaySize(width: 1920, height: 1080)
        #expect(twoD.resolvingGPUDeps(environment: environment).gpuDepsPrefix == nil)
    }

    @Test("the gpu flag is checked before the boot source")
    func gpuFlagCheckedFirst() {
        var configuration = SecantMachineConfiguration()
        configuration.gpuBootFramebuffer = true
        #expect(validationError(configuration) == .gpuBootFramebufferNeedsVirtioGPU)
    }

    // MARK: - Memory and CPUs

    @Test("guest RAM below 64 MiB is refused")
    func memoryBelowMinimum() {
        var configuration = kernelConfiguration()
        configuration.memoryMiB = 63
        #expect(validationError(configuration) == .memoryBelowMinimum)
    }

    @Test("zero vCPUs is refused")
    func zeroCPUs() {
        var configuration = kernelConfiguration()
        configuration.cpuCount = 0
        #expect(validationError(configuration) == .cpuCountOutOfRange(0))
    }

    @Test("nine vCPUs is refused")
    func tooManyCPUs() {
        var configuration = kernelConfiguration()
        configuration.cpuCount = 9
        #expect(validationError(configuration) == .cpuCountOutOfRange(9))
    }

    // MARK: - Messages

    @Test("messages match the CLI's text, without the ERROR prefix")
    func messages() {
        #expect(SecantConfigurationError.firmwareWithKernelOptions.description
            == "--firmware cannot be combined with --kernel, --initrd or --append")
        #expect(SecantConfigurationError.firmwareRequiresVars.description
            == "--firmware requires --vars")
        #expect(SecantConfigurationError.varsOnlyWithFirmware.description
            == "--vars is only valid with --firmware")
        #expect(SecantConfigurationError.noACPIOnlyWithFirmware.description
            == "--no-acpi is only valid with --firmware")
        #expect(SecantConfigurationError.gpuBootFramebufferNeedsVirtioGPU.description
            == "--gpu-boot-framebuffer needs --virtio-gpu")
        #expect(SecantConfigurationError.virtioGPU3DNeedsVirtioGPU.description
            == "--virtio-gpu-3d needs --virtio-gpu")
        #expect(SecantConfigurationError.memoryBelowMinimum.description
            == "--memory-mib must be at least 64")
        #expect(SecantConfigurationError.cpuCountOutOfRange(9).description
            == "--cpus expects 1...8, got 9")
    }
}
