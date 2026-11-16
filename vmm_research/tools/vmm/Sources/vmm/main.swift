// v2 — a home-made ARM64 VMM that boots a Linux kernel on Hypervisor.framework
// with a PCIe host bridge and a modern virtio-pci block device.
//
// Clean-room: written from the specifications below. No QEMU / crosvm /
// cloud-hypervisor source was copied, and none is linked.
//
//   - Arm ARM (DDI 0487): ESR_ELx syndrome fields (EC, ISV, SAS, SRT, SF, WnR),
//     PSTATE / SPSR encodings for EL1h, system register encoding (Op0/Op1/CRn/CRm/Op2)
//   - Arm GICv3 architecture specification: distributor and redistributor layout
//   - Arm PSCI specification (DEN 0022) and SMC Calling Convention (DEN 0028)
//   - Arm "Booting a Linux kernel": arm64 Image header (text_offset, image_size, magic)
//   - PCI Local Bus Specification 3.0 and PCI Express Base Specification:
//     ECAM layout, type 0/1 config headers, BAR sizing, interrupt pin swizzle
//   - virtio 1.2 specification: modern virtio-pci transport (4.1) and block
//     device (5.2)
//   - Devicetree Specification v0.4
//   - Apple, Hypervisor.framework headers (hv_vm.h, hv_vcpu.h, hv_gic*.h, hv_vcpu_types.h)
//
// The vCPU is created, run and destroyed on one dedicated thread, as HVF requires.
// The GIC device must be created before any vCPU exists.

import Darwin
import Foundation
import Hypervisor
import VMMCore

// MARK: - Machine layout (guest physical addresses)

private let ramBase: UInt64 = 0x4000_0000
private let gicDistributorBase: UInt64 = 0x0800_0000
private let gicRedistributorBase: UInt64 = 0x0a00_0000
/// Largest redistributor region the design allows: 0x0A00_0000..0x0C00_0000.
private let gicRedistributorMaximumSize: UInt64 = 0x0200_0000
private let uartBase: UInt64 = 0x0900_0000
private let uartSize: UInt64 = 0x1000
private let uartSPI: UInt32 = 1

// PCIe. The ECAM window is one 1 MiB configuration space per bus.
private let pcieECAMBase: UInt64 = 0x3f00_0000
private let pcieECAMSize: UInt64 = 0x0100_0000
private let pcieBusCount = 16
private let pcieMMIOBase: UInt64 = 0x1000_0000
private let pcieMMIOSize: UInt64 = 0x2f00_0000
/// First SPI number used for INTx (INTID 35 for slot 0 pin A).
private let pcieINTxSPIBase: UInt32 = 3

private let kernelLoadOffset: UInt64 = 0x20_0000
private let initrdAlignment: UInt64 = 0x20_0000
private let dtbRegionSize: UInt64 = 0x20_0000

private let initialCPSR: UInt64 = 0x3c5  // EL1h, D/A/I/F masked
private let maximumIdleNanos: UInt64 = 10_000_000  // 10 ms cap for WFI/WFE

// MARK: - Diagnostics

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("ERROR: " + message + "\n").utf8))
    restoreTerminal()
    exit(1)
}

private func hex(_ value: UInt64) -> String {
    String(format: "0x%llx", value)
}

private func hex32(_ value: UInt32) -> String {
    String(format: "0x%08x", value)
}

private func check(_ name: String, _ result: hv_return_t) {
    guard result == 0 else {
        fail("\(name) failed with \(hex32(UInt32(bitPattern: result)))")
    }
}

private func alignUp(_ value: UInt64, _ alignment: UInt64) -> UInt64 {
    precondition(alignment != 0)
    return (value &+ (alignment &- 1)) & ~(alignment &- 1)
}

// MARK: - Monitor timebase

/// CNTVCT_EL0 counts in mach absolute time units (hv_vcpu.h documents
/// `CNTVCT_EL0 = mach_absolute_time() - vtimer_offset`), so the monitor
/// frequency follows the host timebase.
private let timebaseNumer: UInt32 = {
    var info = mach_timebase_info_data_t(numer: 0, denom: 0)
    mach_timebase_info(&info)
    return info.numer == 0 ? 1 : info.numer
}()

private let timebaseDenom: UInt32 = {
    var info = mach_timebase_info_data_t(numer: 0, denom: 0)
    mach_timebase_info(&info)
    return info.denom == 0 ? 1 : info.denom
}()

private func ticksToNanos(_ ticks: UInt64) -> UInt64 {
    let product = Double(ticks) * Double(timebaseNumer)
    return UInt64(product / Double(timebaseDenom))
}

private func nanosToTicks(_ nanos: UInt64) -> UInt64 {
    let product = Double(nanos) * Double(timebaseDenom)
    return UInt64(product / Double(timebaseNumer))
}

private func monotonicNanos() -> UInt64 {
    var spec = timespec()
    clock_gettime(CLOCK_MONOTONIC, &spec)
    return UInt64(spec.tv_sec) * 1_000_000_000 &+ UInt64(spec.tv_nsec)
}

// MARK: - Terminal handling

nonisolated(unsafe) private var savedTermios = termios()
nonisolated(unsafe) private var termiosIsRaw = false
nonisolated(unsafe) private var signalReceived: Int32 = 0

private func restoreTerminal() {
    guard termiosIsRaw else { return }
    termiosIsRaw = false
    var attributes = savedTermios
    _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &attributes)
}

private func makeTerminalRaw() {
    guard isatty(STDIN_FILENO) != 0 else { return }
    var current = termios()
    guard tcgetattr(STDIN_FILENO, &current) == 0 else { return }
    savedTermios = current
    var raw = current
    cfmakeraw(&raw)
    guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) == 0 else { return }
    termiosIsRaw = true
}

// MARK: - Shared control block

private final class Mutex: @unchecked Sendable {
    private var raw = pthread_mutex_t()

    init() {
        pthread_mutex_init(&raw, nil)
    }

    deinit {
        pthread_mutex_destroy(&raw)
    }

    func withLock<T>(_ body: () -> T) -> T {
        pthread_mutex_lock(&raw)
        defer { pthread_mutex_unlock(&raw) }
        return body()
    }
}

/// Per-address MMIO access counts, collected only when `--trace-mmio-stats` is
/// given. One entry per guest physical address keeps the table small: the guest
/// only exposes a handful of registers.
private final class MMIOStatistics: @unchecked Sendable {
    struct Entry {
        var reads = 0
        var writes = 0
        var total: Int { reads + writes }
    }

    private let mutex = Mutex()
    private var entries: [UInt64: Entry] = [:]
    private var enabled = false

    var isEnabled: Bool { mutex.withLock { enabled } }

    func enable() { mutex.withLock { enabled = true } }

    func record(_ address: UInt64, isWrite: Bool) {
        mutex.withLock {
            guard enabled else { return }
            var entry = entries[address] ?? Entry()
            if isWrite { entry.writes += 1 } else { entry.reads += 1 }
            entries[address] = entry
        }
    }

    /// The most frequently accessed addresses, highest count first.
    func top(_ limit: Int) -> [(address: UInt64, entry: Entry)] {
        mutex.withLock {
            entries.sorted { first, second in
                if first.value.total != second.value.total { return first.value.total > second.value.total }
                return first.key < second.key
            }
            .prefix(limit)
            .map { (address: $0.key, entry: $0.value) }
        }
    }

    func totalAccesses() -> Int {
        mutex.withLock { entries.values.reduce(0) { $0 + $1.total } }
    }

    func distinctAddresses() -> Int {
        mutex.withLock { entries.count }
    }
}

/// State shared between the orchestrator, the stdin thread and the vCPU thread.
private final class Control: @unchecked Sendable {
    private let mutex = Mutex()

    private var exitRequested = false
    private var vcpu: hv_vcpu_t?
    private var inputPending = false
    private var exitCode: Int32 = 0

    private var loggedVTimer = false
    private var loggedUnknownMMIO = false
    private var loggedSystemRegister = false

    private var dataAbortCount = 0
    private var hvcCount = 0
    private var systemRegisterTrapCount = 0
    private var vtimerCount = 0
    private var wfiCount = 0

    var shouldExit: Bool {
        mutex.withLock { exitRequested }
    }

    func requestExit() {
        mutex.withLock { exitRequested = true }
    }

    func setVCpu(_ id: hv_vcpu_t) {
        mutex.withLock { vcpu = id }
    }

    /// Ask a running vCPU to leave hv_vcpu_run as soon as possible.
    func kickVCpu() {
        let id = mutex.withLock { vcpu }
        guard let id else { return }
        var list = [id]
        _ = hv_vcpus_exit(&list, 1)
    }

    func noteInput() {
        mutex.withLock { inputPending = true }
    }

    func consumeInputPending() -> Bool {
        mutex.withLock {
            let pending = inputPending
            inputPending = false
            return pending
        }
    }

    func firstVTimerExit() -> Bool {
        mutex.withLock {
            if loggedVTimer { return false }
            loggedVTimer = true
            return true
        }
    }

    func firstUnknownMMIO() -> Bool {
        mutex.withLock {
            if loggedUnknownMMIO { return false }
            loggedUnknownMMIO = true
            return true
        }
    }

    func firstSystemRegisterTrap() -> Bool {
        mutex.withLock {
            if loggedSystemRegister { return false }
            loggedSystemRegister = true
            return true
        }
    }

    func setExitCode(_ code: Int32) {
        mutex.withLock { exitCode = code }
    }

    func currentExitCode() -> Int32 {
        mutex.withLock { exitCode }
    }

    func countDataAbort() { mutex.withLock { dataAbortCount += 1 } }
    func countHVC() { mutex.withLock { hvcCount += 1 } }
    func countSystemRegisterTrap() { mutex.withLock { systemRegisterTrapCount += 1 } }
    func countVTimer() { mutex.withLock { vtimerCount += 1 } }
    func countWFI() { mutex.withLock { wfiCount += 1 } }

    func summary() -> String {
        mutex.withLock {
            "data aborts=\(dataAbortCount) hvc=\(hvcCount) sysreg traps=\(systemRegisterTrapCount)"
                + " vtimer=\(vtimerCount) wfi/wfe=\(wfiCount)"
        }
    }
}

private let control = Control()
private let mmioStatistics = MMIOStatistics()

// MARK: - Thread helper

private final class ThreadBox: @unchecked Sendable {
    let body: @Sendable () -> Void

    init(_ body: @escaping @Sendable () -> Void) {
        self.body = body
    }
}

private func startThread(_ body: @escaping @Sendable () -> Void) -> pthread_t {
    let box = Unmanaged.passRetained(ThreadBox(body))
    var thread: pthread_t?
    let result = pthread_create(&thread, nil, { rawPointer in
        let box = Unmanaged<ThreadBox>.fromOpaque(rawPointer).takeRetainedValue()
        box.body()
        return nil
    }, box.toOpaque())
    guard result == 0, let thread else {
        if result != 0 { box.release() }
        fail("pthread_create failed with errno \(result)")
    }
    return thread
}

// MARK: - Command line

private struct Options {
    var kernelPath: String?
    var initrdPath: String?
    var append: String = "console=ttyAMA0 earlycon=pl011,0x9000000"
    var memoryMiB: UInt64 = 1024
    var diskPath: String?
    var diskReadOnly = false
    var traceMMIOStats = false
}

private func printUsage() {
    let text = """
    usage: v2 --kernel <Image> [--initrd <file>] [--append <bootargs>] [--memory-mib <n>]
              [--disk <file>] [--disk-readonly] [--trace-mmio-stats]

      --kernel <Image>     uncompressed arm64 Linux Image (boot protocol header)
      --initrd <file>      initramfs / initrd archive (optional)
      --append <bootargs>  kernel command line (default: console=ttyAMA0 earlycon=pl011,0x9000000)
      --memory-mib <n>     guest RAM in MiB (default: 1024)
      --disk <file>        raw disk image exposed as a virtio-blk device (/dev/vda)
      --disk-readonly      open the disk image read only (sets VIRTIO_BLK_F_RO)
      --trace-mmio-stats   count MMIO accesses per guest physical address and
                           print the ten busiest when the VMM stops
    """
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

private func parseOptions() -> Options {
    var options = Options()
    var arguments = Array(CommandLine.arguments.dropFirst())
    while !arguments.isEmpty {
        let argument = arguments.removeFirst()
        func value() -> String {
            guard !arguments.isEmpty else {
                printUsage()
                exit(2)
            }
            return arguments.removeFirst()
        }
        switch argument {
        case "--kernel":
            options.kernelPath = value()
        case "--initrd":
            options.initrdPath = value()
        case "--append":
            options.append = value()
        case "--memory-mib":
            let text = value()
            guard let size = UInt64(text), size >= 16 else {
                printUsage()
                exit(2)
            }
            options.memoryMiB = size
        case "--disk":
            options.diskPath = value()
        case "--disk-readonly":
            options.diskReadOnly = true
        case "--trace-mmio-stats":
            options.traceMMIOStats = true
        case "-h", "--help":
            printUsage()
            exit(0)
        default:
            FileHandle.standardError.write(Data(("ERROR: unknown argument \(argument)\n").utf8))
            printUsage()
            exit(2)
        }
    }
    return options
}

// MARK: - Reading files

private func readFile(_ path: String) -> Data {
    guard let data = FileManager.default.contents(atPath: path) else {
        fail("cannot read \(path)")
    }
    return data
}

private func littleEndianU32(_ data: Data, _ offset: Int) -> UInt32 {
    var value: UInt32 = 0
    _ = withUnsafeMutableBytes(of: &value) { destination in
        data.copyBytes(to: destination, from: offset ..< (offset + 4))
    }
    return UInt32(littleEndian: value)
}

private func littleEndianU64(_ data: Data, _ offset: Int) -> UInt64 {
    var value: UInt64 = 0
    _ = withUnsafeMutableBytes(of: &value) { destination in
        data.copyBytes(to: destination, from: offset ..< (offset + 8))
    }
    return UInt64(littleEndian: value)
}

/// What the arm64 Linux boot protocol guarantees in the Image header.
private struct ImageHeader {
    var textOffset: UInt64
    var imageSize: UInt64
    var flags: UInt64
}

private func inspectImageHeader(_ data: Data) -> ImageHeader {
    guard data.count >= 64 else {
        fail("kernel image is only \(data.count) bytes; an arm64 Image header needs 64")
    }
    let magic = littleEndianU32(data, 56)
    // "ARMd" stored little endian, i.e. bytes 'A' 'R' 'M' 0x64.
    guard magic == 0x644d_5241 else {
        fail("bad arm64 Image magic \(hex32(magic)) at offset 56 (expected 0x644d5241 \"ARMd\")")
    }
    let header = ImageHeader(textOffset: littleEndianU64(data, 8),
                             imageSize: littleEndianU64(data, 16),
                             flags: littleEndianU64(data, 48))
    guard header.imageSize > 0 else {
        fail("arm64 Image header reports image_size 0")
    }
    guard header.imageSize <= UInt64(data.count) else {
        fail("arm64 Image header reports image_size \(header.imageSize) but the file is \(data.count) bytes")
    }
    return header
}

// MARK: - Devices

/// Everything the exception handlers need to reach.
private struct Devices: @unchecked Sendable {
    let pl011: PL011
    let pci: PCIHostBridge
    let blockBackend: VirtioBlockBackend?
    let diskDescriptor: Int32
}

// MARK: - Register helpers

private func readRegister(_ vcpu: hv_vcpu_t, _ which: hv_reg_t) -> UInt64 {
    var value: UInt64 = 0
    check("hv_vcpu_get_reg", hv_vcpu_get_reg(vcpu, which, &value))
    return value
}

private func writeRegister(_ vcpu: hv_vcpu_t, _ which: hv_reg_t, _ value: UInt64) {
    check("hv_vcpu_set_reg", hv_vcpu_set_reg(vcpu, which, value))
}

private func readSystemRegister(_ vcpu: hv_vcpu_t, _ which: hv_sys_reg_t) -> UInt64 {
    var value: UInt64 = 0
    check("hv_vcpu_get_sys_reg", hv_vcpu_get_sys_reg(vcpu, which, &value))
    return value
}

/// X0..X30 are numbered consecutively from HV_REG_X0.
private func generalRegister(_ index: UInt64) -> hv_reg_t {
    guard index <= 30 else {
        fail("x\(index) is not a general purpose register")
    }
    return hv_reg_t(rawValue: HV_REG_X0.rawValue + UInt32(index))
}

private func exitReasonName(_ reason: hv_exit_reason_t) -> String {
    switch reason {
    case HV_EXIT_REASON_CANCELED: return "CANCELED"
    case HV_EXIT_REASON_EXCEPTION: return "EXCEPTION"
    case HV_EXIT_REASON_VTIMER_ACTIVATED: return "VTIMER_ACTIVATED"
    case HV_EXIT_REASON_UNKNOWN: return "UNKNOWN"
    default: return "unknown (\(reason.rawValue))"
    }
}

// MARK: - PSCI (HVC), function IDs from DEN 0022

private let psciVersion: UInt64 = 0x8400_0000
private let psciCpuSuspend: UInt64 = 0xc400_0001
private let psciCpuOff: UInt64 = 0x8400_0002
private let psciCpuOn: UInt64 = 0xc400_0003
private let psciAffinityInfo: UInt64 = 0xc400_0004
private let psciMigrateInfoType: UInt64 = 0x8400_0006
private let psciSystemOff: UInt64 = 0x8400_0008
private let psciSystemReset: UInt64 = 0x8400_0009
private let psciFeatures: UInt64 = 0x8400_000a

private let psciImplementedFunctions: Set<UInt64> = [
    psciVersion, psciCpuSuspend, psciCpuOff, psciCpuOn, psciAffinityInfo,
    psciMigrateInfoType, psciSystemOff, psciSystemReset, psciFeatures,
]

private let psciNotSupported: UInt64 = ~UInt64(0)  // -1, as a 64-bit return value

private enum RunOutcome {
    case keepRunning
    case stop
}

// MARK: - MMIO statistics helpers

private func classifyMMIO(_ address: UInt64) -> String {
    if address >= uartBase, address < uartBase + uartSize {
        return "PL011 UART+\(hex(address - uartBase))"
    }
    if address >= pcieECAMBase, address < pcieECAMBase + pcieECAMSize {
        let offset = address - pcieECAMBase
        let bus = offset >> 20
        var within: UInt64 = offset & 0xF_FFFF
        let device = within >> 15
        within &= 0x7FFF
        let function = within >> 12
        let register = within & 0xFFF
        return "PCIe ECAM bus \(bus) dev \(device) fn \(function) reg \(hex(register))"
    }
    if address >= pcieMMIOBase, address < pcieMMIOBase + pcieMMIOSize {
        return "PCI MMIO window+\(hex(address - pcieMMIOBase))"
    }
    return "unknown"
}

private func printMMIOStatistics() {
    guard mmioStatistics.isEnabled else { return }
    let entries = mmioStatistics.top(10)
    print("")
    print("[v2] MMIO statistics: \(mmioStatistics.totalAccesses()) accesses to"
          + " \(mmioStatistics.distinctAddresses()) distinct addresses")
    for (rank, item) in entries.enumerated() {
        print(String(format: "[v2]  %2d. %@  reads=%d writes=%d total=%d  (%@)",
                     rank + 1, hex(item.address), item.entry.reads, item.entry.writes,
                     item.entry.total, classifyMMIO(item.address)))
    }
}

// MARK: - Main

private func main() {
    // Diagnostics and the guest console share stdout; keep the ordering and do
    // not lose lines when stdout is a file or a pipe.
    setvbuf(stdout, nil, _IONBF, 0)

    let options = parseOptions()
    guard let kernelPath = options.kernelPath else {
        printUsage()
        exit(2)
    }
    if options.traceMMIOStats {
        mmioStatistics.enable()
    }

    let pageSize = UInt64(getpagesize())
    let ramSize = options.memoryMiB * 1024 * 1024
    guard ramSize % pageSize == 0 else {
        fail("guest RAM size \(ramSize) is not a multiple of the page size \(pageSize)")
    }
    guard ramSize >= 64 * 1024 * 1024 else {
        fail("--memory-mib must be at least 64")
    }

    // The guest physical map must not overlap. Check it before anything runs.
    guard pcieMMIOBase >= gicDistributorBase + 0x0100_0000 else {
        fail("PCI MMIO window at \(hex(pcieMMIOBase)) overlaps the GIC region")
    }
    guard pcieMMIOBase + pcieMMIOSize <= pcieECAMBase else {
        fail("PCI MMIO window \(hex(pcieMMIOBase))..\(hex(pcieMMIOBase + pcieMMIOSize))"
             + " overlaps the ECAM at \(hex(pcieECAMBase))")
    }
    guard pcieECAMBase + pcieECAMSize <= ramBase else {
        fail("PCIE ECAM \(hex(pcieECAMBase))..\(hex(pcieECAMBase + pcieECAMSize))"
             + " reaches guest RAM at \(hex(ramBase))")
    }
    guard UInt64(pcieBusCount) * 0x10_0000 == pcieECAMSize else {
        fail("ECAM size \(hex(pcieECAMSize)) is not \(pcieBusCount) buses of 1 MiB")
    }

    // -- 1. Kernel image and header --------------------------------------
    let kernelData = readFile(kernelPath)
    let header = inspectImageHeader(kernelData)
    print("[v2] kernel: \(kernelPath) \(kernelData.count) bytes")
    print("[v2]   text_offset=\(hex(header.textOffset)) image_size=\(hex(header.imageSize))"
          + " flags=\(hex(header.flags))")

    var initrdData: Data?
    if let initrdPath = options.initrdPath {
        let data = readFile(initrdPath)
        guard !data.isEmpty else {
            fail("initrd \(initrdPath) is empty")
        }
        initrdData = data
        print("[v2] initrd: \(initrdPath) \(data.count) bytes")
    }

    // -- 2. Disk image ----------------------------------------------------
    var diskDescriptor: Int32 = -1
    var diskSize: UInt64 = 0
    if let diskPath = options.diskPath {
        let flags = options.diskReadOnly ? O_RDONLY : O_RDWR
        let descriptor = open(diskPath, flags)
        guard descriptor >= 0 else {
            fail("cannot open \(diskPath): errno \(errno)")
        }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            fail("fstat on \(diskPath) failed")
        }
        guard (status.st_mode & S_IFMT) == S_IFREG else {
            fail("--disk expects a regular file, \(diskPath) is not one")
        }
        diskSize = UInt64(status.st_size)
        guard diskSize > 0, diskSize % 512 == 0 else {
            close(descriptor)
            fail("disk image \(diskPath) is \(diskSize) bytes;"
                 + " it must be a non-zero multiple of 512")
        }
        diskDescriptor = descriptor
        print("[v2] disk: \(diskPath) \(diskSize / 1024 / 1024) MiB"
              + " (\(diskSize / 512) sectors, \(options.diskReadOnly ? "read-only" : "read-write"))")
    }

    // -- 3. GIC geometry, verified against the fixed layout ---------------
    var distributorSize = 0
    var distributorAlignment = 0
    var redistributorRegionSize = 0
    var redistributorAlignment = 0
    check("hv_gic_get_distributor_size", hv_gic_get_distributor_size(&distributorSize))
    check("hv_gic_get_distributor_base_alignment", hv_gic_get_distributor_base_alignment(&distributorAlignment))
    check("hv_gic_get_redistributor_region_size", hv_gic_get_redistributor_region_size(&redistributorRegionSize))
    check("hv_gic_get_redistributor_base_alignment", hv_gic_get_redistributor_base_alignment(&redistributorAlignment))

    print("[v2] GIC distributor: size=\(hex(UInt64(distributorSize)))"
          + " base_alignment=\(hex(UInt64(distributorAlignment)))")
    print("[v2] GIC redistributor: region_size=\(hex(UInt64(redistributorRegionSize)))"
          + " base_alignment=\(hex(UInt64(redistributorAlignment)))")

    guard distributorAlignment > 0, redistributorAlignment > 0 else {
        fail("GIC reported a zero base alignment (distributor \(distributorAlignment),"
             + " redistributor \(redistributorAlignment))")
    }
    guard gicDistributorBase % UInt64(distributorAlignment) == 0 else {
        fail("distributor base \(hex(gicDistributorBase)) is not aligned to \(hex(UInt64(distributorAlignment)))")
    }

    let redistributorSize = UInt64(redistributorRegionSize)
    let redistributorAlignmentValue = UInt64(redistributorAlignment)
    guard redistributorSize <= gicRedistributorMaximumSize else {
        fail("redistributor region needs \(hex(redistributorSize)) bytes but the design"
             + " reserves only \(hex(gicRedistributorMaximumSize)) (0x0A00_0000..0x0C00_0000)")
    }
    guard gicRedistributorBase % redistributorAlignmentValue == 0 else {
        fail("redistributor base \(hex(gicRedistributorBase)) is not aligned to \(hex(redistributorAlignmentValue))")
    }

    let distributorEnd = gicDistributorBase + UInt64(distributorSize)
    let redistributorEnd = gicRedistributorBase + redistributorSize
    print("[v2]   distributor \(hex(gicDistributorBase))..\(hex(distributorEnd))"
          + " redistributor \(hex(gicRedistributorBase))..\(hex(redistributorEnd))")

    guard distributorEnd <= gicRedistributorBase else {
        fail("distributor region \(hex(gicDistributorBase))..\(hex(distributorEnd))"
             + " overlaps the redistributor base \(hex(gicRedistributorBase))")
    }
    let overlapsUART = gicRedistributorBase < uartBase + uartSize && uartBase < redistributorEnd
    guard !overlapsUART else {
        fail("redistributor region \(hex(gicRedistributorBase))..\(hex(redistributorEnd))"
             + " overlaps the UART at \(hex(uartBase))")
    }
    guard redistributorEnd <= pcieMMIOBase else {
        fail("redistributor region \(hex(gicRedistributorBase))..\(hex(redistributorEnd))"
             + " reaches the PCI MMIO window at \(hex(pcieMMIOBase))")
    }

    // -- 4. Guest memory placement ---------------------------------------
    let kernelAddress = ramBase + kernelLoadOffset + header.textOffset
    let kernelEnd = kernelAddress + header.imageSize
    var initrdAddress: UInt64?
    var initrdEnd: UInt64?
    if let data = initrdData {
        let address = alignUp(kernelEnd, initrdAlignment)
        initrdAddress = address
        initrdEnd = address + UInt64(data.count)
    }
    let dtbAddress = alignUp(ramBase + ramSize - dtbRegionSize, 8)
    let ramEnd = ramBase + ramSize

    print("[v2] RAM \(hex(ramBase))..\(hex(ramEnd)) (\(options.memoryMiB) MiB)")
    print("[v2] kernel at \(hex(kernelAddress))..\(hex(kernelEnd)), entry PC \(hex(kernelAddress))")
    if let initrdAddress, let initrdEnd {
        print("[v2] initrd at \(hex(initrdAddress))..\(hex(initrdEnd))")
    }
    print("[v2] DTB region at \(hex(dtbAddress)) (size \(hex(dtbRegionSize)))")
    print("[v2] PCIe ECAM \(hex(pcieECAMBase))..\(hex(pcieECAMBase + pcieECAMSize))"
          + " (\(pcieBusCount) buses), MMIO window \(hex(pcieMMIOBase))..\(hex(pcieMMIOBase + pcieMMIOSize))")

    guard kernelEnd <= dtbAddress else {
        fail("kernel (ends at \(hex(kernelEnd))) does not fit below the DTB region (\(hex(dtbAddress)))")
    }
    if let initrdEnd {
        guard initrdEnd <= dtbAddress else {
            fail("initrd (ends at \(hex(initrdEnd))) does not fit below the DTB region (\(hex(dtbAddress)))")
        }
    }
    guard dtbAddress >= ramBase else {
        fail("DTB region at \(hex(dtbAddress)) is below the start of RAM")
    }

    // -- 5. VM, GIC, RAM --------------------------------------------------
    check("hv_vm_create", hv_vm_create(nil))

    let gicConfig = hv_gic_config_create()
    check("hv_gic_config_set_distributor_base",
          hv_gic_config_set_distributor_base(gicConfig, gicDistributorBase))
    check("hv_gic_config_set_redistributor_base",
          hv_gic_config_set_redistributor_base(gicConfig, gicRedistributorBase))
    check("hv_gic_create", hv_gic_create(gicConfig))
    print("[v2] GICv3 created")

    let ramPointer = mmap(nil, Int(ramSize), PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANON, -1, 0)
    guard ramPointer != MAP_FAILED, let ramPointer else {
        fail("mmap of \(ramSize) bytes failed")
    }
    memset(ramPointer, 0, Int(ramSize))

    let memoryFlags: hv_memory_flags_t =
        hv_memory_flags_t(HV_MEMORY_READ) |
        hv_memory_flags_t(HV_MEMORY_WRITE) |
        hv_memory_flags_t(HV_MEMORY_EXEC)
    check("hv_vm_map", hv_vm_map(ramPointer, ramBase, Int(ramSize), memoryFlags))
    print("[v2] mapped \(options.memoryMiB) MiB at \(hex(ramBase)) (RWX)")

    func hostPointer(_ guestAddress: UInt64) -> UnsafeMutableRawPointer {
        ramPointer.advanced(by: Int(guestAddress - ramBase))
    }

    // -- 6. Load the kernel, the initrd and the device tree ---------------
    _ = kernelData.withUnsafeBytes { bytes in
        memcpy(hostPointer(kernelAddress), bytes.baseAddress!, bytes.count)
    }
    sys_icache_invalidate(hostPointer(kernelAddress), kernelData.count)

    if let data = initrdData, let initrdAddress {
        _ = data.withUnsafeBytes { bytes in
            memcpy(hostPointer(initrdAddress), bytes.baseAddress!, bytes.count)
        }
    }

    let layout = MachineLayout(
        ramBase: ramBase,
        ramSize: ramSize,
        gicDistributorBase: gicDistributorBase,
        gicDistributorSize: UInt64(distributorSize),
        gicRedistributorBase: gicRedistributorBase,
        gicRedistributorSize: UInt64(redistributorRegionSize),
        uartBase: uartBase,
        uartSize: uartSize,
        uartSPI: uartSPI,
        initrdStart: initrdAddress,
        initrdEnd: initrdEnd,
        bootArgs: options.append,
        pcieECAMBase: pcieECAMBase,
        pcieECAMSize: pcieECAMSize,
        pcieBusCount: pcieBusCount,
        pcieMMIOBase: pcieMMIOBase,
        pcieMMIOSize: pcieMMIOSize,
        pcieINTxSPIBase: pcieINTxSPIBase
    )
    let deviceTree = buildDeviceTree(layout)
    guard UInt64(deviceTree.count) <= dtbRegionSize else {
        fail("device tree is \(deviceTree.count) bytes, larger than the \(dtbRegionSize) byte region")
    }
    _ = deviceTree.withUnsafeBytes { bytes in
        memcpy(hostPointer(dtbAddress), bytes.baseAddress!, bytes.count)
    }
    print("[v2] device tree: \(deviceTree.count) bytes at \(hex(dtbAddress))")
    print("[v2] bootargs: \(options.append)")

    // -- 7. Devices -------------------------------------------------------
    let pl011 = PL011(raiseInterrupt: { level in
        let result = hv_gic_set_spi(32 + uartSPI, level)
        if result != 0 {
            FileHandle.standardError.write(Data(("ERROR: hv_gic_set_spi failed with "
                + hex32(UInt32(bitPattern: result)) + "\n").utf8))
        }
    }, transmit: { byte in
        var value = byte
        _ = withUnsafeBytes(of: &value) { write(STDOUT_FILENO, $0.baseAddress, 1) }
    })

    let pciBridge = PCIHostBridge(
        ecamBase: pcieECAMBase,
        busCount: pcieBusCount,
        mmioWindow: pcieMMIOBase ..< (pcieMMIOBase + pcieMMIOSize),
        spiForSlotPin: { slot, pin in
            pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: slot, pin: pin)
        },
        raiseSPI: { spi, level in
            let result = hv_gic_set_spi(32 + spi, level)
            if result != 0 {
                FileHandle.standardError.write(Data(("ERROR: hv_gic_set_spi("
                    + String(32 + spi) + ") failed with "
                    + hex32(UInt32(bitPattern: result)) + "\n").utf8))
            }
        })
    print("[v2] PCIe host bridge: class 0x060000 in slot 0")

    let memory = GuestMemory(base: ramBase, pointer: ramPointer, size: Int(ramSize))
    var blockBackend: VirtioBlockBackend?
    if diskDescriptor >= 0 {
        do {
            let backend = try VirtioBlockBackend(fileDescriptor: diskDescriptor,
                                                 readOnly: options.diskReadOnly,
                                                 memory: memory)
            let device = VirtioPCIDevice(backend: backend, memory: memory)
            pciBridge.attach(device, slot: 1)
            blockBackend = backend
            print("[v2] virtio-blk: slot 1, INTx pin A -> SPI"
                  + " \(pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 1, pin: 1))"
                  + " (INTID \(32 + pcieSPIForSlotPin(base: pcieINTxSPIBase, slot: 1, pin: 1)))")
        } catch {
            fail("virtio-blk backend setup failed: \(error)")
        }
    }

    let devices = Devices(pl011: pl011, pci: pciBridge, blockBackend: blockBackend,
                          diskDescriptor: diskDescriptor)

    // -- 8. Threads -------------------------------------------------------
    makeTerminalRaw()
    installSignalHandlers()

    let vcpuThreadID = startThread {
        let code = runVirtualCPU(entryPC: kernelAddress, dtbAddress: dtbAddress, devices: devices)
        control.setExitCode(code)
        control.requestExit()
    }
    let stdinThreadID = startThread {
        readStandardInput(pl011: pl011)
    }

    // -- 9. Orchestrate ----------------------------------------------------
    let started = monotonicNanos()
    while !control.shouldExit && signalReceived == 0 {
        usleep(10_000)
    }
    let elapsed = monotonicNanos() - started

    control.requestExit()
    control.kickVCpu()
    restoreTerminal()

    pthread_join(vcpuThreadID, nil)
    pthread_join(stdinThreadID, nil)

    hv_vm_destroy()
    munmap(ramPointer, Int(ramSize))
    if diskDescriptor >= 0 {
        close(diskDescriptor)
    }

    let exitCode = control.currentExitCode()
    print("")
    print("[v2] stopped after \(String(format: "%.2f", Double(elapsed) / 1e9)) s: \(control.summary())")
    printMMIOStatistics()
    if signalReceived != 0 {
        exit(128 + signalReceived)
    }
    exit(exitCode)
}

// MARK: - Signals

nonisolated(unsafe) private var signalHandlerInstalled = false

private func installSignalHandlers() {
    guard !signalHandlerInstalled else { return }
    signalHandlerInstalled = true
    var action = sigaction()
    action.__sigaction_u.__sa_handler = { number in
        signalReceived = number
    }
    sigemptyset(&action.sa_mask)
    action.sa_flags = 0
    for number in [SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGALRM] {
        sigaction(number, &action, nil)
    }
    atexit {
        restoreTerminal()
    }
}

// MARK: - Standard input

/// Terminal input thread: raw byte stream into the PL011 receive FIFO.
/// Ctrl-] (0x1D) asks the VMM to stop.
private func readStandardInput(pl011: PL011) {
    defer { restoreTerminal() }

    var buffer = [UInt8](repeating: 0, count: 256)
    readLoop: while !control.shouldExit && signalReceived == 0 {
        var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, 100)
        if ready < 0 {
            if errno == EINTR { continue }
            break readLoop
        }
        if ready == 0 { continue }

        let count = read(STDIN_FILENO, &buffer, buffer.count)
        if count <= 0 {
            // EOF (e.g. stdin connected to /dev/null) or a read error: the
            // guest keeps running without console input.
            break readLoop
        }
        for index in 0 ..< count {
            let byte = buffer[index]
            if byte == 0x1d {
                FileHandle.standardError.write(Data("[v2] Ctrl-] received, stopping\n".utf8))
                control.requestExit()
                control.kickVCpu()
                break readLoop
            }
            // The UART model holds 32 bytes; pace the feed so that a burst
            // (pasted line) is not lost while the guest drains the FIFO.
            if index > 0 {
                usleep(300)
            }
            control.noteInput()
            pl011.receive(byte)
        }
    }
}

// MARK: - vCPU thread

/// Creates, runs and destroys the vCPU. All three happen on this thread.
private func runVirtualCPU(entryPC: UInt64, dtbAddress: UInt64, devices: Devices) -> Int32 {
    var vcpu: hv_vcpu_t = 0
    var exitInfoPointer: UnsafeMutablePointer<hv_vcpu_exit_t>?
    guard hv_vcpu_create(&vcpu, &exitInfoPointer, nil) == 0, let exitInfo = exitInfoPointer else {
        fail("hv_vcpu_create failed")
    }
    defer { hv_vcpu_destroy(vcpu) }
    control.setVCpu(vcpu)

    // Affinity 0.0.0: the GIC routes redistributors by MPIDR affinity and the
    // value must be final before the vCPU runs.
    check("hv_vcpu_set_sys_reg(MPIDR_EL1)",
          hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_MPIDR_EL1, 0x8000_0000))

    writeRegister(vcpu, HV_REG_X0, dtbAddress)
    for index in 1 ... 3 {
        writeRegister(vcpu, generalRegister(UInt64(index)), 0)
    }
    writeRegister(vcpu, HV_REG_PC, entryPC)
    writeRegister(vcpu, HV_REG_CPSR, initialCPSR)

    // hv_vcpu.h: while the VTimer mask is set the vCPU does not exit when the
    // timer expires. Clear it once at start-up so the very first expiry is
    // reported (and delivered by the GIC device).
    var vtimerMasked = true
    check("hv_vcpu_get_vtimer_mask", hv_vcpu_get_vtimer_mask(vcpu, &vtimerMasked))
    print("[v2] vtimer mask at start: \(vtimerMasked)")
    if vtimerMasked {
        check("hv_vcpu_set_vtimer_mask", hv_vcpu_set_vtimer_mask(vcpu, false))
    }

    print("[v2] vCPU 0: PC=\(hex(entryPC)) x0(dtb)=\(hex(dtbAddress)) CPSR=\(hex(initialCPSR))")
    print("[v2] running (Ctrl-] stops the VMM)")
    print("")

    var lastReason = "none"
    var lastPC = entryPC
    var lastESR: UInt64 = 0
    var lastFAR: UInt64 = 0
    var lastIPA: UInt64 = 0
    var exitCode: Int32 = 0
    var consecutiveVTimerExits = 0

    runLoop: while true {
        if control.shouldExit || signalReceived != 0 {
            break
        }
        let result = hv_vcpu_run(vcpu)
        guard result == 0 else {
            if control.shouldExit || signalReceived != 0 {
                break
            }
            fail("hv_vcpu_run failed with \(hex32(UInt32(bitPattern: result)))"
                 + " at PC=\(hex(readRegister(vcpu, HV_REG_PC)))")
        }

        let exit = exitInfo.pointee
        lastReason = exitReasonName(exit.reason)
        lastESR = exit.exception.syndrome
        lastFAR = exit.exception.virtual_address
        lastIPA = exit.exception.physical_address

        switch exit.reason {
        case HV_EXIT_REASON_EXCEPTION:
            consecutiveVTimerExits = 0
            let outcome = handleException(vcpu, syndrome: lastESR,
                                          virtualAddress: lastFAR, physicalAddress: lastIPA,
                                          devices: devices)
            lastPC = readRegister(vcpu, HV_REG_PC)
            if outcome == .stop {
                exitCode = 0
                break runLoop
            }

        case HV_EXIT_REASON_VTIMER_ACTIVATED:
            control.countVTimer()
            consecutiveVTimerExits += 1
            if control.firstVTimerExit() {
                print("[v2] virtual timer activated; the HVF GIC device delivers the"
                      + " EL1 virtual timer interrupt, so the timer mask is cleared immediately")
            }
            if consecutiveVTimerExits > 1000 {
                print("[v2] virtual timer kept activating for 1000 consecutive exits;"
                      + " the guest never reprogrammed CNTV_CVAL_EL0, giving up")
                lastPC = readRegister(vcpu, HV_REG_PC)
                exitCode = 1
                break runLoop
            }
            // hv_vcpu.h: the exit masks the timer automatically and the caller
            // is expected to make the guest interrupt pending; with the GIC
            // device the interrupt is delivered by the GIC itself, so the mask is
            // cleared again right away and the guest reprograms CNTV_CVAL_EL0
            // when it services the interrupt.
            check("hv_vcpu_set_vtimer_mask", hv_vcpu_set_vtimer_mask(vcpu, false))
            lastPC = readRegister(vcpu, HV_REG_PC)

        case HV_EXIT_REASON_CANCELED:
            if control.shouldExit || signalReceived != 0 {
                break runLoop
            }
            // A stray cancellation: resume the guest.
            continue

        default:
            lastPC = readRegister(vcpu, HV_REG_PC)
            print("[v2] unexpected exit: reason=\(lastReason)"
                  + " esr=\(hex(lastESR)) far=\(hex(lastFAR)) ipa=\(hex(lastIPA))"
                  + " pc=\(hex(lastPC))")
            exitCode = 1
            break runLoop
        }
    }

    print("")
    print("[v2] last exit: \(lastReason) pc=\(hex(lastPC)) esr=\(hex(lastESR))"
          + " far=\(hex(lastFAR)) ipa=\(hex(lastIPA))")
    return exitCode
}

// MARK: - Exceptions

private func handleException(_ vcpu: hv_vcpu_t, syndrome: UInt64,
                             virtualAddress: UInt64, physicalAddress: UInt64,
                             devices: Devices) -> RunOutcome {
    let exceptionClass = (syndrome >> 26) & 0x3f

    switch exceptionClass {
    case 0x24:
        return handleDataAbort(vcpu, syndrome: syndrome, physicalAddress: physicalAddress,
                               devices: devices)
    case 0x16:
        return handleHVC(vcpu)
    case 0x18:
        return handleSystemRegisterTrap(vcpu, syndrome: syndrome)
    case 0x01:
        return handleWaitForInterrupt(vcpu)
    default:
        let pc = readRegister(vcpu, HV_REG_PC)
        print("[v2] unhandled exception: EC=" + String(format: "0x%llx", exceptionClass)
              + " esr=\(hex(syndrome)) far=\(hex(virtualAddress)) ipa=\(hex(physicalAddress))"
              + " pc=\(hex(pc))")
        return .stop
    }
}

/// EC 0x24: data abort from a lower exception level, taken because the
/// accessed IPA is not mapped. With ISV=1 the ESR carries the transfer
/// details needed to emulate the access.
///
/// Dispatch order: PL011, then PCIe (ECAM and the BARs inside the MMIO
/// window), then anything else.
private func handleDataAbort(_ vcpu: hv_vcpu_t, syndrome: UInt64,
                             physicalAddress: UInt64, devices: Devices) -> RunOutcome {
    control.countDataAbort()

    let isValid = (syndrome >> 24) & 0x1
    let sizeAccess = (syndrome >> 22) & 0x3
    let transferRegister = (syndrome >> 16) & 0x1f
    let is64Bit = (syndrome >> 15) & 0x1
    let isWrite = (syndrome >> 6) & 0x1
    let width = 1 << Int(sizeAccess)
    let address = physicalAddress

    defer {
        let pc = readRegister(vcpu, HV_REG_PC)
        writeRegister(vcpu, HV_REG_PC, pc &+ 4)
    }

    guard isValid == 1 else {
        print("[v2] data abort without a valid syndrome register (ISV=0) at \(hex(address));"
              + " skipping the instruction")
        return .keepRunning
    }

    let valueMask: UInt64 = width >= 8 ? ~0 : (UInt64(1) << (8 * width)) - 1

    func storeResult(_ value: UInt64) {
        guard isWrite == 0, transferRegister != 31 else { return }
        let registerValue = is64Bit == 1 ? value : (value & 0xffff_ffff)
        writeRegister(vcpu, generalRegister(transferRegister), registerValue)
    }

    func transferValue() -> UInt64 {
        if transferRegister == 31 {
            return 0  // XZR as the transfer register: writing zero
        }
        return readRegister(vcpu, generalRegister(transferRegister)) & valueMask
    }

    // -- PL011 ------------------------------------------------------------
    if address >= uartBase, address + UInt64(width) <= uartBase + uartSize {
        mmioStatistics.record(address, isWrite: isWrite == 1)
        let offset = address - uartBase
        if isWrite == 1 {
            devices.pl011.write(offset: offset, size: width, value: transferValue())
        } else {
            storeResult(devices.pl011.read(offset: offset, size: width) & valueMask)
        }
        return .keepRunning
    }

    // -- PCIe (ECAM configuration space and the MMIO window) --------------
    let inECAM = address >= pcieECAMBase && address + UInt64(width) <= pcieECAMBase + pcieECAMSize
    let inMMIOWindow = address >= pcieMMIOBase && address + UInt64(width) <= pcieMMIOBase + pcieMMIOSize

    if inECAM || inMMIOWindow {
        mmioStatistics.record(address, isWrite: isWrite == 1)
        if isWrite == 1 {
            // A write to the configuration space of an unimplemented function
            // has no effect (PCI Express Base Specification, configuration
            // mechanisms); the bridge reports it by returning false.
            _ = devices.pci.mmioWrite(address: address, size: width, value: transferValue())
        } else if let value = devices.pci.mmioRead(address: address, size: width) {
            storeResult(value & valueMask)
        } else {
            // A configuration read from an unimplemented function and a read
            // from an unassigned part of the MMIO window both return all ones.
            storeResult(~0 & valueMask)
        }
        return .keepRunning
    }

    // -- Unknown ----------------------------------------------------------
    mmioStatistics.record(address, isWrite: isWrite == 1)
    if control.firstUnknownMMIO() {
        let direction = isWrite == 1 ? "write" : "read"
        print("[v2] unhandled MMIO \(direction) at \(hex(address)) (\(width) byte\(width == 1 ? "" : "s"),"
              + " x\(transferRegister)); reads return 0 from now on")
    }
    storeResult(0)
    return .keepRunning
}

/// EC 0x16: HVC from a lower exception level. Used as the PSCI conduit.
private func handleHVC(_ vcpu: hv_vcpu_t) -> RunOutcome {
    control.countHVC()

    let function = readRegister(vcpu, HV_REG_X0)
    let argument1 = readRegister(vcpu, HV_REG_X1)
    let pc = readRegister(vcpu, HV_REG_PC)

    switch function {
    case psciVersion:
        writeRegister(vcpu, HV_REG_X0, 0x0001_0000)  // PSCI 1.0
    case psciCpuSuspend:
        writeRegister(vcpu, HV_REG_X0, 0)  // accepted, nothing to do
    case psciCpuOff:
        print("[v2] PSCI CPU_OFF at pc=\(hex(pc))")
        return .stop
    case psciCpuOn:
        writeRegister(vcpu, HV_REG_X0, ~UInt64(1))  // INVALID_PARAMETERS (-2): one CPU
    case psciAffinityInfo:
        writeRegister(vcpu, HV_REG_X0, 0)  // ON
    case psciMigrateInfoType:
        writeRegister(vcpu, HV_REG_X0, 2)  // not required
    case psciSystemOff:
        print("[v2] PSCI SYSTEM_OFF at pc=\(hex(pc))")
        return .stop
    case psciSystemReset:
        print("[v2] PSCI SYSTEM_RESET at pc=\(hex(pc)) (reset)")
        return .stop
    case psciFeatures:
        writeRegister(vcpu, HV_REG_X0, psciImplementedFunctions.contains(argument1) ? 0 : psciNotSupported)
    default:
        writeRegister(vcpu, HV_REG_X0, psciNotSupported)
    }

    // HVC leaves PC on the following instruction already.
    return .keepRunning
}

/// EC 0x18: trapped system register access. V2 answers reads with 0 and
/// ignores writes, which is enough for the registers a guest probes.
private func handleSystemRegisterTrap(_ vcpu: hv_vcpu_t, syndrome: UInt64) -> RunOutcome {
    control.countSystemRegisterTrap()

    // ISS: Op0[21:20] Op2[19:17] Op1[16:14] CRn[13:10] Rt[9:5] CRm[4:1] Direction[0]
    let op0 = (syndrome >> 20) & 0x3
    let op2 = (syndrome >> 17) & 0x7
    let op1 = (syndrome >> 14) & 0x7
    let crn = (syndrome >> 10) & 0xf
    let rt = (syndrome >> 5) & 0x1f
    let crm = (syndrome >> 1) & 0xf
    let isWrite = syndrome & 0x1

    if control.firstSystemRegisterTrap() {
        print(String(format: "[v2] trapped system register S%d_%d_C%d_C%d_%d (x%d, %@);"
                     + " reads return 0 and writes are ignored",
                     op0, op1, crn, crm, op2, rt, isWrite == 1 ? "write" : "read"))
    }

    if isWrite == 0, rt != 31 {
        writeRegister(vcpu, generalRegister(rt), 0)
    }

    let pc = readRegister(vcpu, HV_REG_PC)
    writeRegister(vcpu, HV_REG_PC, pc &+ 4)
    return .keepRunning
}

/// EC 0x01: WFI or WFE. Sleep until the virtual timer expires (at most 10 ms)
/// or input arrives, so that an idle guest still makes progress and the host
/// does not spin.
private func handleWaitForInterrupt(_ vcpu: hv_vcpu_t) -> RunOutcome {
    control.countWFI()

    let controlRegister = readSystemRegister(vcpu, HV_SYS_REG_CNTV_CTL_EL0)
    let compareValue = readSystemRegister(vcpu, HV_SYS_REG_CNTV_CVAL_EL0)
    var offset: UInt64 = 0
    check("hv_vcpu_get_vtimer_offset", hv_vcpu_get_vtimer_offset(vcpu, &offset))
    let counter = mach_absolute_time() &- offset

    let enabled = (controlRegister & 0x1) != 0
    let masked = (controlRegister & 0x2) != 0
    var sleepTicks: UInt64 = 0
    if enabled, !masked {
        let remaining = Int64(bitPattern: compareValue &- counter)
        if remaining > 0 {
            sleepTicks = min(UInt64(remaining), nanosToTicks(maximumIdleNanos))
        }
    }

    if sleepTicks > 0 {
        let deadline = monotonicNanos() &+ ticksToNanos(sleepTicks)
        while !control.shouldExit, signalReceived == 0, monotonicNanos() < deadline {
            if control.consumeInputPending() {
                break
            }
            usleep(500)
        }
    }

    let pc = readRegister(vcpu, HV_REG_PC)
    writeRegister(vcpu, HV_REG_PC, pc &+ 4)
    return .keepRunning
}

// MARK: - Entry point

main()
