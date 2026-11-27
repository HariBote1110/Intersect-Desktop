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

    /// Records the BAR address and Memory Space Enable, and returns the host
    /// mapping work needed to follow them, unmap before map.
    public mutating func update(barAddress: UInt64, memoryEnabled: Bool) -> [Action] {
        let wanted: UInt64? = isUsable(barAddress, memoryEnabled: memoryEnabled) ? barAddress : nil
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

    private func isUsable(_ address: UInt64, memoryEnabled: Bool) -> Bool {
        guard memoryEnabled, address != 0, size > 0 else { return false }
        guard address % size == 0 else { return false }
        guard window.upperBound >= size else { return false }
        return address >= window.lowerBound && address <= window.upperBound - size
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
