import Foundation

/// A read-only CD-ROM drive behind the SCSI side of the bulk-only transport
/// (SPC-3 / MMC-3, the command subset in `vmm_research/notes/v4d-xhci.md` §6).
///
/// The medium is a plain file descriptor opened `O_RDONLY` with 2048-byte
/// sectors. Every command returns either the data-in payload of the data phase
/// or a status the BOT layer turns into a CSW; the sense a failed command leaves
/// behind is what the next `REQUEST SENSE` reports. Multi-byte SCSI fields are
/// big endian. All state is touched from the vCPU thread only (the BOT stack is
/// doorbell driven), so the class is `@unchecked Sendable` without a lock, per
/// the threading contract in §5 of the design.
public final class SCSICDROM: BOTMedia, @unchecked Sendable {
    /// Errors raised while opening the medium.
    public enum StartError: Error, Equatable {
        /// The file status could not be read, so the capacity is unknown.
        case fileStatusFailed
        /// The size is not a whole number of 2048-byte sectors.
        case partialSector
        /// The image is larger than READ CAPACITY(10) can address (2 TiB).
        case imageTooLarge
        /// The backing store failed a read.
        case readFailed
        /// The file is empty: a CD-ROM image needs at least one sector.
        case emptyImage
    }

    /// Logical block size of the medium.
    public static let sectorSize = 2048
    /// READ CAPACITY(10) addresses at most this many bytes: 2^30 sectors of
    /// 2048 bytes (2 TiB).
    public static let maximumByteCount: UInt64 = 2_199_023_255_552
    /// Largest transfer a single READ(10)/READ(12) may ask for: 8192 sectors
    /// (16 MiB). Anything larger is refused before a buffer is allocated.
    public static let maximumTransferSectors: UInt32 = 8_192

    // MARK: - SCSI constants

    private enum Opcode {
        static let testUnitReady: UInt8 = 0x00
        static let requestSense: UInt8 = 0x03
        static let inquiry: UInt8 = 0x12
        static let startStopUnit: UInt8 = 0x1B
        static let preventAllowRemoval: UInt8 = 0x1E
        static let modeSense6: UInt8 = 0x1A
        static let readCapacity10: UInt8 = 0x25
        static let read10: UInt8 = 0x28
        static let readTOC: UInt8 = 0x43
        static let getConfiguration: UInt8 = 0x46
        static let getEventStatusNotification: UInt8 = 0x4A
        static let modeSense10: UInt8 = 0x5A
        static let read12: UInt8 = 0xA8
    }

    private enum Sense {
        static let noSense = BOTStatusInfo(senseKey: 0x00, asc: 0x00, ascq: 0x00)
        /// Invalid command operation code (SPC-3 §4.3.1).
        static let invalidOpcode = BOTStatusInfo(senseKey: 0x05, asc: 0x20, ascq: 0x00)
        /// Logical block address out of range.
        static let lbaOutOfRange = BOTStatusInfo(senseKey: 0x05, asc: 0x21, ascq: 0x00)
        /// Invalid field in CDB.
        static let invalidField = BOTStatusInfo(senseKey: 0x05, asc: 0x24, ascq: 0x00)
        /// Saving parameters not supported.
        static let savingNotSupported = BOTStatusInfo(senseKey: 0x05, asc: 0x39, ascq: 0x00)
        /// An unrecovered read error from the backing store (SPC-3 sense key 03h,
        /// ASC 11h: read error). Distinct from an out-of-range request.
        static let mediumError = BOTStatusInfo(senseKey: 0x03, asc: 0x11, ascq: 0x00)
    }

    private enum Inquiry {
        static let peripheralDeviceType: UInt8 = 0x05
        static let vendor = "INTERSEC"
        static let product = "VMM CDROM       "
        static let revision = "1.0 "
        static let standardLength = 36
    }

    /// Page 2Ah of MODE SENSE: the CD-ROM capabilities page, 30 bytes total with
    /// all capability bits clear (read-only, no writing, no audio).
    private static let modePage2A: [UInt8] = {
        var page = [UInt8](repeating: 0, count: 30)
        page[0] = 0x2A
        page[1] = 28 // bytes following the length byte
        return page
    }()

    /// The changeable-value mask of page 2Ah (PC = 1): the same 30 bytes with
    /// every bit clear, because no value of this page can be changed.
    private static let modePageMask = [UInt8](repeating: 0, count: 30)

    // MARK: - State

    private let fileDescriptor: Int32
    private let sectorCount: UInt32

    /// The sense a following REQUEST SENSE reports. Cleared to NO SENSE by every
    /// command that completes GOOD (SPC-3 §4.4.3), latched by every failure.
    public private(set) var pendingSense: BOTStatusInfo = Sense.noSense

    // MARK: - Lifecycle

    /// `fileDescriptor` must be opened `O_RDONLY`; its size must be a non-zero
    /// whole number of 2048-byte sectors and at most 2 TiB (2^30 sectors).
    public init(fileDescriptor: Int32) throws {
        var status = stat()
        guard fstat(fileDescriptor, &status) == 0, status.st_size >= 0 else {
            throw StartError.fileStatusFailed
        }

        let byteCount = UInt64(status.st_size)
        guard byteCount > 0 else {
            throw StartError.emptyImage
        }
        guard byteCount % UInt64(Self.sectorSize) == 0 else {
            throw StartError.partialSector
        }
        guard byteCount <= Self.maximumByteCount else {
            throw StartError.imageTooLarge
        }

        self.fileDescriptor = fileDescriptor
        self.sectorCount = UInt32(byteCount / UInt64(Self.sectorSize))
    }

    // MARK: - BOTMedia

    public func execute(command: [UInt8], outData: [UInt8]) -> BOTMediaResult {
        guard let opcode = command.first else {
            return failure(Sense.invalidOpcode)
        }

        switch opcode {
        case Opcode.testUnitReady:
            return completeStatus()
        case Opcode.requestSense:
            return success(senseData())
        case Opcode.inquiry:
            return inquiry(command)
        case Opcode.readCapacity10:
            return success(readCapacity())
        case Opcode.modeSense6:
            return modeSense(command, headerLength: 4)
        case Opcode.modeSense10:
            return modeSense(command, headerLength: 8)
        case Opcode.getConfiguration:
            return getConfiguration(command)
        case Opcode.readTOC:
            return readTOC(command)
        case Opcode.getEventStatusNotification:
            return getEventStatus(command)
        case Opcode.preventAllowRemoval, Opcode.startStopUnit:
            return completeStatus()
        case Opcode.read10:
            return read(command, lbaOffset: 2, blocksOffset: 7, blocksLength: 2)
        case Opcode.read12:
            return read(command, lbaOffset: 2, blocksOffset: 6, blocksLength: 4)
        default:
            return failure(Sense.invalidOpcode)
        }
    }

    public func formatUnitData() -> [UInt8] {
        []
    }

    // MARK: - Status helpers

    /// A GOOD completion: clears the sense, then answers with the payload (which
    /// is already truncated to the allocation length by the caller).
    private func success(_ data: [UInt8]) -> BOTMediaResult {
        pendingSense = Sense.noSense
        return .dataIn(data)
    }

    /// A GOOD completion with no data phase at all (TEST UNIT READY and the two
    /// no-op commands): clears the sense and lets the BOT layer emit the CSW
    /// straight away.
    private func completeStatus() -> BOTMediaResult {
        pendingSense = Sense.noSense
        return .status(phase: Sense.noSense)
    }

    /// A CHECK CONDITION: latches the sense for the following REQUEST SENSE.
    private func failure(_ sense: BOTStatusInfo) -> BOTMediaResult {
        pendingSense = sense
        return .status(phase: sense)
    }

    // MARK: - INQUIRY

    private func inquiry(_ command: [UInt8]) -> BOTMediaResult {
        let allocationLength = Int(byte(command, 4))
        let isVPD = byte(command, 1) & 0x01 != 0
        let page = byte(command, 2)

        var data: [UInt8]
        if isVPD {
            switch page {
            case 0x00:
                // Supported VPD pages: 00h, 80h, 83h.
                data = [Inquiry.peripheralDeviceType, 0x00, 0x00, 0x03, 0x00, 0x80, 0x83]
            case 0x80:
                let serial = Array("0001".utf8)
                data = [Inquiry.peripheralDeviceType, 0x80, 0x00, UInt8(serial.count)]
                data.append(contentsOf: serial)
            case 0x83:
                // One T10 vendor identification descriptor: code set 2 (ASCII),
                // designator type 1, vendor "INTERSEC" plus the product name.
                let identifier = Array("INTERSEC".utf8) + Array("VMMCDROM000001".utf8)
                data = [
                    Inquiry.peripheralDeviceType, 0x83, 0x00, UInt8(4 + identifier.count),
                    0x02, 0x01, 0x00, UInt8(identifier.count),
                ]
                data.append(contentsOf: identifier)
            default:
                return failure(Sense.invalidField)
            }
        } else {
            var standard = [UInt8](repeating: 0, count: Inquiry.standardLength)
            standard[0] = Inquiry.peripheralDeviceType
            // RMB: removable medium.
            standard[1] = 0x80
            // No version claim; response data format 2.
            standard[2] = 0x00
            standard[3] = 0x02
            // Additional length: every byte after this one (SPC-3 §6.4.2).
            standard[4] = UInt8(Inquiry.standardLength - 5)
            Self.write(Array(Inquiry.vendor.utf8), into: &standard, at: 8, length: 8)
            Self.write(Array(Inquiry.product.utf8), into: &standard, at: 16, length: 16)
            Self.write(Array(Inquiry.revision.utf8), into: &standard, at: 32, length: 4)
            data = standard
        }

        return success(Self.truncate(data, to: allocationLength))
    }

    // MARK: - READ CAPACITY(10)

    private func readCapacity() -> [UInt8] {
        // The image always has at least one sector, so the last LBA is well
        // defined and fits the 32-bit field (2^30 sectors at most).
        let lastLBA = sectorCount - 1
        return Self.bigEndian(lastLBA) + Self.bigEndian(UInt32(Self.sectorSize))
    }

    // MARK: - MODE SENSE(6) / MODE SENSE(10)

    /// Both variants share the page bytes; only the header differs (4 bytes for
    /// MODE SENSE(6), 8 for MODE SENSE(10)) and so does where the allocation
    /// length lives in the CDB.
    private func modeSense(_ command: [UInt8], headerLength: Int) -> BOTMediaResult {
        // Byte 2 of the CDB: page control in bits 7:6, page code in bits 5:0.
        let pageControl = byte(command, 2) >> 6
        let pageCode = byte(command, 2) & 0x3F
        let allocationLength = headerLength == 4
            ? Int(byte(command, 4))
            : Int(Self.bigEndianUInt16(command, at: 7))

        // Only saved values (PC = 3) are unsupported: the drive keeps no
        // non-volatile copy (SPC-3 §6.13, ASC 39h).
        if pageControl == 3 {
            return failure(Sense.savingNotSupported)
        }
        guard pageCode == 0x2A else {
            return failure(Sense.invalidField)
        }

        // PC = 1 asks for the changeable-value mask: same layout and length as
        // the page, but every value zero because nothing here can be changed.
        // PC = 0 (current) and PC = 2 (default) both answer the stored page.
        let page = pageControl == 1 ? Self.modePageMask : Self.modePage2A

        var data = [UInt8](repeating: 0, count: headerLength)
        data.append(contentsOf: page)

        if headerLength == 4 {
            // Mode data length counts everything but itself.
            data[0] = UInt8(data.count - 1)
        } else {
            let length = UInt16(data.count - 2)
            data[0] = UInt8(length >> 8)
            data[1] = UInt8(length & 0xFF)
        }
        // No block descriptor in either header (byte 3 / byte 7 stay zero).

        return success(Self.truncate(data, to: allocationLength))
    }

    // MARK: - GET CONFIGURATION

    private func getConfiguration(_ command: [UInt8]) -> BOTMediaResult {
        let allocationLength = Int(Self.bigEndianUInt16(command, at: 7))
        let profile = Self.bigEndian(UInt16(0x0008)) // CD-ROM

        var data: [UInt8] = []
        // Header: data length (filled in last), one reserved word, then the
        // current profile (MMC-3 §5.3.2: eight bytes before the features).
        data.append(contentsOf: [0, 0, 0, 0])
        data.append(contentsOf: [0, 0])
        data.append(contentsOf: profile)
        // Feature 0000h: the profile list, version 1, current, four bytes of
        // payload.
        data.append(contentsOf: [0x00, 0x00, 0x03, 0x04])
        data.append(contentsOf: profile)
        // Profile descriptor: profile number (u16 BE), then a byte whose bit 0
        // is CurrentP, then a reserved byte (MMC-3 §5.3.2).
        data.append(contentsOf: [0x01, 0x00])

        let dataLength = UInt32(data.count - 4)
        data[0] = UInt8((dataLength >> 24) & 0xFF)
        data[1] = UInt8((dataLength >> 16) & 0xFF)
        data[2] = UInt8((dataLength >> 8) & 0xFF)
        data[3] = UInt8(dataLength & 0xFF)

        return success(Self.truncate(data, to: allocationLength))
    }

    // MARK: - READ TOC

    private func readTOC(_ command: [UInt8]) -> BOTMediaResult {
        let msf = byte(command, 1) & 0x02 != 0
        let format = byte(command, 2) & 0x0F
        let track = byte(command, 6)
        let allocationLength = Int(Self.bigEndianUInt16(command, at: 7))

        guard format == 0 else {
            return failure(Sense.invalidField)
        }

        let capacity = sectorCount
        // Track 0 and 0xAA (lead-out) are the only descriptors of a single
        // data track starting at LBA 0.
        let descriptorTrack: UInt8
        let start: UInt32
        if track == 0xAA {
            descriptorTrack = 0xAA
            start = capacity
        } else if track == 0 || track == 1 {
            descriptorTrack = 1
            start = 0
        } else {
            return failure(Sense.invalidField)
        }

        var data: [UInt8] = [0, 0, 0x01, 0x01]
        // Descriptor: reserved, ADR 1 with the control nibble 4 (data track),
        // track number, reserved, then the start address.
        data.append(contentsOf: [0x00, 0x14, descriptorTrack, 0x00])
        data.append(contentsOf: address(start, msf: msf))

        let dataLength = UInt16(data.count - 2)
        data[0] = UInt8(dataLength >> 8)
        data[1] = UInt8(dataLength & 0xFF)

        return success(Self.truncate(data, to: allocationLength))
    }

    /// LBA form (four big-endian bytes) or the MSF form (a reserved byte then
    /// minute, second, frame) of a track start address.
    private func address(_ lba: UInt32, msf: Bool) -> [UInt8] {
        guard msf else { return Self.bigEndian(lba) }
        // Two seconds of lead-in precede LBA 0 in the MSF form.
        let frames = UInt64(lba) + 150
        let minutes = UInt8(min(frames / (75 * 60), 99))
        let seconds = UInt8((frames / 75) % 60)
        let frame = UInt8(frames % 75)
        return [0x00, minutes, seconds, frame]
    }

    // MARK: - GET EVENT STATUS NOTIFICATION

    /// The media event class bit in the CDB's notification-class byte and in
    /// the response's supported-class byte (MMC-3 §6.17: media = bit 4).
    private static let mediaEventClass: UInt8 = 0x10

    private func getEventStatus(_ command: [UInt8]) -> BOTMediaResult {
        let allocationLength = Int(Self.bigEndianUInt16(command, at: 7))
        // Bit 0 of byte 1 is Polled: without it the command would block until an
        // event occurs, which this drive never reports.
        guard byte(command, 1) & 0x01 != 0 else {
            return failure(Sense.invalidField)
        }

        // Only the media class is implemented; any other request answers "no
        // event available yet" with NEA set.
        let requestedClasses = byte(command, 4)
        guard requestedClasses & Self.mediaEventClass != 0 else {
            return success(Self.truncate([0x00, 0x02, 0x80, Self.mediaEventClass], to: allocationLength))
        }

        // Event header: length 6 counts the six bytes after the length field,
        // byte 2 = NEA (clear) plus the reported class 4 (media), byte 3 = the
        // supported classes (media bit 4), byte 4 = event code 0 (no change),
        // byte 5 = media status bit 1 (media present), bytes 6...7 reserved.
        let data: [UInt8] = [0x00, 0x06, 0x04, Self.mediaEventClass, 0x00, 0x02, 0x00, 0x00]
        return success(Self.truncate(data, to: allocationLength))
    }

    // MARK: - READ(10) / READ(12)

    private func read(
        _ command: [UInt8],
        lbaOffset: Int,
        blocksOffset: Int,
        blocksLength: Int
    ) -> BOTMediaResult {
        let lba = Self.bigEndianUInt32(command, at: lbaOffset)
        var blocks: UInt32 = 0
        for index in 0..<blocksLength {
            blocks = (blocks << 8) | UInt32(byte(command, blocksOffset + index))
        }

        // A zero-length READ has no data phase: GOOD, nothing transferred.
        guard blocks > 0 else {
            return completeStatus()
        }
        // Refuse an oversized transfer before allocating anything for it: no
        // single command may move more than 16 MiB (INVALID FIELD IN CDB).
        guard blocks <= Self.maximumTransferSectors else {
            return failure(Sense.invalidField)
        }
        // The whole request must lie inside the medium.
        let lastLBA = sectorCount - 1
        guard lba <= lastLBA, blocks - 1 <= lastLBA - lba else {
            return failure(Sense.lbaOutOfRange)
        }

        let byteCount = Int(blocks) * Self.sectorSize
        var data = [UInt8](repeating: 0, count: byteCount)
        let offset = off_t(UInt64(lba) * UInt64(Self.sectorSize))
        let bytesRead = data.withUnsafeMutableBytes { buffer -> Int in
            var remaining = byteCount
            var position = 0
            while remaining > 0 {
                let result = pread(
                    fileDescriptor,
                    buffer.baseAddress!.advanced(by: position),
                    remaining,
                    offset + off_t(position)
                )
                if result < 0 {
                    if errno == EINTR { continue }
                    return -1
                }
                if result == 0 { return -1 }
                remaining -= result
                position += result
            }
            return position
        }
        // The LBA range was legal, so a short or failed read means the backing
        // store itself is unusable: MEDIUM ERROR, not "out of range".
        guard bytesRead == byteCount else {
            return failure(Sense.mediumError)
        }

        return success(data)
    }

    // MARK: - REQUEST SENSE

    /// The 18-byte fixed-format sense data of the latched status.
    private func senseData() -> [UInt8] {
        let sense = pendingSense
        var data = [UInt8](repeating: 0, count: 18)
        // Current errors, fixed format.
        data[0] = 0x70
        data[2] = sense.senseKey
        data[7] = 0x0A // additional sense length
        data[12] = sense.asc
        data[13] = sense.ascq
        return data
    }

    // MARK: - Byte helpers

    private func byte(_ command: [UInt8], _ index: Int) -> UInt8 {
        index < command.count ? command[index] : 0
    }

    private static func truncate(_ data: [UInt8], to length: Int) -> [UInt8] {
        guard length >= 0, length < data.count else { return data }
        return Array(data[0..<length])
    }

    private static func write(_ source: [UInt8], into target: inout [UInt8], at offset: Int, length: Int) {
        for index in 0..<length where index < source.count && offset + index < target.count {
            target[offset + index] = source[index]
        }
    }

    private static func bigEndian(_ value: UInt32) -> [UInt8] {
        [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ]
    }

    private static func bigEndian(_ value: UInt16) -> [UInt8] {
        [UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
    }

    private static func bigEndianUInt16(_ command: [UInt8], at index: Int) -> UInt16 {
        func byte(_ offset: Int) -> UInt16 {
            offset < command.count ? UInt16(command[offset]) : 0
        }
        return (byte(index) << 8) | byte(index + 1)
    }

    private static func bigEndianUInt32(_ command: [UInt8], at index: Int) -> UInt32 {
        var value: UInt32 = 0
        for offset in 0..<4 {
            value = (value << 8) | UInt32(index + offset < command.count ? command[index + offset] : 0)
        }
        return value
    }
}
