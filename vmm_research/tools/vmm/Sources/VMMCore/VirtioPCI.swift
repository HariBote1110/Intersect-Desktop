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
}

extension VirtioDeviceBackend {
    /// Mass storage, subclass 0x80 (other), as the transport has always reported.
    public var pciClassCode: UInt32 { 0x01_80_00 }

    /// The subsystem ID the transport has always reported.
    public var pciSubsystemID: UInt16 { 0x1100 }
}

/// Modern virtio-pci transport (virtio 1.2, section 4.1) on a single 32-bit
/// MMIO BAR.
///
/// The register model follows `struct virtio_pci_common_cfg` and the four
/// vendor-specific capabilities of the specification. Only the legacy-free
/// ("modern") interface is implemented: the device always offers
/// `VIRTIO_F_VERSION_1`, MSI-X is absent and every MSI-X vector register reads
/// as `NO_VECTOR`.
///
/// The model is thread safe: the vCPU thread performs the BAR accesses while
/// the interrupt line may be observed from the host side. All state is guarded
/// by a lock, and the interrupt callback is invoked after the lock has been
/// released.
public final class VirtioPCIDevice: PCIDevice, @unchecked Sendable {
    /// Size of the memory BAR exposed by the transport.
    public static let barSize: UInt64 = 0x4000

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
        static let featuresOK: UInt8 = 1 << 3
    }

    /// `VIRTIO_F_VERSION_1`; the transport always offers it.
    private static let version1Feature: UInt64 = 1 << 32

    /// Configuration types of `struct virtio_pci_cap` (virtio 1.2, 4.1.4).
    private enum CapabilityType: UInt8 {
        case common = 1
        case notify = 2
        case ISR = 3
        case device = 4
    }

    /// Value read from the MSI-X vector registers when no vector is assigned.
    private static let noVector: UInt16 = 0xFFFF

    /// State of one virtqueue as configured through the common configuration.
    private struct QueueState {
        var size: UInt16
        var enabled = false
        var descriptorAddress: UInt64 = 0
        var driverAddress: UInt64 = 0
        var deviceAddress: UInt64 = 0
        var queue: VirtQueue?
    }

    private enum AddressField {
        case descriptor
        case driver
        case device
    }

    private let backend: VirtioDeviceBackend
    private let memory: GuestMemory
    private let lock = NSLock()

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

    /// Interrupt status byte. Only bit 0 (queue interrupt) is modelled.
    private var interruptStatus: UInt8 = 0

    public init(backend: VirtioDeviceBackend, memory: GuestMemory) {
        self.backend = backend
        self.memory = memory
        self.queues = (0..<max(backend.queueCount, 0)).map { _ in
            QueueState(size: backend.maxQueueSize)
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

    public var bars: [PCIBar?] {
        var bars: [PCIBar?] = [PCIBar(size: Self.barSize)]
        bars.append(contentsOf: Array(repeating: nil, count: 5))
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
            )
        ]
    }

    public func connectInterrupt(_ setLevel: @escaping (Bool) -> Void) {
        lock.lock()
        interruptHandler = setLevel
        lock.unlock()
    }

    /// Resets the transport and the backend, as a write of zero to
    /// `device_status` does. The driver then negotiates from scratch.
    public func reset() {
        var pendingLineState: Bool?

        lock.lock()
        pendingLineState = resetLocked()
        lock.unlock()

        if let state = pendingLineState {
            interruptHandler?(state)
        }
    }

    // MARK: - BAR access

    public func barRead(bar: Int, offset: UInt64, size: Int) -> UInt64 {
        guard bar == 0, size > 0, offset < Self.barSize else { return 0 }

        var pendingLineState: Bool?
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
                    pendingLineState = false
                }
            }

        case UInt64(Region.deviceOffset)..<UInt64(Region.notifyOffset):
            value = backend.readConfig(
                offset: Int(offset - UInt64(Region.deviceOffset)),
                size: size
            )

        default:
            // The notification area is write only.
            value = 0
        }
        lock.unlock()

        if let state = pendingLineState {
            interruptHandler?(state)
        }
        return mask(value, size: size)
    }

    public func barWrite(bar: Int, offset: UInt64, size: Int, value: UInt64) {
        guard bar == 0, size > 0, offset < Self.barSize else { return }

        var pendingLineState: Bool?

        lock.lock()
        switch offset {
        case ..<UInt64(Region.isrOffset):
            pendingLineState = writeCommonLocked(offset: offset, size: size, value: value)

        case UInt64(Region.isrOffset)..<UInt64(Region.deviceOffset):
            // The ISR status register is read only.
            break

        case UInt64(Region.deviceOffset)..<UInt64(Region.notifyOffset):
            backend.writeConfig(
                offset: Int(offset - UInt64(Region.deviceOffset)),
                size: size,
                value: mask(value, size: size)
            )

        default:
            pendingLineState = notifyLocked(offset: offset)
        }
        lock.unlock()

        if let state = pendingLineState {
            interruptHandler?(state)
        }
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
        append(UInt64(Self.noVector), width: 2, to: &bytes)                   // 0x10
        append(UInt64(queues.count), width: 2, to: &bytes)                    // 0x12
        append(UInt64(deviceStatus), width: 1, to: &bytes)                    // 0x14
        append(0, width: 1, to: &bytes)                                       // 0x15
        append(UInt64(queueSelect), width: 2, to: &bytes)                     // 0x16
        // A queue that does not exist reports a size of zero.
        append(queue.map { UInt64($0.size) } ?? 0, width: 2, to: &bytes)       // 0x18
        append(UInt64(Self.noVector), width: 2, to: &bytes)                   // 0x1A
        append(queue?.enabled == true ? 1 : 0, width: 2, to: &bytes)          // 0x1C
        append(UInt64(queueSelect), width: 2, to: &bytes)                     // 0x1E
        append(queue?.descriptorAddress ?? 0, width: 8, to: &bytes)           // 0x20
        append(queue?.driverAddress ?? 0, width: 8, to: &bytes)               // 0x28
        append(queue?.deviceAddress ?? 0, width: 8, to: &bytes)               // 0x30
        return bytes
    }

    /// The 32-bit device feature word chosen by `device_feature_select`.
    private func offeredFeatureWordLocked() -> UInt64 {
        let offered = backend.deviceFeatures | Self.version1Feature
        guard deviceFeatureSelect < 2 else { return 0 }
        return UInt64(UInt32(truncatingIfNeeded: offered >> (32 * UInt64(deviceFeatureSelect))))
    }

    /// The 32-bit driver feature word chosen by `driver_feature_select`.
    private func driverFeatureWordLocked() -> UInt64 {
        guard driverFeatureSelect < 2 else { return 0 }
        return UInt64(UInt32(truncatingIfNeeded: driverFeatures >> (32 * UInt64(driverFeatureSelect))))
    }

    /// Writes a common configuration register. Returns the new line state when
    /// the interrupt line changed and the callback must be invoked.
    private func writeCommonLocked(offset: UInt64, size: Int, value: UInt64) -> Bool? {
        switch offset {
        case Common.deviceFeatureSelect:
            deviceFeatureSelect = UInt32(truncatingIfNeeded: value)

        case Common.driverFeatureSelect:
            driverFeatureSelect = UInt32(truncatingIfNeeded: value)

        case Common.driverFeature:
            let offered = backend.deviceFeatures | Self.version1Feature
            guard driverFeatureSelect < 2 else { return nil }
            let shift = 32 * UInt64(driverFeatureSelect)
            let mask = UInt64(0xFFFF_FFFF) << shift
            let accepted = ((value & 0xFFFF_FFFF) << shift) & offered
            driverFeatures = (driverFeatures & ~mask) | accepted

        case Common.deviceStatus:
            return writeDeviceStatusLocked(UInt8(truncatingIfNeeded: value))

        case Common.queueSelect:
            queueSelect = UInt16(truncatingIfNeeded: value)

        case Common.queueSize:
            // The driver chooses the queue size. Only a power of two between
            // one and the maximum offered by the device is adopted; anything
            // else is ignored (virtio 1.2, 4.1.4.3).
            let requested = UInt16(truncatingIfNeeded: value)
            let maximum = backend.maxQueueSize
            guard requested > 0, requested <= maximum, requested & (requested &- 1) == 0 else {
                return nil
            }
            withSelectedQueueLocked { queue in
                guard !queue.enabled else { return }
                queue.size = requested
            }

        case Common.queueEnable:
            setQueueEnabledLocked(UInt16(truncatingIfNeeded: value) != 0)

        case Common.queueDescriptor..<(Common.queueDescriptor + 8):
            writeQueueAddressLocked(field: .descriptor, offset: offset, size: size, value: value)

        case Common.queueDriver..<(Common.queueDriver + 8):
            writeQueueAddressLocked(field: .driver, offset: offset, size: size, value: value)

        case Common.queueDevice..<(Common.queueDevice + 8):
            writeQueueAddressLocked(field: .device, offset: offset, size: size, value: value)

        default:
            // device_feature, config_msix_vector, num_queues, config_generation,
            // queue_msix_vector and queue_notify_off are read only.
            break
        }
        return nil
    }

    private func writeDeviceStatusLocked(_ value: UInt8) -> Bool? {
        // A write of zero resets the whole transport.
        guard value != 0 else {
            return resetLocked()
        }

        var status = value
        if status & Status.featuresOK != 0, driverFeatures & Self.version1Feature == 0 {
            // The driver did not acknowledge VIRTIO_F_VERSION_1, so the
            // feature set cannot be accepted.
            status &= ~Status.featuresOK
        }
        deviceStatus = status
        return nil
    }

    /// Resets every transport register and the backend.
    private func resetLocked() -> Bool? {
        deviceStatus = 0
        deviceFeatureSelect = 0
        driverFeatureSelect = 0
        driverFeatures = 0
        queueSelect = 0
        interruptStatus = 0
        for index in queues.indices {
            queues[index] = QueueState(size: backend.maxQueueSize)
        }

        var pending: Bool?
        if interruptLineActive {
            interruptLineActive = false
            pending = false
        }
        backend.reset()
        return pending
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
        withSelectedQueueLocked { queue in
            if enabled {
                guard !queue.enabled else { return }
                queue.enabled = true
                queue.queue = VirtQueue(
                    memory: memory,
                    size: queue.size,
                    descriptorTable: queue.descriptorAddress,
                    availableRing: queue.driverAddress,
                    usedRing: queue.deviceAddress
                )
            } else {
                queue.enabled = false
                queue.queue = nil
            }
        }
    }

    // MARK: - Notification and interrupts

    /// Handles a write to the notification area. Returns the new line state when
    /// the interrupt line changed.
    private func notifyLocked(offset: UInt64) -> Bool? {
        let base = UInt64(Region.notifyOffset)
        let multiplier = UInt64(Region.notifyMultiplier)
        guard offset >= base, (offset - base) % multiplier == 0 else { return nil }

        // The address selects the queue (`queue_notify_off` = queue index).
        let index = Int((offset - base) / multiplier)
        guard queues.indices.contains(index), queues[index].enabled, let queue = queues[index].queue else {
            return nil
        }

        guard backend.processQueue(index: index, queue: queue) else { return nil }
        guard queue.shouldInterrupt() else { return nil }

        interruptStatus |= 1
        guard !interruptLineActive else { return nil }
        interruptLineActive = true
        return true
    }

    // MARK: - Helpers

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
        var body: [UInt8] = [capabilityLength, type.rawValue, 0, 0, 0, 0]
        body.append(contentsOf: littleEndian(offset))
        body.append(contentsOf: littleEndian(length))
        if let multiplier = notifyMultiplier {
            body.append(contentsOf: littleEndian(multiplier))
        }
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
