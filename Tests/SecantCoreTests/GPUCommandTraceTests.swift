import Foundation
import Testing
@testable import SecantCore

@Suite("GPUCommandTrace switch and sampling")
struct GPUCommandTraceTests {

    @Test("SECANT_GPU3D_TRACE is off when unset, empty or 0, and on otherwise")
    func environmentSwitch() {
        #expect(GPUCommandTrace.make(environment: [:], sink: { _ in }) == nil)
        #expect(GPUCommandTrace.make(environment: ["SECANT_GPU3D_TRACE": ""], sink: { _ in }) == nil)
        #expect(GPUCommandTrace.make(environment: ["SECANT_GPU3D_TRACE": "0"], sink: { _ in }) == nil)
        #expect(GPUCommandTrace.make(environment: ["SECANT_GPU3D_TRACE": "1"], sink: { _ in }) != nil)
    }

    @Test("the first 200 occurrences are written, then every 1000th")
    func sampling() {
        #expect(GPUCommandTrace.isWritten(occurrence: 1))
        #expect(GPUCommandTrace.isWritten(occurrence: 200))
        #expect(!GPUCommandTrace.isWritten(occurrence: 201))
        #expect(!GPUCommandTrace.isWritten(occurrence: 999))
        #expect(GPUCommandTrace.isWritten(occurrence: 1000))
        #expect(!GPUCommandTrace.isWritten(occurrence: 1001))
        #expect(GPUCommandTrace.isWritten(occurrence: 2000))
    }

    @Test("a short request reads its missing arguments as zero rather than trapping")
    func shortRequest() {
        let text = GPUCommandTrace.arguments(VirtioGPU.Command.resourceCreate3D, [0, 0, 0])
        #expect(text.contains("res=0"))
        #expect(text.contains("0x0"))
    }

    @Test("replies are named; an unknown reply is written in hex")
    func replyNames() {
        #expect(GPUCommandTrace.replyName(0x1100) == "OK_NODATA")
        #expect(GPUCommandTrace.replyName(0x1203) == "0x1203")
    }

    @Test("the frame hash is FNV-1a over every 64th row, so it is cheap and sees a change in row 0 and row 64")
    func frameHashSamplesEvery64thRow() {
        // FNV-1a 64 of one byte 0x61 and of the empty input, from the published test vectors.
        #expect(GPUCommandTrace.frameHash([0x61], rowBytes: 1, height: 1) == 0xaf63_dc4c_8601_ec8c)
        #expect(GPUCommandTrace.frameHash([], rowBytes: 0, height: 0) == 0xcbf2_9ce4_8422_2325)

        let rowBytes = 4
        let height = 128
        var frame = [UInt8](repeating: 0, count: rowBytes * height)
        let base = GPUCommandTrace.frameHash(frame, rowBytes: rowBytes, height: height)

        frame[1 * rowBytes] = 0xFF            // row 1 is not sampled
        #expect(GPUCommandTrace.frameHash(frame, rowBytes: rowBytes, height: height) == base)

        frame[64 * rowBytes] = 0xFF           // row 64 is sampled
        #expect(GPUCommandTrace.frameHash(frame, rowBytes: rowBytes, height: height) != base)
    }

    @Test("a scanout frame is logged when its hash changes, and unchanged flushes are counted at 1, 2, 4, ...")
    func scanoutFrameLogsChangesAndCounts() {
        var lines: [String] = []
        let trace = GPUCommandTrace(sink: { lines.append($0) })
        for _ in 0..<3 { trace.scanoutFrame(resourceID: 13, hash: 0xAA) }
        trace.scanoutFrame(resourceID: 13, hash: 0xBB)
        trace.scanoutFrame(resourceID: 14, hash: 0xAA)

        let frameLines = lines.filter { $0.hasPrefix("gpu3d: BLOB_SCANOUT frame ") }
        #expect(frameLines.count == 5)
        #expect(frameLines[0].contains("res=13") && frameLines[0].contains("first"))
        #expect(frameLines[1].contains("res=13") && frameLines[1].contains("unchanged=1"))
        #expect(frameLines[2].contains("res=13") && frameLines[2].contains("unchanged=2"))
        #expect(frameLines[3].contains("res=13") && frameLines[3].contains("changed") && frameLines[3].contains("hash=0x00000000000000bb"))
        #expect(frameLines[4].contains("res=14") && frameLines[4].contains("first"))
    }
}
