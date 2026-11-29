import Foundation
import Testing

@testable import SecantCore

// The opt-in latency trace: events are stamped on record, written as tab-separated
// lines, and nothing is lost when several threads record at once.

private func tempTracePath() -> String {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("latency-\(UUID().uuidString).tsv").path
}

private func readFields(_ path: String) throws -> [[String]] {
    let text = try String(contentsOfFile: path, encoding: .utf8)
    return text
        .split(separator: "\n", omittingEmptySubsequences: true)
        .map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
}

@Test func recordsEventsInOrderWithMonotonicTimestamps() throws {
    let path = tempTracePath()
    defer { try? FileManager.default.removeItem(atPath: path) }
    let trace = try LatencyTrace(path: path)

    trace.record(.inputKey, 4)
    trace.record(.hidComplete, 1)
    trace.record(.present)
    trace.flush()

    let lines = try readFields(path)
    #expect(lines.map { $0[1] } == ["inputKey", "hidComplete", "present"])
    let stamps = lines.compactMap { UInt64($0[0]) }
    #expect(stamps.count == 3)
    #expect(stamps == stamps.sorted())
}

@Test func writesTabSeparatedNanosecondStampNameAndDetail() throws {
    let path = tempTracePath()
    defer { try? FileManager.default.removeItem(atPath: path) }
    let trace = try LatencyTrace(path: path)

    trace.record(.gpuFlush, 640 * 480)
    trace.record(.present)
    trace.flush()

    let lines = try readFields(path)
    #expect(lines.count == 2)
    #expect(lines.allSatisfy { $0.count == 3 })
    #expect(lines.allSatisfy { UInt64($0[0]) != nil })
    #expect(lines[0][1] == "gpuFlush")
    #expect(lines[0][2] == "307200")
    #expect(lines[1][1] == "present")
    #expect(lines[1][2] == "0")
}

@Test func disabledSharedTraceIsNilSoRecordingIsANoOp() {
    #expect(LatencyTrace.shared == nil)
    LatencyTrace.shared?.record(.inputKey, 4)
    LatencyTrace.shared?.record(.captureChanged, 12)
}

@Test func concurrentRecordsFromSeveralThreadsLoseNothing() throws {
    let path = tempTracePath()
    defer { try? FileManager.default.removeItem(atPath: path) }
    let trace = try LatencyTrace(path: path)
    let threads = 4
    let perThread = 500

    DispatchQueue.concurrentPerform(iterations: threads) { thread in
        for index in 0..<perThread {
            trace.record(.captureChanged, thread * perThread + index)
        }
    }
    trace.flush()

    let lines = try readFields(path)
    #expect(lines.count == threads * perThread)
    let details = Set(lines.compactMap { Int($0[2]) })
    #expect(details.count == threads * perThread)
    let stamps = lines.compactMap { UInt64($0[0]) }
    #expect(stamps == stamps.sorted())
}
