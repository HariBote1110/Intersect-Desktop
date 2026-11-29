import Foundation

/// Which virtio-pci transports print their handshake, from `SECANT_VIRTIO_TRACE`.
///
/// The variable takes `all` or a comma-separated list of PCI slot numbers. When it
/// is unset, empty or names no valid slot, nothing is traced.
public enum VirtioTraceSelection: Equatable, Sendable {
    case off
    case slots(Set<Int>)
    case all

    /// Parses the value of `SECANT_VIRTIO_TRACE`.
    public static func parse(_ text: String?) -> VirtioTraceSelection {
        guard let text else { return .off }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return .off }
        if trimmed.lowercased() == "all" { return .all }
        let slots = Set(
            trimmed.split(separator: ",").compactMap { token -> Int? in
                guard let slot = Int(token.trimmingCharacters(in: .whitespaces)), slot >= 0 else { return nil }
                return slot
            }
        )
        return slots.isEmpty ? .off : .slots(slots)
    }

    /// True when the transport in PCI slot `slot` is to be traced.
    public func includes(slot: Int) -> Bool {
        switch self {
        case .off: return false
        case .all: return true
        case .slots(let slots): return slots.contains(slot)
        }
    }

    /// A tracer for `slot`, or nil when that slot is not selected.
    public func makeTracer(slot: Int, sink: @escaping (String) -> Void) -> VirtioTracer? {
        includes(slot: slot) ? VirtioTracer(slot: slot, sink: sink) : nil
    }
}

/// Names the set bits of `device_status`, in handshake order. Zero is "none".
public func virtioStatusFlagNames(_ status: UInt8) -> String {
    if status == 0 { return "none" }
    let named: [(bit: UInt8, name: String)] = [
        (0x01, "ACK"), (0x02, "DRIVER"), (0x08, "FEATURES_OK"),
        (0x04, "DRIVER_OK"), (0x40, "NEEDS_RESET"), (0x80, "FAILED"),
    ]
    var names = named.filter { status & $0.bit != 0 }.map(\.name)
    let known = named.reduce(UInt8(0)) { $0 | $1.bit }
    let unknown = status & ~known
    if unknown != 0 {
        names.append(virtioHex(UInt64(unknown), digits: 2))
    }
    return names.joined(separator: "|")
}

/// Describes one `device_status` write: the previous value, the applied value, and
/// whether a requested FEATURES_OK was refused.
public func describeVirtioStatusWrite(old: UInt8, requested: UInt8, applied: UInt8) -> String {
    let head = "device_status \(virtioHex(UInt64(old), digits: 2)) (\(virtioStatusFlagNames(old)))"
    if requested == 0 {
        return head + " -> \(virtioHex(0, digits: 2)) (none); reset"
    }
    var line = head + " -> \(virtioHex(UInt64(applied), digits: 2)) (\(virtioStatusFlagNames(applied)))"
    let featuresOK: UInt8 = 0x08
    if requested & featuresOK != 0, applied & featuresOK == 0 {
        line += "; FEATURES_OK refused"
    }
    return line
}

/// `0x`-prefixed upper-case hexadecimal, zero-padded to `digits` digits.
func virtioHex(_ value: UInt64, digits: Int) -> String {
    let text = String(value, radix: 16, uppercase: true)
    return "0x" + String(repeating: "0", count: max(0, digits - text.count)) + text
}

/// Records the handshake of one virtio-pci transport. Every line is prefixed
/// `virtio-pci[slot N]: `. The transport calls it while holding its own lock, so the
/// tracer itself needs no lock.
public final class VirtioTracer: @unchecked Sendable {
    /// Notifications logged per queue; later ones are only counted.
    public static let notificationLogLimit = 4

    public let slot: Int
    private let sink: (String) -> Void
    private var notificationCounts: [Int: Int] = [:]

    public init(slot: Int, sink: @escaping (String) -> Void) {
        self.slot = slot
        self.sink = sink
    }

    private func emit(_ body: String) {
        sink("virtio-pci[slot \(slot)]: " + body)
    }

    public func deviceStatusWrite(old: UInt8, requested: UInt8, applied: UInt8) {
        emit(describeVirtioStatusWrite(old: old, requested: requested, applied: applied))
    }

    public func driverFeaturesAccepted(_ features: UInt64) {
        emit("driver features accepted " + virtioHex(features, digits: 16))
    }

    public func sharedMemoryBaseChanged(id: UInt8, base: UInt64?) {
        let text = base.map { virtioHex($0, digits: 16) } ?? "none"
        emit("shared memory \(id) base \(text)")
    }

    public func msixEnableChange(old: Bool, new: Bool) {
        emit("MSI-X enable \(old ? 1 : 0) -> \(new ? 1 : 0)")
    }

    public func msixFunctionMaskChange(old: Bool, new: Bool) {
        emit("MSI-X function mask \(old ? 1 : 0) -> \(new ? 1 : 0)")
    }

    public func deviceFeatureSelectWrite(_ select: UInt32) {
        emit("device_feature_select \(select)")
    }

    public func deviceFeatureRead(select: UInt32, value: UInt64) {
        emit("device_feature read select \(select) value " + virtioHex(value, digits: 8))
    }

    public func driverFeatureSelectWrite(_ select: UInt32) {
        emit("driver_feature_select \(select)")
    }

    public func driverFeatureWrite(select: UInt32, value: UInt64) {
        emit("driver_feature write select \(select) value " + virtioHex(value, digits: 8))
    }

    public func msixConfigWrite(written: UInt16, readBack: UInt16) {
        emit("msix_config write " + virtioHex(UInt64(written), digits: 4)
             + " read back " + virtioHex(UInt64(readBack), digits: 4))
    }

    public func queueSelectWrite(_ index: UInt16) {
        emit("queue_select \(index)")
    }

    public func queueSizeWrite(queue: Int, written: UInt16, adopted: Bool) {
        emit("queue \(queue) size write " + virtioHex(UInt64(written), digits: 4)
             + (adopted ? " adopted" : " ignored"))
    }

    public func queueSizeRead(queue: Int, value: UInt64) {
        emit("queue \(queue) size read " + virtioHex(value, digits: 4))
    }

    public func queueMSIXVectorWrite(queue: Int, written: UInt16, readBack: UInt16) {
        emit("queue \(queue) msix_vector write " + virtioHex(UInt64(written), digits: 4)
             + " read back " + virtioHex(UInt64(readBack), digits: 4))
    }

    public func queueEnable(queue: Int, size: UInt16, descriptor: UInt64, driver: UInt64, device: UInt64) {
        emit("queue \(queue) enable size \(size) descriptor " + virtioHex(descriptor, digits: 16)
             + " driver " + virtioHex(driver, digits: 16)
             + " device " + virtioHex(device, digits: 16))
    }

    public func queueDisable(queue: Int) {
        emit("queue \(queue) disable")
    }

    public func deviceConfigRead(offset: Int, size: Int, value: UInt64) {
        emit("device config read offset " + virtioHex(UInt64(offset), digits: 4)
             + " size \(size) value " + virtioHex(value, digits: max(2, size * 2)))
    }

    /// Counts a notification of `queue`, logging the first few per queue.
    public func notification(queue: Int, handled: Bool) {
        let count = (notificationCounts[queue] ?? 0) + 1
        notificationCounts[queue] = count
        guard count <= Self.notificationLogLimit else { return }
        emit("notification queue \(queue) count \(count)" + (handled ? " handled" : " ignored (queue not enabled)"))
    }

    /// Prints the notification counts, once, at the end of the run.
    public func emitSummary() {
        let counts = notificationCounts.sorted { $0.key < $1.key }
        guard !counts.isEmpty else {
            emit("notifications: none")
            return
        }
        let parts = counts.map { queue, count in
            "queue \(queue): \(count)" + (count > Self.notificationLogLimit ? " (first \(Self.notificationLogLimit) logged)" : "")
        }
        emit("notifications " + parts.joined(separator: ", "))
    }
}
