import Foundation
import Testing

@testable import SecantTPM

@Suite("SecantTPM state file")
struct TPMStateFileTests {
    private func makeScratchDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("secant-tpm-state-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func loadReturnsNilWhenFileIsMissing() throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = TPMStateFile(url: dir.appendingPathComponent("tpm-state.bin"))
        #expect(try file.load() == nil)
    }

    @Test func saveThenLoadRoundTripsTheImage() throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let image = Data((0..<TPMEngine.nvImageSize).map { UInt8($0 & 0xff) })
        let file = TPMStateFile(url: dir.appendingPathComponent("tpm-state.bin"))
        try file.save(image)
        #expect(try file.load() == image)
    }

    @Test func saveReplacesTheOldImageAndLeavesNoTempFiles() throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = TPMStateFile(url: dir.appendingPathComponent("tpm-state.bin"))
        try file.save(Data(repeating: 0, count: TPMEngine.nvImageSize))

        let image = Data((0..<TPMEngine.nvImageSize).map { UInt8(($0 * 7) & 0xff) })
        try file.save(image)

        #expect(try file.load() == image)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["tpm-state.bin"])
    }

    @Test func loadRejectsFileOfWrongSize() throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("tpm-state.bin")
        try Data(count: 10).write(to: url)
        let file = TPMStateFile(url: url)
        #expect(throws: TPMEngineError.stateSizeMismatch(expected: TPMEngine.nvImageSize, actual: 10)) {
            _ = try file.load()
        }
    }
}
