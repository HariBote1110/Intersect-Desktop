import Foundation
import Testing

@testable import VMMCore

// MARK: - Fixtures

/// A temporary CD-ROM image created with `mkstemp`. Every 2048-byte sector
/// starts with its own LBA written as a big-endian `UInt32`, so a read can be
/// checked without keeping the whole image in memory.
private final class TempImage {
    enum Failure: Error {
        case createFailed
        case writeFailed
        case resizeFailed
    }

    static let sectorSize = 2048

    let path: String
    private(set) var fd: Int32

    /// An image of `sectors` sectors, each starting with its LBA.
    init(sectors: Int) throws {
        let template = NSTemporaryDirectory() + "vmm-scsi-XXXXXX"
        var templateBytes = Array(template.utf8CString)
        let writable = mkstemp(&templateBytes)
        guard writable >= 0 else { throw Failure.createFailed }
        path = String(cString: templateBytes)
        fd = writable

        guard ftruncate(writable, off_t(sectors * Self.sectorSize)) == 0 else {
            unlink(path)
            throw Failure.resizeFailed
        }

        var buffer = [UInt8](repeating: 0, count: Self.sectorSize * 64)
        for chunkStart in stride(from: 0, to: sectors, by: 64) {
            let count = min(64, sectors - chunkStart)
            for index in 0..<count {
                Self.stamp(lba: UInt32(chunkStart + index), into: &buffer, at: index * Self.sectorSize)
            }
            let total = count * Self.sectorSize
            var written = 0
            while written < total {
                let result = buffer.withUnsafeBytes { source in
                    pwrite(
                        writable,
                        source.baseAddress!.advanced(by: written),
                        total - written,
                        off_t((chunkStart * Self.sectorSize) + written)
                    )
                }
                if result <= 0 {
                    unlink(path)
                    throw Failure.writeFailed
                }
                written += result
            }
        }

        close(writable)
        fd = open(path, O_RDONLY)
        guard fd >= 0 else {
            unlink(path)
            throw Failure.createFailed
        }
    }

    /// A sparse file of `fileSize` bytes: nothing is written, the size alone is
    /// what `SCSICDROM.init` validates.
    init(fileSize: Int64) throws {
        let template = NSTemporaryDirectory() + "vmm-scsi-XXXXXX"
        var templateBytes = Array(template.utf8CString)
        let writable = mkstemp(&templateBytes)
        guard writable >= 0 else { throw Failure.createFailed }
        path = String(cString: templateBytes)
        fd = writable

        guard ftruncate(writable, off_t(fileSize)) == 0 else {
            unlink(path)
            throw Failure.resizeFailed
        }

        close(writable)
        fd = open(path, O_RDONLY)
        guard fd >= 0 else {
            unlink(path)
            throw Failure.createFailed
        }
    }

    deinit {
        if fd >= 0 { close(fd) }
        unlink(path)
    }

    private static func stamp(lba: UInt32, into buffer: inout [UInt8], at offset: Int) {
        buffer[offset] = UInt8((lba >> 24) & 0xFF)
        buffer[offset + 1] = UInt8((lba >> 16) & 0xFF)
        buffer[offset + 2] = UInt8((lba >> 8) & 0xFF)
        buffer[offset + 3] = UInt8(lba & 0xFF)
    }

    func stamp(atLBA lba: Int) -> UInt32 {
        var bytes = [UInt8](repeating: 0, count: 4)
        let count = pread(fd, &bytes, 4, off_t(lba * Self.sectorSize))
        guard count == 4 else { return 0xFFFF_FFFF }
        return (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16)
            | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
    }
}

// MARK: - CDB builders

private func cdb(_ opcode: UInt8, _ rest: [UInt8], length: Int) -> [UInt8] {
    var command = [UInt8](repeating: 0, count: length)
    command[0] = opcode
    for (index, byte) in rest.enumerated() where index + 1 < length {
        command[index + 1] = byte
    }
    return command
}

private func read10(lba: UInt32, blocks: UInt16) -> [UInt8] {
    [
        0x28, 0x00,
        UInt8((lba >> 24) & 0xFF), UInt8((lba >> 16) & 0xFF),
        UInt8((lba >> 8) & 0xFF), UInt8(lba & 0xFF),
        0x00,
        UInt8((blocks >> 8) & 0xFF), UInt8(blocks & 0xFF),
        0x00,
    ]
}

private func read12(lba: UInt32, blocks: UInt32) -> [UInt8] {
    [
        0xA8, 0x00,
        UInt8((lba >> 24) & 0xFF), UInt8((lba >> 16) & 0xFF),
        UInt8((lba >> 8) & 0xFF), UInt8(lba & 0xFF),
        UInt8((blocks >> 24) & 0xFF), UInt8((blocks >> 16) & 0xFF),
        UInt8((blocks >> 8) & 0xFF), UInt8(blocks & 0xFF),
        0x00,
    ]
}

private func inquiry(allocationLength: UInt8 = 36) -> [UInt8] {
    [0x12, 0x00, 0x00, 0x00, allocationLength, 0x00]
}

private func inquiryVPD(page: UInt8, allocationLength: UInt8 = 0xFF) -> [UInt8] {
    [0x12, 0x01, page, 0x00, allocationLength, 0x00]
}

/// MODE SENSE(6): the page control bits live in byte 2, the allocation length
/// in byte 4.
private func modeSense6(page: UInt8, pageControl: UInt8 = 0, allocationLength: UInt8 = 0xFF) -> [UInt8] {
    [0x1A, 0x00, (pageControl << 6) | (page & 0x3F), 0x00, allocationLength, 0x00]
}

/// MODE SENSE(10): the allocation length sits in bytes 7…8.
private func modeSense10(
    page: UInt8,
    pageControl: UInt8 = 0,
    allocationLength: UInt16 = 0xFFFF
) -> [UInt8] {
    [
        0x5A, 0x00, (pageControl << 6) | (page & 0x3F), 0x00,
        0x00, 0x00, 0x00,
        UInt8((allocationLength >> 8) & 0xFF), UInt8(allocationLength & 0xFF),
        0x00,
    ]
}

/// GET EVENT STATUS NOTIFICATION: byte 1 bit 0 = polled, byte 4 = the
/// requested notification classes.
private func getEventStatus(
    polled: Bool,
    classes: UInt8,
    allocationLength: UInt16 = 8
) -> [UInt8] {
    [
        0x4A, polled ? 0x01 : 0x00, 0x00, 0x00, classes,
        0x00, 0x00,
        UInt8((allocationLength >> 8) & 0xFF), UInt8(allocationLength & 0xFF),
        0x00,
    ]
}

private func getConfiguration(allocationLength: UInt16) -> [UInt8] {
    [
        0x46, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00,
        UInt8((allocationLength >> 8) & 0xFF), UInt8(allocationLength & 0xFF),
        0x00,
    ]
}

private func readTOC(format: UInt8, track: UInt8, allocationLength: UInt16, msf: Bool = false) -> [UInt8] {
    [
        0x43, msf ? 0x02 : 0x00, format & 0x0F, 0x00, 0x00, 0x00, track,
        UInt8((allocationLength >> 8) & 0xFF), UInt8(allocationLength & 0xFF),
        0x00,
    ]
}

private let noSense = BOTStatusInfo(senseKey: 0x00, asc: 0x00, ascq: 0x00)
private let illegalRequest = BOTStatusInfo(senseKey: 0x05, asc: 0x20, ascq: 0x00)
private let logicalBlockOutOfRange = BOTStatusInfo(senseKey: 0x05, asc: 0x21, ascq: 0x00)
private let invalidFieldInCDB = BOTStatusInfo(senseKey: 0x05, asc: 0x24, ascq: 0x00)
private let savingNotSupported = BOTStatusInfo(senseKey: 0x05, asc: 0x39, ascq: 0x00)
private let mediumError = BOTStatusInfo(senseKey: 0x03, asc: 0x11, ascq: 0x00)

// MARK: - Suite

@Suite("SCSICDROM")
struct SCSICDROMTests {
    private static let sectorSize = 2048

    /// The SCSI model borrows the descriptor, so a fixture image must outlive the
    /// test that created it; this keeps every image alive until the test ends.
    private final class ImageStore {
        var images: [TempImage] = []
    }

    private let store = ImageStore()

    private func makeROM(sectors: Int = 8) throws -> (SCSICDROM, TempImage) {
        let image = try TempImage(sectors: sectors)
        store.images.append(image)
        return (try SCSICDROM(fileDescriptor: image.fd), image)
    }

    // MARK: INQUIRY

    @Test func inquiryReportsAPeripheralDeviceTypeOfFive() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: inquiry(), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("INQUIRY must return a data-in payload, got \(result)")
            return
        }
        #expect(bytes.count == 36)
        // Peripheral device type 5, removable medium.
        #expect(bytes[0] == 0x05)
        #expect(bytes[1] == 0x80)
        #expect(bytes[2] == 0x00)
        #expect(bytes[3] == 0x02)
        #expect(bytes[4] == 0x1F)
        #expect(bytes[5] == 0x00)
        #expect(bytes[6] == 0x00)
        #expect(bytes[7] == 0x00)
        #expect(Array(bytes[8..<16]) == Array("INTERSEC".utf8))
        #expect(Array(bytes[16..<32]) == Array("VMM CDROM       ".utf8))
        #expect(Array(bytes[32..<36]) == Array("1.0 ".utf8))
        #expect(rom.pendingSense == noSense)
    }

    @Test func inquiryHonoursAShortAllocationLength() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: inquiry(allocationLength: 5), outData: [])
        #expect(result == .dataIn([0x05, 0x80, 0x00, 0x02, 0x1F]))
        #expect(rom.pendingSense == noSense)
    }

    @Test func inquiryVPDListsTheSupportedPages() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: inquiryVPD(page: 0x00), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("INQUIRY VPD page 0 must return data, got \(result)")
            return
        }
        #expect(bytes == [0x05, 0x00, 0x00, 0x03, 0x00, 0x80, 0x83])
    }

    @Test func inquiryVPDUnitSerialNumberHasAConsistentLength() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: inquiryVPD(page: 0x80), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("INQUIRY VPD page 0x80 must return data, got \(result)")
            return
        }
        #expect(bytes[0] == 0x05)
        #expect(bytes[1] == 0x80)
        #expect(Int(bytes[3]) + 4 == bytes.count)
        #expect(bytes[3] > 0)
    }

    @Test func inquiryVPDDeviceIdentificationDescribesTheVendor() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: inquiryVPD(page: 0x83), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("INQUIRY VPD page 0x83 must return data, got \(result)")
            return
        }
        #expect(bytes[0] == 0x05)
        #expect(bytes[1] == 0x83)
        // The page length must match the identifier that follows it.
        #expect(Int(bytes[3]) + 4 == bytes.count)
        // One T10 vendor identification descriptor.
        #expect(bytes[4] == 0x02)
        #expect(bytes[5] == 0x01)
        #expect(Int(bytes[7]) == bytes.count - 8)
        #expect(Array(bytes[8..<(8 + 8)]) == Array("INTERSEC".utf8))
    }

    @Test func inquiryWithAnUnsupportedVPDCodeIsRefused() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: inquiryVPD(page: 0x55), outData: [])
        #expect(result == .status(phase: invalidFieldInCDB))
    }

    // MARK: TEST UNIT READY

    @Test func testUnitReadyIsGood() throws {
        let (rom, _) = try makeROM()
        #expect(rom.execute(command: cdb(0x00, [], length: 6), outData: []) == .status(phase: noSense))
        #expect(rom.pendingSense == noSense)
    }

    // MARK: READ CAPACITY(10)

    @Test func readCapacityReportsTheLastLBA() throws {
        let (rom, _) = try makeROM(sectors: 1024)
        let result = rom.execute(command: cdb(0x25, [], length: 10), outData: [])
        #expect(result == .dataIn([0x00, 0x00, 0x03, 0xFF, 0x00, 0x00, 0x08, 0x00]))
        #expect(rom.pendingSense == noSense)
    }

    @Test func readCapacityOfASingleSectorImage() throws {
        let (rom, _) = try makeROM(sectors: 1)
        let result = rom.execute(command: cdb(0x25, [], length: 10), outData: [])
        #expect(result == .dataIn([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x08, 0x00]))
    }

    // MARK: MODE SENSE

    @Test func modeSense6ReportsTheCDROMPage() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: modeSense6(page: 0x2A), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("MODE SENSE(6) must return data, got \(result)")
            return
        }
        // Four header bytes plus a 30-byte page 2Ah, no block descriptor.
        #expect(bytes.count == 34)
        #expect(Int(bytes[0]) + 1 == bytes.count)
        #expect(bytes[1] == 0x00)
        #expect(bytes[2] == 0x00)
        #expect(bytes[3] == 0x00)
        #expect(Array(bytes[4..<8]) == [0x2A, 0x1C, 0x00, 0x00])
        #expect(rom.pendingSense == noSense)
    }

    @Test func modeSense6HonoursTheAllocationLength() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: modeSense6(page: 0x2A, allocationLength: 8), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("MODE SENSE(6) must return data, got \(result)")
            return
        }
        #expect(bytes.count == 8)
        // The mode data length field still reports the full response.
        #expect(bytes[0] == 33)
    }

    @Test func modeSense10ReportsTheCDROMPage() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: modeSense10(page: 0x2A), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("MODE SENSE(10) must return data, got \(result)")
            return
        }
        // Eight header bytes plus the same 30-byte page 2Ah.
        #expect(bytes.count == 38)
        #expect(Array(bytes[0..<2]) == [0x00, 0x24])
        #expect(bytes[2] == 0x00)
        #expect(bytes[3] == 0x00)
        #expect(Array(bytes[4..<8]) == [0x00, 0x00, 0x00, 0x00])
        #expect(Array(bytes[8..<12]) == [0x2A, 0x1C, 0x00, 0x00])
    }

    @Test func modeSense10HonoursTheAllocationLength() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: modeSense10(page: 0x2A, allocationLength: 12), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("MODE SENSE(10) must return data, got \(result)")
            return
        }
        #expect(bytes.count == 12)
        #expect(Array(bytes[0..<2]) == [0x00, 0x24])
        #expect(Array(bytes[8..<12]) == [0x2A, 0x1C, 0x00, 0x00])
    }

    @Test func modeSenseWithAnotherPageIsRefused() throws {
        let (rom, _) = try makeROM()
        #expect(rom.execute(command: modeSense6(page: 0x0B), outData: []) == .status(phase: invalidFieldInCDB))
        #expect(rom.execute(command: modeSense10(page: 0x0B), outData: []) == .status(phase: invalidFieldInCDB))
        #expect(rom.pendingSense == invalidFieldInCDB)
    }

    /// Page control 2 (default values) answers the same page as the current
    /// values: nothing distinguishes them on this drive.
    @Test func modeSenseWithDefaultValuesReportsTheCurrentPage() throws {
        let (rom, _) = try makeROM()
        let current = rom.execute(command: modeSense6(page: 0x2A), outData: [])
        let defaults = rom.execute(command: modeSense6(page: 0x2A, pageControl: 2), outData: [])
        #expect(defaults == current)
        let current10 = rom.execute(command: modeSense10(page: 0x2A), outData: [])
        let defaults10 = rom.execute(command: modeSense10(page: 0x2A, pageControl: 2), outData: [])
        #expect(defaults10 == current10)
    }

    /// Page control 1 (changeable values) answers a same-sized mask whose values
    /// are all zero: no capability bit can be changed.
    @Test func modeSenseWithChangeableValuesReturnsAZeroMask() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: modeSense6(page: 0x2A, pageControl: 1), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("MODE SENSE(6) with PC=1 must return data, got \(result)")
            return
        }
        #expect(bytes.count == 34)
        #expect(bytes[0] == 33)
        #expect(Array(bytes[4..<34]) == [UInt8](repeating: 0, count: 30))
        #expect(rom.pendingSense == noSense)
    }

    @Test func modeSense10WithChangeableValuesReturnsAZeroMask() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: modeSense10(page: 0x2A, pageControl: 1), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("MODE SENSE(10) with PC=1 must return data, got \(result)")
            return
        }
        #expect(bytes.count == 38)
        #expect(Array(bytes[0..<2]) == [0x00, 0x24])
        #expect(Array(bytes[8..<38]) == [UInt8](repeating: 0, count: 30))
        #expect(rom.pendingSense == noSense)
    }

    @Test func modeSenseWithSavedValuesIsRefused() throws {
        let (rom, _) = try makeROM()
        #expect(
            rom.execute(command: modeSense6(page: 0x2A, pageControl: 3), outData: [])
                == .status(phase: savingNotSupported)
        )
        #expect(
            rom.execute(command: modeSense10(page: 0x2A, pageControl: 3), outData: [])
                == .status(phase: savingNotSupported)
        )
        #expect(rom.pendingSense == savingNotSupported)
    }

    // MARK: GET CONFIGURATION

    @Test func getConfigurationReportsTheCDROMProfile() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: getConfiguration(allocationLength: 0xFFFF), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("GET CONFIGURATION must return data, got \(result)")
            return
        }
        #expect(bytes.count == 16)
        // Data length counts every byte after the four length bytes.
        #expect(Array(bytes[0..<4]) == [0x00, 0x00, 0x00, 0x0C])
        // Eight-byte header: reserved word, then the current profile.
        #expect(Array(bytes[4..<6]) == [0x00, 0x00])
        #expect(Array(bytes[6..<8]) == [0x00, 0x08])
        // Feature 0000h (profile list), version 1, current, four-byte payload.
        #expect(Array(bytes[8..<10]) == [0x00, 0x00])
        #expect(bytes[10] == 0x03)
        #expect(bytes[11] == 0x04)
        // Its single profile descriptor: profile number 0008h, then a byte
        // whose bit 0 is CurrentP, then a reserved byte.
        #expect(Array(bytes[12..<16]) == [0x00, 0x08, 0x01, 0x00])
    }

    @Test func getConfigurationHonoursTheAllocationLength() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: getConfiguration(allocationLength: 8), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("GET CONFIGURATION must return data, got \(result)")
            return
        }
        #expect(bytes.count == 8)
        // The data length still reports the whole response.
        #expect(Array(bytes[0..<4]) == [0x00, 0x00, 0x00, 0x0C])
        #expect(Array(bytes[4..<8]) == [0x00, 0x00, 0x00, 0x08])
    }

    // MARK: READ TOC

    @Test func readTOCFormatZeroDescribesOneTrack() throws {
        let (rom, _) = try makeROM(sectors: 100)
        let result = rom.execute(command: readTOC(format: 0, track: 1, allocationLength: 0xFFFF), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("READ TOC must return data, got \(result)")
            return
        }
        #expect(bytes.count == 12)
        #expect(Array(bytes[0..<2]) == [0x00, 0x0A])
        #expect(bytes[2] == 1)
        #expect(bytes[3] == 1)
        // One data-track descriptor starting at LBA 0.
        #expect(bytes[4] == 0x00)
        #expect(bytes[5] == 0x14)
        #expect(bytes[6] == 0x01)
        #expect(bytes[7] == 0x00)
        #expect(Array(bytes[8..<12]) == [0x00, 0x00, 0x00, 0x00])
        #expect(rom.pendingSense == noSense)
    }

    @Test func readTOCFormatZeroCanUseMSFAddresses() throws {
        let (rom, _) = try makeROM(sectors: 100)
        let result = rom.execute(command: readTOC(format: 0, track: 1, allocationLength: 0xFFFF, msf: true), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("READ TOC with MSF must return data, got \(result)")
            return
        }
        // LBA 0 addresses as 00:02:00 (a reserved byte, then minute/second/frame).
        #expect(Array(bytes[9..<12]) == [0x00, 0x02, 0x00])
    }

    @Test func readTOCHonoursTheAllocationLength() throws {
        let (rom, _) = try makeROM(sectors: 100)
        let result = rom.execute(command: readTOC(format: 0, track: 1, allocationLength: 8), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("READ TOC must return data, got \(result)")
            return
        }
        #expect(bytes.count == 8)
        #expect(Array(bytes[0..<2]) == [0x00, 0x0A])
    }

    @Test func readTOCLeadOutStartsWithTheCapacity() throws {
        let (rom, _) = try makeROM(sectors: 100)
        let result = rom.execute(command: readTOC(format: 0, track: 0xAA, allocationLength: 0xFFFF), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("READ TOC lead-out must return data, got \(result)")
            return
        }
        #expect(bytes.count == 12)
        #expect(Array(bytes[0..<2]) == [0x00, 0x0A])
        #expect(bytes[6] == 0xAA)
        #expect(Array(bytes[8..<12]) == [0x00, 0x00, 0x00, 0x64])
    }

    @Test func readTOCWithAnUnsupportedFormatIsRefused() throws {
        let (rom, _) = try makeROM()
        #expect(rom.execute(command: readTOC(format: 1, track: 1, allocationLength: 0xFFFF), outData: []) == .status(phase: invalidFieldInCDB))
        #expect(rom.execute(command: readTOC(format: 2, track: 1, allocationLength: 0xFFFF), outData: []) == .status(phase: invalidFieldInCDB))
    }

    // MARK: GET EVENT STATUS NOTIFICATION

    @Test func getEventStatusReportsMediaPresent() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: getEventStatus(polled: true, classes: 0x10), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("GESN must return data, got \(result)")
            return
        }
        // 00 06: eight-byte response, six bytes after the length. Byte 2 = NEA
        // (0) plus the media class 4; byte 3 = supported class bit 4; byte 4 =
        // the event code "no change"; byte 5 = media present (bit 1).
        #expect(bytes == [0x00, 0x06, 0x04, 0x10, 0x00, 0x02, 0x00, 0x00])
        #expect(rom.pendingSense == noSense)
    }

    @Test func getEventStatusHonoursTheAllocationLength() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(
            command: getEventStatus(polled: true, classes: 0x10, allocationLength: 4),
            outData: []
        )
        #expect(result == .dataIn([0x00, 0x06, 0x04, 0x10]))
    }

    /// A non-polled request waits for an event, which this drive never reports,
    /// so it is refused.
    @Test func getEventStatusWithoutPolledIsRefused() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: getEventStatus(polled: false, classes: 0x10), outData: [])
        #expect(result == .status(phase: invalidFieldInCDB))
        #expect(rom.pendingSense == invalidFieldInCDB)
    }

    /// A request that does not include the media class (bit 4) answers "no
    /// event available" instead of a media response.
    @Test func getEventStatusWithoutTheMediaClassReportsNoEvent() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: getEventStatus(polled: true, classes: 0x02), outData: [])
        #expect(result == .dataIn([0x00, 0x02, 0x80, 0x10]))
    }

    // MARK: READ(10) / READ(12)

    @Test func read10ReturnsSeveralSectors() throws {
        let (rom, image) = try makeROM(sectors: 32)
        let result = rom.execute(command: read10(lba: 2, blocks: 3), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("READ(10) must return data, got \(result)")
            return
        }
        #expect(bytes.count == 3 * Self.sectorSize)
        #expect(Array(bytes[0..<4]) == [0x00, 0x00, 0x00, 0x02])
        #expect(Array(bytes[Self.sectorSize..<(Self.sectorSize + 4)]) == [0x00, 0x00, 0x00, 0x03])
        #expect(Array(bytes[(2 * Self.sectorSize)..<(2 * Self.sectorSize + 4)]) == [0x00, 0x00, 0x00, 0x04])
        #expect(image.stamp(atLBA: 2) == 2)
        #expect(rom.pendingSense == noSense)
    }

    @Test func read10ReturnsTheFinalSector() throws {
        let (rom, _) = try makeROM(sectors: 16)
        let result = rom.execute(command: read10(lba: 15, blocks: 1), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("READ(10) must return data, got \(result)")
            return
        }
        #expect(bytes.count == Self.sectorSize)
        #expect(Array(bytes[0..<4]) == [0x00, 0x00, 0x00, 0x0F])
    }

    @Test func read10BeyondTheImageIsIllegalRequest21() throws {
        let (rom, _) = try makeROM(sectors: 16)
        let result = rom.execute(command: read10(lba: 16, blocks: 1), outData: [])
        #expect(result == .status(phase: logicalBlockOutOfRange))
        #expect(rom.pendingSense == logicalBlockOutOfRange)
    }

    @Test func read10PartlyBeyondTheImageIsIllegalRequest21() throws {
        let (rom, _) = try makeROM(sectors: 16)
        let result = rom.execute(command: read10(lba: 15, blocks: 2), outData: [])
        #expect(result == .status(phase: logicalBlockOutOfRange))
    }

    @Test func read10WithZeroBlocksIsGoodAndEmpty() throws {
        let (rom, _) = try makeROM(sectors: 16)
        // A zero-length READ has no data phase at all: GOOD with no payload.
        #expect(rom.execute(command: read10(lba: 0, blocks: 0), outData: []) == .status(phase: noSense))
        #expect(rom.pendingSense == noSense)
    }

    @Test func read12WithZeroBlocksIsGoodAndEmpty() throws {
        let (rom, _) = try makeROM(sectors: 16)
        #expect(rom.execute(command: read12(lba: 4, blocks: 0), outData: []) == .status(phase: noSense))
        #expect(rom.pendingSense == noSense)
    }

    /// One command may transfer at most 8192 sectors (16 MiB).
    @Test func read10AboveTheTransferLimitIsInvalidField() throws {
        let (rom, _) = try makeROM(sectors: 16)
        let result = rom.execute(command: read10(lba: 0, blocks: 8_193), outData: [])
        #expect(result == .status(phase: invalidFieldInCDB))
        #expect(rom.pendingSense == invalidFieldInCDB)
    }

    @Test func read12AboveTheTransferLimitIsInvalidField() throws {
        let (rom, _) = try makeROM(sectors: 16)
        let result = rom.execute(command: read12(lba: 0, blocks: 8_193), outData: [])
        #expect(result == .status(phase: invalidFieldInCDB))
        #expect(rom.pendingSense == invalidFieldInCDB)
    }

    /// A huge transfer length must be rejected before anything is allocated.
    @Test func read12WithAnEnormousTransferLengthIsRefused() throws {
        let (rom, _) = try makeROM(sectors: 16)
        let result = rom.execute(command: read12(lba: 0, blocks: 0xFFFF_FFFF), outData: [])
        #expect(result == .status(phase: invalidFieldInCDB))
    }

    @Test func readOfTheMaximumTransferLengthIsAllowed() throws {
        let image = try TempImage(fileSize: Int64(8_192 * Self.sectorSize))
        store.images.append(image)
        let rom = try SCSICDROM(fileDescriptor: image.fd)
        let result = rom.execute(command: read12(lba: 0, blocks: 8_192), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("READ(12) of 8192 sectors must return data, got \(result)")
            return
        }
        #expect(bytes.count == 8_192 * Self.sectorSize)
        #expect(rom.pendingSense == noSense)
    }

    /// A backing store that shrank after init is a medium error, not a
    /// request that points outside the image.
    @Test func readOfATruncatedImageIsMediumError() throws {
        let (rom, image) = try makeROM(sectors: 16)
        try #require(truncate(image.path, off_t(Self.sectorSize)) == 0)
        let result = rom.execute(command: read10(lba: 8, blocks: 1), outData: [])
        #expect(result == .status(phase: mediumError))
        #expect(rom.pendingSense == mediumError)
    }

    /// The same distinction for a read that starts inside the medium but runs
    /// past the shortened file.
    @Test func readPartlyInsideATruncatedImageIsMediumError() throws {
        let (rom, image) = try makeROM(sectors: 16)
        try #require(truncate(image.path, off_t(Self.sectorSize * 3 + 100)) == 0)
        let result = rom.execute(command: read10(lba: 2, blocks: 2), outData: [])
        #expect(result == .status(phase: mediumError))
        #expect(rom.pendingSense == mediumError)
    }

    @Test func read12MatchesRead10() throws {
        let (rom, _) = try makeROM(sectors: 32)
        let result = rom.execute(command: read12(lba: 4, blocks: 2), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("READ(12) must return data, got \(result)")
            return
        }
        #expect(bytes.count == 2 * Self.sectorSize)
        #expect(Array(bytes[0..<4]) == [0x00, 0x00, 0x00, 0x04])
        #expect(Array(bytes[Self.sectorSize..<(Self.sectorSize + 4)]) == [0x00, 0x00, 0x00, 0x05])
    }

    @Test func read12BeyondTheImageIsIllegalRequest21() throws {
        let (rom, _) = try makeROM(sectors: 16)
        #expect(rom.execute(command: read12(lba: 16, blocks: 1), outData: []) == .status(phase: logicalBlockOutOfRange))
    }

    // MARK: PREVENT ALLOW / START STOP

    @Test func preventAllowAndStartStopAreAccepted() throws {
        let (rom, _) = try makeROM()
        #expect(rom.execute(command: cdb(0x1E, [0x00, 0x00, 0x00, 0x00], length: 6), outData: []) == .status(phase: noSense))
        #expect(rom.execute(command: cdb(0x1B, [0x00, 0x00, 0x00, 0x00], length: 6), outData: []) == .status(phase: noSense))
        // Spun down or not, the medium stays ready.
        #expect(rom.execute(command: cdb(0x00, [], length: 6), outData: []) == .status(phase: noSense))
    }

    // MARK: REQUEST SENSE

    @Test func requestSenseReportsNoSenseInitially() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: cdb(0x03, [0x00, 0x00, 0x00, 0x12, 0x00], length: 6), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("REQUEST SENSE must return data, got \(result)")
            return
        }
        #expect(bytes.count == 18)
        #expect(bytes[0] == 0x70)
        #expect(bytes[2] == 0x00)
        #expect(bytes[7] == 0x0A)
        #expect(bytes[12] == 0x00)
        #expect(bytes[13] == 0x00)
        #expect(Array(bytes[14..<18]) == [0x00, 0x00, 0x00, 0x00])
    }

    @Test func requestSenseReturnsTheLastFailure() throws {
        let (rom, _) = try makeROM(sectors: 16)
        _ = rom.execute(command: read10(lba: 99, blocks: 1), outData: [])
        let result = rom.execute(command: cdb(0x03, [0x00, 0x00, 0x00, 0x12, 0x00], length: 6), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("REQUEST SENSE must return data, got \(result)")
            return
        }
        #expect(bytes[2] == 0x05)
        #expect(bytes[12] == 0x21)
        #expect(bytes[13] == 0x00)
    }

    @Test func aGoodCommandClearsTheSense() throws {
        let (rom, _) = try makeROM(sectors: 16)
        _ = rom.execute(command: read10(lba: 99, blocks: 1), outData: [])
        #expect(rom.pendingSense == logicalBlockOutOfRange)
        _ = rom.execute(command: cdb(0x00, [], length: 6), outData: [])
        #expect(rom.pendingSense == noSense)
    }

    // MARK: Unknown opcode

    @Test func unknownOpcodeIsIllegalRequest20() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: cdb(0xFF, [], length: 10), outData: [])
        #expect(result == .status(phase: illegalRequest))
        #expect(rom.pendingSense == illegalRequest)
    }

    // MARK: init validation

    @Test func initRejectsAFileThatIsNotAMultipleOf2048() throws {
        let image = try TempImage(fileSize: 2048 * 4 + 512)
        #expect(throws: (any Error).self) { _ = try SCSICDROM(fileDescriptor: image.fd) }
    }

    @Test func initRejectsAFileLargerThanTwoTiB() throws {
        let image = try TempImage(fileSize: 2_199_023_255_552 + 2048)
        #expect(throws: (any Error).self) { _ = try SCSICDROM(fileDescriptor: image.fd) }
    }

    @Test func initRejectsAnEmptyFile() throws {
        let image = try TempImage(fileSize: 0)
        #expect(throws: SCSICDROM.StartError.emptyImage) {
            _ = try SCSICDROM(fileDescriptor: image.fd)
        }
    }

    @Test func formatUnitDataIsEmpty() throws {
        let (rom, _) = try makeROM()
        #expect(rom.formatUnitData() == [])
    }
}
