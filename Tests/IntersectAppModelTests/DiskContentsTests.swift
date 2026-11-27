import Foundation
import Testing
@testable import IntersectAppModel

@Suite("DiskContents looksBlank")
struct DiskContentsTests {

    /// Writes `data` to a fresh temporary file and returns its URL.
    private func makeFile(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskContentsTests-\(UUID().uuidString).img")
        try data.write(to: url)
        return url
    }

    @Test("a 1 MiB all-zero disk is blank")
    func zeroFileIsBlank() throws {
        let url = try makeFile(Data(count: 1 << 20))
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(DiskContents.looksBlank(at: url))
    }

    @Test("an MBR boot signature at bytes 510 and 511 means the disk is not blank")
    func mbrSignatureIsNotBlank() throws {
        var bytes = [UInt8](repeating: 0, count: 1 << 20)
        bytes[510] = 0x55
        bytes[511] = 0xAA
        let url = try makeFile(Data(bytes))
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(!DiskContents.looksBlank(at: url))
    }

    @Test("a GPT header signature at byte 512 means the disk is not blank")
    func gptHeaderIsNotBlank() throws {
        var bytes = [UInt8](repeating: 0, count: 1 << 20)
        for (offset, character) in "EFI PART".utf8.enumerated() {
            bytes[512 + offset] = character
        }
        let url = try makeFile(Data(bytes))
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(!DiskContents.looksBlank(at: url))
    }

    @Test("a file shorter than 512 bytes is blank")
    func shortFileIsBlank() throws {
        let url = try makeFile(Data(count: 100))
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(DiskContents.looksBlank(at: url))
    }

    @Test("a missing file is not blank, so a start is never blocked by an I/O error")
    func missingFileIsNotBlank() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskContentsTests-missing-\(UUID().uuidString).img")

        #expect(!DiskContents.looksBlank(at: url))
    }
}
