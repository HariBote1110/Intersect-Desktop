import Foundation

// MARK: - Shared HID plumbing

/// Descriptor bundle and control-request state shared by the two HID models.
///
/// It is a plain value used only while the owning device holds its own lock, so
/// no internal locking is needed here.
struct HIDControlState {
    /// Full 18-byte device descriptor.
    let deviceDescriptor: [UInt8]
    /// Configuration 0's descriptor bundle.
    let configurationDescriptor: [UInt8]
    /// The report descriptor the HID descriptor points at.
    let reportDescriptor: [UInt8]
    let manufacturer: String
    let product: String
    let serial: String
    /// Whether an output report's first byte is kept (the keyboard's LED byte).
    let storesOutputReport: Bool

    /// Latched configuration value: 0 = unconfigured, 1 = configured.
    var configuration: UInt8 = 0
    /// Latched HID protocol: 0 = boot, 1 = report.
    var protocolValue: UInt8 = 0
    /// Latched idle duration in units of 4 ms (HID 1.11 §7.2.4).
    var idleDuration: UInt8 = 0
    /// Last output report byte (the keyboard's LED bitmap).
    var leds: UInt8 = 0
    /// DEVICE_REMOTE_WAKEUP armed through SET_FEATURE, reported in bit 1 of the
    /// device's GET_STATUS and cleared by CLEAR_FEATURE or a bus reset.
    var remoteWakeup = false
    /// Length of the feature report in bytes. Zero means the device has none, so
    /// GET_REPORT and SET_REPORT of the feature type keep their keyboard answers.
    var featureReportLength = 0
    /// The stored feature report: `featureReportLength` bytes once the device has one.
    var featureReport: [UInt8] = []

    /// The nine-byte HID descriptor taken out of the configuration bundle.
    var hidDescriptor: [UInt8] {
        let start = 18
        let end = start + 9
        guard configurationDescriptor.count >= end else { return [] }
        return Array(configurationDescriptor[start..<end])
    }

    /// Standard and class request handling, exactly the set §7.3 pins. Anything
    /// not listed stalls.
    ///
    /// - Parameters:
    ///   - inputReport: the device's current input report (report ID 0).
    ///   - dataOut: the host-to-device data stage.
    mutating func respond(
        to setup: USBSetup,
        dataOut: [UInt8],
        inputReport: [UInt8]
    ) -> USBControlResponse {
        switch setup.type {
        case 0:
            return respondToStandard(setup)
        case 1:
            return respondToClass(setup, dataOut: dataOut, inputReport: inputReport)
        default:
            return .stall
        }
    }

    private mutating func respondToStandard(_ setup: USBSetup) -> USBControlResponse {
        switch setup.request {
        case 0x00: // GET_STATUS
            // Bit 1 is Remote Wakeup, but only for the device recipient: the
            // interface and endpoint selectors have no such bit.
            let status: UInt8 = setup.recipient == 0 && remoteWakeup ? 0x02 : 0x00
            return .dataIn([status, 0x00])

        case 0x01: // CLEAR_FEATURE
            // DEVICE_REMOTE_WAKEUP (selector 1) disarms; a halted endpoint is
            // already clear because nothing here sets a halt.
            if setup.recipient == 0 && setup.value == 0x0001 {
                remoteWakeup = false
            }
            return .none

        case 0x03: // SET_FEATURE
            if setup.recipient == 0 && setup.value == 0x0001 {
                remoteWakeup = true
            }
            return .none

        case 0x05: // SET_ADDRESS: the controller owns the address
            return .none

        case 0x06: // GET_DESCRIPTOR
            return descriptor(setup: setup)

        case 0x08: // GET_CONFIGURATION
            return .dataIn([configuration])

        case 0x09: // SET_CONFIGURATION: only the single configuration is legal
            guard setup.value == 0 || setup.value == 1 else { return .stall }
            configuration = UInt8(truncatingIfNeeded: setup.value)
            return .none

        default:
            return .stall
        }
    }

    private mutating func respondToClass(
        _ setup: USBSetup,
        dataOut: [UInt8],
        inputReport: [UInt8]
    ) -> USBControlResponse {
        switch setup.request {
        case 0x01: // GET_REPORT
            // The high byte of wValue is the report type: 1 = input,
            // 2 = output, 3 = feature. An output report (the keyboard's LED
            // byte) exists only on the keyboard.
            switch setup.value >> 8 {
            case 0x01:
                return .dataIn(inputReport)
            case 0x02 where storesOutputReport:
                return .dataIn([leds])
            case 0x03 where featureReportLength > 0:
                // The controller cuts the answer to wLength.
                return .dataIn(featureReport)
            default:
                return .stall
            }

        case 0x02: // GET_IDLE
            return .dataIn([idleDuration])

        case 0x03: // GET_PROTOCOL
            return .dataIn([protocolValue])

        case 0x09: // SET_REPORT
            // Never stall it. A feature report is stored when the device has one;
            // otherwise only an output report (type 2 in the high byte of wValue)
            // is meaningful, and input reports are swallowed.
            if setup.value >> 8 == 0x03, featureReportLength > 0 {
                var stored = [UInt8](repeating: 0, count: featureReportLength)
                for (index, byte) in dataOut.prefix(featureReportLength).enumerated() {
                    stored[index] = byte
                }
                featureReport = stored
                return .dataAccepted(count: min(dataOut.count, featureReportLength))
            }
            let count = dataOut.isEmpty ? 0 : 1
            if storesOutputReport, setup.value >> 8 == 0x02, let first = dataOut.first {
                leds = first
            }
            return .dataAccepted(count: count)

        case 0x0A: // SET_IDLE: the duration's high byte is the idle value
            idleDuration = UInt8(truncatingIfNeeded: setup.value >> 8)
            return .none

        case 0x0B: // SET_PROTOCOL: latch it, reports always stay in boot format
            guard setup.value <= 1 else { return .stall }
            protocolValue = UInt8(truncatingIfNeeded: setup.value)
            return .none

        default:
            return .stall
        }
    }

    /// GET_DESCRIPTOR dispatch: device, configuration, string, HID and report.
    private func descriptor(setup: USBSetup) -> USBControlResponse {
        let type = UInt8(truncatingIfNeeded: setup.value >> 8)
        let index = UInt8(truncatingIfNeeded: setup.value)

        switch type {
        case 0x01:
            return .dataIn(deviceDescriptor)
        case 0x02:
            guard index == 0 else { return .stall }
            return .dataIn(configurationDescriptor)
        case 0x03:
            guard let bytes = stringDescriptor(index: index, language: setup.index) else {
                return .stall
            }
            return .dataIn(bytes)
        case 0x21:
            let bytes = hidDescriptor
            return bytes.isEmpty ? .stall : .dataIn(bytes)
        case 0x22:
            return .dataIn(reportDescriptor)
        default:
            return .stall
        }
    }

    /// Language 0x0409 strings at indices 1, 2 and 3, plus the language list at
    /// index 0 (which is not language dependent, USB 2.0 §9.6.7).
    func stringDescriptor(index: UInt8, language: UInt16) -> [UInt8]? {
        // Index 0 is the LANGID list itself: it must answer for any wIndex.
        if index == 0 {
            return [0x04, 0x03, 0x09, 0x04]
        }
        guard language == 0x0409 else { return nil }
        switch index {
        case 1:
            return HIDControlState.utf16Descriptor(manufacturer)
        case 2:
            return HIDControlState.utf16Descriptor(product)
        case 3:
            return HIDControlState.utf16Descriptor(serial)
        default:
            return nil
        }
    }

    /// A USB 2.0 §9.6.7 string descriptor (bLength, bDescriptorType 3, UTF-16LE).
    static func utf16Descriptor(_ text: String) -> [UInt8] {
        var bytes: [UInt8] = [0, 0x03]
        for unit in text.utf16 {
            bytes.append(UInt8(truncatingIfNeeded: unit))
            bytes.append(UInt8(truncatingIfNeeded: unit >> 8))
        }
        bytes[0] = UInt8(truncatingIfNeeded: bytes.count)
        return bytes
    }
}

// MARK: - Keyboard

/// USB HID boot-protocol keyboard on a root port. It is a full-speed device
/// (bcdUSB 0110h, no high-speed chirp), so the interrupt endpoint's bInterval
/// is a plain millisecond value. Thread safe: key events arrive from the host UI
/// thread while the vCPU thread polls.
public final class USBKeyboard: USBDevice, @unchecked Sendable {
    /// Size of one boot keyboard report in bytes (HID 1.11 Appendix B.1).
    public static let reportLength = 8

    /// Deepest backlog of report changes. A press and its release that both
    /// happen before the guest polls are therefore both delivered.
    static let queueDepth = 32

    private static let deviceDescriptor: [UInt8] = [
        0x12, 0x01, 0x10, 0x01, 0x00, 0x00, 0x00, 0x40,
        0x27, 0x06, 0x01, 0x00, 0x00, 0x01, 0x01, 0x02, 0x00, 0x01
    ]

    private static let configurationDescriptor: [UInt8] = [
        0x09, 0x02, 0x22, 0x00, 0x01, 0x01, 0x00, 0xA0, 0x32,
        0x09, 0x04, 0x00, 0x00, 0x01, 0x03, 0x01, 0x01, 0x00,
        0x09, 0x21, 0x11, 0x01, 0x00, 0x01, 0x22, 0x3F, 0x00,
        0x07, 0x05, 0x81, 0x03, 0x08, 0x00, 0x0A
    ]

    private static let reportDescriptor: [UInt8] = [
        0x05, 0x01, 0x09, 0x06, 0xA1, 0x01, 0x75, 0x01,
        0x95, 0x08, 0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7,
        0x15, 0x00, 0x25, 0x01, 0x81, 0x02, 0x95, 0x01,
        0x75, 0x08, 0x81, 0x01, 0x95, 0x05, 0x75, 0x01,
        0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x91, 0x02,
        0x95, 0x01, 0x75, 0x03, 0x91, 0x01, 0x95, 0x06,
        0x75, 0x08, 0x15, 0x00, 0x25, 0xFF, 0x05, 0x07,
        0x19, 0x00, 0x29, 0xFF, 0x81, 0x00, 0xC0
    ]

    private let lock = NSLock()
    private var state = HIDControlState(
        deviceDescriptor: USBKeyboard.deviceDescriptor,
        configurationDescriptor: USBKeyboard.configurationDescriptor,
        reportDescriptor: USBKeyboard.reportDescriptor,
        manufacturer: "Intersect",
        product: "Intersect USB Keyboard",
        serial: "0",
        storesOutputReport: true
    )

    private var dataReady: (@Sendable (USBDevice) -> Void)?

    /// Modifier bitmap: bit 0 = usage 0xE0, ..., bit 7 = usage 0xE7.
    private var modifiers: UInt8 = 0
    /// Non-modifier usages in press order; more than six gives ErrorRollOver.
    private var heldKeys: [UInt8] = []
    /// Queued report changes, oldest first.
    private var queue: [[UInt8]] = []
    /// The newest report the device has produced, so an unchanged state queues
    /// nothing.
    private var lastReport = [UInt8](repeating: 0, count: USBKeyboard.reportLength)

    public init() {}

    // MARK: - USBDevice

    public var speed: USBSpeed { .fullSpeed }

    public var deviceDescriptor: [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        return state.deviceDescriptor
    }

    public func configurationDescriptor(_ index: UInt8) -> [UInt8]? {
        lock.lock()
        defer { lock.unlock() }
        return index == 0 ? state.configurationDescriptor : nil
    }

    public func stringDescriptor(_ index: UInt8, language: UInt16) -> [UInt8]? {
        lock.lock()
        defer { lock.unlock() }
        return state.stringDescriptor(index: index, language: language)
    }

    public var dataEndpoints: [USBEndpoint] {
        [USBEndpoint(address: 0x81, transferType: 3, maxPacketSize: 8, interval: 0x0A)]
    }

    public func controlTransfer(
        setup: USBSetup,
        dataOut: [UInt8],
        dataInCapacity: Int
    ) -> USBControlResponse {
        lock.lock()
        defer { lock.unlock() }
        return state.respond(to: setup, dataOut: dataOut, inputReport: currentReportLocked())
    }

    public func endpointOut(address: UInt8, data: [UInt8]) -> USBOutResult {
        .stalled
    }

    public func endpointIn(address: UInt8) -> USBInResult {
        guard address == 0x81 else { return .stalled }
        lock.lock()
        defer { lock.unlock() }
        guard !queue.isEmpty else { return .noData }
        return .data(queue.removeFirst())
    }

    public func reset() {
        lock.lock()
        state.configuration = 0
        state.protocolValue = 0
        state.idleDuration = 0
        state.leds = 0
        state.remoteWakeup = false
        modifiers = 0
        heldKeys = []
        queue = []
        lastReport = [UInt8](repeating: 0, count: USBKeyboard.reportLength)
        lock.unlock()
    }

    public func setDataReady(_ callback: (@Sendable (USBDevice) -> Void)?) {
        lock.lock()
        dataReady = callback
        lock.unlock()
    }

    // MARK: - Host input

    /// Queues a key press. `usage` is a HID usage ID from the keycode page
    /// (0x04...0xE7); usages 0xE0...0xE7 are the modifiers.
    public func keyDown(usage: UInt8) {
        var callback: (@Sendable (USBDevice) -> Void)?
        lock.lock()
        if usage >= 0xE0 && usage <= 0xE7 {
            modifiers |= UInt8(1) << (usage - 0xE0)
        } else if usage != 0, !heldKeys.contains(usage) {
            heldKeys.append(usage)
        }
        callback = recordCurrentStateLocked(usage: Int(usage))
        lock.unlock()
        callback?(self)
    }

    /// Queues a key release. Releasing an unpressed usage is ignored.
    public func keyUp(usage: UInt8) {
        var callback: (@Sendable (USBDevice) -> Void)?
        lock.lock()
        if usage >= 0xE0 && usage <= 0xE7 {
            modifiers &= ~(UInt8(1) << (usage - 0xE0))
        } else if let index = heldKeys.firstIndex(of: usage) {
            heldKeys.remove(at: index)
        }
        callback = recordCurrentStateLocked(usage: Int(usage))
        lock.unlock()
        callback?(self)
    }

    /// Releases every key and modifier, queueing an all-zero report when the
    /// state differs from the previous one.
    public func releaseAll() {
        var callback: (@Sendable (USBDevice) -> Void)?
        lock.lock()
        modifiers = 0
        heldKeys = []
        callback = recordCurrentStateLocked()
        lock.unlock()
        callback?(self)
    }

    // MARK: - Report building

    /// The report for the current key state, HID 1.11 Appendix B.1: modifier
    /// bitmap, reserved byte, then six key slots. A seventh simultaneous key
    /// turns every slot into the ErrorRollOver usage 0x01.
    private func currentReportLocked() -> [UInt8] {
        var report = [UInt8](repeating: 0, count: USBKeyboard.reportLength)
        report[0] = modifiers
        if heldKeys.count > 6 {
            for slot in 2..<USBKeyboard.reportLength {
                report[slot] = 0x01
            }
        } else {
            for (slot, usage) in heldKeys.enumerated() {
                report[2 + slot] = usage
            }
        }
        return report
    }

    /// Appends the current report when it differs from the last produced one.
    /// Returns the data-ready callback when the queue left the empty state, so
    /// the caller can invoke it after unlocking.
    private func recordCurrentStateLocked(usage: Int = 0) -> (@Sendable (USBDevice) -> Void)? {
        let report = currentReportLocked()
        guard report != lastReport else { return nil }
        lastReport = report
        let wasEmpty = queue.isEmpty
        queue.append(report)
        if queue.count > USBKeyboard.queueDepth {
            queue.removeFirst(queue.count - USBKeyboard.queueDepth)
        }
        LatencyTrace.shared?.record(.inputKey, usage)
        return wasEmpty ? dataReady : nil
    }
}
