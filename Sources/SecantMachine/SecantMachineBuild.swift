import Darwin
import Foundation
import Hypervisor
import SecantCore
import SecantNAT
import SecantVirgl

// MARK: - Set-up (S6)
//
// `build(diagnostics:)` is the machine's set-up, in the order the CLI always ran
// it. Each phase is one private method. The values that the thread start, the run
// loop and the teardown need are stored properties of SecantMachine; a value that
// only one phase uses stays local to that phase.

extension SecantMachine {
    /// Sets the machine up: checks the layout, loads the boot images, creates the VM,
    /// the GIC and guest RAM, writes the boot images, maps the flash and creates every
    /// device. Nothing runs until the caller starts the vCPUs.
    /// A failure part-way releases what was made (the VM included), so that the process
    /// can build another machine. Call once per machine, and not while `stop()` runs.
    package func build(diagnostics: SecantDiagnostics) throws {
        try lifecycleMutex.withLock {
            guard lifecycle == .idle else {
                throw SecantMachineError.failed("build() runs once per machine")
            }
        }
        do {
            try configuration.validate()
            try prepareMachine(diagnostics: diagnostics)
            try loadBootImages()
            try openDisk()
            try checkGICGeometry()
            try checkMSIFrame()
            try layOutMemory()
            try createVirtualMachine()
            try writeBootImages()
            try mapFlash()
            try attachPlatformDevices()
            try attachTPM()
            try attachFwCfg(diagnostics: diagnostics)
            try attachNVMe()
            try attachUSBDevices()
            try attachVirtioDevices()
            attachAudio()
            assembleDevices()
        } catch {
            releaseResources()
            variableStore = nil
            throw error
        }
        lifecycleMutex.withLock { lifecycle = .built }
    }

    /// The guest RAM address as a host pointer.
    private func guestPointer(_ guestAddress: UInt64) -> UnsafeMutableRawPointer {
        ramPointer.advanced(by: Int(guestAddress - ramBase))
    }

    // MARK: Phase: flags, global settings and the address map

    private func prepareMachine(diagnostics: SecantDiagnostics) throws {
        let firmwareMode = configuration.firmwarePath != nil
        firmwareBootMode = firmwareMode
        rebootOnReset = !configuration.noReboot
        // fw_cfg, the ACPI/SMBIOS tables and the MSI frame all arrive together: with
        // `--no-acpi` the machine is the V3 one, which the guest boots from the DT.
        fwCfgBootMode = firmwareMode && !configuration.noACPI
        fwCfgTrace = diagnostics.traceFwCfg
        if diagnostics.traceMMIOStats {
            mmioStatistics.enable()
        }
        control.configure(cpuCount: configuration.cpuCount)
        stateRound = StateSnapshotRound(vcpuCount: configuration.cpuCount)
        stateDumpDirectory = diagnostics.stateDumpDirectory
        stateDumpOriginNanos = monotonicNanos()
        if let directory = diagnostics.stateDumpDirectory {
            try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        }

        let pageSize = UInt64(getpagesize())
        ramSize = configuration.memoryMiB * 1024 * 1024
        guard ramSize % pageSize == 0 else {
            throw SecantMachineError.failed("guest RAM size \(ramSize) is not a multiple of the page size \(pageSize)")
        }

        // The guest physical map must not overlap. Check it before anything runs.
        guard pcieMMIOBase >= gicDistributorBase + 0x0100_0000 else {
            throw SecantMachineError.failed("PCI MMIO window at \(hex(pcieMMIOBase)) overlaps the GIC region")
        }
        guard pcieMMIOBase + pcieMMIOSize <= pcieECAMBase else {
            throw SecantMachineError.failed("PCI MMIO window \(hex(pcieMMIOBase))..\(hex(pcieMMIOBase + pcieMMIOSize))"
                 + " overlaps the ECAM at \(hex(pcieECAMBase))")
        }
        guard pcieECAMBase + pcieECAMSize <= ramBase else {
            throw SecantMachineError.failed("PCIE ECAM \(hex(pcieECAMBase))..\(hex(pcieECAMBase + pcieECAMSize))"
                 + " reaches guest RAM at \(hex(ramBase))")
        }
        guard UInt64(pcieBusCount) * 0x10_0000 == pcieECAMSize else {
            throw SecantMachineError.failed("ECAM size \(hex(pcieECAMSize)) is not \(pcieBusCount) buses of 1 MiB")
        }
    }

    // MARK: Phase: kernel image or firmware

    private func loadBootImages() throws {
        if let firmwarePath = configuration.firmwarePath {
            let data = try readFile(firmwarePath)
            guard !data.isEmpty else {
                throw SecantMachineError.failed("firmware \(firmwarePath) is empty")
            }
            guard UInt64(data.count) <= flashBankSize else {
                throw SecantMachineError.failed("firmware \(firmwarePath) is \(data.count) bytes;"
                     + " bank 0 of the flash is \(flashBankSize) bytes")
            }
            firmwareData = data
            log("[v2] firmware: \(firmwarePath) \(data.count) bytes at \(hex(flashBase)) (read/execute)")
        } else if let kernelPath = configuration.kernelPath {
            let data = try readFile(kernelPath)
            let header = try inspectImageHeader(data)
            kernelData = data
            kernelEntryAddress = ramBase + kernelLoadOffset + header.textOffset
            kernelEndAddress = kernelEntryAddress + header.imageSize
            log("[v2] kernel: \(kernelPath) \(data.count) bytes")
            log("[v2]   text_offset=\(hex(header.textOffset)) image_size=\(hex(header.imageSize))"
                  + " flags=\(hex(header.flags))")

            if let initrdPath = configuration.initrdPath {
                let initrd = try readFile(initrdPath)
                guard !initrd.isEmpty else {
                    throw SecantMachineError.failed("initrd \(initrdPath) is empty")
                }
                initrdData = initrd
                log("[v2] initrd: \(initrdPath) \(initrd.count) bytes")
            }
        }
    }

    // MARK: Phase: disk image

    private func openDisk() throws {
        if let diskPath = configuration.diskPath {
            let flags = configuration.diskReadOnly ? O_RDONLY : O_RDWR
            let descriptor = open(diskPath, flags)
            guard descriptor >= 0 else {
                throw SecantMachineError.failed("cannot open \(diskPath): errno \(errno)")
            }
            var status = stat()
            guard fstat(descriptor, &status) == 0 else {
                throw SecantMachineError.failed("fstat on \(diskPath) failed")
            }
            guard (status.st_mode & S_IFMT) == S_IFREG else {
                throw SecantMachineError.failed("--disk expects a regular file, \(diskPath) is not one")
            }
            let diskSize = UInt64(status.st_size)
            guard diskSize > 0, diskSize % 512 == 0 else {
                close(descriptor)
                throw SecantMachineError.failed("disk image \(diskPath) is \(diskSize) bytes;"
                     + " it must be a non-zero multiple of 512")
            }
            diskDescriptor = descriptor
            log("[v2] disk: \(diskPath) \(diskSize / 1024 / 1024) MiB"
                  + " (\(diskSize / 512) sectors, \(configuration.diskReadOnly ? "read-only" : "read-write"))")
        }
    }

    // MARK: Phase: GIC geometry, verified against the fixed layout

    private func checkGICGeometry() throws {
        var distributorSize = 0
        var distributorAlignment = 0
        var redistributorRegionSize = 0
        var redistributorAlignment = 0
        try check("hv_gic_get_distributor_size", hv_gic_get_distributor_size(&distributorSize))
        try check("hv_gic_get_distributor_base_alignment", hv_gic_get_distributor_base_alignment(&distributorAlignment))
        try check("hv_gic_get_redistributor_region_size", hv_gic_get_redistributor_region_size(&redistributorRegionSize))
        try check("hv_gic_get_redistributor_base_alignment", hv_gic_get_redistributor_base_alignment(&redistributorAlignment))

        log("[v2] GIC distributor: size=\(hex(UInt64(distributorSize)))"
              + " base_alignment=\(hex(UInt64(distributorAlignment)))")
        log("[v2] GIC redistributor: region_size=\(hex(UInt64(redistributorRegionSize)))"
              + " base_alignment=\(hex(UInt64(redistributorAlignment)))")

        guard distributorAlignment > 0, redistributorAlignment > 0 else {
            throw SecantMachineError.failed("GIC reported a zero base alignment (distributor \(distributorAlignment),"
                 + " redistributor \(redistributorAlignment))")
        }
        guard gicDistributorBase % UInt64(distributorAlignment) == 0 else {
            throw SecantMachineError.failed("distributor base \(hex(gicDistributorBase)) is not aligned to \(hex(UInt64(distributorAlignment)))")
        }

        let redistributorSize = UInt64(redistributorRegionSize)
        let redistributorAlignmentValue = UInt64(redistributorAlignment)
        guard redistributorSize <= gicRedistributorMaximumSize else {
            throw SecantMachineError.failed("redistributor region needs \(hex(redistributorSize)) bytes but the design"
                 + " reserves only \(hex(gicRedistributorMaximumSize)) (0x0A00_0000..0x0C00_0000)")
        }
        guard gicRedistributorBase % redistributorAlignmentValue == 0 else {
            throw SecantMachineError.failed("redistributor base \(hex(gicRedistributorBase)) is not aligned to \(hex(redistributorAlignmentValue))")
        }

        // How many vCPUs the GIC can host, from the size of one redistributor.
        var redistributorSizePerVCpu = 0
        try check("hv_gic_get_redistributor_size", hv_gic_get_redistributor_size(&redistributorSizePerVCpu))
        var maximumVCpus: UInt32 = 0
        try check("hv_vm_get_max_vcpu_count", hv_vm_get_max_vcpu_count(&maximumVCpus))
        guard redistributorSizePerVCpu > 0 else {
            throw SecantMachineError.failed("hv_gic_get_redistributor_size reported zero")
        }
        let perVCpuSize = UInt64(redistributorSizePerVCpu)
        let redistributorsThatFit = Int(gicRedistributorMaximumSize / perVCpuSize)
        log("[v2] GIC redistributor: one vCPU takes \(hex(perVCpuSize)) bytes;"
              + " \(redistributorsThatFit) fit in \(hex(gicRedistributorMaximumSize))")
        log("[v2] vCPUs: \(configuration.cpuCount)"
              + " (hypervisor maximum \(maximumVCpus), GIC room \(redistributorsThatFit))")
        guard configuration.cpuCount <= Int(maximumVCpus) else {
            throw SecantMachineError.failed("--cpus \(configuration.cpuCount) exceeds the hypervisor maximum of \(maximumVCpus)")
        }
        guard configuration.cpuCount <= redistributorsThatFit else {
            throw SecantMachineError.failed("--cpus \(configuration.cpuCount) needs \(UInt64(configuration.cpuCount) * perVCpuSize) bytes of"
                 + " redistributor space, but only \(hex(gicRedistributorMaximumSize)) is reserved")
        }

        let distributorEnd = gicDistributorBase + UInt64(distributorSize)
        let redistributorEnd = gicRedistributorBase + redistributorSize
        log("[v2]   distributor \(hex(gicDistributorBase))..\(hex(distributorEnd))"
              + " redistributor \(hex(gicRedistributorBase))..\(hex(redistributorEnd))")

        guard distributorEnd <= gicRedistributorBase else {
            throw SecantMachineError.failed("distributor region \(hex(gicDistributorBase))..\(hex(distributorEnd))"
                 + " overlaps the redistributor base \(hex(gicRedistributorBase))")
        }
        let overlapsUART = gicRedistributorBase < uartBase + uartSize && uartBase < redistributorEnd
        guard !overlapsUART else {
            throw SecantMachineError.failed("redistributor region \(hex(gicRedistributorBase))..\(hex(redistributorEnd))"
                 + " overlaps the UART at \(hex(uartBase))")
        }
        guard redistributorEnd <= pcieMMIOBase else {
            throw SecantMachineError.failed("redistributor region \(hex(gicRedistributorBase))..\(hex(redistributorEnd))"
                 + " reaches the PCI MMIO window at \(hex(pcieMMIOBase))")
        }

        if configuration.tpmStateURL != nil, let problem = tpmPlacementProblem(redistributorEnd: redistributorEnd) {
            throw SecantMachineError.failed(problem)
        }

        gicDistributorSize = distributorSize
        gicRedistributorRegionSize = redistributorRegionSize
        gicPerVCpuRedistributorSize = perVCpuSize
    }

    // MARK: Phase: GIC MSI frame (V4a): size and alignment come from HVF

    private func checkMSIFrame() throws {
        let acpiEnabled = fwCfgBootMode
        var msiRegionSize = 0
        var msiRegionAlignment = 0
        try check("hv_gic_get_msi_region_size", hv_gic_get_msi_region_size(&msiRegionSize))
        try check("hv_gic_get_msi_region_base_alignment",
              hv_gic_get_msi_region_base_alignment(&msiRegionAlignment))
        var spiINTIDBase: UInt32 = 0
        var spiINTIDCount: UInt32 = 0
        try check("hv_gic_get_spi_interrupt_range", hv_gic_get_spi_interrupt_range(&spiINTIDBase, &spiINTIDCount))

        log("[v2] GIC MSI region: size=\(hex(UInt64(msiRegionSize)))"
              + " base_alignment=\(hex(UInt64(msiRegionAlignment)))"
              + " (HVF SPI range \(spiINTIDBase)..\(spiINTIDBase + spiINTIDCount - 1))")
        msiRegionSizeValue = UInt64(msiRegionSize)

        if acpiEnabled {
            guard msiRegionSize > 0, msiRegionAlignment > 0 else {
                throw SecantMachineError.failed("the GIC MSI region reports size \(msiRegionSize) and alignment"
                     + " \(msiRegionAlignment); both must be non-zero")
            }
            let msiSize = UInt64(msiRegionSize)
            let msiAlignment = UInt64(msiRegionAlignment)
            guard msiFrameBase % msiAlignment == 0 else {
                throw SecantMachineError.failed("MSI frame base \(hex(msiFrameBase)) is not aligned to \(hex(msiAlignment))")
            }
            // The frame lives between the distributor and the redistributors, which
            // is the only hole in the interrupt-controller region.
            let distributorEnd = gicDistributorBase + UInt64(gicDistributorSize)
            guard msiFrameBase >= distributorEnd else {
                throw SecantMachineError.failed("MSI frame \(hex(msiFrameBase))..\(hex(msiFrameBase + msiSize)) overlaps the"
                     + " distributor region, which ends at \(hex(distributorEnd))")
            }
            guard msiFrameBase + msiSize <= gicRedistributorBase else {
                throw SecantMachineError.failed("MSI frame \(hex(msiFrameBase))..\(hex(msiFrameBase + msiSize)) does not fit"
                     + " below the redistributor base \(hex(gicRedistributorBase))")
            }
            guard msiINTIDBase >= spiINTIDBase,
                  msiINTIDBase + msiINTIDCount <= spiINTIDBase + spiINTIDCount else {
                throw SecantMachineError.failed("MSI INTIDs \(msiINTIDBase)..\(msiINTIDBase + msiINTIDCount - 1) are outside"
                     + " the HVF SPI range \(spiINTIDBase)..\(spiINTIDBase + spiINTIDCount - 1)")
            }
            let eventINTID = 32 + genericEventDeviceSPI
            guard eventINTID >= spiINTIDBase, eventINTID < spiINTIDBase + spiINTIDCount else {
                throw SecantMachineError.failed("the event device INTID \(eventINTID) is outside"
                     + " the HVF SPI range \(spiINTIDBase)..\(spiINTIDBase + spiINTIDCount - 1)")
            }
            log("[v2] MSI frame at \(hex(msiFrameBase))..\(hex(msiFrameBase + msiSize)),"
                  + " INTIDs \(msiINTIDBase)..\(msiINTIDBase + msiINTIDCount - 1)")
        } else {
            log("[v2] MSI frame: disabled (--no-acpi)")
        }
    }

    // MARK: Phase: guest memory placement

    private func layOutMemory() throws {
        let firmwareMode = configuration.firmwarePath != nil
        let acpiEnabled = fwCfgBootMode
        if firmwareMode {
            // The firmware is handed the device tree at the very start of RAM.
            dtbAddress = alignUp(ramBase, 8)
            let ramEnd = ramBase + ramSize

            log("[v2] RAM \(hex(ramBase))..\(hex(ramEnd)) (\(configuration.memoryMiB) MiB)")
            log("[v2] firmware entry PC 0x0, DTB at \(hex(dtbAddress))")
            log("[v2] PCIe ECAM \(hex(pcieECAMBase))..\(hex(pcieECAMBase + pcieECAMSize))"
                  + " (\(pcieBusCount) buses), MMIO window \(hex(pcieMMIOBase))..\(hex(pcieMMIOBase + pcieMMIOSize))")
            log("[v2] flash bank 0 \(hex(flashBase))..\(hex(flashBase + flashBankSize)) (code, RX),"
                  + " bank 1 \(hex(flashBase + flashBankSize))..\(hex(flashBase + 2 * flashBankSize))"
                  + " (variables, MMIO)")
            log("[v2] PL031 RTC at \(hex(rtcBase)) (SPI \(rtcSPI))")

            // The two flash banks and the RTC must stay clear of everything else.
            guard flashBase + 2 * flashBankSize <= gicDistributorBase else {
                throw SecantMachineError.failed("the flash banks end at \(hex(flashBase + 2 * flashBankSize)),"
                     + " above the GIC distributor at \(hex(gicDistributorBase))")
            }
            guard rtcBase >= uartBase + uartSize, rtcBase + rtcSize <= gicRedistributorBase else {
                throw SecantMachineError.failed("the PL031 at \(hex(rtcBase)) does not fit between the UART and the redistributors")
            }
            if acpiEnabled {
                // The fw_cfg window sits right above the RTC, in the hole between the
                // UART and the redistributors.
                guard fwCfgBase >= rtcBase + rtcSize, fwCfgBase + fwCfgSize <= gicRedistributorBase else {
                    throw SecantMachineError.failed("the fw_cfg window \(hex(fwCfgBase))..\(hex(fwCfgBase + fwCfgSize))"
                         + " does not fit between the PL031 (ends \(hex(rtcBase + rtcSize)))"
                         + " and the redistributors (\(hex(gicRedistributorBase)))")
                }
                log("[v2] fw_cfg at \(hex(fwCfgBase))..\(hex(fwCfgBase + fwCfgSize))"
                      + " (ACPI and SMBIOS tables)")
            } else {
                log("[v2] fw_cfg: disabled (--no-acpi), the guest boots from the device tree")
            }
        } else {
            let kernelAddress = kernelEntryAddress
            let kernelEnd = kernelEndAddress
            if let data = initrdData {
                let address = alignUp(kernelEnd, initrdAlignment)
                initrdAddress = address
                initrdEnd = address + UInt64(data.count)
            }
            dtbAddress = alignUp(ramBase + ramSize - dtbRegionSize, 8)
            let ramEnd = ramBase + ramSize

            log("[v2] RAM \(hex(ramBase))..\(hex(ramEnd)) (\(configuration.memoryMiB) MiB)")
            log("[v2] kernel at \(hex(kernelAddress))..\(hex(kernelEnd)), entry PC \(hex(kernelAddress))")
            if let address = initrdAddress, let end = initrdEnd {
                log("[v2] initrd at \(hex(address))..\(hex(end))")
            }
            log("[v2] DTB region at \(hex(dtbAddress)) (size \(hex(dtbRegionSize)))")
            log("[v2] PCIe ECAM \(hex(pcieECAMBase))..\(hex(pcieECAMBase + pcieECAMSize))"
                  + " (\(pcieBusCount) buses), MMIO window \(hex(pcieMMIOBase))..\(hex(pcieMMIOBase + pcieMMIOSize))")

            guard kernelEnd <= dtbAddress else {
                throw SecantMachineError.failed("kernel (ends at \(hex(kernelEnd))) does not fit below the DTB region (\(hex(dtbAddress)))")
            }
            if let end = initrdEnd {
                guard end <= dtbAddress else {
                    throw SecantMachineError.failed("initrd (ends at \(hex(end))) does not fit below the DTB region (\(hex(dtbAddress)))")
                }
            }
            guard dtbAddress >= ramBase else {
                throw SecantMachineError.failed("DTB region at \(hex(dtbAddress)) is below the start of RAM")
            }
        }
    }

    // MARK: Phase: VM, GIC and guest RAM

    private func createVirtualMachine() throws {
        let acpiEnabled = fwCfgBootMode
        if configuration.virtioGPU3D {
            // The 64 bit PCI window lives above 4 GiB, so the IPA must be wide enough.
            var maximumIPABits: UInt32 = 0
            try check("hv_vm_config_get_max_ipa_size", hv_vm_config_get_max_ipa_size(&maximumIPABits))
            let plan: PCIHighWindowPlan
            switch pciHighWindowPlan(maximumIPABits: maximumIPABits, ramEnd: ramBase + ramSize) {
            case .success(let chosen):
                plan = chosen
            case .failure(let problem):
                throw SecantMachineError.failed(problem.description)
            }
            let hostVisibleSize = configuration.virtioGPUHostMemory
                ?? GPU3DConfiguration.neptuneOnly.hostVisibleSize
            guard hostVisibleSize <= UInt64(plan.window.count) else {
                throw SecantMachineError.failed("--virtio-gpu-hostmem \(hostVisibleSize) bytes does not fit"
                    + " the \(plan.window.count)-byte 64 bit PCI window the hypervisor allows")
            }
            let vmConfig = hv_vm_config_create()
            try check("hv_vm_config_set_ipa_size", hv_vm_config_set_ipa_size(vmConfig, plan.ipaBits))
            // The 4 KiB granule (macOS 26) lets the guest's 4 KiB-aligned blobs be mapped. If it
            // cannot be set, the VM keeps the 16 KiB granule and the blob mapper refuses the rest.
            if #available(macOS 26.0, *) {
                blobMapGranule = chooseBlobMapGranule(
                    threeD: true,
                    setGranule: { granule in hv_vm_config_set_ipa_granule(vmConfig, granule) },
                    log: { self.log($0) })
            } else {
                blobMapGranule = BlobMapGranule.sixteenKiB
                log("[v2] 3D: IPA granule 16 KiB (hv_vm_config_set_ipa_granule needs macOS 26)")
            }
            try check("hv_vm_create", hv_vm_create(vmConfig))
            pciHighWindow = plan.window
            log("[v2] 3D: max IPA \(maximumIPABits) bits, VM IPA \(plan.ipaBits) bits,"
                + " 64 bit PCI window \(hex(plan.window.lowerBound))..\(hex(plan.window.upperBound))"
                + ", host visible region \(hostVisibleSize) bytes")
        } else {
            try check("hv_vm_create", hv_vm_create(nil))
        }
        virtualMachineCreated = true

        let gicConfig = hv_gic_config_create()
        try check("hv_gic_config_set_distributor_base",
              hv_gic_config_set_distributor_base(gicConfig, gicDistributorBase))
        try check("hv_gic_config_set_redistributor_base",
              hv_gic_config_set_redistributor_base(gicConfig, gicRedistributorBase))
        if acpiEnabled {
            try check("hv_gic_config_set_msi_region_base",
                  hv_gic_config_set_msi_region_base(gicConfig, msiFrameBase))
            try check("hv_gic_config_set_msi_interrupt_range",
                  hv_gic_config_set_msi_interrupt_range(gicConfig, msiINTIDBase, msiINTIDCount))
            log("[v2] GIC MSI region configured: base \(hex(msiFrameBase)),"
                  + " INTIDs \(msiINTIDBase)..\(msiINTIDBase + msiINTIDCount - 1)")
        }
        try check("hv_gic_create", hv_gic_create(gicConfig))
        log("[v2] GICv3 created")

        let mapped = mmap(nil, Int(ramSize), PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANON, -1, 0)
        guard mapped != MAP_FAILED, let mapped else {
            throw SecantMachineError.failed("mmap of \(ramSize) bytes failed")
        }
        memset(mapped, 0, Int(ramSize))
        ramPointer = mapped

        let memoryFlags: hv_memory_flags_t =
            hv_memory_flags_t(HV_MEMORY_READ) |
            hv_memory_flags_t(HV_MEMORY_WRITE) |
            hv_memory_flags_t(HV_MEMORY_EXEC)
        try check("hv_vm_map", hv_vm_map(mapped, ramBase, Int(ramSize), memoryFlags))
        log("[v2] mapped \(configuration.memoryMiB) MiB at \(hex(ramBase)) (RWX)")
    }

    // MARK: Phase: kernel, initrd and device tree into RAM

    private func writeBootImages() throws {
        let firmwareMode = configuration.firmwarePath != nil
        let acpiEnabled = fwCfgBootMode
        if let kernelImage = kernelData {
            _ = kernelImage.withUnsafeBytes { bytes in
                memcpy(guestPointer(kernelEntryAddress), bytes.baseAddress!, bytes.count)
            }
            sys_icache_invalidate(guestPointer(kernelEntryAddress), kernelImage.count)
        }

        if let data = initrdData, let address = initrdAddress {
            _ = data.withUnsafeBytes { bytes in
                memcpy(guestPointer(address), bytes.baseAddress!, bytes.count)
            }
        }

        var layout = MachineLayout(
            ramBase: ramBase,
            ramSize: ramSize,
            gicDistributorBase: gicDistributorBase,
            gicDistributorSize: UInt64(gicDistributorSize),
            gicRedistributorBase: gicRedistributorBase,
            gicRedistributorSize: UInt64(gicRedistributorRegionSize),
            uartBase: uartBase,
            uartSize: uartSize,
            uartSPI: uartSPI,
            initrdStart: initrdAddress,
            initrdEnd: initrdEnd,
            bootArgs: configuration.append,
            pcieECAMBase: pcieECAMBase,
            pcieECAMSize: pcieECAMSize,
            pcieBusCount: pcieBusCount,
            pcieMMIOBase: pcieMMIOBase,
            pcieMMIOSize: pcieMMIOSize,
            pcieINTxSPIBase: pcieINTxSPIBase,
            bootMode: firmwareMode ? .firmware : .kernel,
            flashBase: flashBase,
            flashBankSize: flashBankSize,
            rtcBase: rtcBase,
            rtcSize: rtcSize,
            rtcSPI: rtcSPI,
            cpuCount: configuration.cpuCount,
            fwCfgBase: acpiEnabled ? fwCfgBase : nil,
            fwCfgSize: fwCfgSize
        )
        if configuration.tpmStateURL != nil {
            layout.tpmBase = tpmBase
            layout.tpmSize = tpmSize
        }
        layout.pcieHighWindow = pciHighWindow
        let deviceTree = buildDeviceTree(layout)
        let dtbLimit = firmwareMode ? firmwareDTBLimit : dtbRegionSize
        guard UInt64(deviceTree.count) <= dtbLimit else {
            throw SecantMachineError.failed("device tree is \(deviceTree.count) bytes, larger than the \(dtbLimit) byte region")
        }
        _ = deviceTree.withUnsafeBytes { bytes in
            memcpy(guestPointer(dtbAddress), bytes.baseAddress!, bytes.count)
        }
        log("[v2] device tree: \(deviceTree.count) bytes at \(hex(dtbAddress))")
        if firmwareMode {
            log("[v2] boot mode: firmware (x0..x3 = 0; the DTB at \(hex(dtbAddress)) is found"
                  + " at the start of RAM)")
        } else {
            log("[v2] bootargs: \(configuration.append)")
        }

        // Everything a boot loader wrote, kept so that a warm reset can put it back.
        bootImages = BootImages(deviceTree: deviceTree, dtbAddress: dtbAddress,
                                kernel: kernelData, kernelAddress: kernelData == nil ? nil : kernelEntryAddress,
                                initrd: initrdData, initrdAddress: initrdAddress)
    }

    // MARK: Phase: flash bank 0 (code, read/execute) and bank 1 (variables)

    private func mapFlash() throws {
        let firmwareMode = configuration.firmwarePath != nil
        let pageSize = UInt64(getpagesize())
        rtc = firmwareMode ? PL031(now: { UInt32(Date().timeIntervalSince1970) }) : nil
        if let firmwareImage = firmwareData {
            // Round the image up to a whole page and map it read/execute only: the
            // guest can fetch from it but every write traps.
            let rounded = alignUp(UInt64(firmwareImage.count), pageSize)
            let pointer = mmap(nil, Int(rounded), PROT_READ | PROT_WRITE,
                               MAP_PRIVATE | MAP_ANON, -1, 0)
            guard pointer != MAP_FAILED, let pointer else {
                throw SecantMachineError.failed("mmap of \(rounded) bytes for the firmware failed")
            }
            memset(pointer, 0, Int(rounded))
            _ = firmwareImage.withUnsafeBytes { bytes in
                memcpy(pointer, bytes.baseAddress!, bytes.count)
            }
            let codeFlags = hv_memory_flags_t(HV_MEMORY_READ) | hv_memory_flags_t(HV_MEMORY_EXEC)
            try check("hv_vm_map(firmware)", hv_vm_map(pointer, flashBase, Int(rounded), codeFlags))
            firmwareMapping = pointer
            firmwareMappedSize = rounded
            log("[v2] mapped firmware at \(hex(flashBase))..\(hex(flashBase + rounded)) (RX)")

            // In read-array mode the bank reads like ordinary memory, so it is
            // mapped read-only for the guest whenever the model is in that mode;
            // a write (a CFI command) arrives as a data abort and is emulated by
            // CFIFlash, which writes changes back to the file.
            guard let varsPath = configuration.varsPath else {
                throw SecantMachineError.failed("--firmware requires --vars")
            }
            let (store, contents) = try openVariableStore(varsPath, log: logSink)
            variableStore = store
            let model = CFIFlash(contents: contents, windowSize: flashBankSize)
            model.onWarning = { message in
                self.log("[v2] \(message)")
            }
            flash = model
            let bank1Base = flashBase + flashBankSize
            let mapping = VarsFlashMapping(flash: model, guestBase: bank1Base, log: logSink)
            // VMM_FLASH_DIRECT_MAP=0 leaves the bank unmapped so that every
            // access is emulated: the before/after measurement for this change,
            // and the documented fallback if a read-only mapping ever proves
            // unusable on some host.
            if ProcessInfo.processInfo.environment["VMM_FLASH_DIRECT_MAP"] == "0" {
                log("[v2] CFI flash bank 1 direct map disabled (VMM_FLASH_DIRECT_MAP=0)")
            } else {
                model.onReadArrayModeChange = { entered in
                    mapping.notification(entered)
                }
                mapping.install()
                varsFlashMapping = mapping
            }
            log("[v2] CFI flash bank 1 at \(hex(bank1Base))"
                  + "..\(hex(flashBase + 2 * flashBankSize)) (window \(flashBankSize)),"
                  + " read-only direct map \(model.mappableSize) bytes while in read-array mode")
        }
    }

    // MARK: Phase: platform devices (PL011, PCI host bridge, guest memory, boot framebuffer)

    private func attachPlatformDevices() throws {
        let acpiEnabled = fwCfgBootMode
        if acpiEnabled {
            genericEventDevice = GenericEventDevice()
            log("[v2] Generic Event Device at \(hex(genericEventDeviceBase))..\(hex(genericEventDeviceBase + genericEventDeviceSize))"
                  + " (SPI \(genericEventDeviceSPI), INTID \(32 + genericEventDeviceSPI), power button)")
        }
        pl011 = PL011(raiseInterrupt: { level in
            let result = hv_gic_set_spi(32 + uartSPI, level)
            if result != 0 {
                self.logError("ERROR: hv_gic_set_spi failed with "
                    + hex32(UInt32(bitPattern: result)) + "\n")
            }
        }, transmit: { byte in
            var value = byte
            _ = withUnsafeBytes(of: &value) { write(STDOUT_FILENO, $0.baseAddress, 1) }
        })

        pciBridge = PCIHostBridge(
            ecamBase: pcieECAMBase,
            busCount: pcieBusCount,
            mmioWindow: pcieMMIOBase ..< (pcieMMIOBase + pcieMMIOSize),
            mmioWindow64: pciHighWindow,
            spiForSlotPin: { slot, pin in
                pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: slot, pin: pin)
            },
            raiseSPI: { spi, level in
                let result = hv_gic_set_spi(32 + spi, level)
                if result != 0 {
                    self.logError("ERROR: hv_gic_set_spi("
                        + String(32 + spi) + ") failed with "
                        + hex32(UInt32(bitPattern: result)) + "\n")
                }
            })
        log("[v2] PCIe host bridge: class 0x060000 in slot 0")

        memory = GuestMemory(base: ramBase, pointer: ramPointer, size: Int(ramSize))

        // Boot framebuffer (--gpu-boot-framebuffer): one host buffer that
        // BAR 0 of the virtio-gpu function maps at the BAR address.
        if configuration.gpuBootFramebuffer {
            guard acpiEnabled else {
                throw SecantMachineError.failed("--gpu-boot-framebuffer needs the firmware's fw_cfg; it is not available with --no-acpi")
            }
            let framebufferFlags = hv_memory_flags_t(HV_MEMORY_READ) | hv_memory_flags_t(HV_MEMORY_WRITE)
            bootFramebuffer = BootFramebuffer(
                window: pcieMMIOBase ..< (pcieMMIOBase + pcieMMIOSize),
                map: { base, host, size in
                    hv_vm_map(host, base, size, framebufferFlags)
                },
                unmap: { base, size in
                    hv_vm_unmap(base, size)
                })
            bootFramebuffer?.onEvent = { line in
                self.log("[v2] \(line)")
            }
        }
    }

    // MARK: Phase: TPM (V5, only with --tpm-state)

    /// Loads or manufactures the TPM state, powers the engine on and makes the CRB device
    /// that fronts it. The state is saved to the file as it changes, and again on release.
    private func attachTPM() throws {
        guard let stateURL = configuration.tpmStateURL else { return }
        let host = try TPMHost(stateURL: stateURL, onWarning: { [weak self] message in
            self?.log("[v2] \(message)")
        })
        let device = TPMCRBDevice(base: tpmBase, executor: { [weak host] command in
            host?.execute(command) ?? []
        })
        log("[v2] TPM 2.0 CRB at \(hex(tpmBase))..\(hex(tpmBase + tpmSize)),"
              + " state \(stateURL.path) (\(host.loadedFromFile ? "loaded" : "new"))")
        tpmHost = host
        tpmDevice = device
    }

    // MARK: Phase: fw_cfg (V4a): ACPI and SMBIOS tables, ramfb

    private func attachFwCfg(diagnostics: SecantDiagnostics) throws {
        let acpiEnabled = fwCfgBootMode
        guard acpiEnabled else { return }
        let device = FwCfg(memory: memory)

        // ACPI. edk2's AcpiPlatformDxe processes the loader script and installs
        // the leaf tables again through EFI_ACPI_TABLE_PROTOCOL; the RSDP and
        // the XSDT in the file are only there for the firmware to find.
        let acpiPlatform = ACPIPlatform(
            cpuCount: configuration.cpuCount,
            gicDistributorBase: gicDistributorBase,
            gicRedistributorBase: gicRedistributorBase,
            gicRedistributorStride: gicPerVCpuRedistributorSize,
            msiFrameBase: msiFrameBase,
            msiSPIBase: msiINTIDBase,
            msiSPICount: msiINTIDCount,
            uartBase: uartBase,
            uartINTID: 32 + uartSPI,
            ecamBase: pcieECAMBase,
            busCount: pcieBusCount,
            mmio32Base: pcieMMIOBase,
            mmio32Size: pcieMMIOSize,
            intxINTIDBase: 32 + pcieINTxSPIBase,
            eventDevice: ACPIEventDevice(base: genericEventDeviceBase,
                                         interruptINTID: 32 + genericEventDeviceSPI),
            tpm: tpmDevice == nil ? nil : ACPITPM(base: tpmBase, size: tpmSize),
            mmio64Window: pciHighWindow)
        let acpi = buildACPI(acpiPlatform)
        device.addFile("etc/acpi/rsdp", contents: acpi.rsdp)
        device.addFile("etc/acpi/tables", contents: acpi.tables)
        device.addFile("etc/table-loader", contents: acpi.loader)
        log("[v2] fw_cfg: etc/acpi/rsdp \(acpi.rsdp.count) bytes,"
              + " etc/acpi/tables \(acpi.tables.count) bytes,"
              + " etc/table-loader \(acpi.loader.count) bytes (\(configuration.cpuCount) CPUs)")

        // Boot menu wait. Selector 0x000e is edk2's QemuFwCfgItemBootMenu; 1
        // enables the menu so it reads etc/boot-menu-wait, whose little endian
        // milliseconds decide the Boot Manager timeout. Serving 0 there means
        // the firmware does not linger 5 s (its Timeout default) before booting.
        guard device.setItem(BootMenuWait.menuSelector, contents: BootMenuWait.menuEnabledContents) else {
            throw SecantMachineError.failed("fw_cfg refused the boot menu item")
        }
        device.addFile(BootMenuWait.fileName,
                       contents: BootMenuWait.contents(configuration.bootMenuWaitMs))
        log("[v2] fw_cfg: \(BootMenuWait.fileName) \(configuration.bootMenuWaitMs) ms")

        // SMBIOS. The UUID is fresh on every boot, which is what a real machine
        // does when it is not keeping one in NVRAM.
        let uuid = UUID()
        let processorVersion = SMBIOSPlatform.hostProcessorVersion()
        let smbios = buildSMBIOS(SMBIOSPlatform(
            cpuCount: configuration.cpuCount,
            ramBase: ramBase,
            ramSize: ramSize,
            uuid: uuid,
            processorVersion: processorVersion))
        device.addFile("etc/smbios/smbios-anchor", contents: smbios.anchor)
        device.addFile("etc/smbios/smbios-tables", contents: smbios.tables)
        log("[v2] fw_cfg: etc/smbios/smbios-anchor \(smbios.anchor.count) bytes,"
              + " etc/smbios/smbios-tables \(smbios.tables.count) bytes"
              + " (CPU \(processorVersion), UUID \(uuid.uuidString))")

        // V4b ramfb. The record is writable, so QemuRamfbDxe can publish the
        // frame buffer it chose; a change reconfigures the model at once.
        // With --virtio-gpu it stays published: edk2 and early boot draw to ramfb,
        // and the screenshot and window show the virtio-gpu scanout only once the
        // guest has transferred pixels to it (VirtioGPU.hasScanoutContent).
        if let framebuffer = bootFramebuffer {
            // Boot framebuffer mode: the same 28 byte record goes to
            // opt/org.secant/gpu-fb, and the model accepts it only at BAR 0.
            // etc/ramfb is not published, so the firmware sees one display.
            framebuffer.onWarning = { message in
                self.log("[v2] \(message)")
            }
            device.addFile(BootFramebufferConfig.fwCfgName,
                           contents: [UInt8](repeating: 0, count: RamFBConfig.byteCount),
                           writable: true,
                           onWrite: { contents in
                               framebuffer.configure(contents)
                           })
            log("[v2] fw_cfg: \(BootFramebufferConfig.fwCfgName) \(RamFBConfig.byteCount) bytes"
                  + " (writable, XR24, BAR 0)")
        } else {
            let ramfb = RamFB(memory: memory)
            ramfb.onWarning = { message in
                self.log("[v2] \(message)")
            }
            device.addFile("etc/ramfb",
                           contents: [UInt8](repeating: 0, count: RamFBConfig.byteCount),
                           writable: true,
                           onWrite: { contents in
                               ramfb.configure(contents)
                           })
            log("[v2] fw_cfg: etc/ramfb \(RamFBConfig.byteCount) bytes (writable, XR24)")
            ramFB = ramfb
        }
        if let size = configuration.displaySize {
            device.addFile(RamFBDisplaySize.fwCfgName,
                           contents: RamFBDisplaySize.fwCfgContents(of: (width: size.width, height: size.height)))
            log("[v2] fw_cfg: \(RamFBDisplaySize.fwCfgName) \(size.width)x\(size.height)")
        }
        screenshot.configure(ramfb: ramFB, path: diagnostics.screenshotPath)
        fwCfg = device
    }

    // MARK: Phase: NVMe (V4c): a second disk on MSI-X

    private func attachNVMe() throws {
        guard let nvmePath = configuration.nvmePath else { return }
        let flags = configuration.nvmeReadOnly ? O_RDONLY : O_RDWR
        let descriptor = open(nvmePath, flags)
        guard descriptor >= 0 else {
            throw SecantMachineError.failed("cannot open \(nvmePath): errno \(errno)")
        }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw SecantMachineError.failed("fstat on \(nvmePath) failed")
        }
        guard (status.st_mode & S_IFMT) == S_IFREG else {
            close(descriptor)
            throw SecantMachineError.failed("--nvme expects a regular file, \(nvmePath) is not one")
        }
        guard status.st_size > 0, status.st_size % 512 == 0 else {
            close(descriptor)
            throw SecantMachineError.failed("NVMe image \(nvmePath) is \(status.st_size) bytes;"
                 + " it must be a non-zero multiple of 512")
        }
        nvmeDescriptor = descriptor
        do {
            let serial = URL(fileURLWithPath: nvmePath).lastPathComponent
            let controller = try NVMeController(fileDescriptor: descriptor,
                                                 readOnly: configuration.nvmeReadOnly,
                                                 memory: memory, serial: serial)
            // hv_gic.h: "@param intid Interrupt identifier for the message
            // based SPI." The GICv2m frame the MADT publishes (base 80, 64
            // vectors) makes Linux compose messages with data = the INTID
            // itself, so the model's payload goes through unchanged; the
            // observed value is 80 for the first vector (see the trace).
            nonisolated(unsafe) var tracedMSIMessages = 0
            controller.connectMSI { address, intid in
                if tracedMSIMessages < 8 {
                    tracedMSIMessages += 1
                    self.log("[v2] nvme MSI: address=\(hex(address)) data(=INTID)=\(intid)")
                }
                let result = hv_gic_send_msi(address, intid)
                if result != 0 {
                    self.logError("ERROR: hv_gic_send_msi(address "
                        + hex(address) + ", intid \(intid)) failed with "
                        + hex32(UInt32(bitPattern: result)) + "\n")
                }
            }
            pciBridge.attach(controller, slot: 2)
            nvmeController = controller
            log("[v2] nvme: \(nvmePath) \(status.st_size / 1024 / 1024) MiB"
                  + " (\(status.st_size / 512) blocks, serial \(serial),"
                  + " \(configuration.nvmeReadOnly ? "read-only" : "read-write")), slot 2, MSI-X")
        } catch {
            close(descriptor)
            throw SecantMachineError.failed("NVMe controller setup failed: \(error)")
        }
    }

    // MARK: Phase: xHCI and the USB devices

    /// Opens a read-only image and attaches it as a USB mass storage CD-ROM on
    /// `port`. Returns the descriptor the teardown closes.
    private func attachReadOnlyCDROM(
        path: String, label: String, port: Int, controller: XHCIController
    ) throws -> Int32 {
        // Read only: the image is never written to. SCSICDROM through
        // USBMassStorageBOT gives the guest a plain SCSI CD-ROM.
        let descriptor = try openReadOnlyUSBMedia(path: path, option: "--\(label)")
        var status = stat()
        _ = fstat(descriptor, &status)
        do {
            let media = try SCSICDROM(fileDescriptor: descriptor)
            let bot = USBMassStorageBOT(media: media)
            // The device announces host-bound data from whatever thread
            // queued it. Running the resulting poll under `dataAbortLock`
            // keeps it out of a warm reset, which holds the same lock while
            // it puts the controller back; the announcement is already
            // asynchronous, so a vCPU that holds the lock can still make
            // one without deadlocking on itself.
            bot.notificationExecutor = { body in
                DispatchQueue.global(qos: .userInitiated).async {
                    self.dataAbortLock.withReadLock { body() }
                }
            }
            controller.attach(bot, port: port)
            log("[v2] \(label): \(path) \(status.st_size / 1024) KiB"
                  + " (\(status.st_size / Int64(SCSICDROM.sectorSize)) sectors of"
                  + " \(SCSICDROM.sectorSize) bytes, read-only), port \(port)")
            return descriptor
        } catch {
            close(descriptor)
            throw SecantMachineError.failed("\(label) setup failed: \(error)")
        }
    }

    private func attachUSBDevices() throws {
        if configuration.usbCDROMPath != nil || configuration.usbAnswerMediaPath != nil
            || configuration.usbInput || configuration.usbNet {
            let controller = XHCIController(memory: memory)

            // The guest picks the vector and INTID when it programs the MSI-X
            // table; the numbers below only say which of the GICv2m frame's vectors
            // the model expects it to choose (NVMe first, xHCI next when both are
            // present), so the log can be compared against the guest's choice.
            let vector = nvmeDescriptor >= 0 ? UInt32(1) : UInt32(0)
            let intid = msiINTIDBase + vector
            controller.connectMSI { address, data in
                let result = hv_gic_send_msi(address, data)
                if result != 0 {
                    self.logError("ERROR: hv_gic_send_msi(address "
                        + hex(address) + ", intid \(data)) failed with "
                        + hex32(UInt32(bitPattern: result)) + "\n")
                }
            }

            // A ring slot the guest is still writing is re-read shortly after the
            // doorbell or poll gave up on it. An OUT endpoint would otherwise wait
            // for the guest's next doorbell and an IN one for the device, which
            // leaves a torn CBW or read stuck until the guest times out. The
            // executor is the one the BOT device uses and for the same reason: run
            // `body` off the locking thread, under `dataAbortLock`, so a re-read can
            // never touch the controller while a warm reset is putting it back.
            // A re-read that a reset overtook finds the endpoint or slot gone and
            // does nothing.
            controller.retryScheduler = { body in
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .microseconds(200)) {
                    self.dataAbortLock.withReadLock { body() }
                }
            }
            pciBridge.attach(controller, slot: 3)

            // Every device sits on a USB 2 root port. The model's keyboard and
            // tablet are full speed devices (the guest reports `full-speed`), and a
            // USB 2 port accepts them, so the port is described by its generation
            // and not by the link speed of the device behind it.
            let layout = USBPortLayout(
                input: configuration.usbInput,
                installCDROM: configuration.usbCDROMPath != nil,
                answerMedia: configuration.usbAnswerMediaPath != nil,
                network: configuration.usbNet)
            if let keyboardPort = layout.keyboard, let tabletPort = layout.tablet {
                let keyboard = USBKeyboard()
                let tablet = USBTablet()
                controller.attach(keyboard, port: keyboardPort)
                controller.attach(tablet, port: tabletPort)
                usbKeyboard = keyboard
                usbTablet = tablet
                log("[v2] usb: keyboard on port \(keyboardPort) (full speed), absolute pointer"
                      + " tablet on port \(tabletPort) (full speed), HID")
            }
            if let port = layout.installCDROM, let isoPath = configuration.usbCDROMPath {
                usbCDROMDescriptor = try attachReadOnlyCDROM(
                    path: isoPath, label: "usb-cdrom", port: port, controller: controller)
            }
            if let port = layout.answerMedia, let answerPath = configuration.usbAnswerMediaPath {
                usbAnswerMediaDescriptor = try attachReadOnlyCDROM(
                    path: answerPath, label: "usb-answer-media", port: port, controller: controller)
            }
            if let port = layout.network {
                // The adapter's own address is the one the guest reports; the host
                // side is the SecantNAT gateway, which the NAT answers for itself.
                let device = USBNCMDevice(guestMACAddress: [0x52, 0x54, 0x00, 0x12, 0x34, 0x56])
                // SecantNAT's replies come from its own thread: hand them to the
                // device, which announces them through the executor below.
                do {
                    let network = try SecantNetwork(onFrame: { [weak device] frame in
                        device?.receive(frame: frame)
                    })
                    device.onTransmit = { frame in network.send(frame: frame) }
                    usbNetwork = network
                } catch {
                    throw SecantMachineError.failed("USB network setup failed: \(error)")
                }
                // The announcement runs off the thread that queued the frame, under
                // `dataAbortLock`, the same rule the mass-storage device follows, so
                // a poll never touches the controller while a warm reset is putting
                // it back.
                device.notificationExecutor = { body in
                    DispatchQueue.global(qos: .userInitiated).async {
                        self.dataAbortLock.withReadLock { body() }
                    }
                }
                controller.attach(device, port: port)
                log("[v2] usb-net: USB CDC-NCM on port \(port) (full speed),"
                      + " guest MAC 52:54:00:12:34:56, SecantNAT on 10.0.2.0/24")
            }
            usbController = controller
            log("[v2] xhci: PCI slot 3, one \(XHCIController.barSize) byte BAR,"
                  + " MSI-X (expected vector \(vector), INTID \(intid); the guest"
                  + " chooses the table entry),"
                  + " \(XHCIController.portCount) USB 2 ports")
        }

        if ProcessInfo.processInfo.environment["VMM_TRACE_XHCI"] != nil {
            xhciTraceEnabled = true
            log("[v2] tracing the xHCI BAR: the guest's BAR assignment is logged,"
                  + " then every access to the \(hex(XHCIController.barSize)) byte window")
        }
    }

    // MARK: Phase: virtio devices (block, GPU, clipboard console, shared directory)

    /// The virtio-pci handshake trace for `slot`, selected by `SECANT_VIRTIO_TRACE`.
    private func virtioTracer(slot: Int) -> VirtioTracer? {
        let selection = VirtioTraceSelection.parse(ProcessInfo.processInfo.environment["SECANT_VIRTIO_TRACE"])
        return selection.makeTracer(slot: slot) { [weak self] line in self?.log(line) }
    }

    /// Prints the notification counts of every traced virtio-pci transport. Called at exit.
    package func emitVirtioTraceSummaries() {
        for device in [virtioPCIDevice, virtioGPUPCIDevice, virtioFSPCIDevice, virtioConsolePCIDevice] {
            device?.emitTraceSummary()
        }
    }

    private func attachVirtioDevices() throws {
        // Virtio-pci MSI-X messages. The guest writes the INTID into the table, so
        // the data goes to the GIC unchanged, as for NVMe.
        let virtioMSISink: (UInt64, UInt32) -> Void = { address, data in
            let result = hv_gic_send_msi(address, data)
            if result != 0 {
                self.logError("ERROR: hv_gic_send_msi(address "
                    + hex(address) + ", intid \(data)) failed with "
                    + hex32(UInt32(bitPattern: result)) + "\n")
            }
        }

        if diskDescriptor >= 0 {
            do {
                let backend = try VirtioBlockBackend(fileDescriptor: diskDescriptor,
                                                     readOnly: configuration.diskReadOnly,
                                                     memory: memory,
                                                     asynchronous: true)
                let device = VirtioPCIDevice(backend: backend, memory: memory, trace: virtioTracer(slot: 1))
                device.connectMSI(virtioMSISink)
                pciBridge.attach(device, slot: 1)
                blockBackend = backend
                virtioPCIDevice = device
                log("[v2] virtio-blk: slot 1, INTx pin A -> SPI"
                      + " \(pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 1, pin: 1))"
                      + " (INTID \(32 + pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 1, pin: 1)))")
            } catch {
                throw SecantMachineError.failed("virtio-blk backend setup failed: \(error)")
            }
        }

        // virtio-gpu (V4f): a 2D display on PCI slot 4.
        if let size = configuration.virtioGPUSize {
            let threeD: GPU3DConfiguration?
            if configuration.virtioGPU3D {
                let hostVisibleSize = configuration.virtioGPUHostMemory
                    ?? GPU3DConfiguration.neptuneOnly.hostVisibleSize
                let granule = blobMapGranule
                if let prefix = configuration.gpuDepsPrefix {
                    // virglrenderer is opened on the device's GPU thread, which owns its EGL context.
                    threeD = GPU3DConfiguration(
                        capsets: GPU3DConfiguration.neptuneOnly.capsets,
                        hostVisibleSize: hostVisibleSize,
                        makeBackend: { try VirglRendererBackend.open(prefix: prefix, blobMapGranule: granule) },
                        blobMapGranule: granule
                    )
                } else {
                    log("[v2] 3D: no renderer given (--gpu-deps or SECANT_GPU_DEPS): Neptune capset only,"
                        + " 3D commands refused")
                    threeD = GPU3DConfiguration(
                        capsets: GPU3DConfiguration.neptuneOnly.capsets,
                        hostVisibleSize: hostVisibleSize,
                        blobMapGranule: granule
                    )
                }
            } else {
                threeD = nil
            }
            let backend: VirtioGPU
            do {
                backend = try VirtioGPU(width: size.width, height: size.height, memory: memory, threeD: threeD)
            } catch {
                throw SecantMachineError.failed("virtio-gpu 3D renderer failed to start: \(error)")
            }
            // SECANT_GPU3D_TRACE: one line per control command, fence and failed readback (see GPUCommandTrace).
            backend.commandTrace = GPUCommandTrace.make(environment: ProcessInfo.processInfo.environment) { [weak self] line in
                self?.log("[v2] \(line)")
            }
            let device = VirtioPCIDevice(
                backend: backend,
                memory: memory,
                bootFramebuffer: bootFramebuffer,
                trace: virtioTracer(slot: 4)
            )
            device.connectMSI(virtioMSISink)
            pciBridge.attach(device, slot: 4)
            if let framebuffer = bootFramebuffer {
                // The boot framebuffer stays mapped with decode off unless another BAR
                // claims its range, so the bridge tells it when any claim may have changed.
                let bridge: PCIHostBridge = pciBridge
                let owner = ObjectIdentifier(device)
                framebuffer.claimedByOthers = { [weak bridge] range in
                    bridge?.claimsMemory(range, excludingDevice: owner) ?? false
                }
                bridge.onBARClaimsChanged = { [weak framebuffer] in
                    framebuffer?.recheckClaims()
                }
            }
            // RESOURCE_MAP_BLOB: the renderer's memory goes to guest BAR4 + offset (see GuestBlobMapper).
            let blobMapper = GuestBlobMapper(
                hostVisibleBase: { [weak backend] in backend?.hostVisibleBaseAddress },
                map: { pointer, ipa, size in
                    hv_vm_map(pointer, ipa, Int(size), hv_memory_flags_t(HV_MEMORY_READ) | hv_memory_flags_t(HV_MEMORY_WRITE))
                },
                unmap: { ipa, size in hv_vm_unmap(ipa, Int(size)) },
                log: { [weak self] line in self?.log("[v2] \(line)") },
                granule: blobMapGranule)
            backend.blobMapped = { offset, mapping in blobMapper.blobMapped(offset: offset, mapping: mapping) }
            virtioGPUBackend = backend
            virtioGPUPCIDevice = device
            screenshot.attach(gpu: backend)
            screenshot.attach(bootFramebuffer: bootFramebuffer)
            // Slot 4 shares the swizzle of slot 0, so pin A lands on SPI 3 (INTID 35), the
            // same line the ACPI _PRT and the device tree name for it.
            let spi = pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 4, pin: 1)
            log("[v2] virtio-gpu: slot 4, preferred \(size.width)x\(size.height),"
                  + " INTx pin A -> SPI \(spi) (INTID \(32 + spi))")
            if bootFramebuffer != nil {
                log("[v2] virtio-gpu: BAR 0 is the 16 MiB boot framebuffer (prefetchable),"
                      + " registers on BAR 2")
            }
        }

        // virtio-console (V4f): the clipboard port on PCI slot 6. The CLI creates the
        // ClipboardBridge on `clipboardConsole` once the set-up has returned.
        if configuration.clipboard {
            let backend = VirtioConsole(memory: memory)
            let device = VirtioPCIDevice(backend: backend, memory: memory, trace: virtioTracer(slot: 6))
            device.connectMSI(virtioMSISink)
            pciBridge.attach(device, slot: 6)
            // The bridge answers `send` by asking the transport to service port 1's
            // receive queue. The device is kept by `Devices`, so the weak capture holds.
            backend.requestService = { [weak device] index in device?.serviceQueueFromHost(index: index) }
            clipboardConsole = backend
            virtioConsolePCIDevice = device
            let spi = pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 6, pin: 1)
            log("[v4f] virtio-console: clipboard port slot 6")
            log("[v4f] virtio-console: INTx pin A -> SPI \(spi) (INTID \(32 + spi))")
        }

        // virtio-fs (V4f): a host directory on PCI slot 5.
        if let sharePath = configuration.sharePath {
            do {
                let backend = try VirtioFS(shareRoot: sharePath, readOnly: configuration.shareReadOnly, memory: memory, asynchronous: true)
                let device = VirtioPCIDevice(backend: backend, memory: memory, trace: virtioTracer(slot: 5))
                device.connectMSI(virtioMSISink)
                pciBridge.attach(device, slot: 5)
                virtioFSBackend = backend
                virtioFSPCIDevice = device
            } catch {
                throw SecantMachineError.failed("virtio-fs: cannot open the shared directory \(sharePath): \(error)")
            }
            // Slot 5 has the swizzle of slot 1 (the same four-slot cycle), so pin A
            // shares an SPI with virtio-blk; the _PRT and the interrupt map cover slot 5 the same way.
            log("[v4f] virtio-fs: \(sharePath) tag=share slot 5"
                  + (configuration.shareReadOnly ? " read-only" : "")
                  + " INTx pin A -> SPI \(pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 5, pin: 1))")
        } else if configuration.shareReadOnly {
            throw SecantMachineError.failed("--share-readonly needs --share <dir>")
        }
    }

    // MARK: Phase: Intel HDA audio (PCI slot 7)

    private func attachAudio() {
        guard configuration.audio else { return }
        let logFn: @Sendable (String) -> Void = { [weak self] line in self?.log(line) }
        let backend = HostAudioBackend(log: logFn)
        let controller = IntelHDAController(memory: memory, backend: backend, log: logFn)
        pciBridge.attach(controller, slot: 7)
        hdaController = controller
        let spi = pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 7, pin: 1)
        log("[v2] intel-hda: PCI slot 7, INTx pin A -> SPI \(spi) (INTID \(32 + spi)), speaker + mic")
    }

    // MARK: Phase: the Devices bundle

    private func assembleDevices() {
        devices = Devices(pl011: pl011, pci: pciBridge, blockBackend: blockBackend,
                          diskDescriptor: diskDescriptor, flash: flash,
                          variableStore: variableStore, rtc: rtc, fwCfg: fwCfg, memory: memory,
                          firmwareMode: configuration.firmwarePath != nil,
                          usbController: usbController, usbKeyboard: usbKeyboard,
                          usbTablet: usbTablet,
                          ramFB: ramFB, virtioPCI: virtioPCIDevice, nvme: nvmeController,
                          virtioGPUPCI: virtioGPUPCIDevice,
                          virtioConsolePCI: virtioConsolePCIDevice,
                          virtioFSPCI: virtioFSPCIDevice,
                          bootFramebuffer: bootFramebuffer,
                          genericEventDevice: genericEventDevice,
                          tpm: tpmDevice,
                          hda: hdaController)
    }
}
