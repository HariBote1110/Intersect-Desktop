import Foundation

/// USB HID absolute-position tablet (3 buttons, 16-bit absolute X/Y in
/// 0...32767, 8-bit relative wheel). A full-speed, non-boot HID device (bcdUSB
/// 0110h, interface subclass 0 and protocol 0), so the interrupt endpoint's
/// bInterval is a plain millisecond value. Thread safe like the keyboard.
public final class USBTablet: USBDevice, @unchecked Sendable {
    /// Size of one pointer report in bytes: buttons/padding, X, Y, wheel, AC Pan
    /// and the one constant padding byte the report descriptor declares.
    public static let reportLength = 8

    /// Deepest backlog of undelivered reports.
    static let queueDepth = 32

    /// Largest absolute coordinate the HID report descriptor declares.
    public static let maximumCoordinate: UInt16 = 32_767

    private static let deviceDescriptor: [UInt8] = [
        0x12, 0x01, 0x10, 0x01, 0x00, 0x00, 0x00, 0x40,
        0x27, 0x06, 0x02, 0x00, 0x00, 0x01, 0x01, 0x02, 0x00, 0x01
    ]

    private static let configurationDescriptor: [UInt8] = [
        0x09, 0x02, 0x22, 0x00, 0x01, 0x01, 0x00, 0xA0, 0x32,
        // Interface: HID class 3, subclass 0 and protocol 0 — this is not a
        // boot device, so the interface descriptor says nothing about a mouse.
        0x09, 0x04, 0x00, 0x00, 0x01, 0x03, 0x00, 0x00, 0x00,
        0x09, 0x21, 0x11, 0x01, 0x00, 0x01, 0x22, 0x8C, 0x00,
        0x07, 0x05, 0x81, 0x03, 0x08, 0x00, 0x08
    ]

    /// 140 bytes. The pointer collection holds three button bits with five bits
    /// of constant padding and absolute 16-bit X and Y (0...0x7FFF). The wheel
    /// and AC Pan each sit in a logical collection that first declares a 2-bit
    /// Resolution Multiplier feature (physical 1...120), then the relative input
    /// item (a signed 8-bit wheel, and AC Pan from Consumer 0x0238). A 4-bit
    /// constant feature pad completes the one-byte feature report, and one
    /// constant input byte completes the eight-byte input report.
    private static let reportDescriptor: [UInt8] = [
        0x05, 0x01,
        0x09, 0x02,
        0xA1, 0x01,
        0x09, 0x01,
        0xA1, 0x00,
        0x05, 0x09,
        0x19, 0x01,
        0x29, 0x03,
        0x15, 0x00,
        0x25, 0x01,
        0x95, 0x03,
        0x75, 0x01,
        0x81, 0x02,
        0x95, 0x05,
        0x75, 0x01,
        0x81, 0x01,
        0x05, 0x01,
        0x09, 0x30,
        0x09, 0x31,
        0x15, 0x00,
        0x26, 0xFF, 0x7F,
        0x75, 0x10,
        0x95, 0x02,
        0x81, 0x02,
        0xC0,
        0xA1, 0x02,
        0x05, 0x01,
        0x09, 0x48,
        0x15, 0x00,
        0x25, 0x01,
        0x35, 0x01,
        0x45, 0x78,
        0x75, 0x02,
        0x95, 0x01,
        0xB1, 0x02,
        0x35, 0x00,
        0x45, 0x00,
        0x09, 0x38,
        0x15, 0x81,
        0x25, 0x7F,
        0x75, 0x08,
        0x95, 0x01,
        0x81, 0x06,
        0xC0,
        0xA1, 0x02,
        0x05, 0x01,
        0x09, 0x48,
        0x15, 0x00,
        0x25, 0x01,
        0x35, 0x01,
        0x45, 0x78,
        0x75, 0x02,
        0x95, 0x01,
        0xB1, 0x02,
        0x35, 0x00,
        0x45, 0x00,
        0x05, 0x0C,
        0x0A, 0x38, 0x02,
        0x15, 0x81,
        0x25, 0x7F,
        0x75, 0x08,
        0x95, 0x01,
        0x81, 0x06,
        0xC0,
        0x75, 0x04,
        0x95, 0x01,
        0xB1, 0x03,
        0x95, 0x01,
        0x75, 0x08,
        0x81, 0x03,
        0xC0
    ]

    private let lock = NSLock()
    private var state = HIDControlState(
        deviceDescriptor: USBTablet.deviceDescriptor,
        configurationDescriptor: USBTablet.configurationDescriptor,
        reportDescriptor: USBTablet.reportDescriptor,
        manufacturer: "Intersect",
        product: "Intersect USB Tablet",
        serial: "0",
        storesOutputReport: false,
        featureReportLength: 1,
        featureReport: [0]
    )

    private var dataReady: (@Sendable (USBDevice) -> Void)?

    /// Undelivered reports, oldest first.
    private var queue: [[UInt8]] = []
    /// The newest report the device has produced.
    private var lastReport = [UInt8](repeating: 0, count: USBTablet.reportLength)
    /// The newest report's button bits and wheel, used for the coalescing test
    /// without decoding `lastReport` again.
    private var lastButtons: UInt8 = 0
    private var lastWheel: Int8 = 0
    /// The newest report's AC Pan, used for the same coalescing test.
    private var lastPan: Int8 = 0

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
        [USBEndpoint(address: 0x81, transferType: 3, maxPacketSize: 8, interval: 0x08)]
    }

    public func controlTransfer(
        setup: USBSetup,
        dataOut: [UInt8],
        dataInCapacity: Int
    ) -> USBControlResponse {
        lock.lock()
        let before = state.featureReport.first
        let response = state.respond(to: setup, dataOut: dataOut, inputReport: currentReportLocked())
        let logLine = multiplierLogLocked(before: before)
        lock.unlock()
        if let logLine { print(logLine) }
        return response
    }

    /// Units one wheel detent is worth: 120 once the guest has set the wheel's
    /// resolution multiplier to its logical 1, otherwise 1 (one unit per detent,
    /// the classic wheel).
    public var wheelUnitsPerDetent: Int {
        lock.lock()
        defer { lock.unlock() }
        return unitsPerDetentLocked(shift: 0)
    }

    /// Units one AC Pan detent is worth, with the same rule as `wheelUnitsPerDetent`.
    public var panUnitsPerDetent: Int {
        lock.lock()
        defer { lock.unlock() }
        return unitsPerDetentLocked(shift: 2)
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
        let before = state.featureReport.first
        state.configuration = 0
        state.protocolValue = 0
        state.idleDuration = 0
        state.remoteWakeup = false
        state.featureReport = [UInt8](repeating: 0, count: state.featureReportLength)
        queue = []
        lastReport = USBTablet.makeReport(x: 0, y: 0, buttons: 0, wheel: 0, pan: 0)
        lastButtons = 0
        lastWheel = 0
        lastPan = 0
        let logLine = multiplierLogLocked(before: before)
        lock.unlock()
        if let logLine { print(logLine) }
    }

    public func setDataReady(_ callback: (@Sendable (USBDevice) -> Void)?) {
        lock.lock()
        dataReady = callback
        lock.unlock()
    }

    // MARK: - Host input

    /// Queues one pointer report. `x` and `y` are clamped to 0...32767 and
    /// `wheel` to -127...127, the logical range the report descriptor declares.
    /// Buttons are simple on/off bits; only bits 0...2 have a meaning in the
    /// report.
    ///
    /// A pure motion report (same buttons as the newest queued report, wheel 0)
    /// replaces that report instead of appending, so fast pointer motion does
    /// not overflow the queue. A button or wheel change is always appended.
    public func pointerMove(x: UInt16, y: UInt16, buttons: UInt8, wheel: Int8, pan: Int8 = 0) {
        // The descriptor's wheel and pan ranges are -127...127, one less than
        // Int8 can hold at the bottom, so clamp them before they reach the report.
        let clampedWheel = max(wheel, -127)
        let clampedPan = max(pan, -127)
        let report = USBTablet.makeReport(
            x: min(x, USBTablet.maximumCoordinate),
            y: min(y, USBTablet.maximumCoordinate),
            buttons: buttons & 0x07,
            wheel: clampedWheel,
            pan: clampedPan
        )

        var callback: (@Sendable (USBDevice) -> Void)?
        lock.lock()

        guard report != lastReport else {
            lock.unlock()
            return
        }

        let wasEmpty = queue.isEmpty
        if !wasEmpty,
           clampedWheel == 0,
           clampedPan == 0,
           lastWheel == 0,
           lastPan == 0,
           (buttons & 0x07) == lastButtons {
            queue[queue.index(before: queue.endIndex)] = report
        } else {
            queue.append(report)
            if queue.count > USBTablet.queueDepth {
                queue.removeFirst(queue.count - USBTablet.queueDepth)
            }
        }

        lastReport = report
        lastButtons = buttons & 0x07
        lastWheel = clampedWheel
        lastPan = clampedPan

        if wasEmpty {
            callback = dataReady
        }
        lock.unlock()

        // The callback runs outside the device lock, so an implementation may
        // call back into `endpointIn` without deadlocking.
        callback?(self)
    }

    /// One wheel or pan detent: a report carrying the step, then a report with
    /// the step back at zero. A report that repeats the previous one is dropped,
    /// so the zero report is what lets the next identical step be seen.
    /// Nothing is queued when both steps are zero.
    public func scrollDetent(x: UInt16, y: UInt16, buttons: UInt8, wheel: Int8, pan: Int8) {
        guard wheel != 0 || pan != 0 else { return }
        pointerMove(x: x, y: y, buttons: buttons, wheel: wheel, pan: pan)
        pointerMove(x: x, y: y, buttons: buttons, wheel: 0, pan: 0)
    }

    // MARK: - Report building

    /// The newest undelivered report when one is queued, otherwise the state of
    /// the last report (what a real device would answer for GET_REPORT).
    private func currentReportLocked() -> [UInt8] {
        queue.last ?? lastReport
    }

    /// Units per detent for the wheel (`shift` 0) or AC Pan (`shift` 2), read
    /// from the two-bit resolution multiplier in the feature report.
    private func unitsPerDetentLocked(shift: UInt8) -> Int {
        let feature = state.featureReport.first ?? 0
        return ((feature >> shift) & 0x03) == 1 ? 120 : 1
    }

    /// The log line for a change of the stored feature byte, or nil when the
    /// byte is unchanged. Called with the lock held; the caller prints it after
    /// releasing the lock.
    private func multiplierLogLocked(before: UInt8?) -> String? {
        guard state.featureReport.first != before else { return nil }
        return "[v2] usb tablet: resolution multiplier wheel=\(unitsPerDetentLocked(shift: 0))"
            + " pan=\(unitsPerDetentLocked(shift: 2))"
    }

    /// Byte 0 = buttons and padding, bytes 1...2 = X, bytes 3...4 = Y (both
    /// little endian), byte 5 = the signed wheel, byte 6 = the signed AC Pan,
    /// byte 7 = padding.
    private static func makeReport(x: UInt16, y: UInt16, buttons: UInt8,
                                   wheel: Int8, pan: Int8) -> [UInt8] {
        [
            buttons,
            UInt8(truncatingIfNeeded: x),
            UInt8(truncatingIfNeeded: x >> 8),
            UInt8(truncatingIfNeeded: y),
            UInt8(truncatingIfNeeded: y >> 8),
            UInt8(bitPattern: wheel),
            UInt8(bitPattern: pan),
            0x00
        ]
    }
}
