import Foundation

/// Decides which host mappings keep the boot framebuffer BAR visible to the
/// guest. The hypervisor calls themselves are made by the owner of the buffer;
/// this type only works out what to map and unmap for a BAR address and a
/// Memory Space Enable bit.
///
/// A BAR is mapped only when decoding is on, the address is assigned, aligned
/// to the BAR size, and the whole BAR lies inside the host bridge's MMIO window.
/// Moving or disabling the BAR unmaps the old base first.
public struct BootFramebufferMapping: Sendable {
    public enum Action: Equatable, Sendable {
        case map(base: UInt64)
        case unmap(base: UInt64)
    }

    /// The MMIO window that BARs may be assigned from.
    public let window: Range<UInt64>
    /// Size of the BAR in bytes; a power of two.
    public let size: UInt64
    /// The base currently mapped, or `nil`.
    public private(set) var mappedBase: UInt64?

    public init(window: Range<UInt64>, size: UInt64) {
        self.window = window
        self.size = size
    }

    /// Forgets the mapped base, after the host refused to map it, so that the
    /// next update maps it again.
    public mutating func forgetMapping() {
        mappedBase = nil
    }

    /// Why a BAR at this address with this Memory Space Enable state is not
    /// mapped, or `nil` when it is mapped.
    public func unusableReason(barAddress: UInt64, memoryEnabled: Bool) -> String? {
        if !memoryEnabled { return "decode disabled" }
        if barAddress == 0 { return "address 0" }
        if size == 0 || barAddress % size != 0 { return "not aligned to the BAR size" }
        let fits = window.upperBound >= size && barAddress >= window.lowerBound
            && barAddress <= window.upperBound - size
        return fits ? nil : "outside the MMIO window"
    }

    /// Records the BAR address and Memory Space Enable, and returns the host
    /// mapping work needed to follow them, unmap before map.
    ///
    /// Clearing Memory Space Enable keeps a mapping made at the same address. On
    /// real hardware writes to a disabled BAR are dropped quickly, whereas a trapped
    /// store costs a hypervisor exit, and the guest's boot display writes the whole
    /// frame; trapping every store makes that unusably slow. Nothing else can use
    /// the range while no other BAR claims it, so the mapping is kept. It is
    /// unmapped when the BAR moves, or when another function's enabled memory BAR
    /// overlaps the range (`claimedByOthers`), so that device's MMIO still traps.
    public mutating func update(barAddress: UInt64, memoryEnabled: Bool,
                                claimedByOthers: Bool = false) -> [Action] {
        let wanted = wantedBase(barAddress: barAddress, memoryEnabled: memoryEnabled,
                                claimedByOthers: claimedByOthers)
        guard wanted != mappedBase else { return [] }

        var actions: [Action] = []
        if let mappedBase {
            actions.append(.unmap(base: mappedBase))
        }
        if let wanted {
            actions.append(.map(base: wanted))
        }
        mappedBase = wanted
        return actions
    }

    /// The base that should be mapped for the given state, or `nil`. See ``update(barAddress:memoryEnabled:claimedByOthers:)``.
    private func wantedBase(barAddress: UInt64, memoryEnabled: Bool, claimedByOthers: Bool) -> UInt64? {
        guard !claimedByOthers else { return nil }
        if memoryEnabled {
            return isUsable(barAddress, memoryEnabled: true) ? barAddress : nil
        }
        // Decode off: only a mapping already made at this very address is kept.
        guard mappedBase == barAddress, isUsable(barAddress, memoryEnabled: true) else { return nil }
        return barAddress
    }

    private func isUsable(_ address: UInt64, memoryEnabled: Bool) -> Bool {
        unusableReason(barAddress: address, memoryEnabled: memoryEnabled) == nil
    }
}

/// Why a `gpu-fb` record is refused. The previous configuration stays in force.
public enum BootFramebufferConfigError: Error, Equatable, CustomStringConvertible {
    /// The record is not 28 bytes long.
    case malformedRecord(count: Int)
    /// The FourCC is not `XR24`.
    case unsupportedFormat
    /// The record names another address than the current BAR 0 address.
    case addressMismatch(requested: UInt64, barAddress: UInt64)
    /// Width or height is below 16 pixels.
    case frameTooSmall(width: UInt32, height: UInt32)
    /// The stride is narrower than one row of pixels.
    case strideTooNarrow(stride: UInt32, rowBytes: UInt64)
    /// The visible bytes do not fit in the framebuffer BAR.
    case frameTooLarge(bytes: UInt64)

    public var description: String {
        switch self {
        case .malformedRecord(let count):
            "gpu-fb: ignoring a configuration record of \(count) bytes"
        case .unsupportedFormat:
            "gpu-fb: ignoring a record whose format is not XR24"
        case .addressMismatch(let requested, let barAddress):
            "gpu-fb: ignoring a record at 0x\(String(requested, radix: 16)),"
                + " the boot framebuffer BAR is at 0x\(String(barAddress, radix: 16))"
        case .frameTooSmall(let width, let height):
            "gpu-fb: ignoring a \(width)x\(height) frame, each side needs at least 16 pixels"
        case .strideTooNarrow(let stride, let rowBytes):
            "gpu-fb: ignoring a stride of \(stride) bytes, a row needs \(rowBytes)"
        case .frameTooLarge(let bytes):
            "gpu-fb: ignoring a frame of \(bytes) bytes, the BAR holds 16 MiB"
        }
    }
}

/// Validation of the `opt/org.secant/gpu-fb` record written by the firmware.
///
/// The record has the ramfb layout (``RamFBConfig``). It is accepted only when
/// it names the address of the boot framebuffer BAR, uses XR24, and describes a
/// frame that fits inside that BAR. A stride of zero means one packed row.
public enum BootFramebufferConfig {
    /// The fw_cfg item the firmware writes the record to.
    public static let fwCfgName = "opt/org.secant/gpu-fb"
    /// Smallest accepted side of the frame, in pixels.
    public static let minimumSide: UInt32 = 16

    /// Decodes and validates a record.
    /// - Parameters:
    ///   - bytes: the 28 byte big endian record written by the guest.
    ///   - barAddress: the current guest address of the boot framebuffer BAR.
    ///   - size: the size of that BAR in bytes.
    /// - Returns: the record with the stride made explicit, or the reason it is refused.
    public static func parse(
        _ bytes: [UInt8], barAddress: UInt64, size: UInt64
    ) -> Result<RamFBConfig, BootFramebufferConfigError> {
        guard bytes.count == RamFBConfig.byteCount else {
            return .failure(.malformedRecord(count: bytes.count))
        }
        guard let decoded = RamFBConfig(bytes: bytes) else {
            return .failure(.unsupportedFormat)
        }
        return validate(decoded, barAddress: barAddress, size: size)
    }

    /// Checks a decoded record against the BAR. See ``parse(_:barAddress:size:)``.
    public static func validate(
        _ config: RamFBConfig, barAddress: UInt64, size: UInt64
    ) -> Result<RamFBConfig, BootFramebufferConfigError> {
        guard barAddress != 0, config.address == barAddress else {
            return .failure(.addressMismatch(requested: config.address, barAddress: barAddress))
        }
        guard config.width >= minimumSide, config.height >= minimumSide else {
            return .failure(.frameTooSmall(width: config.width, height: config.height))
        }

        let rowBytes = UInt64(config.width) * 4
        let stride = config.stride == 0 ? rowBytes : UInt64(config.stride)
        guard stride >= rowBytes else {
            return .failure(.strideTooNarrow(stride: config.stride, rowBytes: rowBytes))
        }

        // Rows of the frame, the last one counted without its padding.
        let (span, spanOverflowed) = UInt64(config.height - 1).multipliedReportingOverflow(by: stride)
        let (end, endOverflowed) = span.addingReportingOverflow(rowBytes)
        guard !spanOverflowed, !endOverflowed, end <= size else {
            return .failure(.frameTooLarge(bytes: spanOverflowed || endOverflowed ? UInt64.max : end))
        }

        var accepted = config
        accepted.stride = UInt32(stride)
        return .success(accepted)
    }
}

/// The boot framebuffer behind BAR 0 of the virtio-gpu function.
///
/// One host buffer of 16 MiB, aligned to 16 KiB (the Apple Silicon page size),
/// is mapped into the guest at the BAR address whenever the bridge decodes the
/// BAR, so the guest draws into it without traps. The owner of the VM supplies
/// the mapping calls; this class keeps the mapping state under its lock and
/// holds the `gpu-fb` configuration the firmware wrote.
public final class BootFramebuffer: @unchecked Sendable {
    /// Size of the BAR and of the host buffer.
    public static let size: UInt64 = 16 << 20

    /// Maps `size` bytes of host memory at a guest address with read and write access.
    /// The return value is the hypervisor status, zero on success.
    public typealias MapHandler = (_ guestBase: UInt64, _ host: UnsafeMutableRawPointer, _ size: Int) -> Int32
    /// Removes a mapping made by a ``MapHandler``. The return value is the hypervisor status.
    public typealias UnmapHandler = (_ guestBase: UInt64, _ size: Int) -> Int32

    /// The host buffer. The guest sees it at the BAR address while mapped.
    public let storage: UnsafeMutableRawPointer

    private let lock = NSLock()
    private let mapHandler: MapHandler
    private let unmapHandler: UnmapHandler
    private var mapping: BootFramebufferMapping
    private var barAddress: UInt64 = 0
    private var configuration: RamFBConfig?
    private var warningHandler: ((String) -> Void)?
    private var eventHandler: ((String) -> Void)?
    /// The last BAR state reported, so a skipped mapping is logged once per change.
    private var lastReported: (address: UInt64, enabled: Bool)?
    private var claimCheck: ((Range<UInt64>) -> Bool)?

    /// Creates the buffer. `window` is the MMIO window the BAR is assigned from.
    public init(window: Range<UInt64>, map: @escaping MapHandler, unmap: @escaping UnmapHandler) {
        var pointer: UnsafeMutableRawPointer?
        let status = posix_memalign(&pointer, 16 << 10, Int(Self.size))
        precondition(status == 0, "boot framebuffer: posix_memalign failed with \(status)")
        storage = pointer!
        storage.initializeMemory(as: UInt8.self, repeating: 0, count: Int(Self.size))
        mapHandler = map
        unmapHandler = unmap
        mapping = BootFramebufferMapping(window: window, size: Self.size)
    }

    deinit {
        free(storage)
    }

    /// Receives a warning for a record that is ignored.
    public var onWarning: ((String) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return warningHandler
        }
        set {
            lock.lock()
            warningHandler = newValue
            lock.unlock()
        }
    }

    /// Receives a diagnostic line for every BAR 0 notification, host mapping,
    /// skipped mapping and accepted record. Called outside the lock.
    public var onEvent: ((String) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return eventHandler
        }
        set {
            lock.lock()
            eventHandler = newValue
            lock.unlock()
        }
    }

    /// The base address currently mapped into the guest, or `nil`.
    public var mappedBase: UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return mapping.mappedBase
    }

    /// The current guest address of BAR 0 (zero when unassigned).
    public var currentBARAddress: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return barAddress
    }

    /// Returns whether another function claims a range of guest addresses, that is,
    /// has an enabled memory BAR overlapping it. Installed by the owner of the VM.
    /// Called under this buffer's lock, so it must not call back into the buffer.
    public var claimedByOthers: ((Range<UInt64>) -> Bool)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return claimCheck
        }
        set {
            lock.lock()
            claimCheck = newValue
            lock.unlock()
        }
    }

    /// Called by the PCI function when BAR 0 moves or Memory Space Enable changes.
    /// Performs the mapping work under the lock, so two updates never interleave.
    /// A mapping the host refuses is forgotten, so the next notification retries it.
    public func barDecodeChanged(address: UInt64, memoryEnabled: Bool) {
        var events: [String] = []
        lock.lock()
        let changed = lastReported.map { $0.address != address || $0.enabled != memoryEnabled } ?? true
        lastReported = (address, memoryEnabled)
        barAddress = address
        events.append("BAR 0 at \(hexString(address)), decoding \(memoryEnabled ? "on" : "off")")
        applyLocked(address: address, memoryEnabled: memoryEnabled, changed: changed, events: &events)
        let handler = eventHandler
        lock.unlock()
        for event in events {
            handler?("boot framebuffer: " + event)
        }
    }

    /// Re-checks the mapping after another function's BAR or Command register changed,
    /// so a claim that appeared or went away takes effect on the same BAR state.
    public func recheckClaims() {
        var events: [String] = []
        lock.lock()
        guard let last = lastReported else {
            lock.unlock()
            return
        }
        applyLocked(address: last.address, memoryEnabled: last.enabled, changed: false, events: &events)
        let handler = eventHandler
        lock.unlock()
        for event in events {
            handler?("boot framebuffer: " + event)
        }
    }

    /// Makes the host mapping follow the BAR state and the claims of other functions,
    /// appending a log line for each host call and for each state change. Called under the lock.
    private func applyLocked(address: UInt64, memoryEnabled: Bool, changed: Bool, events: inout [String]) {
        let claimed = claimCheck?(address..<(address &+ Self.size)) ?? false
        let actions = mapping.update(barAddress: address, memoryEnabled: memoryEnabled, claimedByOthers: claimed)
        if changed, mapping.mappedBase == nil {
            let reason = claimed
                ? "claimed by another BAR"
                : mapping.unusableReason(barAddress: address, memoryEnabled: memoryEnabled)
            if let reason {
                events.append("not mapped at \(hexString(address)): \(reason)")
            }
        }
        if changed, !memoryEnabled, mapping.mappedBase == address {
            events.append("decode disabled at \(hexString(address)); keeping the mapping (no other BAR claims it)")
        }
        for action in actions {
            switch action {
            case .map(let base):
                let status = mapHandler(base, storage, Int(Self.size))
                events.append("hv_vm_map \(hexString(base)) size \(hexString(Self.size)) -> rc \(hexString(UInt32(bitPattern: status)))")
                if status != 0 {
                    mapping.forgetMapping()
                }
            case .unmap(let base):
                let status = unmapHandler(base, Int(Self.size))
                events.append("hv_vm_unmap \(hexString(base)) size \(hexString(Self.size)) -> rc \(hexString(UInt32(bitPattern: status)))")
            }
        }
    }

    /// Decodes a `gpu-fb` record written by the firmware. A refused record is
    /// reported through `onWarning` and leaves the previous configuration in force.
    public func configure(_ bytes: [UInt8]) {
        lock.lock()
        let result = BootFramebufferConfig.parse(bytes, barAddress: barAddress, size: Self.size)
        var warning: String?
        var event: String?
        switch result {
        case .success(let config):
            configuration = config
            event = "gpu-fb accepted at \(hexString(config.address)), \(config.width)x\(config.height),"
                + " stride \(config.stride)"
        case .failure(let error):
            warning = error.description
        }
        let handler = warningHandler
        let eventSink = eventHandler
        lock.unlock()
        if let warning {
            handler?(warning)
        }
        if let event {
            eventSink?("boot framebuffer: " + event)
        }
    }

    /// The configuration last accepted, or `nil` while the guest has not set one.
    public var config: RamFBConfig? {
        lock.lock()
        defer { lock.unlock() }
        return configuration
    }

    /// Forgets the configuration, as a warm reset does.
    public func reset() {
        lock.lock()
        configuration = nil
        lock.unlock()
    }

    /// Copies the frame into `frame` as BGRX, row by row, and returns the rows that
    /// changed (see ``BGRXFrame/update(from:width:height:stride:)``). Returns `nil`
    /// while no record is accepted or when no row changed. The host buffer is read
    /// directly; the guest's pixels are never converted.
    public func captureFrame(into frame: BGRXFrame) -> ClosedRange<Int>? {
        guard let config = config else { return nil }
        return frame.update(from: UnsafeRawPointer(storage), width: Int(config.width),
                            height: Int(config.height), stride: Int(config.stride))
    }

    /// The current frame as RGBA8, `width × height × 4` bytes, top row first, or
    /// `nil` while no record is accepted.
    public func snapshotRGBA() -> (width: Int, height: Int, pixels: [UInt8])? {
        guard let config = config else { return nil }
        let width = Int(config.width)
        let height = Int(config.height)
        let stride = Int(config.stride)
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for row in 0..<height {
            for column in 0..<width {
                let source = storage + row * stride + column * 4
                let destination = (row * width + column) * 4
                pixels[destination] = source.load(fromByteOffset: 2, as: UInt8.self)
                pixels[destination + 1] = source.load(fromByteOffset: 1, as: UInt8.self)
                pixels[destination + 2] = source.load(fromByteOffset: 0, as: UInt8.self)
            }
        }
        return (width: width, height: height, pixels: pixels)
    }
}

/// `0x`-prefixed lower case hexadecimal.
private func hexString<T: BinaryInteger>(_ value: T) -> String {
    "0x" + String(value, radix: 16)
}
