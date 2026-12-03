import Foundation
import os

/// A memory mapped window requested by a PCI function.
///
/// A memory mapped window requested by a PCI function.
///
/// The host bridge implements 32 bit and 64 bit memory BARs. A device states the
/// size, whether the window is prefetchable (bit 3 of the BAR, reported read
/// only) and whether it is a 64 bit BAR (type bits 2:1 = 10b). A 64 bit BAR
/// occupies the BAR slot it is declared in and the next one, which the device
/// leaves `nil`. The size must be a power of two and at least 4096 bytes.
public struct PCIBar: Equatable, Sendable {
    public var size: UInt64
    public var prefetchable: Bool
    public var is64Bit: Bool

    public init(size: UInt64, prefetchable: Bool = false, is64Bit: Bool = false) {
        self.size = size
        self.prefetchable = prefetchable
        self.is64Bit = is64Bit
    }
}

/// One entry of the capability linked list of a PCI function.
///
/// The host bridge writes the `id` and `next` header bytes; `body` holds the
/// remaining bytes of the capability structure.
public struct PCICapability: Equatable, Sendable {
    public var id: UInt8
    public var body: [UInt8]

    public init(id: UInt8, body: [UInt8]) {
        self.id = id
        self.body = body
    }
}

/// A function on the PCI bus.
public protocol PCIDevice: AnyObject {
    var vendorID: UInt16 { get }
    var deviceID: UInt16 { get }
    var revisionID: UInt8 { get }
    /// `(class << 16) | (subclass << 8) | progIF`
    var classCode: UInt32 { get }
    var subsystemVendorID: UInt16 { get }
    var subsystemID: UInt16 { get }
    /// 0 = none, 1 = INTA … 4 = INTD
    var interruptPin: UInt8 { get }
    /// Exactly six entries; `nil` marks an unimplemented BAR.
    var bars: [PCIBar?] { get }
    /// Placed from 0x40 upwards; the host bridge fills in the `next` bytes.
    var capabilities: [PCICapability] { get }
    /// Called once when the host bridge attaches the function. The device calls
    /// `setLevel` whenever its interrupt line changes state.
    func connectInterrupt(_ setLevel: @escaping (Bool) -> Void)
    func barRead(bar: Int, offset: UInt64, size: Int) -> UInt64
    func barWrite(bar: Int, offset: UInt64, size: Int, value: UInt64)
    /// Reports the address of a BAR and whether Memory Space Enable is set, after
    /// the guest changed either of them or the function was reset. Called with
    /// the bridge lock released, so the function may map or unmap the window.
    /// The default implementation ignores the report.
    func barDecodeChanged(bar: Int, address: UInt64, memoryEnabled: Bool)
    /// Handles a configuration space write that falls inside the body of a
    /// capability. The default implementation ignores it.
    func capabilityWrite(capabilityIndex: Int, offset: Int, size: Int, value: UInt32)
    /// Current bytes of a capability body. The default returns the static body
    /// supplied by `capabilities`.
    func capabilityBody(capabilityIndex: Int) -> [UInt8]
}

public extension PCIDevice {
    func barDecodeChanged(bar: Int, address: UInt64, memoryEnabled: Bool) {
        _ = bar
        _ = address
        _ = memoryEnabled
    }

    /// Handles a configuration space write that falls inside the body of a
    /// capability.
    ///
    /// `offset` counts from the first byte after the `id` and `next` header
    /// bytes that the host bridge owns, and `size` is the width of the access.
    /// The default implementation ignores the write, which keeps functions with
    /// read-only capabilities (such as virtio-pci) unchanged.
    func capabilityWrite(capabilityIndex: Int, offset: Int, size: Int, value: UInt32) {
        _ = capabilityIndex
        _ = offset
        _ = size
        _ = value
    }

    /// Current bytes of a capability body, without the `id` and `next` header.
    ///
    /// The host bridge asks for this on every configuration space read, so a
    /// function that keeps writable state in a capability (for example the MSI-X
    /// message control word) reports the live value. The default is the static
    /// body of `capabilities[capabilityIndex]`.
    func capabilityBody(capabilityIndex: Int) -> [UInt8] {
        let entries = capabilities
        guard entries.indices.contains(capabilityIndex) else { return [] }
        return entries[capabilityIndex].body
    }
}

/// ECAM host bridge with a single root bus.
///
/// The bridge decodes the flat ECAM address space (bus << 20 | device << 15 |
/// function << 12 | register) and exposes a type 0 configuration header for
/// every attached function. Bus 0, device 0, function 0 is the host bridge
/// itself; a function that does not exist reads as all ones and ignores writes.
///
/// BARs are probed and assigned by the guest in the usual way: writing all ones
/// returns `~(size - 1)` with the low four bits clear, and any other write
/// assigns the base address. A BAR only answers memory accesses while the
/// Command register has Memory Space Enable set and the assigned base address
/// lies inside the host bridge's MMIO window.
///
/// Interrupt lines are level triggered. The bridge counts how many functions
/// currently assert each SPI and reports a change only when the count crosses
/// between zero and one, so functions may share a line.
public final class PCIHostBridge: @unchecked Sendable {
    private static let configurationSpaceSize = 256
    private static let firstCapabilityOffset = 0x40
    private static let busSize: UInt64 = 1 << 20
    private static let slotCount = 32
    private static let commandMemorySpace: UInt16 = 1 << 1
    private static let statusCapabilityList: UInt16 = 1 << 4
    /// The address bits of a memory BAR: the low four bits are type bits.
    private static let barAddressMask: UInt64 = 0xFFFF_FFF0
    /// The address bits of a 64 bit memory BAR.
    private static let barAddressMask64: UInt64 = 0xFFFF_FFFF_FFFF_FFF0

    private final class BarState {
        let size: UInt64
        let prefetchable: Bool
        let is64Bit: Bool
        /// The full 64 bit address; a 32 bit BAR keeps its high half zero.
        var address: UInt64 = 0
        /// Set by an all-ones write to the low dword; cleared by any other write.
        var probing = false
        /// Set by an all-ones write to the high dword of a 64 bit BAR.
        var probingHigh = false

        init(size: UInt64, prefetchable: Bool, is64Bit: Bool) {
            self.size = size
            self.prefetchable = prefetchable
            self.is64Bit = is64Bit
        }

        /// Bit 3 marks the BAR prefetchable; bits 2:1 (the type) are 10b for a 64
        /// bit BAR and zero for a 32 bit BAR.
        var typeBits: UInt64 {
            (prefetchable ? 0x8 : 0) | (is64Bit ? 0x4 : 0)
        }

        var mask: UInt64 {
            size > 0 ? ~(size - 1) : 0
        }
    }

    /// The BAR that a configuration dword belongs to, and whether it is the high
    /// dword of a 64 bit BAR.
    private struct BarHalf {
        let bar: BarState
        let high: Bool
    }

    private final class CapabilityEntry {
        let index: Int
        let offset: Int
        let id: UInt8
        /// Number of body bytes the function supplied; the stored span rounds
        /// this up to a four byte boundary.
        let bodyLength: Int
        var next: UInt8 = 0

        init(index: Int, offset: Int, id: UInt8, bodyLength: Int) {
            self.index = index
            self.offset = offset
            self.id = id
            self.bodyLength = bodyLength
        }
    }

    private final class Slot {
        let device: PCIDevice
        /// SPI reported by `spiForSlotPin` at attach time, or 0 without a pin.
        let interruptSPI: UInt32
        var command: UInt16 = 0
        var interruptLine: UInt8 = 0
        var interruptLevel = false
        let bars: [BarState?]
        let capabilities: [CapabilityEntry]

        init(device: PCIDevice, interruptSPI: UInt32) {
            self.device = device
            self.interruptSPI = interruptSPI

            var bars = device.bars.map {
                $0.map { BarState(size: $0.size, prefetchable: $0.prefetchable, is64Bit: $0.is64Bit) }
            }
            if bars.count < 6 {
                bars.append(contentsOf: [BarState?](repeating: nil, count: 6 - bars.count))
            }
            bars = Array(bars.prefix(6))
            // The high dword of a 64 bit BAR is part of the BAR above it.
            for index in bars.indices where bars[index]?.is64Bit == true && index + 1 < bars.count {
                bars[index + 1] = nil
            }
            self.bars = bars

            var capabilities: [CapabilityEntry] = []
            var offset = PCIHostBridge.firstCapabilityOffset
            for (index, capability) in device.capabilities.enumerated() {
                // id + next + body, rounded up to a four byte boundary.
                let span = (2 + capability.body.count + 3) & ~3
                guard offset + span <= PCIHostBridge.configurationSpaceSize else { break }
                capabilities.append(
                    CapabilityEntry(
                        index: index,
                        offset: offset,
                        id: capability.id,
                        bodyLength: capability.body.count
                    )
                )
                offset += span
            }
            for (index, capability) in capabilities.enumerated() {
                capability.next = index + 1 < capabilities.count
                    ? UInt8(capabilities[index + 1].offset)
                    : 0
            }
            self.capabilities = capabilities
        }
    }

    private struct Target {
        let device: PCIDevice
        let bar: Int
        let offset: UInt64
    }

    /// A configuration space write that falls inside a capability body,
    /// collected under the lock and forwarded after it is released. A function
    /// may raise or lower its INTx line from `capabilityWrite`, which comes
    /// back into `updateInterrupt`; forwarding under the lock would take the
    /// same non-recursive lock twice on one thread.
    private struct CapabilityAccess {
        let device: PCIDevice
        let capabilityIndex: Int
        let offset: Int
        let size: Int
        let value: UInt32
    }

    /// The decoding state of one BAR, collected under the lock and reported after
    /// it is released.
    private struct DecodeReport {
        let device: PCIDevice
        let bar: Int
        let address: UInt64
        let enabled: Bool
    }

    private struct DecodedAddress {
        let bus: Int
        let device: Int
        let function: Int
        let register: Int
    }

    /// Flat cache entry for an enabled, window-valid BAR so MMIO lookup scans
    /// only active BARs instead of all 32 slots x 6 BARs.
    private struct ActiveBAR {
        let base: UInt64
        let size: UInt64
        let device: PCIDevice
        let bar: Int
    }

    private let lock = OSAllocatedUnfairLock()
    private let ecamBase: UInt64
    private let busCount: Int
    private let mmioWindow: Range<UInt64>
    private let mmioWindow64: Range<UInt64>?
    private let spiForSlotPin: (Int, UInt8) -> UInt32
    private let raiseSPI: (UInt32, Bool) -> Void

    private var slots = [Slot?](repeating: nil, count: PCIHostBridge.slotCount)
    /// Flat cache of active decoded BARs in slot/bar order. Guarded by `lock`.
    private var activeBARs: [ActiveBAR] = []
    /// Number of functions currently asserting each SPI.
    private var assertedCounts: [UInt32: Int] = [:]
    /// Called after a configuration write or a reset that may have moved a BAR or
    /// changed Memory Space Enable, so that a function which maps guest memory can
    /// re-check its claims. Called with the lock released.
    private var claimsChanged: (() -> Void)?

    /// Creates a host bridge.
    /// - Parameters:
    ///   - ecamBase: base address of the 16 MiB configuration space.
    ///   - busCount: number of buses decoded behind the bridge.
    ///   - mmioWindow: address range that BARs may be assigned from.
    ///   - mmioWindow64: optional range above 4 GiB that 64 bit BARs may be
    ///     assigned from; nil when the machine has none.
    ///   - spiForSlotPin: maps a slot and pin (1 = INTA) to an SPI number.
    ///   - raiseSPI: called when the level of an SPI changes; the second
    ///     argument is the new level.
    public init(
        ecamBase: UInt64,
        busCount: Int,
        mmioWindow: Range<UInt64>,
        mmioWindow64: Range<UInt64>? = nil,
        spiForSlotPin: @escaping (Int, UInt8) -> UInt32,
        raiseSPI: @escaping (UInt32, Bool) -> Void
    ) {
        self.ecamBase = ecamBase
        self.busCount = max(busCount, 1)
        self.mmioWindow = mmioWindow
        self.mmioWindow64 = mmioWindow64
        self.spiForSlotPin = spiForSlotPin
        self.raiseSPI = raiseSPI

        let hostBridge = HostBridgeFunction()
        slots[0] = Slot(device: hostBridge, interruptSPI: 0)
    }

    /// Receives a notice after each configuration write to a BAR or Command register,
    /// and after a reset, so that a function can re-check ``claimsMemory(_:excludingDevice:)``.
    public var onBARClaimsChanged: (() -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return claimsChanged
        }
        set {
            lock.lock()
            claimsChanged = newValue
            lock.unlock()
        }
    }

    /// Whether an enabled memory BAR of a function other than `excludingDevice` overlaps
    /// `range`. A BAR at address zero is unassigned and claims nothing.
    public func claimsMemory(_ range: Range<UInt64>, excludingDevice: ObjectIdentifier) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        for slot in slots {
            guard let slot, ObjectIdentifier(slot.device) != excludingDevice,
                  slot.command & Self.commandMemorySpace != 0 else { continue }
            for bar in slot.bars {
                guard let bar, bar.address != 0 else { continue }
                if bar.address < range.upperBound, range.lowerBound < bar.address + bar.size {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - Attachment

    /// Attaches a function to a slot. Slots 1 to 31 are available; the host
    /// bridge occupies slot 0.
    public func attach(_ device: PCIDevice, slot: Int) {
        guard slot >= 1, slot < Self.slotCount else { return }
        let spi = device.interruptPin == 0 ? 0 : spiForSlotPin(slot, device.interruptPin)
        let entry = Slot(device: device, interruptSPI: spi)

        lock.lock()
        slots[slot] = entry
        lock.unlock()

        device.connectInterrupt { [weak self] level in
            self?.updateInterrupt(slot: slot, level: level)
        }
    }

    // MARK: - Memory accesses

    /// Reads configuration space or an assigned BAR.
    public func mmioRead(address: UInt64, size: Int) -> UInt64? {
        guard size > 0 else { return nil }

        if let decoded = decodeECAM(address) {
            lock.lock()
            let value = readConfiguration(decoded, size: size)
            lock.unlock()
            return value
        }
        lock.lock()
        guard let target = findBAR(address: address, size: size) else {
            lock.unlock()
            return nil
        }
        lock.unlock()

        let value = target.device.barRead(bar: target.bar, offset: target.offset, size: size)
        return mask(value, size: size)
    }

    /// Writes configuration space or an assigned BAR. Returns whether the
    /// address belongs to the host bridge.
    public func mmioWrite(address: UInt64, size: Int, value: UInt64) -> Bool {
        guard size > 0 else { return false }

        if let decoded = decodeECAM(address) {
            lock.lock()
            var accesses: [CapabilityAccess] = []
            writeConfiguration(decoded, size: size, value: value, accesses: &accesses)
            if decoded.register < 0x28 {
                rebuildActiveBARsLocked()
            }
            let reports = decodeReportsAfterWrite(decoded)
            let notify = decoded.register < 0x28 ? claimsChanged : nil
            lock.unlock()
            // The function hears about BAR moves and Command changes first, then
            // sees the writes in the order the guest made them, and any INTx
            // change it reports reaches `updateInterrupt` with the lock free.
            for report in reports {
                report.device.barDecodeChanged(bar: report.bar, address: report.address, memoryEnabled: report.enabled)
            }
            notify?()
            for access in accesses {
                access.device.capabilityWrite(
                    capabilityIndex: access.capabilityIndex,
                    offset: access.offset,
                    size: access.size,
                    value: access.value
                )
            }
            return true
        }
        lock.lock()
        guard let target = findBAR(address: address, size: size) else {
            lock.unlock()
            return false
        }
        lock.unlock()

        target.device.barWrite(
            bar: target.bar, offset: target.offset, size: size,
            value: mask(value, size: size)
        )
        return true
    }

    /// The decoding state of the function a configuration write reached, when the
    /// write could have changed a BAR or the Command register. Called under the lock.
    private func decodeReportsAfterWrite(_ decoded: DecodedAddress) -> [DecodeReport] {
        guard decoded.register < 0x28 else { return [] }
        guard decoded.bus == 0, decoded.function == 0 else { return [] }
        guard decoded.device < slots.count, let slot = slots[decoded.device] else { return [] }
        return decodeReports(slot)
    }

    /// The decoding state of every BAR of a slot. Called under the lock.
    private func decodeReports(_ slot: Slot) -> [DecodeReport] {
        let enabled = slot.command & Self.commandMemorySpace != 0
        var reports: [DecodeReport] = []
        for (index, bar) in slot.bars.enumerated() {
            guard let bar else { continue }
            reports.append(DecodeReport(device: slot.device, bar: index, address: bar.address, enabled: enabled))
        }
        return reports
    }

    // MARK: - Address decoding

    private func decodeECAM(_ address: UInt64) -> DecodedAddress? {
        guard address >= ecamBase else { return nil }
        let offset = address - ecamBase
        guard offset < UInt64(busCount) * Self.busSize else { return nil }
        return DecodedAddress(
            bus: Int(offset >> 20),
            device: Int((offset >> 15) & 0x1F),
            function: Int((offset >> 12) & 0x7),
            register: Int(offset & 0xFFF)
        )
    }

    private func rebuildActiveBARsLocked() {
        activeBARs.removeAll(keepingCapacity: true)
        for entry in slots {
            guard let entry, entry.command & Self.commandMemorySpace != 0 else { continue }
            for (index, bar) in entry.bars.enumerated() {
                guard let bar, bar.address != 0 else { continue }
                guard mmioWindow.contains(bar.address)
                    || mmioWindow64?.contains(bar.address) == true else { continue }
                activeBARs.append(ActiveBAR(base: bar.address, size: bar.size, device: entry.device, bar: index))
            }
        }
    }

    private func findBAR(address: UInt64, size: Int) -> Target? {
        let width = UInt64(size)
        for entry in activeBARs {
            guard address >= entry.base else { continue }
            let offset = address - entry.base
            if offset + width <= entry.size {
                return Target(device: entry.device, bar: entry.bar, offset: offset)
            }
        }
        return nil
    }

    // MARK: - Configuration space

    private func readConfiguration(_ decoded: DecodedAddress, size: Int) -> UInt64 {
        guard decoded.bus == 0, decoded.function == 0 else {
            return allOnes(size: size)
        }
        guard decoded.device < slots.count, let slot = slots[decoded.device] else {
            return allOnes(size: size)
        }
        guard decoded.register < Self.configurationSpaceSize else { return 0 }

        let bytes = configurationBytes(slot)
        var value: UInt64 = 0
        for index in 0..<size {
            let register = decoded.register + index
            guard register < Self.configurationSpaceSize else { break }
            value |= UInt64(bytes[register]) << (8 * index)
        }
        return value
    }

    private func writeConfiguration(
        _ decoded: DecodedAddress, size: Int, value: UInt64,
        accesses: inout [CapabilityAccess]
    ) {
        guard decoded.bus == 0, decoded.function == 0 else { return }
        guard decoded.device < slots.count, let slot = slots[decoded.device] else { return }

        var index = 0
        while index < size {
            let register = decoded.register + index
            guard register < Self.configurationSpaceSize else { break }

            let isBARWord = register >= 0x10 && register < 0x28
                && register % 4 == 0 && size - index >= 4
            if isBARWord, let half = barHalf(slot, dword: (register - 0x10) / 4) {
                writeBAR(half, value: UInt32(truncatingIfNeeded: value >> (8 * index)))
                index += 4
                continue
            }

            // A write that lies wholly inside one capability body is forwarded
            // as a single access, so the function sees the width it asked for.
            let remaining = size - index
            if let hit = capabilitySpan(slot, register: register, size: remaining) {
                accesses.append(CapabilityAccess(
                    device: slot.device,
                    capabilityIndex: hit.entry.index,
                    offset: hit.offset,
                    size: remaining,
                    value: UInt32(truncatingIfNeeded: value >> (8 * index))
                ))
                index += remaining
                continue
            }

            let byte = UInt8(truncatingIfNeeded: value >> (8 * index))
            writeConfigurationByte(slot, register: register, value: byte, accesses: &accesses)
            index += 1
        }
    }

    /// Maps a configuration space offset and width to a capability body write.
    ///
    /// Returns nil unless the whole access lies inside one capability body; the
    /// header bytes (`id`, `next`) and the padding after the body stay with the
    /// host bridge and are ignored.
    private func capabilitySpan(
        _ slot: Slot, register: Int, size: Int
    ) -> (entry: CapabilityEntry, offset: Int)? {
        guard size > 0 else { return nil }
        for entry in slot.capabilities {
            let start = entry.offset + 2
            guard register >= start, register + size <= start + entry.bodyLength else {
                continue
            }
            return (entry, register - start)
        }
        return nil
    }

    /// Maps one configuration space byte to a capability body write, if the byte
    /// belongs to a body.
    private func capabilityByte(
        _ slot: Slot, register: Int
    ) -> (entry: CapabilityEntry, offset: Int)? {
        capabilitySpan(slot, register: register, size: 1)
    }

    private func writeConfigurationByte(
        _ slot: Slot, register: Int, value: UInt8,
        accesses: inout [CapabilityAccess]
    ) {
        if let hit = capabilityByte(slot, register: register) {
            accesses.append(CapabilityAccess(
                device: slot.device,
                capabilityIndex: hit.entry.index,
                offset: hit.offset,
                size: 1,
                value: UInt32(value)
            ))
            return
        }

        switch register {
        case 0x04:
            slot.command = (slot.command & 0xFF00) | UInt16(value)
        case 0x05:
            slot.command = (slot.command & 0x00FF) | (UInt16(value) << 8)
        case 0x10..<0x28:
            guard let half = barHalf(slot, dword: (register - 0x10) / 4) else { return }
            var shift = UInt64((register - 0x10) % 4 * 8)
            if half.high {
                shift += 32
                half.bar.probingHigh = false
            } else {
                half.bar.probing = false
            }
            half.bar.address = (half.bar.address & ~(UInt64(0xFF) << shift)) | (UInt64(value) << shift)
        case 0x3C:
            slot.interruptLine = value
        default:
            // Status, the identity registers, the header type and the
            // interrupt pin are read-only; every other offset is unimplemented.
            break
        }
    }

    /// The BAR a configuration dword of a BAR register belongs to: the BAR at
    /// that index, or the high dword of the 64 bit BAR below it.
    private func barHalf(_ slot: Slot, dword: Int) -> BarHalf? {
        if let bar = slot.bars[dword] {
            return BarHalf(bar: bar, high: false)
        }
        if dword > 0, let owner = slot.bars[dword - 1], owner.is64Bit {
            return BarHalf(bar: owner, high: true)
        }
        return nil
    }

    private func writeBAR(_ half: BarHalf, value: UInt32) {
        let bar = half.bar
        if half.high {
            guard value != UInt32.max else {
                bar.probingHigh = true
                return
            }
            bar.probingHigh = false
            let high = UInt64(value) << 32
            bar.address = (high | (bar.address & 0xFFFF_FFFF)) & bar.mask & Self.barAddressMask64
            return
        }
        guard value != UInt32.max else {
            // Size probe: the readback becomes ~(size - 1).
            bar.probing = true
            return
        }
        bar.probing = false
        let low = UInt64(value) & bar.mask & Self.barAddressMask
        if bar.is64Bit {
            bar.address = (bar.address & 0xFFFF_FFFF_0000_0000) | low
        } else {
            bar.address = low
        }
    }

    /// The readback of the low dword of a BAR register.
    private func barLowValue(_ bar: BarState) -> UInt32 {
        if bar.probing {
            return UInt32(truncatingIfNeeded: (bar.mask & Self.barAddressMask) | bar.typeBits)
        }
        return UInt32(truncatingIfNeeded: bar.address | bar.typeBits)
    }

    /// The readback of the high dword of a 64 bit BAR register.
    private func barHighValue(_ bar: BarState) -> UInt32 {
        if bar.probingHigh {
            return UInt32(truncatingIfNeeded: bar.mask >> 32)
        }
        return UInt32(truncatingIfNeeded: bar.address >> 32)
    }

    private func barDwordValue(_ slot: Slot, dword: Int) -> UInt32 {
        guard let half = barHalf(slot, dword: dword) else { return 0 }
        return half.high ? barHighValue(half.bar) : barLowValue(half.bar)
    }

    private func configurationBytes(_ slot: Slot) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: Self.configurationSpaceSize)
        let device = slot.device

        store16(&bytes, at: 0x00, device.vendorID)
        store16(&bytes, at: 0x02, device.deviceID)
        store16(&bytes, at: 0x04, slot.command)
        store16(&bytes, at: 0x06, status(of: slot))

        bytes[0x08] = device.revisionID
        bytes[0x09] = UInt8(truncatingIfNeeded: device.classCode)
        bytes[0x0A] = UInt8(truncatingIfNeeded: device.classCode >> 8)
        bytes[0x0B] = UInt8(truncatingIfNeeded: device.classCode >> 16)
        // Cache line size, latency timer, header type 0 and BIST.
        bytes[0x0E] = 0x00

        for index in 0..<6 {
            store32(&bytes, at: 0x10 + 4 * index, barDwordValue(slot, dword: index))
        }

        store16(&bytes, at: 0x2C, device.subsystemVendorID)
        store16(&bytes, at: 0x2E, device.subsystemID)

        bytes[0x34] = slot.capabilities.isEmpty ? 0 : UInt8(Self.firstCapabilityOffset)

        bytes[0x3C] = slot.interruptLine
        bytes[0x3D] = device.interruptPin

        for capability in slot.capabilities {
            bytes[capability.offset] = capability.id
            bytes[capability.offset + 1] = capability.next
            let body = slot.device.capabilityBody(capabilityIndex: capability.index)
            let count = min(capability.bodyLength, body.count)
            for index in 0..<count {
                bytes[capability.offset + 2 + index] = body[index]
            }
        }
        return bytes
    }

    private func status(of slot: Slot) -> UInt16 {
        slot.capabilities.isEmpty ? 0 : Self.statusCapabilityList
    }

    // MARK: - Interrupts

    private func updateInterrupt(slot: Int, level: Bool) {
        var event: (spi: UInt32, level: Bool)?

        lock.lock()
        if let entry = slots[slot],
           entry.device.interruptPin != 0,
           entry.interruptLevel != level {
            entry.interruptLevel = level

            let spi = entry.interruptSPI
            let count = (assertedCounts[spi] ?? 0) + (level ? 1 : -1)
            if count <= 0 {
                assertedCounts.removeValue(forKey: spi)
            } else {
                assertedCounts[spi] = count
            }

            if level, count == 1 {
                event = (spi, true)
            } else if !level, count <= 0 {
                event = (spi, false)
            }
        }
        lock.unlock()

        if let event {
            raiseSPI(event.spi, event.level)
        }
    }

    // MARK: - Warm reset

    /// Returns every function to the state it had before the guest configured
    /// it: BAR addresses and probe flags cleared, Command zero, the interrupt
    /// line register zero. The static configuration (identity, BAR sizes,
    /// capabilities, interrupt pins) is untouched, and every asserted interrupt
    /// line is lowered.
    public func reset() {
        var events: [(spi: UInt32, level: Bool)] = []
        var reports: [DecodeReport] = []

        lock.lock()
        activeBARs.removeAll(keepingCapacity: true)
        let notify = claimsChanged
        for slot in slots {
            guard let slot else { continue }
            for bar in slot.bars {
                guard let bar else { continue }
                bar.address = 0
                bar.probing = false
                bar.probingHigh = false
            }
            slot.command = 0
            slot.interruptLine = 0
            reports += decodeReports(slot)

            guard slot.interruptLevel, slot.device.interruptPin != 0 else { continue }
            slot.interruptLevel = false
            let spi = slot.interruptSPI
            let count = (assertedCounts[spi] ?? 0) - 1
            if count <= 0 {
                assertedCounts.removeValue(forKey: spi)
                events.append((spi, false))
            } else {
                assertedCounts[spi] = count
            }
        }
        lock.unlock()

        for report in reports {
            report.device.barDecodeChanged(bar: report.bar, address: report.address, memoryEnabled: report.enabled)
        }
        notify?()
        for event in events {
            raiseSPI(event.spi, event.level)
        }
    }

    // MARK: - Helpers

    private func mask(_ value: UInt64, size: Int) -> UInt64 {
        switch size {
        case 1: return value & 0xFF
        case 2: return value & 0xFFFF
        case 4: return value & 0xFFFF_FFFF
        default: return value
        }
    }

    private func allOnes(size: Int) -> UInt64 {
        mask(UInt64.max, size: size)
    }

    private func store16(_ bytes: inout [UInt8], at offset: Int, _ value: UInt16) {
        bytes[offset] = UInt8(truncatingIfNeeded: value)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
    }

    private func store32(_ bytes: inout [UInt8], at offset: Int, _ value: UInt32) {
        bytes[offset] = UInt8(truncatingIfNeeded: value)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
        bytes[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
        bytes[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
    }
}

/// The root complex function at bus 0, device 0, function 0.
private final class HostBridgeFunction: PCIDevice {
    var vendorID: UInt16 { 0x1AF4 }
    var deviceID: UInt16 { 0x1100 }
    var revisionID: UInt8 { 0 }
    var classCode: UInt32 { 0x06_00_00 }
    var subsystemVendorID: UInt16 { 0 }
    var subsystemID: UInt16 { 0 }
    var interruptPin: UInt8 { 0 }
    var bars: [PCIBar?] { [nil, nil, nil, nil, nil, nil] }
    var capabilities: [PCICapability] { [] }

    func connectInterrupt(_ setLevel: @escaping (Bool) -> Void) {}

    func barRead(bar: Int, offset: UInt64, size: Int) -> UInt64 { 0 }

    func barWrite(bar: Int, offset: UInt64, size: Int, value: UInt64) {}
}
