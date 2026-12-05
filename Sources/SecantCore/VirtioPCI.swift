import Foundation

/// Backend of a virtio device. The transport owns the PCI and virtqueue
/// plumbing; the backend owns the device-specific behaviour.
public protocol VirtioDeviceBackend: AnyObject {
    var deviceType: UInt16 { get }
    var deviceFeatures: UInt64 { get }
    var queueCount: Int { get }
    var maxQueueSize: UInt16 { get }
    func readConfig(offset: Int, size: Int) -> UInt64
    func writeConfig(offset: Int, size: Int, value: UInt64)
    /// Processes the queue named by a notification. Returns true when the
    /// backend placed something on the used ring; the transport decides
    /// whether that warrants an interrupt.
    func processQueue(index: Int, queue: VirtQueue) -> Bool
    func reset()
    /// PCI class code (base class, subclass, programming interface) of the function.
    var pciClassCode: UInt32 { get }
    /// PCI subsystem device ID of the function.
    var pciSubsystemID: UInt16 { get }
    /// Returns, and forgets, the queues other than the one just processed whose
    /// used rings the backend filled during that call. The transport signals
    /// them as well. Called with the transport lock held.
    func takeExtraUsedQueues() -> [Int]
    /// Shared memory regions (virtio 1.2, 4.1.4.7) the device declares. The
    /// transport places them on BAR 4 as 64 bit prefetchable memory. At most one
    /// region is supported; it sits at offset 0 of the BAR.
    var sharedMemoryRegions: [VirtioSharedMemoryRegion] { get }
    /// Reports the guest-physical base of a shared memory region whenever it
    /// changes, or nil when the BAR is not decoded. Called with the transport
    /// lock released.
    func sharedMemoryBaseChanged(id: UInt8, base: UInt64?)
    /// Reports the feature bits the driver accepted, once, when FEATURES_OK is
    /// set. Called with the transport lock held, so it must not call the transport.
    func driverFeaturesAccepted(_ features: UInt64)
    /// Hands the backend a way to tell the transport that it filled the used ring of
    /// a queue outside a notification, as a 3D device's GPU thread does. The transport
    /// calls it once, from its initialiser. The transport then raises the queue's
    /// interrupt when the driver wants one, under its own lock.
    func connectUsedRingSignal(_ signal: @escaping (_ queue: Int) -> Void)
    /// Hands the backend a way to tell the transport that the device configuration changed,
    /// as a device does when it raises a bit in `events_read`. The transport calls it once,
    /// from its initialiser. The transport then raises the configuration interrupt: the
    /// configuration vector under MSI-X, otherwise INTx with ISR bit 1.
    func connectConfigurationSignal(_ signal: @escaping () -> Void)
}

extension VirtioDeviceBackend {
    /// Mass storage, subclass 0x80 (other), as the transport has always reported.
    public var pciClassCode: UInt32 { 0x01_80_00 }

    /// The subsystem ID the transport has always reported.
    public var pciSubsystemID: UInt16 { 0x1100 }

    /// Most backends use only the queue that was notified.
    public func takeExtraUsedQueues() -> [Int] { [] }

    /// Most devices have no shared memory.
    public var sharedMemoryRegions: [VirtioSharedMemoryRegion] { [] }

    public func sharedMemoryBaseChanged(id: UInt8, base: UInt64?) {}

    public func driverFeaturesAccepted(_ features: UInt64) {}

    public func connectUsedRingSignal(_ signal: @escaping (_ queue: Int) -> Void) {}

    /// Most devices never change their configuration on their own.
    public func connectConfigurationSignal(_ signal: @escaping () -> Void) {}
}

/// A shared memory region of a virtio device (`struct virtio_pci_cap64` with
/// `cfg_type` 8). `id` is the shmid the driver selects the region by; `size` is
/// the region's length in bytes, a power of two of at least 64 KiB.
public struct VirtioSharedMemoryRegion: Equatable, Sendable {
    public var id: UInt8
    public var size: UInt64

    public init(id: UInt8, size: UInt64) {
        self.id = id
        self.size = size
    }
}

/// Modern virtio-pci transport (virtio 1.2, section 4.1) on a single 32-bit
/// MMIO BAR.
///
/// The register model follows `struct virtio_pci_common_cfg` and the four
/// vendor-specific capabilities of the specification. Only the legacy-free
/// ("modern") interface is implemented: the device always offers
/// `VIRTIO_F_VERSION_1`.
///
/// Interrupts use INTx (a level triggered line, with the ISR status register)
/// until the driver enables MSI-X through its PCI capability. The MSI-X table
/// and pending bit array sit in BAR 0 after the virtio regions, and hold one
/// entry per queue plus one for configuration changes (at least two). While
/// MSI-X is enabled, a used buffer notification sends the queue's message and a
/// configuration change sends the configuration message; a vector that was not
/// assigned, or one beyond the table, reads as `NO_VECTOR` and sends nothing.
/// A masked entry or the function mask holds its message in the pending bit
/// array until it is cleared. Messages leave through `connectMSI`, where the
/// data is the INTID, as for NVMe.
///
/// The model is thread safe: the vCPU thread performs the BAR accesses while
/// the interrupt line may be observed from the host side. All state is guarded
/// by a lock, and the interrupt callback is invoked after the lock has been
/// released.
public final class VirtioPCIDevice: PCIDevice, @unchecked Sendable {
    /// Size of the memory BAR exposed by the transport. It must be a power of
    /// two, so the MSI-X table and pending bit array at 0x4000 and 0x5000 fit
    /// in a 32 KiB BAR.
    public static let barSize: UInt64 = 0x8000

    /// Region layout inside BAR 0, from the virtio 1.2 specification 4.1.4.
    private enum Region {
        static let commonOffset: UInt32 = 0x0000
        static let commonLength: UInt32 = 0x38
        static let isrOffset: UInt32 = 0x1000
        static let isrLength: UInt32 = 1
        static let deviceOffset: UInt32 = 0x2000
        /// The backend interface exposes no configuration size, so the
        /// transport reserves one page for the device-specific configuration.
        static let deviceLength: UInt32 = 0x100
        static let notifyOffset: UInt32 = 0x3000
        /// Each queue owns four bytes in the notification area.
        static let notifyMultiplier: UInt32 = 4
        /// MSI-X table, sixteen bytes per entry, after the notification area.
        static let msixTableOffset: UInt32 = 0x4000
        /// MSI-X pending bit array, after the table.
        static let msixPBAOffset: UInt32 = 0x5000
    }

    /// Offsets of `struct virtio_pci_common_cfg` (virtio 1.2, 4.1.4.3).
    private enum Common {
        static let deviceFeatureSelect: UInt64 = 0x00
        static let deviceFeature: UInt64 = 0x04
        static let driverFeatureSelect: UInt64 = 0x08
        static let driverFeature: UInt64 = 0x0C
        static let configMSIXVector: UInt64 = 0x10
        static let numQueues: UInt64 = 0x12
        static let deviceStatus: UInt64 = 0x14
        static let configGeneration: UInt64 = 0x15
        static let queueSelect: UInt64 = 0x16
        static let queueSize: UInt64 = 0x18
        static let queueMSIXVector: UInt64 = 0x1A
        static let queueEnable: UInt64 = 0x1C
        static let queueNotifyOff: UInt64 = 0x1E
        static let queueDescriptor: UInt64 = 0x20
        static let queueDriver: UInt64 = 0x28
        static let queueDevice: UInt64 = 0x30
        /// Total size of the common configuration structure.
        static let length: UInt64 = 0x38
    }

    private enum Status {
        static let driverOK: UInt8 = 1 << 2
        static let featuresOK: UInt8 = 1 << 3
    }

    /// `VIRTIO_F_VERSION_1`; the transport always offers it.
    private static let eventIndexFeature: UInt64 = 1 << 29
    private static let version1Feature: UInt64 = 1 << 32

    /// Configuration types of `struct virtio_pci_cap` (virtio 1.2, 4.1.4).
    private enum CapabilityType: UInt8 {
        case common = 1
        case notify = 2
        case ISR = 3
        case device = 4
        case sharedMemory = 8
    }

    /// BAR that holds the shared memory region, when the device has one.
    static let sharedMemoryBAR = 4

    /// Value read from the MSI-X vector registers when no vector is assigned.
    private static let noVector: UInt16 = 0xFFFF

    /// Index of the MSI-X capability in `capabilities`, after the four virtio ones.
    private static let msixCapabilityIndex = 4

    /// State of one virtqueue as configured through the common configuration.
    private struct QueueState {
        var size: UInt16
        var enabled = false
        var descriptorAddress: UInt64 = 0
        var driverAddress: UInt64 = 0
        var deviceAddress: UInt64 = 0
        var queue: VirtQueue?
        /// Vector of this queue's MSI-X message, or NO_VECTOR.
        var msixVector: UInt16 = VirtioPCIDevice.noVector
    }

    /// Work collected while the lock is held and performed after it is released.
    private struct Effects {
        /// New state of the INTx line, when it changes.
        var line: Bool?
        var messages: [(address: UInt64, data: UInt32)] = []

        /// Adds the work of `other`; a line change takes the later value.
        mutating func merge(_ other: Effects) {
            messages += other.messages
            if let line = other.line {
                self.line = line
            }
        }
    }

    /// One MSI-X table entry in the standard PCI layout.
    private struct MSIXEntry {
        var address: UInt64 = 0
        var data: UInt32 = 0
        var masked = false
    }

    private enum AddressField {
        case descriptor
        case driver
        case device
    }

    private let backend: VirtioDeviceBackend
    private let memory: GuestMemory
    private let lock = NSLock()
    /// The shared memory regions of the device, at most one; see `VirtioDeviceBackend`.
    private let sharedMemoryRegions: [VirtioSharedMemoryRegion]
    /// Last base reported for the shared memory region; nil when not decoded.
    private var sharedMemoryBase: UInt64?
    /// The boot framebuffer that BAR 0 exposes, or `nil` for the plain layout in
    /// which BAR 0 holds the register block.
    private let bootFramebuffer: BootFramebuffer?

    /// Interrupt line callback installed by the PCI host bridge. The line
    /// starts low, so the callback is only used when the state changes.
    private var interruptHandler: ((Bool) -> Void)?
    private var interruptLineActive = false

    // Negotiation state.
    private var deviceFeatureSelect: UInt32 = 0
    private var driverFeatureSelect: UInt32 = 0
    private var driverFeatures: UInt64 = 0
    private var deviceStatus: UInt8 = 0

    private var queueSelect: UInt16 = 0
    private var queues: [QueueState]

    /// Interrupt status byte: bit 0 is a queue interrupt, bit 1 a configuration change.
    private var interruptStatus: UInt8 = 0
    /// ISR bit 1: the device configuration changed (virtio 1.2, 4.1.4.5).
    private static let isrConfigurationChange: UInt8 = 2

    /// Message Control bits the driver can set: Function Mask (bit 14) and
    /// Enable (bit 15). The table size is added when the word is reported.
    private var msixControl: UInt16 = 0
    /// Number of table entries: one per queue plus the configuration vector.
    private let vectorCount: Int
    private var msixTable: [MSIXEntry]
    /// Pending bit array: one bit per entry, set while its message is held.
    private var pendingVectors: [Bool]
    /// `config_msix_vector`, or NO_VECTOR.
    private var configVector: UInt16 = VirtioPCIDevice.noVector
    private var msiSignal: ((UInt64, UInt32) -> Void)?
    /// Records the handshake when `SECANT_VIRTIO_TRACE` selects this slot; nil otherwise.
    private let trace: VirtioTracer?

    /// Creates the transport.
    /// - Parameters:
    ///   - bootFramebuffer: when given, BAR 0 is the 16 MiB boot framebuffer and
    ///     the register block moves to BAR 2. Every capability and the MSI-X
    ///     table and PBA name BAR 2 then.
    ///   - trace: when given, the handshake is recorded through it.
    public init(
        backend: VirtioDeviceBackend,
        memory: GuestMemory,
        bootFramebuffer: BootFramebuffer? = nil,
        trace: VirtioTracer? = nil
    ) {
        let vectors = max(backend.queueCount + 1, 2)
        let regions = backend.sharedMemoryRegions
        precondition(regions.count <= 1, "virtio-pci supports one shared memory region")
        precondition(regions.allSatisfy { $0.size >= 0x1_0000 && $0.size & ($0.size - 1) == 0 },
                     "a shared memory region is a power of two of at least 64 KiB")
        self.backend = backend
        self.memory = memory
        self.bootFramebuffer = bootFramebuffer
        self.trace = trace
        self.sharedMemoryRegions = regions
        self.queues = (0..<max(backend.queueCount, 0)).map { _ in
            QueueState(size: backend.maxQueueSize)
        }
        self.vectorCount = vectors
        self.msixTable = Array(repeating: MSIXEntry(), count: vectors)
        self.pendingVectors = Array(repeating: false, count: vectors)
        backend.connectUsedRingSignal { [weak self] index in
            self?.usedRingUpdated(index: index)
        }
        backend.connectConfigurationSignal { [weak self] in
            self?.signalConfigurationChange()
        }
    }

    // MARK: - PCI identity

    public var vendorID: UInt16 { 0x1AF4 }
    public var deviceID: UInt16 { UInt16(0x1040 &+ Int(backend.deviceType)) }
    public var revisionID: UInt8 { 1 }
    /// Base class 0x01 (mass storage), subclass 0x80, programming interface 0x00.
    public var classCode: UInt32 { backend.pciClassCode }
    public var subsystemVendorID: UInt16 { 0x1AF4 }
    public var subsystemID: UInt16 { backend.pciSubsystemID }
    public var interruptPin: UInt8 { 1 }

    /// BAR that holds the register block: BAR 0, or BAR 2 with a boot framebuffer.
    private var registerBAR: UInt8 {
        bootFramebuffer == nil ? 0 : 2
    }

    public var bars: [PCIBar?] {
        var bars: [PCIBar?]
        if bootFramebuffer != nil {
            bars = [
                PCIBar(size: BootFramebuffer.size, prefetchable: true),
                nil,
                PCIBar(size: Self.barSize),
                nil, nil, nil
            ]
        } else {
            bars = [PCIBar(size: Self.barSize)]
            bars.append(contentsOf: Array(repeating: nil, count: 5))
        }
        // The shared memory region is one 64 bit prefetchable BAR (BAR 4 and 5).
        if let region = sharedMemoryRegions.first {
            bars[Self.sharedMemoryBAR] = PCIBar(size: region.size, prefetchable: true, is64Bit: true)
        }
        return bars
    }

    public var capabilities: [PCICapability] {
        let queueCount = UInt32(max(queues.count, 1))
        return [
            vendorCapability(
                type: .common,
                offset: Region.commonOffset,
                length: Region.commonLength
            ),
            vendorCapability(
                type: .notify,
                offset: Region.notifyOffset,
                length: Region.notifyMultiplier * queueCount,
                notifyMultiplier: Region.notifyMultiplier
            ),
            vendorCapability(
                type: .ISR,
                offset: Region.isrOffset,
                length: Region.isrLength
            ),
            vendorCapability(
                type: .device,
                offset: Region.deviceOffset,
                length: Region.deviceLength
            ),
            PCICapability(
                id: 0x11,
                body: msixCapabilityBody(control: UInt16(vectorCount - 1))
            )
        ] + sharedMemoryRegions.map(sharedMemoryCapability)
    }

    public func connectInterrupt(_ setLevel: @escaping (Bool) -> Void) {
        lock.lock()
        interruptHandler = setLevel
        lock.unlock()
    }

    /// Installs the MSI-X delivery callback; `data` is the INTID, as for NVMe.
    public func connectMSI(_ signal: @escaping (_ address: UInt64, _ data: UInt32) -> Void) {
        lock.lock()
        msiSignal = signal
        lock.unlock()
    }

    /// Signals a configuration change. While MSI-X is enabled, this sends the configuration
    /// vector's message when a vector is assigned. Otherwise INTx is raised with ISR bit 1
    /// (the configuration change bit, virtio 1.2, 4.1.4.5).
    public func signalConfigurationChange() {
        lock.lock()
        var effects = Effects()
        if msixEnabled {
            if configVector != Self.noVector {
                effects = signalVectorLocked(Int(configVector))
            }
        } else {
            interruptStatus |= Self.isrConfigurationChange
            if !interruptLineActive {
                interruptLineActive = true
                effects = Effects(line: true)
            }
        }
        apply(effects)
        lock.unlock()
    }

    /// The MSI-X body is live, so the Message Control word reflects the driver's
    /// choices. The virtio capabilities keep their static bodies.
    public func capabilityBody(capabilityIndex: Int) -> [UInt8] {
        guard capabilityIndex == Self.msixCapabilityIndex else {
            let entries = capabilities
            guard entries.indices.contains(capabilityIndex) else { return [] }
            return entries[capabilityIndex].body
        }
        lock.lock()
        defer { lock.unlock() }
        return msixCapabilityBody(control: msixControlWordLocked())
    }

    /// Handles a write to the MSI-X capability. Only Function Mask (bit 14) and
    /// Enable (bit 15) of Message Control are writable; the virtio capabilities
    /// are read only.
    public func capabilityWrite(capabilityIndex: Int, offset: Int, size: Int, value: UInt32) {
        guard capabilityIndex == Self.msixCapabilityIndex, size > 0 else { return }

        lock.lock()
        var effects = Effects()
        if offset < 2 {
            let shift = UInt32(offset * 8)
            let width = UInt32(min(size, 2 - offset) * 8)
            let fieldMask = ((UInt32(1) << width) - 1) << shift
            let writable = UInt32(0xC000) & fieldMask
            let insertion = (value << shift) & writable
            let wasEnabled = msixEnabled
            let wasMasked = msixFunctionMasked
            msixControl = UInt16(truncatingIfNeeded: (UInt32(msixControl) & ~writable) | insertion)
            if wasEnabled && !msixEnabled {
                // MSI-X gave way to INTx: held messages are dropped. The stored
                // vectors stay, as in QEMU, and are used again once MSI-X is enabled.
                pendingVectors = Array(repeating: false, count: vectorCount)
            }
            if let trace {
                if wasEnabled != msixEnabled {
                    trace.msixEnableChange(old: wasEnabled, new: msixEnabled)
                }
                if wasMasked != msixFunctionMasked {
                    trace.msixFunctionMaskChange(old: wasMasked, new: msixFunctionMasked)
                }
            }
            effects.messages = deliverPendingLocked()
            effects.line = lowerLineForMSIXLocked()
        }
        apply(effects)
        lock.unlock()
    }

    /// Resets the transport and the backend, as a write of zero to
    /// `device_status` does. The driver then negotiates from scratch.
    public func reset() {
        lock.lock()
        let effects = resetLocked()
        apply(effects)
        lock.unlock()
    }

    /// Prints the notification counts of a traced transport. Does nothing when
    /// the transport is not traced.
    public func emitTraceSummary() {
        lock.lock()
        trace?.emitSummary()
        lock.unlock()
    }

    // MARK: - BAR access

    /// Forwards the decoding state of BAR 0 to the boot framebuffer, which maps it,
    /// and reports the base of the shared memory region to the backend when it changes.
    public func barDecodeChanged(bar: Int, address: UInt64, memoryEnabled: Bool) {
        if bar == 0, let bootFramebuffer {
            bootFramebuffer.barDecodeChanged(address: address, memoryEnabled: memoryEnabled)
        }
        guard bar == Self.sharedMemoryBAR, let region = sharedMemoryRegions.first else { return }
        let base: UInt64? = memoryEnabled && address != 0 ? address : nil

        lock.lock()
        guard base != sharedMemoryBase else {
            lock.unlock()
            return
        }
        sharedMemoryBase = base
        trace?.sharedMemoryBaseChanged(id: region.id, base: base)
        lock.unlock()

        backend.sharedMemoryBaseChanged(id: region.id, base: base)
    }

    public func barRead(bar: Int, offset: UInt64, size: Int) -> UInt64 {
        guard bar == Int(registerBAR), size > 0, offset < Self.barSize else { return 0 }

        var effects = Effects()
        var value: UInt64 = 0

        lock.lock()
        switch offset {
        case ..<UInt64(Region.isrOffset):
            value = readCommonLocked(offset: offset, size: size)

        case UInt64(Region.isrOffset)..<UInt64(Region.deviceOffset):
            if offset == UInt64(Region.isrOffset) {
                value = UInt64(interruptStatus)
                // Reading the ISR acknowledges every pending queue interrupt
                // and deasserts the level triggered line.
                interruptStatus = 0
                if interruptLineActive {
                    interruptLineActive = false
                    effects.line = false
                }
            }

        case UInt64(Region.deviceOffset)..<UInt64(Region.notifyOffset):
            value = backend.readConfig(
                offset: Int(offset - UInt64(Region.deviceOffset)),
                size: size
            )
            trace?.deviceConfigRead(
                offset: Int(offset - UInt64(Region.deviceOffset)),
                size: size,
                value: mask(value, size: size)
            )

        case UInt64(Region.msixTableOffset)..<UInt64(Region.msixPBAOffset):
            value = bytesValue(
                msixTableBytesLocked(),
                offset: Int(offset - UInt64(Region.msixTableOffset)),
                size: size
            )

        case UInt64(Region.msixPBAOffset)..<Self.barSize:
            value = bytesValue(
                pbaBytesLocked(),
                offset: Int(offset - UInt64(Region.msixPBAOffset)),
                size: size
            )

        default:
            // The notification area is write only.
            value = 0
        }
        apply(effects)
        lock.unlock()
        return mask(value, size: size)
    }

    public func barWrite(bar: Int, offset: UInt64, size: Int, value: UInt64) {
        guard bar == Int(registerBAR), size > 0, offset < Self.barSize else { return }

        var effects = Effects()

        lock.lock()
        switch offset {
        case ..<UInt64(Region.isrOffset):
            effects = writeCommonLocked(offset: offset, size: size, value: value)

        case UInt64(Region.isrOffset)..<UInt64(Region.deviceOffset):
            // The ISR status register is read only.
            break

        case UInt64(Region.deviceOffset)..<UInt64(Region.notifyOffset):
            backend.writeConfig(
                offset: Int(offset - UInt64(Region.deviceOffset)),
                size: size,
                value: mask(value, size: size)
            )

        case UInt64(Region.notifyOffset)..<UInt64(Region.msixTableOffset):
            effects = notifyLocked(offset: offset)

        case UInt64(Region.msixTableOffset)..<UInt64(Region.msixPBAOffset):
            effects = writeMSIXTableLocked(
                offset: Int(offset - UInt64(Region.msixTableOffset)),
                size: size,
                value: mask(value, size: size)
            )

        default:
            // The pending bit array is read only.
            break
        }
        apply(effects)
        lock.unlock()
    }

    // MARK: - Common configuration

    private func readCommonLocked(offset: UInt64, size: Int) -> UInt64 {
        guard offset < Common.length else { return 0 }
        let bytes = commonRegisterBytesLocked()
        let start = Int(offset)
        let end = min(start + size, bytes.count)

        var value: UInt64 = 0
        for position in start..<end {
            value |= UInt64(bytes[position]) << (8 * UInt64(position - start))
        }
        if let trace {
            if offset == Common.deviceFeature {
                trace.deviceFeatureRead(select: deviceFeatureSelect, value: value)
            } else if offset == Common.queueSize {
                trace.queueSizeRead(queue: Int(queueSelect), value: value)
            }
        }
        return value
    }

    /// Snapshot of the whole `virtio_pci_common_cfg` structure, so that reads of
    /// any width and alignment can be served from one place.
    private func commonRegisterBytesLocked() -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Int(Common.length))

        let queue = selectedQueueLocked()

        append(UInt64(deviceFeatureSelect), width: 4, to: &bytes)             // 0x00
        append(offeredFeatureWordLocked(), width: 4, to: &bytes)              // 0x04
        append(UInt64(driverFeatureSelect), width: 4, to: &bytes)             // 0x08
        append(driverFeatureWordLocked(), width: 4, to: &bytes)               // 0x0C
        append(UInt64(configVector), width: 2, to: &bytes)                   // 0x10
        append(UInt64(queues.count), width: 2, to: &bytes)                    // 0x12
        append(UInt64(deviceStatus), width: 1, to: &bytes)                    // 0x14
        append(0, width: 1, to: &bytes)                                       // 0x15
        append(UInt64(queueSelect), width: 2, to: &bytes)                     // 0x16
        // A queue that does not exist reports a size of zero.
        append(queue.map { UInt64($0.size) } ?? 0, width: 2, to: &bytes)       // 0x18
        append(UInt64(queue?.msixVector ?? Self.noVector), width: 2, to: &bytes)                   // 0x1A
        append(queue?.enabled == true ? 1 : 0, width: 2, to: &bytes)          // 0x1C
        append(UInt64(queueSelect), width: 2, to: &bytes)                     // 0x1E
        append(queue?.descriptorAddress ?? 0, width: 8, to: &bytes)           // 0x20
        append(queue?.driverAddress ?? 0, width: 8, to: &bytes)               // 0x28
        append(queue?.deviceAddress ?? 0, width: 8, to: &bytes)               // 0x30
        return bytes
    }

    /// The 32-bit device feature word chosen by `device_feature_select`.
    private func offeredFeatureWordLocked() -> UInt64 {
        let offered = backend.deviceFeatures | Self.version1Feature | Self.eventIndexFeature
        guard deviceFeatureSelect < 2 else { return 0 }
        return UInt64(UInt32(truncatingIfNeeded: offered >> (32 * UInt64(deviceFeatureSelect))))
    }

    /// The 32-bit driver feature word chosen by `driver_feature_select`.
    private func driverFeatureWordLocked() -> UInt64 {
        guard driverFeatureSelect < 2 else { return 0 }
        return UInt64(UInt32(truncatingIfNeeded: driverFeatures >> (32 * UInt64(driverFeatureSelect))))
    }

    /// Writes a common configuration register. The returned effects are
    /// performed once the lock is released.
    private func writeCommonLocked(offset: UInt64, size: Int, value: UInt64) -> Effects {
        switch offset {
        case Common.deviceFeatureSelect:
            deviceFeatureSelect = UInt32(truncatingIfNeeded: value)
            trace?.deviceFeatureSelectWrite(deviceFeatureSelect)

        case Common.driverFeatureSelect:
            driverFeatureSelect = UInt32(truncatingIfNeeded: value)
            trace?.driverFeatureSelectWrite(driverFeatureSelect)

        case Common.driverFeature:
            trace?.driverFeatureWrite(select: driverFeatureSelect, value: value & 0xFFFF_FFFF)
            let offered = backend.deviceFeatures | Self.version1Feature | Self.eventIndexFeature
            guard driverFeatureSelect < 2 else { return Effects() }
            let shift = 32 * UInt64(driverFeatureSelect)
            let mask = UInt64(0xFFFF_FFFF) << shift
            let accepted = ((value & 0xFFFF_FFFF) << shift) & offered
            driverFeatures = (driverFeatures & ~mask) | accepted

        case Common.deviceStatus:
            return writeDeviceStatusLocked(UInt8(truncatingIfNeeded: value))

        case Common.queueSelect:
            queueSelect = UInt16(truncatingIfNeeded: value)
            trace?.queueSelectWrite(queueSelect)

        case Common.queueSize:
            // The driver chooses the queue size. Only a power of two between
            // one and the maximum offered by the device is adopted; anything
            // else is ignored (virtio 1.2, 4.1.4.3).
            let requested = UInt16(truncatingIfNeeded: value)
            let maximum = backend.maxQueueSize
            guard requested > 0, requested <= maximum, requested & (requested &- 1) == 0 else {
                trace?.queueSizeWrite(queue: Int(queueSelect), written: requested, adopted: false)
                return Effects()
            }
            var adopted = false
            withSelectedQueueLocked { queue in
                guard !queue.enabled else { return }
                queue.size = requested
                adopted = true
            }
            trace?.queueSizeWrite(queue: Int(queueSelect), written: requested, adopted: adopted)

        case Common.queueEnable:
            setQueueEnabledLocked(UInt16(truncatingIfNeeded: value) != 0)

        case Common.configMSIXVector:
            // As QEMU does: the vector is stored and read back whatever the MSI-X
            // Enable state; only a value past the table reads NO_VECTOR. Delivery
            // waits for MSI-X Enable (see `interruptLocked`).
            configVector = storedVector(UInt16(truncatingIfNeeded: value))
            trace?.msixConfigWrite(written: UInt16(truncatingIfNeeded: value), readBack: configVector)

        case Common.queueMSIXVector:
            // Stored whatever the MSI-X Enable state, as for `config_msix_vector`.
            let vector = storedVector(UInt16(truncatingIfNeeded: value))
            withSelectedQueueLocked { queue in
                queue.msixVector = vector
            }
            trace?.queueMSIXVectorWrite(
                queue: Int(queueSelect),
                written: UInt16(truncatingIfNeeded: value),
                readBack: selectedQueueLocked()?.msixVector ?? Self.noVector
            )

        case Common.queueDescriptor..<(Common.queueDescriptor + 8):
            writeQueueAddressLocked(field: .descriptor, offset: offset, size: size, value: value)

        case Common.queueDriver..<(Common.queueDriver + 8):
            writeQueueAddressLocked(field: .driver, offset: offset, size: size, value: value)

        case Common.queueDevice..<(Common.queueDevice + 8):
            writeQueueAddressLocked(field: .device, offset: offset, size: size, value: value)

        default:
            // device_feature, num_queues, config_generation and
            // queue_notify_off are read only.
            break
        }
        return Effects()
    }

    private func writeDeviceStatusLocked(_ value: UInt8) -> Effects {
        let previous = deviceStatus
        // A write of zero resets the whole transport.
        guard value != 0 else {
            trace?.deviceStatusWrite(old: previous, requested: 0, applied: 0)
            return resetLocked()
        }

        var status = value
        if status & Status.featuresOK != 0, driverFeatures & Self.version1Feature == 0 {
            // The driver did not acknowledge VIRTIO_F_VERSION_1, so the
            // feature set cannot be accepted.
            status &= ~Status.featuresOK
        }
        deviceStatus = status
        trace?.deviceStatusWrite(old: previous, requested: value, applied: status)
        if status & Status.featuresOK != 0, previous & Status.featuresOK == 0 {
            trace?.driverFeaturesAccepted(driverFeatures)
            backend.driverFeaturesAccepted(driverFeatures)
        }
        return Effects()
    }

    /// Resets every transport register and the backend. The MSI-X table and
    /// Message Control are PCI state and stay as the driver left them; only the
    /// vector assignments and the messages held for them are cleared.
    private func resetLocked() -> Effects {
        deviceStatus = 0
        deviceFeatureSelect = 0
        driverFeatureSelect = 0
        driverFeatures = 0
        queueSelect = 0
        interruptStatus = 0
        for index in queues.indices {
            queues[index] = QueueState(size: backend.maxQueueSize)
        }
        configVector = Self.noVector
        pendingVectors = Array(repeating: false, count: vectorCount)

        var effects = Effects()
        if interruptLineActive {
            interruptLineActive = false
            effects.line = false
        }
        backend.reset()
        return effects
    }

    private func selectedQueueLocked() -> QueueState? {
        guard queues.indices.contains(Int(queueSelect)) else { return nil }
        return queues[Int(queueSelect)]
    }

    /// Applies `body` to the queue selected by `queue_select`; an out of range
    /// selection is ignored rather than allowed to trap.
    private func withSelectedQueueLocked(_ body: (inout QueueState) -> Void) {
        guard queues.indices.contains(Int(queueSelect)) else { return }
        body(&queues[Int(queueSelect)])
    }

    private func writeQueueAddressLocked(
        field: AddressField,
        offset: UInt64,
        size: Int,
        value: UInt64
    ) {
        let start: UInt64
        switch field {
        case .descriptor: start = Common.queueDescriptor
        case .driver: start = Common.queueDriver
        case .device: start = Common.queueDevice
        }

        guard offset >= start, offset + UInt64(size) <= start + 8, size <= 8 else { return }

        let shift = 8 * (offset - start)
        let width = 8 * UInt64(size)
        let fieldMask = ((width >= 64 ? UInt64.max : (UInt64(1) << width) - 1)) << shift
        let insertion = (value << shift) & fieldMask

        withSelectedQueueLocked { queue in
            // Addresses are frozen once the queue has been enabled.
            guard !queue.enabled else { return }
            switch field {
            case .descriptor:
                queue.descriptorAddress = (queue.descriptorAddress & ~fieldMask) | insertion
            case .driver:
                queue.driverAddress = (queue.driverAddress & ~fieldMask) | insertion
            case .device:
                queue.deviceAddress = (queue.deviceAddress & ~fieldMask) | insertion
            }
        }
    }

    private func setQueueEnabledLocked(_ enabled: Bool) {
        let index = Int(queueSelect)
        withSelectedQueueLocked { queue in
            if enabled {
                guard !queue.enabled else { return }
                queue.enabled = true
                queue.queue = VirtQueue(
                    memory: memory,
                    size: queue.size,
                    descriptorTable: queue.descriptorAddress,
                    availableRing: queue.driverAddress,
                    usedRing: queue.deviceAddress,
                    eventIndex: driverFeatures & Self.eventIndexFeature != 0
                )
                trace?.queueEnable(
                    queue: index,
                    size: queue.size,
                    descriptor: queue.descriptorAddress,
                    driver: queue.driverAddress,
                    device: queue.deviceAddress
                )
            } else {
                guard queue.enabled else { return }
                queue.enabled = false
                queue.queue = nil
                trace?.queueDisable(queue: index)
            }
        }
    }

    // MARK: - Notification and interrupts

    /// Handles a write to the notification area. While MSI-X is enabled the
    /// queue's vector decides how it is signalled; otherwise INTx and the ISR
    /// are used.
    private func notifyLocked(offset: UInt64) -> Effects {
        let base = UInt64(Region.notifyOffset)
        let multiplier = UInt64(Region.notifyMultiplier)
        guard offset >= base, (offset - base) % multiplier == 0 else { return Effects() }

        // The address selects the queue (`queue_notify_off` = queue index).
        let index = Int((offset - base) / multiplier)
        guard queues.indices.contains(index), queues[index].enabled, let queue = queues[index].queue else {
            trace?.notification(queue: index, handled: false)
            return Effects()
        }
        trace?.notification(queue: index, handled: true)
        return serviceLocked(index: index, queue: queue)
    }

    /// Lets the backend process `index` and signals every queue whose used ring
    /// it filled, the notified one included.
    private func serviceLocked(index: Int, queue: VirtQueue) -> Effects {
        var candidates: [Int] = backend.processQueue(index: index, queue: queue) ? [index] : []
        candidates += backend.takeExtraUsedQueues()

        var effects = Effects()
        for candidate in candidates where queues.indices.contains(candidate) {
            guard queues[candidate].enabled, let used = queues[candidate].queue, used.shouldInterrupt() else {
                continue
            }
            effects.merge(interruptLocked(queue: candidate))
        }
        return effects
    }

    /// Raises the interrupt of `queue`: its MSI-X message while MSI-X is enabled,
    /// otherwise INTx with the ISR bit.
    private func interruptLocked(queue index: Int) -> Effects {
        if msixEnabled {
            // NO_VECTOR means no interrupt at all, so neither INTx nor the ISR
            // is touched.
            let vector = queues[index].msixVector
            guard vector != Self.noVector else { return Effects() }
            return signalVectorLocked(Int(vector))
        }

        interruptStatus |= 1
        guard !interruptLineActive else { return Effects() }
        interruptLineActive = true
        return Effects(line: true)
    }

    /// Raises the interrupt of `index` after the backend filled its used ring from outside a
    /// notification. Nothing happens unless the driver is OK, the queue is enabled and the
    /// driver wants an interrupt for it. Called from the backend's own thread; the lock makes
    /// the used ring's writes visible before the interrupt is raised.
    func usedRingUpdated(index: Int) {
        lock.lock()
        var effects = Effects()
        if deviceStatus & Status.driverOK != 0,
           queues.indices.contains(index),
           queues[index].enabled,
           let used = queues[index].queue,
           used.shouldInterrupt() {
            effects = interruptLocked(queue: index)
        }
        apply(effects)
        lock.unlock()
    }

    /// Lets the backend push data to the guest: the host side of a device calls
    /// this after it has queued bytes for a receive queue. The queue is processed
    /// as a notification would process it, but only once the driver is OK and the
    /// queue is enabled; otherwise nothing happens and the data stays with the
    /// backend. Must not be called from inside the backend's own callbacks.
    public func serviceQueueFromHost(index: Int) {
        lock.lock()
        var effects = Effects()
        if deviceStatus & Status.driverOK != 0,
           queues.indices.contains(index),
           queues[index].enabled,
           let queue = queues[index].queue {
            effects = serviceLocked(index: index, queue: queue)
        }
        apply(effects)
        lock.unlock()
    }

    // MARK: - MSI-X

    private var msixEnabled: Bool {
        msixControl & 0x8000 != 0
    }

    private var msixFunctionMasked: Bool {
        msixControl & 0x4000 != 0
    }

    /// Message Control as reported: the fixed table size plus the live bits.
    private func msixControlWordLocked() -> UInt16 {
        msixControl | UInt16(vectorCount - 1)
    }

    /// Sends the message of `vector` now, or holds it in the pending bit array
    /// while it is masked.
    private func signalVectorLocked(_ vector: Int) -> Effects {
        if msixEnabled, !msixFunctionMasked, !msixTable[vector].masked {
            return Effects(messages: [(address: msixTable[vector].address, data: msixTable[vector].data)])
        }
        pendingVectors[vector] = true
        return Effects()
    }

    /// Sends every held message whose entry is no longer masked, and clears its
    /// pending bit.
    private func deliverPendingLocked() -> [(address: UInt64, data: UInt32)] {
        guard msixEnabled, !msixFunctionMasked else { return [] }
        var messages: [(address: UInt64, data: UInt32)] = []
        for vector in msixTable.indices where pendingVectors[vector] && !msixTable[vector].masked {
            pendingVectors[vector] = false
            messages.append((address: msixTable[vector].address, data: msixTable[vector].data))
        }
        return messages
    }

    /// While MSI-X is enabled the INTx line stays low, so a line raised before
    /// the switch is lowered.
    private func lowerLineForMSIXLocked() -> Bool? {
        guard msixEnabled, interruptLineActive else { return nil }
        interruptLineActive = false
        return false
    }

    /// The table entry for `value`, or NO_VECTOR when it lies beyond the table.
    private func storedVector(_ value: UInt16) -> UInt16 {
        Int(value) < vectorCount ? value : Self.noVector
    }

    private func msixTableBytesLocked() -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(vectorCount * 16)
        for entry in msixTable {
            append(entry.address, width: 8, to: &bytes)
            append(UInt64(entry.data), width: 4, to: &bytes)
            append(entry.masked ? 1 : 0, width: 4, to: &bytes)
        }
        return bytes
    }

    /// The pending bit array, one bit per entry, padded to whole 64 bit words.
    private func pbaBytesLocked() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: (vectorCount + 63) / 64 * 8)
        for vector in pendingVectors.indices where pendingVectors[vector] {
            bytes[vector / 8] |= UInt8(1) << UInt8(vector % 8)
        }
        return bytes
    }

    /// Writes into the MSI-X table. Changing an entry can release a held message.
    private func writeMSIXTableLocked(offset: Int, size: Int, value: UInt64) -> Effects {
        for index in 0..<size {
            let position = offset + index
            guard position < vectorCount * 16 else { break }
            let entryIndex = position / 16
            let fieldOffset = position % 16
            let byte = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index)))

            switch fieldOffset {
            case 0..<8:
                let shift = UInt64(fieldOffset * 8)
                msixTable[entryIndex].address &= ~(UInt64(0xFF) << shift)
                msixTable[entryIndex].address |= UInt64(byte) << shift
            case 8..<12:
                let shift = UInt32((fieldOffset - 8) * 8)
                msixTable[entryIndex].data &= ~(UInt32(0xFF) << shift)
                msixTable[entryIndex].data |= UInt32(byte) << shift
            default:
                // Vector control: bit 0 is the mask; the other bits are reserved.
                if fieldOffset == 12 {
                    msixTable[entryIndex].masked = byte & 1 != 0
                }
            }
        }
        return Effects(messages: deliverPendingLocked())
    }

    // MARK: - Helpers

    /// Performs the work collected under the lock. Called with the lock released.
    /// Sends the effects. Called with the lock held, so that the line levels reach the
    /// handler in the order the state changed them: a level delivered after the lock is
    /// released can overtake a later one, which leaves the line low while the state is high.
    private func apply(_ effects: Effects) {
        for message in effects.messages {
            msiSignal?(message.address, message.data)
        }
        if let line = effects.line {
            interruptHandler?(line)
        }
    }

    /// Body of the MSI-X capability: Message Control, then the table and PBA
    /// offsets (both in BAR 0). The `id` and `next` bytes are added by the bridge.
    private func msixCapabilityBody(control: UInt16) -> [UInt8] {
        var body: [UInt8] = [
            UInt8(truncatingIfNeeded: control),
            UInt8(truncatingIfNeeded: control >> 8)
        ]
        // The BIR in the low three bits names the BAR of each structure.
        body.append(contentsOf: littleEndian(Region.msixTableOffset | UInt32(registerBAR)))
        body.append(contentsOf: littleEndian(Region.msixPBAOffset | UInt32(registerBAR)))
        return body
    }

    /// Reads `size` little-endian bytes at `offset` from a register snapshot.
    /// Bytes beyond the snapshot read as zero.
    private func bytesValue(_ bytes: [UInt8], offset: Int, size: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<size {
            let position = offset + index
            guard bytes.indices.contains(position) else { break }
            value |= UInt64(bytes[position]) << (8 * UInt64(index))
        }
        return value
    }

    /// Builds one vendor-specific capability. `body` excludes the `cap_vndr`
    /// and `cap_next` bytes, which the host bridge fills in.
    private func vendorCapability(
        type: CapabilityType,
        offset: UInt32,
        length: UInt32,
        notifyMultiplier: UInt32? = nil
    ) -> PCICapability {
        let capabilityLength: UInt8 = notifyMultiplier == nil ? 16 : 20
        // cap_len, cfg_type, bar, id, padding[2]
        var body: [UInt8] = [capabilityLength, type.rawValue, registerBAR, 0, 0, 0]
        body.append(contentsOf: littleEndian(offset))
        body.append(contentsOf: littleEndian(length))
        if let multiplier = notifyMultiplier {
            body.append(contentsOf: littleEndian(multiplier))
        }
        return PCICapability(id: 0x09 /* vendor specific */, body: body)
    }

    /// Builds the shared memory capability: `virtio_pci_cap64` with cfg_type 8,
    /// the region at offset 0 of BAR 4, and its length split in two dwords.
    private func sharedMemoryCapability(_ region: VirtioSharedMemoryRegion) -> PCICapability {
        // cap_len 24, cfg_type 8, bar, id (shmid), padding[2]
        var body: [UInt8] = [24, 8, UInt8(Self.sharedMemoryBAR), region.id, 0, 0]
        body.append(contentsOf: littleEndian(0))                                             // offset
        body.append(contentsOf: littleEndian(UInt32(truncatingIfNeeded: region.size)))       // length
        body.append(contentsOf: littleEndian(0))                                             // offset_hi
        body.append(contentsOf: littleEndian(UInt32(truncatingIfNeeded: region.size >> 32))) // length_hi
        return PCICapability(id: 0x09 /* vendor specific */, body: body)
    }

    private func littleEndian(_ value: UInt32) -> [UInt8] {
        [
            UInt8(truncatingIfNeeded: value),
            UInt8(truncatingIfNeeded: value >> 8),
            UInt8(truncatingIfNeeded: value >> 16),
            UInt8(truncatingIfNeeded: value >> 24)
        ]
    }

    private func append(_ value: UInt64, width: Int, to bytes: inout [UInt8]) {
        for index in 0..<width {
            bytes.append(UInt8(truncatingIfNeeded: value >> (8 * UInt64(index))))
        }
    }

    private func mask(_ value: UInt64, size: Int) -> UInt64 {
        switch size {
        case 1: return value & 0xFF
        case 2: return value & 0xFFFF
        case 4: return value & 0xFFFF_FFFF
        default: return value
        }
    }
}
