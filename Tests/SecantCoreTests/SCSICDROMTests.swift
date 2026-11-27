import Foundation
import Testing

@testable import SecantCore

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

private func getConfiguration(
    reportType: UInt8 = 0,
    startFeature: UInt16 = 0,
    allocationLength: UInt16
) -> [UInt8] {
    [
        0x46, reportType & 0x03,
        UInt8((startFeature >> 8) & 0xFF), UInt8(startFeature & 0xFF),
        0x00, 0x00, 0x00,
        UInt8((allocationLength >> 8) & 0xFF), UInt8(allocationLength & 0xFF),
        0x00,
    ]
}

/// READ DISC INFORMATION: byte 1 holds the data type, bytes 7...8 the
/// allocation length (34 bytes of payload).
private func readDiscInformation(dataType: UInt8 = 0, allocationLength: UInt16 = 0x0024) -> [UInt8] {
    [
        0x51, dataType & 0x07, 0x00, 0x00, 0x00, 0x00, 0x00,
        UInt8((allocationLength >> 8) & 0xFF), UInt8(allocationLength & 0xFF),
        0x00,
    ]
}

/// READ TRACK INFORMATION: byte 1 holds the address type in bits 1:0, bytes
/// 2...5 the track number or LBA, bytes 7...8 the allocation length (36 bytes
/// of payload).
private func readTrackInformation(
    addressType: UInt8,
    address: UInt32,
    allocationLength: UInt16 = 0x0024
) -> [UInt8] {
    [
        0x52, addressType & 0x03,
        UInt8((address >> 24) & 0xFF), UInt8((address >> 16) & 0xFF),
        UInt8((address >> 8) & 0xFF), UInt8(address & 0xFF),
        0x00,
        UInt8((allocationLength >> 8) & 0xFF), UInt8(allocationLength & 0xFF),
        0x00,
    ]
}

private func requestSense(allocationLength: UInt8) -> [UInt8] {
    [0x03, 0x00, 0x00, 0x00, allocationLength, 0x00]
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

    /// SPC-3 §6.4.1: with EVPD = 0 the page code must be zero.
    @Test func inquiryWithAPageCodeButWithoutEVPDIsRefused() throws {
        let (rom, _) = try makeROM()
        let command: [UInt8] = [0x12, 0x00, 0x55, 0x00, 0x24, 0x00]
        #expect(rom.execute(command: command, outData: []) == .status(phase: invalidFieldInCDB))
        #expect(rom.pendingSense == invalidFieldInCDB)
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

    /// Page 3Fh ("return all pages") answers the only page the drive has.
    @Test func modeSensePage3FReturnsTheCDROMPage() throws {
        let (rom, _) = try makeROM()
        let all6 = rom.execute(command: modeSense6(page: 0x3F), outData: [])
        let page6 = rom.execute(command: modeSense6(page: 0x2A), outData: [])
        #expect(all6 == page6)
        let all10 = rom.execute(command: modeSense10(page: 0x3F), outData: [])
        let page10 = rom.execute(command: modeSense10(page: 0x2A), outData: [])
        #expect(all10 == page10)
        #expect(rom.pendingSense == noSense)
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

    /// The 8-byte header plus the four features the design pins, in order.
    ///
    /// Each feature descriptor is: feature code (u16 BE), then a byte whose
    /// bits 5:2 are the version and bits 1:0 are Persistent and Current
    /// (MMC-6 Table 96), then the additional length and its payload.
    private static let expectedFeatures: [[UInt8]] = [
        [0x00, 0x00, 0x03, 0x04, 0x00, 0x08, 0x01, 0x00],
        [0x00, 0x01, 0x0B, 0x08, 0x00, 0x00, 0x00, 0x08, 0x01, 0x00, 0x00, 0x00],
        [0x00, 0x03, 0x03, 0x04, 0x29, 0x00, 0x00, 0x00],
        [0x00, 0x10, 0x01, 0x08, 0x00, 0x00, 0x08, 0x00, 0x00, 0x01, 0x00, 0x00],
    ]

    @Test func getConfigurationReportsTheProfileListAndTheThreeFeatures() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: getConfiguration(allocationLength: 0xFFFF), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("GET CONFIGURATION must return data, got \(result)")
            return
        }
        var expected: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x08]
        for feature in Self.expectedFeatures {
            expected.append(contentsOf: feature)
        }
        // The data length counts everything after the four length bytes.
        expected[3] = UInt8(expected.count - 4)
        #expect(bytes == expected)
        #expect(bytes.count == 8 + 8 + 12 + 8 + 12)
        // The current profile in the header is CD-ROM (0008h).
        #expect(Array(bytes[6..<8]) == [0x00, 0x08])
        #expect(rom.pendingSense == noSense)
    }

    @Test func getConfigurationFeatureZeroIsTheProfileList() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: getConfiguration(allocationLength: 0xFFFF), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("GET CONFIGURATION must return data, got \(result)")
            return
        }
        // Feature 0000h: version 0 in bits 7:2, persistent (bit 1) and current
        // (bit 0), then a four-byte payload holding the profile descriptor.
        #expect(Array(bytes[8..<16]) == [0x00, 0x00, 0x03, 0x04, 0x00, 0x08, 0x01, 0x00])
    }

    @Test func getConfigurationReportTypeZeroStartsAtTheFeatureNumber() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(
            command: getConfiguration(reportType: 0, startFeature: 0x0003, allocationLength: 0xFFFF),
            outData: []
        )
        guard case .dataIn(let bytes) = result else {
            Issue.record("GET CONFIGURATION must return data, got \(result)")
            return
        }
        #expect(Array(bytes[8...]) == Self.expectedFeatures[2] + Self.expectedFeatures[3])
        // 8-byte header plus the 20 bytes of the two features, less the four
        // length bytes.
        #expect(Array(bytes[0..<4]) == [0x00, 0x00, 0x00, 0x18])
    }

    @Test func getConfigurationReportTypeOneSkipsNothingBecauseAllIsCurrent() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(
            command: getConfiguration(reportType: 1, startFeature: 0x0000, allocationLength: 0xFFFF),
            outData: []
        )
        guard case .dataIn(let bytes) = result else {
            Issue.record("GET CONFIGURATION must return data, got \(result)")
            return
        }
        // Same payload as RT=0: every feature here is current.
        #expect(bytes.count == 8 + 8 + 12 + 8 + 12)
    }

    @Test func getConfigurationReportTypeOneAlsoHonoursTheFeatureNumber() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(
            command: getConfiguration(reportType: 1, startFeature: 0x0010, allocationLength: 0xFFFF),
            outData: []
        )
        guard case .dataIn(let bytes) = result else {
            Issue.record("GET CONFIGURATION must return data, got \(result)")
            return
        }
        #expect(Array(bytes[8...]) == Self.expectedFeatures[3])
    }

    @Test func getConfigurationReportTypeTwoReturnsOnlyTheNamedFeature() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(
            command: getConfiguration(reportType: 2, startFeature: 0x0010, allocationLength: 0xFFFF),
            outData: []
        )
        #expect(result == .dataIn([0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00, 0x08]
            + Self.expectedFeatures[3]))
        #expect(rom.pendingSense == noSense)
    }

    @Test func getConfigurationReportTypeTwoForAnUnknownFeatureReturnsOnlyTheHeader() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(
            command: getConfiguration(reportType: 2, startFeature: 0x0099, allocationLength: 0xFFFF),
            outData: []
        )
        #expect(result == .dataIn([0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x08]))
        #expect(rom.pendingSense == noSense)
    }

    /// RT = 01b starts at the feature number as well, so a number above every
    /// feature leaves only the eight-byte header.
    @Test func getConfigurationReportTypeOneAboveTheLastFeatureReturnsOnlyTheHeader() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(
            command: getConfiguration(reportType: 1, startFeature: 0x00FF, allocationLength: 0xFFFF),
            outData: []
        )
        #expect(result == .dataIn([0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x08]))
    }

    @Test func getConfigurationWithTheReservedReportTypeIsRefused() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(
            command: getConfiguration(reportType: 3, startFeature: 0, allocationLength: 0xFFFF),
            outData: []
        )
        #expect(result == .status(phase: invalidFieldInCDB))
        #expect(rom.pendingSense == invalidFieldInCDB)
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
        #expect(Array(bytes[0..<4]) == [0x00, 0x00, 0x00, 0x2C])
        #expect(Array(bytes[4..<8]) == [0x00, 0x00, 0x00, 0x08])
    }

    // MARK: READ TOC

    @Test func readTOCFormatZeroDescribesTheTrackAndTheLeadOut() throws {
        let (rom, _) = try makeROM(sectors: 100)
        let result = rom.execute(command: readTOC(format: 0, track: 1, allocationLength: 0xFFFF), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("READ TOC must return data, got \(result)")
            return
        }
        // Data length 0x0012, first/last track 1, then two descriptors.
        #expect(bytes == [
            0x00, 0x12, 0x01, 0x01,
            0x00, 0x14, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x14, 0xAA, 0x00, 0x00, 0x00, 0x00, 0x64,
        ])
        #expect(rom.pendingSense == noSense)
    }

    /// Track 0 asks for the whole table, exactly like track 1 on a one-track
    /// disc.
    @Test func readTOCFormatZeroWithTrackZeroMatchesTrackOne() throws {
        let (rom, _) = try makeROM(sectors: 100)
        let whole = rom.execute(command: readTOC(format: 0, track: 0, allocationLength: 0xFFFF), outData: [])
        let first = rom.execute(command: readTOC(format: 0, track: 1, allocationLength: 0xFFFF), outData: [])
        #expect(whole == first)
    }

    @Test func readTOCFormatZeroCanUseMSFAddresses() throws {
        let (rom, _) = try makeROM(sectors: 100)
        let result = rom.execute(command: readTOC(format: 0, track: 1, allocationLength: 0xFFFF, msf: true), outData: [])
        guard case .dataIn(let bytes) = result, bytes.count == 20 else {
            Issue.record("READ TOC with MSF must return a 20-byte payload, got \(result)")
            return
        }
        // LBA 0 addresses as 00:02:00 (a reserved byte, then minute/second/frame
        // as binary values, not BCD).
        #expect(Array(bytes[8..<12]) == [0x00, 0x00, 0x02, 0x00])
        // The lead-out is LBA 100, i.e. frame 250 of the MSF timeline: 00:03:25.
        #expect(Array(bytes[16..<20]) == [0x00, 0x00, 0x03, 0x19])
    }

    /// Above 100 minutes the minute field is still binary (0x50 = 80 minutes).
    @Test func readTOCMSFMinutesStayBinary() throws {
        let (rom, _) = try makeROM(sectors: 80 * 60 * 75)
        let result = rom.execute(
            command: readTOC(format: 0, track: 0xAA, allocationLength: 0xFFFF, msf: true),
            outData: []
        )
        guard case .dataIn(let bytes) = result, bytes.count == 12 else {
            Issue.record("READ TOC lead-out must return a 12-byte payload, got \(result)")
            return
        }
        #expect(Array(bytes[8..<12]) == [0x00, 0x50, 0x02, 0x00])
    }

    @Test func readTOCHonoursTheAllocationLength() throws {
        let (rom, _) = try makeROM(sectors: 100)
        let result = rom.execute(command: readTOC(format: 0, track: 1, allocationLength: 8), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("READ TOC must return data, got \(result)")
            return
        }
        #expect(bytes.count == 8)
        // The data length still reports the full response.
        #expect(Array(bytes[0..<2]) == [0x00, 0x12])
    }

    @Test func readTOCLeadOutStartsWithTheCapacity() throws {
        let (rom, _) = try makeROM(sectors: 100)
        let result = rom.execute(command: readTOC(format: 0, track: 0xAA, allocationLength: 0xFFFF), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("READ TOC lead-out must return data, got \(result)")
            return
        }
        // Only the lead-out descriptor, so the data length covers 2 + 8 bytes.
        #expect(bytes == [
            0x00, 0x0A, 0x01, 0x01,
            0x00, 0x14, 0xAA, 0x00, 0x00, 0x00, 0x00, 0x64,
        ])
    }

    /// Format 1 (multi-session information, MMC-6 §6.3.3): a four-byte header
    /// (data length, reserved, first session) and one eight-byte session
    /// descriptor. This medium is one complete session starting at LBA 0.
    @Test func readTOCFormatOneDescribesTheSingleSession() throws {
        let (rom, _) = try makeROM(sectors: 100)
        let result = rom.execute(command: readTOC(format: 1, track: 0, allocationLength: 0xFFFF), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("READ TOC format 1 must return data, got \(result)")
            return
        }
        #expect(bytes == [
            0x00, 0x0A, 0x01, 0x01,
            0x00, 0x14, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00,
        ])
        #expect(rom.pendingSense == noSense)
    }

    /// The session start address follows the MSF bit: LBA 0 is 00:02:00.
    @Test func readTOCFormatOneCanUseMSFAddresses() throws {
        let (rom, _) = try makeROM(sectors: 100)
        let result = rom.execute(
            command: readTOC(format: 1, track: 0, allocationLength: 0xFFFF, msf: true),
            outData: []
        )
        guard case .dataIn(let bytes) = result, bytes.count == 12 else {
            Issue.record("READ TOC format 1 with MSF must return 12 bytes, got \(result)")
            return
        }
        #expect(Array(bytes[8..<12]) == [0x00, 0x00, 0x02, 0x00])
    }

    /// A short allocation length truncates the payload but not the length
    /// field, which still reports the whole 0x000A response.
    @Test func readTOCFormatOneHonoursTheAllocationLength() throws {
        let (rom, _) = try makeROM(sectors: 100)
        let result = rom.execute(command: readTOC(format: 1, track: 0, allocationLength: 8), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("READ TOC format 1 must return data, got \(result)")
            return
        }
        #expect(bytes.count == 8)
        #expect(Array(bytes[0..<2]) == [0x00, 0x0A])
        #expect(Array(bytes[2..<4]) == [0x01, 0x01])
        #expect(Array(bytes[4..<8]) == [0x00, 0x14, 0x01, 0x00])
    }

    @Test func readTOCWithAnUnsupportedFormatIsRefused() throws {
        let (rom, _) = try makeROM()
        #expect(rom.execute(command: readTOC(format: 2, track: 1, allocationLength: 0xFFFF), outData: []) == .status(phase: invalidFieldInCDB))
        #expect(rom.execute(command: readTOC(format: 3, track: 1, allocationLength: 0xFFFF), outData: []) == .status(phase: invalidFieldInCDB))
        #expect(rom.pendingSense == invalidFieldInCDB)
    }

    /// A track number that does not exist is an invalid field of the CDB.
    @Test func readTOCForATrackAboveTheLastTrackIsRefused() throws {
        let (rom, _) = try makeROM()
        #expect(
            rom.execute(command: readTOC(format: 0, track: 2, allocationLength: 0xFFFF), outData: [])
                == .status(phase: invalidFieldInCDB)
        )
        #expect(
            rom.execute(command: readTOC(format: 0, track: 0xA9, allocationLength: 0xFFFF), outData: [])
                == .status(phase: invalidFieldInCDB)
        )
    }

    // MARK: READ DISC INFORMATION / READ TRACK INFORMATION / SET CD SPEED

    @Test func readDiscInformationDescribesOneCompleteSession() throws {
        let (rom, _) = try makeROM(sectors: 100)
        let result = rom.execute(command: readDiscInformation(), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("READ DISC INFORMATION must return data, got \(result)")
            return
        }
        #expect(bytes.count == 34)
        // Data length 0x0020 counts the 32 bytes that follow.
        #expect(Array(bytes[0..<2]) == [0x00, 0x20])
        // Disc status 10b (complete), last session state 11b (complete) and
        // Erasable clear in byte 2, data type 000b.
        #expect(bytes[2] == 0x0E)
        // First track 1, one session, tracks 1...1 in the last session.
        #expect(bytes[3] == 0x01)
        #expect(bytes[4] == 0x01)
        #expect(bytes[5] == 0x01)
        #expect(bytes[6] == 0x01)
        // DID_V, DBC_V, URU and DAC_V clear, disc type 00h.
        #expect(bytes[7] == 0x00)
        #expect(bytes[8] == 0x00)
        // Disc identification and last session lead-in stay zero.
        #expect(Array(bytes[9..<17]) == [UInt8](repeating: 0, count: 8))
        // Last possible lead-out start = FFFFFFFFh (unknown), bytes 20...23.
        #expect(Array(bytes[20..<24]) == [0xFF, 0xFF, 0xFF, 0xFF])
        // Everything else, including bar code and application code, is zero.
        #expect(Array(bytes[17..<20]) == [0x00, 0x00, 0x00])
        #expect(Array(bytes[24..<34]) == [UInt8](repeating: 0, count: 10))
        #expect(rom.pendingSense == noSense)
    }

    @Test func readDiscInformationWithANonZeroDataTypeIsRefused() throws {
        let (rom, _) = try makeROM()
        let result = rom.execute(command: readDiscInformation(dataType: 1), outData: [])
        #expect(result == .status(phase: invalidFieldInCDB))
        #expect(rom.pendingSense == invalidFieldInCDB)
    }

    @Test func readTrackInformationDescribesTrackOneByTrackNumber() throws {
        let (rom, _) = try makeROM(sectors: 100)
        let result = rom.execute(
            command: readTrackInformation(addressType: 0x01, address: 1),
            outData: []
        )
        guard case .dataIn(let bytes) = result else {
            Issue.record("READ TRACK INFORMATION must return data, got \(result)")
            return
        }
        #expect(bytes.count == 36)
        #expect(Array(bytes[0..<2]) == [0x00, 0x22])
        // Track 1 in session 1, track mode 4 (data, uninterrupted), data mode 1.
        #expect(bytes[2] == 0x01)
        #expect(bytes[3] == 0x01)
        #expect(bytes[5] == 0x04)
        #expect(bytes[6] == 0x01)
        // Track start 0, track size = the sector count.
        #expect(Array(bytes[8..<12]) == [0x00, 0x00, 0x00, 0x00])
        #expect(Array(bytes[24..<28]) == [0x00, 0x00, 0x00, 0x64])
        #expect(rom.pendingSense == noSense)
    }

    @Test func readTrackInformationAcceptsAnLBAInsideTheDisc() throws {
        let (rom, _) = try makeROM(sectors: 100)
        let result = rom.execute(
            command: readTrackInformation(addressType: 0x00, address: 99),
            outData: []
        )
        guard case .dataIn(let bytes) = result else {
            Issue.record("READ TRACK INFORMATION must return data, got \(result)")
            return
        }
        #expect(bytes[2] == 0x01)
        #expect(Array(bytes[24..<28]) == [0x00, 0x00, 0x00, 0x64])
    }

    @Test func readTrackInformationBeyondTheDiscIsRefused() throws {
        let (rom, _) = try makeROM(sectors: 100)
        // Track 2 does not exist.
        #expect(
            rom.execute(command: readTrackInformation(addressType: 0x01, address: 2), outData: [])
                == .status(phase: logicalBlockOutOfRange)
        )
        #expect(rom.pendingSense == logicalBlockOutOfRange)
        // An LBA past the last sector does not either.
        #expect(
            rom.execute(command: readTrackInformation(addressType: 0x00, address: 100), outData: [])
                == .status(phase: logicalBlockOutOfRange)
        )
    }

    /// GET PERFORMANCE stays unsupported, as the design pins.
    @Test func getPerformanceIsStillAnIllegalRequest() throws {
        let (rom, _) = try makeROM()
        let command: [UInt8] = [
            0xAC, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00,
        ]
        #expect(rom.execute(command: command, outData: []) == .status(phase: illegalRequest))
    }

    @Test func setCDSpeedIsAccepted() throws {
        let (rom, _) = try makeROM()
        let command: [UInt8] = [
            0xBB, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        ]
        #expect(rom.execute(command: command, outData: []) == .status(phase: noSense))
        #expect(rom.pendingSense == noSense)
    }

    // MARK: Allocation length zero

    /// A zero allocation length means "no data stage", not "an empty one": the
    /// BOT layer would take an empty `.dataIn` for a phase error.
    @Test func dataInCommandsWithZeroAllocationLengthAreGoodWithoutData() throws {
        let (rom, _) = try makeROM(sectors: 100)
        let zeroAllocation: [(String, [UInt8])] = [
            ("INQUIRY", inquiry(allocationLength: 0)),
            ("INQUIRY VPD", inquiryVPD(page: 0x00, allocationLength: 0)),
            ("MODE SENSE(6)", modeSense6(page: 0x2A, allocationLength: 0)),
            ("MODE SENSE(10)", modeSense10(page: 0x2A, allocationLength: 0)),
            ("GET CONFIGURATION", getConfiguration(allocationLength: 0)),
            ("READ TOC", readTOC(format: 0, track: 1, allocationLength: 0)),
            ("READ TOC format 1", readTOC(format: 1, track: 0, allocationLength: 0)),
            ("GET EVENT STATUS NOTIFICATION", getEventStatus(polled: true, classes: 0x10, allocationLength: 0)),
            ("READ DISC INFORMATION", readDiscInformation(allocationLength: 0)),
            ("READ TRACK INFORMATION", readTrackInformation(addressType: 1, address: 1, allocationLength: 0)),
            ("REQUEST SENSE", requestSense(allocationLength: 0)),
        ]
        for (name, command) in zeroAllocation {
            #expect(rom.execute(command: command, outData: []) == .status(phase: noSense), "\(name)")
        }
    }

    /// A REQUEST SENSE with a zero allocation length reports nothing, so it
    /// must not consume the latched sense either.
    @Test func requestSenseWithZeroAllocationLengthKeepsTheSense() throws {
        let (rom, _) = try makeROM(sectors: 16)
        _ = rom.execute(command: read10(lba: 99, blocks: 1), outData: [])
        #expect(rom.pendingSense == logicalBlockOutOfRange)

        #expect(rom.execute(command: requestSense(allocationLength: 0), outData: []) == .status(phase: noSense))
        #expect(rom.pendingSense == logicalBlockOutOfRange)

        // The following full REQUEST SENSE still reports it.
        let result = rom.execute(command: requestSense(allocationLength: 18), outData: [])
        guard case .dataIn(let bytes) = result else {
            Issue.record("REQUEST SENSE must return data, got \(result)")
            return
        }
        #expect(bytes[12] == 0x21)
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
