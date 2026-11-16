import Foundation
import Testing
import IntersectCLI
import IntersectCore

// MARK: - Helpers

/// 1 回の `CommandRunner.run` の結果。出力は呼び出し単位の塊のまま保持する。
private struct RunResult {
    var exitCode: Int32
    var standardOutputChunks: [String]
    var standardErrorChunks: [String]

    var standardOutput: String { standardOutputChunks.joined() }
    var standardError: String { standardErrorChunks.joined() }
}

/// 各テスト専用の一時ディレクトリ。テスト終了時に丸ごと消す。
private func makeBaseDirectory() throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("CommandRunnerTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

private func run(_ arguments: [String], environment: [String: String]) -> RunResult {
    var output: [String] = []
    var errors: [String] = []
    let code = CommandRunner.run(
        arguments: arguments,
        environment: environment,
        standardOutput: { output.append($0) },
        standardError: { errors.append($0) }
    )
    return RunResult(exitCode: code, standardOutputChunks: output, standardErrorChunks: errors)
}

/// `/var` と `/private/var` のような差異で比較が揺れないようにそろえる。
private func normalised(_ url: URL) -> URL {
    url.standardizedFileURL.resolvingSymlinksInPath()
}

private func exists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

private func makeDefinition(
    name: String = "win11",
    guest: GuestOS = .windowsARM,
    cpuCount: Int = 4,
    memoryMiB: Int = 8192,
    disks: [DiskDefinition] = [DiskDefinition(path: "disk.img", sizeGiB: 1)]
) -> VMDefinition {
    VMDefinition(
        name: name,
        guest: guest,
        cpuCount: cpuCount,
        memoryMiB: memoryMiB,
        disks: disks
    )
}

private func makeStore(at root: URL) -> VMStore {
    VMStore(rootDirectory: root)
}

/// 定義 JSON を一時ディレクトリに書き、そのパスを返す。
@discardableResult
private func writeDefinitionFile(
    _ definition: VMDefinition,
    in base: URL,
    named fileName: String = "definition.json"
) throws -> URL {
    let url = base.appendingPathComponent(fileName)
    try definition.encoded().write(to: url)
    return url
}

/// 正常なバンドル 2 つと壊れたバンドル 2 つを持つ root を作る。
private func makeListingFixture(in base: URL) throws -> URL {
    let root = base.appendingPathComponent("root", isDirectory: true)
    let store = makeStore(at: root)
    _ = try store.create(makeDefinition(name: "alpha", guest: .windowsARM, cpuCount: 2, memoryMiB: 2048))
    _ = try store.create(makeDefinition(name: "beta", guest: .linuxARM, cpuCount: 1, memoryMiB: 1024))

    // vm.json を持たないバンドルは壊れたバンドルとして扱われる。
    // 正常なバンドルの名前より前に並ぶ名前を付けて、ディレクトリ名順に並べる実装では
    // 通らないようにしている（正常が先、壊れたものが後）。
    for name in ["a-broken.intersectvm", "b-broken.intersectvm"] {
        let broken = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
    }
    return root
}

// MARK: - help

@Suite("CommandRunner help")
struct CommandRunnerHelpTests {

    @Test("help, --help and -h print the usage and exit 0")
    func helpVariantsPrintUsage() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let environment = ["HOME": base.path]

        for arguments in [["help"], ["--help"], ["-h"]] {
            let result = run(arguments, environment: environment)

            #expect(result.exitCode == 0, "arguments: \(arguments)")
            #expect(!result.standardOutput.isEmpty, "arguments: \(arguments)")
            #expect(result.standardOutput.hasSuffix("\n"), "arguments: \(arguments)")
            #expect(result.standardError.isEmpty, "arguments: \(arguments)")
        }
    }

    @Test("every help variant prints the same usage")
    func helpVariantsAgree() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let environment = ["HOME": base.path]

        let usage = run(["help"], environment: environment).standardOutput
        for arguments in [["--help"], ["-h"]] {
            #expect(run(arguments, environment: environment).standardOutput == usage,
                    "arguments: \(arguments)")
        }
    }
}

// MARK: - usage errors

@Suite("CommandRunner usage errors")
struct CommandRunnerUsageErrorTests {

    @Test("no arguments is a usage error")
    func noArgumentsIsUsageError() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let result = run([], environment: ["HOME": base.path])

        #expect(result.exitCode == 64)
        #expect(result.standardError.hasPrefix("error: "))
        #expect(result.standardError.hasSuffix("\n"))
    }

    @Test("an unknown command is a usage error")
    func unknownCommandIsUsageError() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let result = run(["frobnicate"], environment: ["HOME": base.path])

        #expect(result.exitCode == 64)
        #expect(result.standardError.hasPrefix("error: "))
    }

    @Test("wrong argument counts are usage errors")
    func wrongArgumentCountsAreUsageErrors() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let environment = ["HOME": base.path]

        let invalid: [[String]] = [
            ["list", "extra"],
            ["create"],
            ["create", "a.json", "b.json"],
            ["show"],
            ["show", "a", "b"],
            ["delete"],
            ["delete", "win11", "--permanent", "extra"]
        ]

        for arguments in invalid {
            let result = run(arguments, environment: environment)

            #expect(result.exitCode == 64, "arguments: \(arguments)")
            #expect(result.standardError.hasPrefix("error: "), "arguments: \(arguments)")
        }
    }

    @Test("unknown options are usage errors")
    func unknownOptionsAreUsageErrors() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let environment = ["HOME": base.path]

        let invalid: [[String]] = [
            ["list", "--json"],
            ["list", "--permanent"],
            ["show", "win11", "--verbose"],
            ["delete", "win11", "--permanent", "--force"]
        ]

        for arguments in invalid {
            let result = run(arguments, environment: environment)

            #expect(result.exitCode == 64, "arguments: \(arguments)")
            #expect(result.standardError.hasPrefix("error: "), "arguments: \(arguments)")
        }
    }

    @Test("a --root without a value is a usage error")
    func rootWithoutValueIsUsageError() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let environment = ["HOME": base.path]

        let someRoot = base.appendingPathComponent("some-root", isDirectory: true)

        for arguments in [
            ["list", "--root"],
            ["--root", "list", "--root"],
            // --root を先に取り除いた結果、コマンドが無くなる場合も使い方の誤り。
            ["--root", someRoot.path]
        ] {
            let result = run(arguments, environment: environment)

            #expect(result.exitCode == 64, "arguments: \(arguments)")
            #expect(result.standardError.hasPrefix("error: "), "arguments: \(arguments)")
        }
    }

    @Test("a --root with an empty value is a usage error")
    func emptyRootValueIsUsageError() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let environment = ["HOME": base.path]

        for arguments in [
            ["--root", "", "list"],
            ["list", "--root", ""],
            ["create", "--root", "", "definition.json"]
        ] {
            let result = run(arguments, environment: environment)

            #expect(result.exitCode == 64, "arguments: \(arguments)")
            #expect(result.standardError.hasPrefix("error: "), "arguments: \(arguments)")
            #expect(result.standardError.hasSuffix("\n"), "arguments: \(arguments)")
        }
    }

    @Test("a usage error writes the error line first, then the usage")
    func usageErrorOrdersErrorThenUsage() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let environment = ["HOME": base.path]

        let result = run(["frobnicate"], environment: environment)
        let lines = result.standardError.split(separator: "\n", omittingEmptySubsequences: false)

        #expect(lines.count >= 2, "the usage must follow the error line")
        #expect(lines.first?.hasPrefix("error: ") == true, "the error line must come first")
        #expect(lines.dropFirst().contains { !$0.isEmpty }, "the usage must follow the error line")
        #expect(result.standardError.hasSuffix("\n"))
    }
}

// MARK: - double dash

@Suite("CommandRunner double dash")
struct CommandRunnerDoubleDashTests {

    @Test("arguments after -- are operands even when they start with a dash")
    func doubleDashMakesDashNamesOperands() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let environment = ["HOME": base.path]

        let root = base.appendingPathComponent("root", isDirectory: true)
        let definitionFile = try writeDefinitionFile(makeDefinition(name: "-x"), in: base)

        let created = run(["--root", root.path, "create", "--", definitionFile.path], environment: environment)
        #expect(created.exitCode == 0, "stderr: \(created.standardError)")
        #expect(exists(root.appendingPathComponent("-x.intersectvm/vm.json")))

        let shown = run(["--root", root.path, "show", "--", "-x"], environment: environment)
        #expect(shown.exitCode == 0, "stderr: \(shown.standardError)")
        #expect(shown.standardOutput
            == String(decoding: try makeDefinition(name: "-x").encoded(), as: UTF8.self) + "\n")

        let deleted = run(
            ["--root", root.path, "delete", "--permanent", "--", "-x"],
            environment: environment
        )
        #expect(deleted.exitCode == 0, "stderr: \(deleted.standardError)")
        #expect(deleted.standardOutputChunks.isEmpty)
        #expect(!exists(root.appendingPathComponent("-x.intersectvm")))
    }

    @Test("a --root after -- is a positional argument")
    func rootAfterDoubleDashIsOperand() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let environment = ["HOME": base.path]

        let root = base.appendingPathComponent("root", isDirectory: true)

        // `--root` が位置引数（VM 名）になるので、使い方の誤りではなく notFound になる。
        let shown = run(["--root", root.path, "show", "--", "--root"], environment: environment)
        #expect(shown.exitCode == 1, "stderr: \(shown.standardError)")
        #expect(shown.standardError == "error: no VM named '--root'\n")

        // `--` 自体は取り除かれ、位置引数として数えられない。
        let listed = run(["--root", root.path, "list", "--"], environment: environment)
        #expect(listed.exitCode == 0, "stderr: \(listed.standardError)")
        #expect(listed.standardOutput.isEmpty)
    }
}

// MARK: - root resolution

@Suite("CommandRunner root resolution")
struct CommandRunnerRootTests {

    @Test("--root overrides INTERSECT_ROOT")
    func rootFlagOverridesEnvironment() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let flagRoot = base.appendingPathComponent("flag-root", isDirectory: true)
        let environmentRoot = base.appendingPathComponent("env-root", isDirectory: true)
        let definitionFile = try writeDefinitionFile(makeDefinition(), in: base)

        let result = run(
            ["--root", flagRoot.path, "create", definitionFile.path],
            environment: ["HOME": base.path, "INTERSECT_ROOT": environmentRoot.path]
        )

        #expect(result.exitCode == 0)
        #expect(exists(flagRoot.appendingPathComponent("win11.intersectvm/vm.json")))
        #expect(!exists(environmentRoot), "the environment root must be left alone")
        #expect(throws: VMStoreError.notFound("win11")) {
            try makeStore(at: environmentRoot).load(named: "win11")
        }
    }

    @Test("--root may appear before or after the command")
    func rootFlagMayAppearAnywhere() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let environment = ["HOME": base.path]

        let root = base.appendingPathComponent("root", isDirectory: true)
        let definitionFile = try writeDefinitionFile(makeDefinition(), in: base)

        let created = run(["create", definitionFile.path, "--root", root.path], environment: environment)
        #expect(created.exitCode == 0)
        #expect(exists(root.appendingPathComponent("win11.intersectvm/vm.json")))

        let listed = run(["--root", root.path, "list"], environment: environment)
        #expect(listed.exitCode == 0)
        #expect(listed.standardOutput == "win11\twindows-arm\t4\t8192\n")

        // コマンドの後ろでも位置引数でもない、中間の位置。
        let middleRoot = base.appendingPathComponent("middle-root", isDirectory: true)
        let middle = run(["create", "--root", middleRoot.path, definitionFile.path], environment: environment)
        #expect(middle.exitCode == 0)
        #expect(exists(middleRoot.appendingPathComponent("win11.intersectvm/vm.json")))
    }

    @Test("the first --root wins when --root is given twice")
    func firstRootFlagWins() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let firstRoot = base.appendingPathComponent("first-root", isDirectory: true)
        let secondRoot = base.appendingPathComponent("second-root", isDirectory: true)
        let definitionFile = try writeDefinitionFile(makeDefinition(), in: base)

        let result = run(
            ["--root", firstRoot.path, "--root", secondRoot.path, "create", definitionFile.path],
            environment: ["HOME": base.path]
        )

        #expect(result.exitCode == 0)
        #expect(exists(firstRoot.appendingPathComponent("win11.intersectvm/vm.json")))
        #expect(!exists(secondRoot), "the second root must be ignored")
        #expect(throws: VMStoreError.notFound("win11")) {
            try makeStore(at: secondRoot).load(named: "win11")
        }
    }

    @Test("INTERSECT_ROOT is used when --root is absent")
    func environmentRootUsedWithoutFlag() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let environmentRoot = base.appendingPathComponent("env-root", isDirectory: true)
        let definitionFile = try writeDefinitionFile(makeDefinition(), in: base)

        let result = run(
            ["create", definitionFile.path],
            environment: ["HOME": base.path, "INTERSECT_ROOT": environmentRoot.path]
        )

        #expect(result.exitCode == 0)
        #expect(exists(environmentRoot.appendingPathComponent("win11.intersectvm/vm.json")))
    }

    @Test("INTERSECT_ROOT wins over the default HOME path")
    func environmentRootOverridesHome() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let home = base.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let environmentRoot = base.appendingPathComponent("env-root", isDirectory: true)
        let definitionFile = try writeDefinitionFile(makeDefinition(), in: base)

        let result = run(
            ["create", definitionFile.path],
            environment: ["HOME": home.path, "INTERSECT_ROOT": environmentRoot.path]
        )

        #expect(result.exitCode == 0)
        #expect(exists(environmentRoot.appendingPathComponent("win11.intersectvm/vm.json")))
        #expect(!exists(home.appendingPathComponent("Library/Application Support/Intersect/VMs")),
                "the default path must be left alone")
    }

    @Test("the default root is ~/Library/Application Support/Intersect/VMs")
    func defaultRootUsesHome() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let home = base.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let environment = ["HOME": home.path]
        let defaultRoot = home.appendingPathComponent("Library/Application Support/Intersect/VMs", isDirectory: true)
        let definitionFile = try writeDefinitionFile(makeDefinition(), in: base)

        let created = run(["create", definitionFile.path], environment: environment)
        #expect(created.exitCode == 0)
        #expect(exists(defaultRoot.appendingPathComponent("win11.intersectvm/vm.json")))

        // list と show も同じ既定パスを見ているはず。
        let listed = run(["list"], environment: environment)
        #expect(listed.exitCode == 0)
        #expect(listed.standardOutput == "win11\twindows-arm\t4\t8192\n")

        let shown = run(["show", "win11"], environment: environment)
        #expect(shown.exitCode == 0)
        #expect(shown.standardOutput == String(decoding: try makeDefinition().encoded(), as: UTF8.self) + "\n")
    }
}

// MARK: - list

@Suite("CommandRunner list")
struct CommandRunnerListTests {

    @Test("a missing root lists nothing and exits 0")
    func missingRootListsNothing() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("missing-root", isDirectory: true)
        let result = run(["--root", root.path, "list"], environment: ["HOME": base.path])

        #expect(result.exitCode == 0)
        #expect(result.standardOutput.isEmpty)
        #expect(result.standardError.isEmpty)
    }

    @Test("healthy bundles come first in list order, then broken bundles")
    func listsHealthyThenBroken() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = try makeListingFixture(in: base)
        let result = run(["--root", root.path, "list"], environment: ["HOME": base.path])

        #expect(result.exitCode == 0)
        #expect(result.standardOutput
            == "alpha\twindows-arm\t2\t2048\n"
            + "beta\tlinux-arm\t1\t1024\n"
            + "broken\ta-broken.intersectvm\n"
            + "broken\tb-broken.intersectvm\n")
        #expect(result.standardError.isEmpty)
    }

    @Test("each output call carries whole lines, newline included")
    func outputChunksHoldCompleteLines() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = try makeListingFixture(in: base)
        let result = run(["--root", root.path, "list"], environment: ["HOME": base.path])

        // 仕様: 1 回の呼び出しで 1 行以上、改行を含めた文字列を渡す。
        #expect(!result.standardOutputChunks.isEmpty)
        for chunk in result.standardOutputChunks {
            #expect(chunk.hasSuffix("\n"), "chunk must end with a newline: \(chunk.debugDescription)")
        }
    }
}

// MARK: - create

@Suite("CommandRunner create")
struct CommandRunnerCreateTests {

    @Test("create makes the bundle and prints its path")
    func createPrintsBundlePath() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let definition = makeDefinition()
        let definitionFile = try writeDefinitionFile(definition, in: base)

        let result = run(["--root", root.path, "create", definitionFile.path], environment: ["HOME": base.path])

        #expect(result.exitCode == 0)
        #expect(result.standardError.isEmpty)

        let expectedURL = root.appendingPathComponent("win11.intersectvm", isDirectory: true)
        let printedPath = result.standardOutput.hasSuffix("\n")
            ? String(result.standardOutput.dropLast())
            : result.standardOutput
        #expect(normalised(URL(fileURLWithPath: printedPath)) == normalised(expectedURL))
        #expect(result.standardOutput.filter { $0 == "\n" }.count == 1, "one line only")

        #expect(exists(expectedURL.appendingPathComponent("vm.json")))
        let stored = try VMDefinition.decode(from: Data(contentsOf: expectedURL.appendingPathComponent("vm.json")))
        #expect(stored == definition)
    }

    @Test("create of an existing name reports alreadyExists")
    func createExistingNameFails() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let definitionFile = try writeDefinitionFile(makeDefinition(), in: base)
        let arguments = ["--root", root.path, "create", definitionFile.path]

        #expect(run(arguments, environment: ["HOME": base.path]).exitCode == 0)

        let second = run(arguments, environment: ["HOME": base.path])
        #expect(second.exitCode == 1)
        #expect(second.standardError == "error: a VM named 'win11' already exists\n")
    }

    @Test("create of an invalid definition reports a runtime failure")
    func createInvalidDefinitionFails() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let definitionFile = try writeDefinitionFile(makeDefinition(cpuCount: 0), in: base)

        let result = run(["--root", root.path, "create", definitionFile.path], environment: ["HOME": base.path])

        #expect(result.exitCode == 1)
        #expect(result.standardError.hasPrefix("error: invalid VM definition: "))
        #expect(result.standardError.hasSuffix("\n"))
    }

    @Test("create of an invalid name reports a runtime failure")
    func createInvalidNameFails() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let definitionFile = try writeDefinitionFile(makeDefinition(name: "a/b"), in: base)

        let result = run(["--root", root.path, "create", definitionFile.path], environment: ["HOME": base.path])

        #expect(result.exitCode == 1)
        #expect(result.standardError == "error: 'a/b' is not a valid VM name\n")
    }

    @Test("create of an escaping disk path reports a runtime failure")
    func createInvalidDiskPathFails() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let definition = makeDefinition(disks: [DiskDefinition(path: "../x.img", sizeGiB: 1)])
        let definitionFile = try writeDefinitionFile(definition, in: base)

        let result = run(["--root", root.path, "create", definitionFile.path], environment: ["HOME": base.path])

        #expect(result.exitCode == 1)
        #expect(result.standardError == "error: '../x.img' is not a valid disk path\n")
    }

    @Test("create of a missing definition file reports a runtime failure")
    func createMissingFileFails() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let missing = base.appendingPathComponent("absent.json")

        let result = run(["--root", root.path, "create", missing.path], environment: ["HOME": base.path])

        #expect(result.exitCode == 1)
        #expect(result.standardError.hasPrefix("error: "))
        #expect(result.standardError.hasSuffix("\n"))
        #expect(!exists(root), "nothing must be written for an unreadable file")
    }

    @Test("create of a file that is not a definition reports a runtime failure")
    func createMalformedFileFails() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let malformed = base.appendingPathComponent("malformed.json")
        try Data("{ not json".utf8).write(to: malformed)

        let result = run(["--root", root.path, "create", malformed.path], environment: ["HOME": base.path])

        #expect(result.exitCode == 1)
        #expect(result.standardError.hasPrefix("error: "))
        #expect(result.standardError.hasSuffix("\n"))
    }
}

// MARK: - show

@Suite("CommandRunner show")
struct CommandRunnerShowTests {

    @Test("show prints the encoded definition")
    func showPrintsEncodedDefinition() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let bundle = try makeStore(at: root).create(makeDefinition())

        let result = run(["--root", root.path, "show", "win11"], environment: ["HOME": base.path])

        let expected = String(decoding: try bundle.definition.encoded(), as: UTF8.self) + "\n"
        #expect(result.exitCode == 0)
        #expect(result.standardOutput == expected)
        #expect(result.standardError.isEmpty)
    }

    @Test("show of an unknown name reports notFound")
    func showUnknownNameFails() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)

        let result = run(["--root", root.path, "show", "nope"], environment: ["HOME": base.path])

        #expect(result.exitCode == 1)
        #expect(result.standardError == "error: no VM named 'nope'\n")
    }

    @Test("show of a traversing name reports an invalid VM name")
    func showTraversingNameFails() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sibling = base.appendingPathComponent("x.intersectvm", isDirectory: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try makeDefinition(name: "x").encoded().write(to: sibling.appendingPathComponent("vm.json"))

        let result = run(["--root", root.path, "show", "../x"], environment: ["HOME": base.path])

        #expect(result.exitCode == 1)
        #expect(result.standardError == "error: '../x' is not a valid VM name\n")
        #expect(exists(sibling))
    }

    @Test("show of a bundle with a missing vm.json reports a runtime failure")
    func showMissingDefinitionFails() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let broken = root.appendingPathComponent("broken.intersectvm", isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)

        let result = run(["--root", root.path, "show", "broken"], environment: ["HOME": base.path])

        // メッセージは実装に任せる（error.localizedDescription）。接頭辞だけ固定する。
        #expect(result.exitCode == 1)
        #expect(result.standardError.hasPrefix("error: "))
        #expect(result.standardError.hasSuffix("\n"))
        #expect(exists(broken), "the broken bundle must survive")
    }

    @Test("show of a tampered bundle reports an inconsistent bundle")
    func showInconsistentBundleFails() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = makeStore(at: root)
        let bundle = try store.create(makeDefinition())
        try makeDefinition(name: "other").encoded().write(to: bundle.definitionURL)

        let result = run(["--root", root.path, "show", "win11"], environment: ["HOME": base.path])

        #expect(result.exitCode == 1)
        #expect(result.standardError == "error: the bundle for 'win11' is inconsistent with its vm.json\n")
    }
}

// MARK: - delete

@Suite("CommandRunner delete")
struct CommandRunnerDeleteTests {

    @Test("delete --permanent removes the bundle and prints nothing")
    func permanentDeleteRemovesBundle() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        let store = makeStore(at: root)
        let bundle = try store.create(makeDefinition())

        let result = run(
            ["--root", root.path, "delete", "win11", "--permanent"],
            environment: ["HOME": base.path]
        )

        #expect(result.exitCode == 0)
        #expect(result.standardOutputChunks.isEmpty, "delete must print nothing")
        #expect(result.standardError.isEmpty)
        #expect(!exists(bundle.url))
        #expect(exists(root))
        #expect(throws: VMStoreError.notFound("win11")) {
            try store.load(named: "win11")
        }
    }

    @Test("delete --permanent of an unknown name reports notFound")
    func deleteUnknownNameFails() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let result = run(
            ["--root", root.path, "delete", "win11", "--permanent"],
            environment: ["HOME": base.path]
        )

        #expect(result.exitCode == 1)
        #expect(result.standardError == "error: no VM named 'win11'\n")
        #expect(result.standardOutputChunks.isEmpty)
    }

    @Test("delete without --permanent parses the default mode and reports notFound")
    func deleteUnknownNameWithoutPermanentFlagFails() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // --permanent 無しの既定モード（ゴミ箱）。存在しない名前なので trashItem には届かない。
        let result = run(["--root", root.path, "delete", "nope"], environment: ["HOME": base.path])

        #expect(result.exitCode == 1)
        #expect(result.standardError == "error: no VM named 'nope'\n")
        #expect(result.standardOutputChunks.isEmpty)
    }

    @Test("delete --permanent of a traversing name reports an invalid VM name")
    func deleteTraversingNameFails() throws {
        let base = try makeBaseDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let root = base.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sibling = base.appendingPathComponent("x.intersectvm", isDirectory: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try makeDefinition(name: "x").encoded().write(to: sibling.appendingPathComponent("vm.json"))

        let result = run(
            ["--root", root.path, "delete", "../x", "--permanent"],
            environment: ["HOME": base.path]
        )

        #expect(result.exitCode == 1)
        #expect(result.standardError == "error: '../x' is not a valid VM name\n")
        #expect(exists(sibling), "the sibling bundle must survive")
    }
}
