// The line protocol between the app and a Secant helper process (I4).

import Foundation
import Testing
import IntersectRuntime

@Suite("Secant helper line protocol")
struct SecantHelperProtocolTests {

    @Test("a state line has the agreed shape")
    func stateLineShape() {
        let line = SecantHelperWire.line(for: .state(.running, code: nil))
        #expect(line == #"{"event":"state","state":"running"}"#)
    }

    @Test("an exited line carries its code")
    func exitedLineShape() {
        let line = SecantHelperWire.line(for: .state(.exited, code: 3))
        #expect(line == #"{"code":3,"event":"state","state":"exited"}"#)
    }

    @Test("every helper state round-trips without a code")
    func everyStateRoundTrips() {
        #expect(SecantHelperState.allCases.count == 5)
        for state in SecantHelperState.allCases {
            let event = SecantHelperEvent.state(state, code: nil)
            #expect(SecantHelperWire.event(from: SecantHelperWire.line(for: event)) == event)
        }
    }

    @Test("an exited state keeps its code through a round trip")
    func exitedRoundTrips() {
        let event = SecantHelperEvent.state(.exited, code: 42)
        #expect(SecantHelperWire.event(from: SecantHelperWire.line(for: event)) == event)
    }

    @Test("failed and warning events round-trip, even with quotes, newlines and Japanese text")
    func messagesRoundTrip() {
        let message = "bad \"quoted\"\nsecond line 日本語"
        let failed = SecantHelperEvent.failed(message)
        let warning = SecantHelperEvent.warning(message)
        for event in [failed, warning] {
            let line = SecantHelperWire.line(for: event)
            #expect(!line.contains("\n"))
            #expect(SecantHelperWire.event(from: line) == event)
        }
    }

    @Test("every command round-trips and has the agreed shape")
    func commandsRoundTrip() {
        #expect(SecantHelperWire.line(for: .powerOff) == #"{"command":"powerOff"}"#)
        #expect(SecantHelperWire.line(for: .stop) == #"{"command":"stop"}"#)
        #expect(SecantHelperWire.line(for: .showDisplay) == #"{"command":"showDisplay"}"#)
        #expect(SecantHelperCommand.allCases.count == 3)
        for command in SecantHelperCommand.allCases {
            #expect(SecantHelperWire.command(from: SecantHelperWire.line(for: command)) == command)
        }
    }

    @Test("garbage and unknown lines decode to nothing as events")
    func garbageIsNotAnEvent() {
        let lines = [
            "",
            "not json",
            "{",
            "[]",
            "{}",
            #"{"event":"unknown"}"#,
            #"{"event":"state"}"#,
            #"{"event":"state","state":"paused"}"#,
            #"{"event":"state","state":"weird"}"#,
            #"{"event":"failed"}"#,
            #"{"event":"warning","message":3}"#,
            #"{"command":"powerOff"}"#,
        ]
        for line in lines {
            #expect(SecantHelperWire.event(from: line) == nil, "\(line)")
        }
    }

    @Test("garbage and unknown lines decode to nothing as commands")
    func garbageIsNotACommand() {
        let lines = [
            "",
            "not json",
            "{}",
            #"{"command":"explode"}"#,
            #"{"command":3}"#,
            #"{"event":"state","state":"running"}"#,
        ]
        for line in lines {
            #expect(SecantHelperWire.command(from: line) == nil, "\(line)")
        }
    }

    // MARK: - Line buffer

    @Test("the line buffer joins a line split across chunks")
    func bufferJoinsSplitLines() {
        var buffer = SecantHelperLineBuffer()
        #expect(buffer.append(Data("{\"command\":\"pow".utf8)).isEmpty)
        #expect(buffer.append(Data("erOff\"}\n{\"command\"".utf8)) == [#"{"command":"powerOff"}"#])
        #expect(buffer.append(Data(":\"stop\"}\n".utf8)) == [#"{"command":"stop"}"#])
    }

    @Test("the line buffer returns several lines from one chunk and skips empty ones")
    func bufferSplitsManyLines() {
        var buffer = SecantHelperLineBuffer()
        let lines = buffer.append(Data("a\n\nb\nc".utf8))
        #expect(lines == ["a", "b"])
        #expect(buffer.append(Data("\n".utf8)) == ["c"])
    }

    @Test("the line buffer keeps multi-byte characters intact across chunks")
    func bufferKeepsUTF8() {
        var buffer = SecantHelperLineBuffer()
        let bytes = Array("日本語\n".utf8)
        #expect(buffer.append(Data(bytes[0..<4])).isEmpty)
        #expect(buffer.append(Data(bytes[4...])) == ["日本語"])
    }

    // MARK: - Arguments

    @Test("helper arguments are parsed from the full command line")
    func parsesHelperArguments() {
        let parse = SecantHelperArguments.parse([
            "/Applications/Intersect.app/Contents/MacOS/IntersectApp",
            "--secant-helper", "--root", "/tmp/VMs", "--name", "Windows 11",
        ])
        #expect(parse == .helper(SecantHelperArguments(rootPath: "/tmp/VMs", name: "Windows 11")))
    }

    @Test("the launch arguments parse back to the same helper")
    func launchArgumentsRoundTrip() {
        let arguments = SecantHelperArguments(rootPath: "/tmp/VMs", name: "win")
        #expect(arguments.commandLineArguments == ["--secant-helper", "--root", "/tmp/VMs", "--name", "win"])
        #expect(SecantHelperArguments.parse(["exe"] + arguments.commandLineArguments) == .helper(arguments))
    }

    @Test("install media paths reach the helper in order")
    func installMediaArguments() {
        let arguments = SecantHelperArguments(rootPath: "/tmp/VMs", name: "win", installMedia: ["/a.iso", "/b.iso"])
        #expect(arguments.commandLineArguments == [
            "--secant-helper", "--root", "/tmp/VMs", "--name", "win",
            "--install-media", "/a.iso", "--install-media", "/b.iso",
        ])
        #expect(SecantHelperArguments.parse(["exe"] + arguments.commandLineArguments) == .helper(arguments))
    }

    @Test("an install-media option without a path is invalid")
    func installMediaNeedsPath() {
        guard case .invalid = SecantHelperArguments.parse(["exe", "--secant-helper", "--root", "/tmp", "--name", "win", "--install-media"]) else {
            Issue.record("--install-media with no path must be invalid")
            return
        }
    }

    @Test("the answer media path reaches the helper and parses back")
    func answerMediaArguments() {
        let arguments = SecantHelperArguments(
            rootPath: "/tmp/VMs", name: "win", installMedia: ["/a.iso"], answerMedia: "/tmp/answer.iso")
        #expect(arguments.commandLineArguments == [
            "--secant-helper", "--root", "/tmp/VMs", "--name", "win",
            "--install-media", "/a.iso", "--answer-media", "/tmp/answer.iso",
        ])
        #expect(SecantHelperArguments.parse(["exe"] + arguments.commandLineArguments) == .helper(arguments))
    }

    @Test("without an answer media option the helper has none")
    func answerMediaAbsentByDefault() {
        let parse = SecantHelperArguments.parse(["exe", "--secant-helper", "--root", "/tmp", "--name", "win"])
        guard case .helper(let arguments) = parse else {
            Issue.record("expected a helper")
            return
        }
        #expect(arguments.answerMedia == nil)
    }

    @Test("an answer-media option without a path is invalid")
    func answerMediaNeedsPath() {
        guard case .invalid = SecantHelperArguments.parse(["exe", "--secant-helper", "--root", "/tmp", "--name", "win", "--answer-media"]) else {
            Issue.record("--answer-media with no path must be invalid")
            return
        }
    }

    @Test("a command line without the flag is not a helper")
    func ordinaryLaunchIsNotHelper() {
        #expect(SecantHelperArguments.parse(["exe"]) == .notHelper)
        #expect(SecantHelperArguments.parse(["exe", "--render-previews", "/tmp/x"]) == .notHelper)
    }

    @Test("a helper without a root or a name is invalid")
    func helperNeedsRootAndName() {
        guard case .invalid = SecantHelperArguments.parse(["exe", "--secant-helper", "--name", "win"]) else {
            Issue.record("missing --root must be invalid")
            return
        }
        guard case .invalid = SecantHelperArguments.parse(["exe", "--secant-helper", "--root", "/tmp"]) else {
            Issue.record("missing --name must be invalid")
            return
        }
        guard case .invalid = SecantHelperArguments.parse(["exe", "--secant-helper", "--root", "/tmp", "--name", ""]) else {
            Issue.record("an empty --name must be invalid")
            return
        }
        guard case .invalid = SecantHelperArguments.parse(["exe", "--secant-helper", "--root", "--name", "win"]) else {
            Issue.record("a --root with no value must be invalid")
            return
        }
    }

    // MARK: - End-of-input policy

    @Test("end of input stops a helper according to its state")
    func endOfInputPolicy() {
        #expect(SecantHelperEOFPolicy.action(for: .stopped) == .exitNow)
        #expect(SecantHelperEOFPolicy.action(for: .exited(0)) == .exitNow)
        #expect(SecantHelperEOFPolicy.action(for: .failed("x")) == .exitNow)
        #expect(SecantHelperEOFPolicy.action(for: .starting) == .stopNow)
        #expect(SecantHelperEOFPolicy.action(for: .running) == .powerOffThenStop)
        #expect(SecantHelperEOFPolicy.action(for: .paused) == .powerOffThenStop)
        #expect(SecantHelperEOFPolicy.action(for: .stopping) == .waitThenStop)
        #expect(SecantHelperEOFPolicy.powerOffTimeout == 60)
    }
}
