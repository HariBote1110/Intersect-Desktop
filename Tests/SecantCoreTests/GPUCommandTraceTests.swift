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
}
