import Foundation

/// A TPM 2.0 device on the Command Response Buffer (CRB) interface, the register
/// set TpmPtp.h (PTP CRB definition) describes, at a guest-physical `base`.
///
/// Only locality 0 is implemented. Localities 1 to 4 read as all ones and ignore
/// writes. A command runs synchronously when the guest sets CTRL_START: the bytes of
/// the command are handed to `executor`, and the response replaces them in the data
/// buffer. `executor` is the TPM engine's `execute`; this type does not know about it.
///
/// Access widths of 1, 2, 4 and 8 bytes are accepted at any offset, little endian.
/// The device has no state of its own that a read changes, so reads are side-effect free.
public final class TPMCRBDevice: @unchecked Sendable {
    /// Five 4 KiB localities.
    public static let size: UInt64 = 0x5000
    public static let localityStride: UInt64 = 0x1000
    /// Offset of the command and response buffer inside locality 0.
    public static let dataBufferOffset: UInt64 = 0x80
    /// The buffer size, 0x1000 - 0x80, which is what CMD_SIZE and RSP_SIZE report.
    public static let dataBufferSize = 0xF80
    /// The vendor and device IDs the interface reports (VID is a neutral value,
    /// not one that belongs to a real TPM).
    public static let vendorID: UInt16 = 0x1014
    public static let deviceID: UInt16 = 0x0001

    /// INTF_ID: InterfaceType CRB, InterfaceVersion CRB, CapDataXferSizeSupport 64 bytes,
    /// CapCRB, InterfaceSelector CRB, IntfSelLock, RID 1. Locality, idle bypass, FIFO
    /// are off.
    private static let interfaceIdentifier: UInt32 =
        1                   // InterfaceType: CRB
        | (1 << 4)          // InterfaceVersion: CRB
        | (3 << 11)         // CapDataXferSizeSupport: 64 bytes
        | (1 << 14)         // CapCRB
        | (1 << 17)         // InterfaceSelector: CRB
        | (1 << 19)         // IntfSelLock
        | (1 << 24)         // RID

    // Register offsets (locality 0).
    private static let localityStateOffset: UInt64 = 0x00
    private static let localityControlOffset: UInt64 = 0x08
    private static let localityStatusOffset: UInt64 = 0x0C
    private static let interfaceIdOffset: UInt64 = 0x30
    private static let controlRequestOffset: UInt64 = 0x40
    private static let controlStatusOffset: UInt64 = 0x44
    private static let controlCancelOffset: UInt64 = 0x48
    private static let controlStartOffset: UInt64 = 0x4C
    private static let commandSizeOffset: UInt64 = 0x58
    private static let commandAddressLowOffset: UInt64 = 0x5C
    private static let commandAddressHighOffset: UInt64 = 0x60
    private static let responseSizeOffset: UInt64 = 0x64
    private static let responseAddressOffset: UInt64 = 0x68

    private let base: UInt64
    private let executor: ([UInt8]) -> [UInt8]
    private let lock = NSLock()

    private var granted = false
    private var idle = true
    private var commandSize = UInt32(TPMCRBDevice.dataBufferSize)
    private var responseSize = UInt32(TPMCRBDevice.dataBufferSize)
    private var buffer = [UInt8](repeating: 0, count: TPMCRBDevice.dataBufferSize)

    /// `base` is the guest-physical address of locality 0; `executor` runs one TPM command.
    public init(base: UInt64, executor: @escaping ([UInt8]) -> [UInt8]) {
        self.base = base
        self.executor = executor
    }

    /// Reads `width` bytes at `offset` from the start of the device, little endian.
    public func read(offset: UInt64, width: Int) -> UInt64 {
        lock.withLock {
            var value: UInt64 = 0
            for index in 0..<width {
                value |= UInt64(byte(at: offset + UInt64(index))) << (8 * UInt64(index))
            }
            return value
        }
    }

    /// Writes the low `width` bytes of `value` at `offset`. Localities 1 to 4 ignore writes.
    public func write(offset: UInt64, width: Int, value: UInt64) {
        lock.withLock {
            var index = 0
            while index < width {
                let target = offset + UInt64(index)
                guard target < Self.localityStride else {
                    index += 1
                    continue
                }
                if target >= Self.dataBufferOffset {
                    let position = Int(target - Self.dataBufferOffset)
                    if position < buffer.count {
                        buffer[position] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index)))
                    }
                    index += 1
                    continue
                }
                // A register: merge the bytes of this write into its dword and write it once.
                let dwordOffset = target & ~3
                var word = dword(at: dwordOffset)
                while index < width, offset + UInt64(index) < Self.localityStride,
                      (offset + UInt64(index)) & ~3 == dwordOffset,
                      offset + UInt64(index) < Self.dataBufferOffset {
                    let position = (offset + UInt64(index)) & 3
                    let part = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index)))
                    word = (word & ~(UInt32(0xFF) << (8 * UInt32(position))))
                        | (UInt32(part) << (8 * UInt32(position)))
                    index += 1
                }
                writeDword(dwordOffset, word)
            }
        }
    }

    // MARK: - Reads

    private func byte(at offset: UInt64) -> UInt8 {
        if offset / Self.localityStride != 0 {
            // Localities 1 to 4 are not implemented.
            return 0xFF
        }
        if offset >= Self.dataBufferOffset {
            let position = Int(offset - Self.dataBufferOffset)
            return position < buffer.count ? buffer[position] : 0
        }
        let word = dword(at: offset & ~3)
        return UInt8(truncatingIfNeeded: word >> (8 * UInt32(offset & 3)))
    }

    /// The register dword at a 4-byte aligned locality 0 offset below the data buffer.
    private func dword(at offset: UInt64) -> UInt32 {
        let address = base + Self.dataBufferOffset
        switch offset {
        case Self.localityStateOffset:
            // TPM_REG_VALID_STS | ACTIVE_LOCALITY 0 | LOCALITY_ASSIGNED | TPM_ESTABLISHED
            return 0x80 | 0x01 | (granted ? 0x02 : 0)
        case Self.localityStatusOffset:
            return granted ? 0x01 : 0
        case Self.interfaceIdOffset:
            return Self.interfaceIdentifier
        case Self.interfaceIdOffset + 4:
            return UInt32(Self.vendorID) | UInt32(Self.deviceID) << 16
        case Self.controlStatusOffset:
            return idle ? 0x02 : 0
        case Self.commandSizeOffset:
            return commandSize
        case Self.commandAddressLowOffset:
            return UInt32(truncatingIfNeeded: address)
        case Self.commandAddressHighOffset:
            return UInt32(truncatingIfNeeded: address >> 32)
        case Self.responseSizeOffset:
            return responseSize
        case Self.responseAddressOffset:
            return UInt32(truncatingIfNeeded: address)
        case Self.responseAddressOffset + 4:
            return UInt32(truncatingIfNeeded: address >> 32)
        default:
            // Requests, cancel, start, interrupt registers and reserved space read as zero.
            return 0
        }
    }

    // MARK: - Writes

    private func writeDword(_ offset: UInt64, _ value: UInt32) {
        switch offset {
        case Self.localityControlOffset:
            if value & 0x02 != 0 {          // relinquish
                granted = false
            }
            if value & 0x05 != 0 {          // requestAccess or seize
                granted = true
            }
        case Self.controlRequestOffset:
            if value & 0x02 != 0 {          // goIdle
                idle = true
            }
            if value & 0x01 != 0 {          // cmdReady
                idle = false
            }
        case Self.controlStartOffset:
            if value & 0x01 != 0 {
                runCommand()
            }
        case Self.commandSizeOffset:
            commandSize = value
        case Self.responseSizeOffset:
            responseSize = value
        default:
            // Read-only or ignored: status, locality state, identifiers, addresses, cancel.
            break
        }
    }

    /// Runs the command in the data buffer and replaces the buffer with the response.
    ///
    /// The command is CMD_SIZE bytes at most. edk2 writes the whole buffer size there,
    /// while the reference TPM takes the command length from the header (bytes 2 to 5,
    /// big endian) and rejects a mismatch, so the header length is used when it fits.
    private func runCommand() {
        let limit = min(Int(commandSize), buffer.count)
        var command = Array(buffer.prefix(limit))
        if command.count >= 6 {
            let declared = command[2..<6].reduce(0) { ($0 << 8) | Int($1) }
            if declared >= 10, declared <= command.count {
                command = Array(command.prefix(declared))
            }
        }
        let response = executor(command)
        for index in buffer.indices {
            buffer[index] = index < response.count ? response[index] : 0
        }
    }
}
