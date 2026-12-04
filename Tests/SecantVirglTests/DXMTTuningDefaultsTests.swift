import Foundation
import Testing
@testable import SecantVirgl

/// Tests for `DXMTTuningDefaults`, which sets the DXMT switches for the render server child process.
struct DXMTTuningDefaultsTests {
    private let names = DXMTTuningDefaults.variables

    @Test func emptyEnvironmentMapsAllThreeToOne() {
        let result = DXMTTuningDefaults.missing(in: [:])
        #expect(result == [
            "SECANT_DXMT_FAST_MATH": "1",
            "SECANT_DXMT_DEFER_QUERY_FLUSH": "1",
            "SECANT_DXMT_COALESCE_EMPTY_SIGNAL": "1",
        ])
    }

    @Test func presentZeroKeepsFastMathOffAndSetsTheOthers() {
        let result = DXMTTuningDefaults.missing(in: ["SECANT_DXMT_FAST_MATH": "0"])
        #expect(result["SECANT_DXMT_FAST_MATH"] == nil)
        #expect(result["SECANT_DXMT_DEFER_QUERY_FLUSH"] == "1")
        #expect(result["SECANT_DXMT_COALESCE_EMPTY_SIGNAL"] == "1")
        #expect(result.count == 2)
    }

    @Test func emptyStringValueCountsAsPresent() {
        let result = DXMTTuningDefaults.missing(in: ["SECANT_DXMT_DEFER_QUERY_FLUSH": ""])
        #expect(result["SECANT_DXMT_DEFER_QUERY_FLUSH"] == nil)
        #expect(result.count == 2)
    }

    @Test func anyOtherValueCountsAsPresent() {
        let result = DXMTTuningDefaults.missing(in: ["SECANT_DXMT_COALESCE_EMPTY_SIGNAL": "yes"])
        #expect(result["SECANT_DXMT_COALESCE_EMPTY_SIGNAL"] == nil)
        #expect(result.count == 2)
    }

    @Test func allThreePresentGivesEmptyResult() {
        var environment: [String: String] = [:]
        for name in names {
            environment[name] = "0"
        }
        #expect(DXMTTuningDefaults.missing(in: environment).isEmpty)
    }

    @Test func unrelatedVariablesAreIgnored() {
        let result = DXMTTuningDefaults.missing(in: [
            "PATH": "/usr/bin",
            "SECANT_GPU3D_TRACE": "1",
            "SECANT_DXMT_FAST_MATH_EXTRA": "0",
        ])
        #expect(result.count == 3)
        #expect(result["SECANT_DXMT_FAST_MATH"] == "1")
        #expect(result["PATH"] == nil)
    }

    @Test func variablesAreListedInOrder() {
        #expect(names == [
            "SECANT_DXMT_FAST_MATH",
            "SECANT_DXMT_DEFER_QUERY_FLUSH",
            "SECANT_DXMT_COALESCE_EMPTY_SIGNAL",
        ])
    }

    @Test func applySetsMissingNamesInOrderThroughSetter() {
        final class Recorder: @unchecked Sendable {
            var calls: [(String, String)] = []
        }
        let recorder = Recorder()
        DXMTTuningDefaults.apply(
            environment: ["SECANT_DXMT_DEFER_QUERY_FLUSH": "0"],
            setter: { name, value in recorder.calls.append((name, value)) }
        )
        #expect(recorder.calls.map(\.0) == ["SECANT_DXMT_FAST_MATH", "SECANT_DXMT_COALESCE_EMPTY_SIGNAL"])
        #expect(recorder.calls.map(\.1) == ["1", "1"])
    }

    @Test func applyWithAllPresentCallsSetterNever() {
        final class Counter: @unchecked Sendable {
            var count = 0
        }
        let counter = Counter()
        DXMTTuningDefaults.apply(
            environment: [
                "SECANT_DXMT_FAST_MATH": "1",
                "SECANT_DXMT_DEFER_QUERY_FLUSH": "1",
                "SECANT_DXMT_COALESCE_EMPTY_SIGNAL": "1",
            ],
            setter: { _, _ in counter.count += 1 }
        )
        #expect(counter.count == 0)
    }
}
