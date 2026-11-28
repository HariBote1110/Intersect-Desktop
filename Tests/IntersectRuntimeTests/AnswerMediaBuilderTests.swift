// Tests for AnswerMediaBuilder: staging files into a read-only ISO 9660 + Joliet image.
// The fake runner stands in for hdiutil and records what was staged; the integration test runs the real
// `hdiutil makehybrid`, which needs no mounting, and is skipped when hdiutil is missing.

import Foundation
import Testing
@testable import IntersectRuntime

/// Stands in for `hdiutil makehybrid`. It records the staged relative paths and writes a file
/// with the ISO 9660 volume descriptor signature at sector 16 to the `-o` path.
private final class FakeMakehybridRunner: HdiutilRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedArguments: [[String]] = []
    private var recordedStagedPaths: [String] = []
    private var recordedStageURL: URL?
    var failure: HdiutilError?
    var writeSignature = true

    var arguments: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return recordedArguments
    }

    var stagedPaths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recordedStagedPaths
    }

    var stageURL: URL? {
        lock.lock()
        defer { lock.unlock() }
        return recordedStageURL
    }

    func run(_ arguments: [String]) throws -> Data {
        lock.lock()
        recordedArguments.append(arguments)
        let failure = self.failure
        lock.unlock()
        if let failure { throw failure }

        guard let stagePath = arguments.last,
              let outputIndex = arguments.firstIndex(of: "-o"),
              arguments.indices.contains(outputIndex + 1)
        else {
            throw HdiutilError(status: 1, message: "bad arguments")
        }
        let stage = URL(fileURLWithPath: stagePath, isDirectory: true)
        let paths = relativeFilePaths(in: stage)
        lock.lock()
        recordedStageURL = stage
        recordedStagedPaths = paths
        lock.unlock()

        var bytes = [UInt8](repeating: 0, count: 32 * 1024)
        if writeSignature {
            bytes.replaceSubrange(32769..<32774, with: Array("CD001".utf8))
        }
        try Data(bytes).write(to: URL(fileURLWithPath: arguments[outputIndex + 1]))
        return Data()
    }

    private func relativeFilePaths(in root: URL) -> [String] {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return []
        }
        var paths: [String] = []
        for case let url as URL in enumerator {
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if !isDirectory {
                paths.append(String(url.path.dropFirst(root.path.count + 1)))
            }
        }
        return paths.sorted()
    }
}

private func answerTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("AnswerMediaBuilderTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// A source directory holding `GuestTools/install.cmd`-style content for the copy tests.
private func makeGuestToolsSource(in base: URL) throws -> URL {
    let source = base.appendingPathComponent("GuestToolsSource", isDirectory: true)
    try FileManager.default.createDirectory(at: source.appendingPathComponent("drivers"), withIntermediateDirectories: true)
    try Data("@echo off".utf8).write(to: source.appendingPathComponent("install.cmd"))
    try Data([0x01, 0x02]).write(to: source.appendingPathComponent("drivers/viogpudo.inf"))
    return source
}

private func hasISOSignature(_ url: URL) throws -> Bool {
    let data = try Data(contentsOf: url)
    guard data.count >= 32774 else { return false }
    return Array(data[32769..<32774]) == Array("CD001".utf8)
}

@Suite("AnswerMediaBuilder")
struct AnswerMediaBuilderTests {
    @Test("stages files and copied directories, then runs makehybrid with Joliet and the volume name")
    func stagesAndRunsMakehybrid() throws {
        let base = try answerTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let destination = base.appendingPathComponent("answer.iso")
        let runner = FakeMakehybridRunner()

        try AnswerMediaBuilder.build(
            files: [
                "autounattend.xml": Data("<unattend/>".utf8),
                "setup/first-logon.cmd": Data("echo hi".utf8)
            ],
            copying: ["GuestTools": try makeGuestToolsSource(in: base)],
            volumeName: "INTERSECT_ANSWER",
            to: destination,
            runner: runner
        )

        #expect(runner.stagedPaths == [
            "GuestTools/drivers/viogpudo.inf",
            "GuestTools/install.cmd",
            "autounattend.xml",
            "setup/first-logon.cmd"
        ])
        let arguments = try #require(runner.arguments.first)
        #expect(arguments.starts(with: ["makehybrid", "-iso", "-joliet", "-default-volume-name", "INTERSECT_ANSWER", "-o"]))
        #expect(try hasISOSignature(destination))
    }

    @Test("the stage directory is removed after the image is made")
    func removesStage() throws {
        let base = try answerTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let destination = base.appendingPathComponent("answer.iso")
        let runner = FakeMakehybridRunner()

        try AnswerMediaBuilder.build(
            files: ["autounattend.xml": Data()],
            copying: [:],
            volumeName: "X",
            to: destination,
            runner: runner
        )

        let stage = try #require(runner.stageURL)
        #expect(!FileManager.default.fileExists(atPath: stage.path))
    }

    @Test("an existing destination is replaced and no partial file is left beside it")
    func replacesDestinationAtomically() throws {
        let base = try answerTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let destination = base.appendingPathComponent("answer.iso")
        try Data("old".utf8).write(to: destination)

        try AnswerMediaBuilder.build(
            files: ["autounattend.xml": Data()],
            copying: [:],
            volumeName: "X",
            to: destination,
            runner: FakeMakehybridRunner()
        )

        #expect(try hasISOSignature(destination))
        let siblings = try FileManager.default.contentsOfDirectory(atPath: base.path)
        #expect(siblings == ["answer.iso"])
    }

    @Test("a path that escapes the stage is rejected before anything is made")
    func rejectsEscapingPath() throws {
        let base = try answerTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let destination = base.appendingPathComponent("answer.iso")
        let runner = FakeMakehybridRunner()

        #expect(throws: AnswerMediaError.invalidPath("../escape.txt")) {
            try AnswerMediaBuilder.build(
                files: ["../escape.txt": Data()],
                copying: [:],
                volumeName: "X",
                to: destination,
                runner: runner
            )
        }
        #expect(runner.arguments.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test("a failed makehybrid throws, leaves no destination, and removes the stage")
    func makehybridFailure() throws {
        let base = try answerTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let destination = base.appendingPathComponent("answer.iso")
        let runner = FakeMakehybridRunner()
        runner.failure = HdiutilError(status: 1, message: "boom")

        #expect(throws: HdiutilError.self) {
            try AnswerMediaBuilder.build(
                files: ["autounattend.xml": Data()],
                copying: [:],
                volumeName: "X",
                to: destination,
                runner: runner
            )
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        let stage = try #require(runner.stageURL)
        #expect(!FileManager.default.fileExists(atPath: stage.path))
    }

    @Test("an image without the CD001 signature is rejected and not installed")
    func rejectsImageWithoutSignature() throws {
        let base = try answerTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let destination = base.appendingPathComponent("answer.iso")
        let runner = FakeMakehybridRunner()
        runner.writeSignature = false

        #expect(throws: AnswerMediaError.self) {
            try AnswerMediaBuilder.build(
                files: ["autounattend.xml": Data()],
                copying: [:],
                volumeName: "X",
                to: destination,
                runner: runner
            )
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: base.path) == [])
    }

    @Test("remove(at:) deletes the file, and does nothing when it is missing")
    func removeDeletes() throws {
        let base = try answerTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let file = base.appendingPathComponent("answer.iso")
        try Data("x".utf8).write(to: file)

        AnswerMediaBuilder.remove(at: file)
        #expect(!FileManager.default.fileExists(atPath: file.path))

        AnswerMediaBuilder.remove(at: file)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test(
        "makes a real ISO with hdiutil makehybrid",
        .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/hdiutil"), "hdiutil is required")
    )
    func realMakehybrid() throws {
        let base = try answerTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let destination = base.appendingPathComponent("answer.iso")

        try AnswerMediaBuilder.build(
            files: [
                "autounattend.xml": Data("<unattend/>".utf8),
                "setup/first-logon.cmd": Data("echo hi".utf8)
            ],
            copying: ["GuestTools": try makeGuestToolsSource(in: base)],
            volumeName: "INTERSECT_ANSWER",
            to: destination
        )

        #expect(try hasISOSignature(destination))
        #expect(try FileManager.default.contentsOfDirectory(atPath: base.path) == ["answer.iso"])
    }
}
