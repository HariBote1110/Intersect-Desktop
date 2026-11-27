import Testing

@testable import VMMCore

@Suite("Scroll accumulator turns host scroll deltas into wheel detents")
struct ScrollAccumulatorTests {
    @Test("Precise deltas below one detent sum to detents at the named point count")
    func preciseSmallDeltasSum() {
        var accumulator = ScrollAccumulator()
        let step = ScrollAccumulator.pointsPerDetent / 3
        #expect(accumulator.add(deltaX: 0, deltaY: step, isPrecise: true, isMomentum: false).vertical == 0)
        #expect(accumulator.add(deltaX: 0, deltaY: step, isPrecise: true, isMomentum: false).vertical == 0)
        #expect(accumulator.add(deltaX: 0, deltaY: step, isPrecise: true, isMomentum: false).vertical == 1)
    }

    @Test("The named detent size is 12 points")
    func detentSizeConstant() {
        #expect(ScrollAccumulator.pointsPerDetent == 12)
    }

    @Test("The remainder carries forward to the next event")
    func remainderCarries() {
        var accumulator = ScrollAccumulator()
        #expect(accumulator.add(deltaX: 0, deltaY: 30, isPrecise: true, isMomentum: false).vertical == 2)
        #expect(accumulator.add(deltaX: 0, deltaY: 5, isPrecise: true, isMomentum: false).vertical == 0)
        #expect(accumulator.add(deltaX: 0, deltaY: 1, isPrecise: true, isMomentum: false).vertical == 1)
        #expect(accumulator.add(deltaX: 0, deltaY: 6, isPrecise: true, isMomentum: false).vertical == 0)
        #expect(accumulator.add(deltaX: 0, deltaY: 6, isPrecise: true, isMomentum: false).vertical == 1)
    }

    @Test("A sign change discards the remainder of the opposite direction")
    func signChangeResets() {
        var accumulator = ScrollAccumulator()
        // 10 points are kept as remainder. Reversing by 5 must start afresh:
        // a kept 10 would give 5 and then -2 (no detent), a reset gives -12 (one detent).
        #expect(accumulator.add(deltaX: 0, deltaY: 10, isPrecise: true, isMomentum: false).vertical == 0)
        #expect(accumulator.add(deltaX: 0, deltaY: -5, isPrecise: true, isMomentum: false).vertical == 0)
        #expect(accumulator.add(deltaX: 0, deltaY: -7, isPrecise: true, isMomentum: false).vertical == -1)
    }

    @Test("Non-precise line deltas give one detent per line, at least one for a non-zero delta")
    func nonPreciseLines() {
        var accumulator = ScrollAccumulator()
        #expect(accumulator.add(deltaX: 0, deltaY: 1, isPrecise: false, isMomentum: false).vertical == 1)
        #expect(accumulator.add(deltaX: 0, deltaY: -3, isPrecise: false, isMomentum: false).vertical == -3)
        #expect(accumulator.add(deltaX: 0, deltaY: 0.4, isPrecise: false, isMomentum: false).vertical == 1)
        #expect(accumulator.add(deltaX: 0, deltaY: 2.6, isPrecise: false, isMomentum: false).vertical == 3)
        #expect(accumulator.add(deltaX: 0, deltaY: 0, isPrecise: false, isMomentum: false) == .none)
    }

    @Test("Momentum-phase events are ignored and do not accumulate")
    func momentumIgnored() {
        var accumulator = ScrollAccumulator()
        #expect(accumulator.add(deltaX: 0, deltaY: 100, isPrecise: true, isMomentum: true) == .none)
        #expect(accumulator.add(deltaX: 0, deltaY: 12, isPrecise: true, isMomentum: false).vertical == 1)
    }

    @Test("Horizontal deltas accumulate independently of vertical ones")
    func horizontalIndependent() {
        var accumulator = ScrollAccumulator()
        #expect(accumulator.add(deltaX: 12, deltaY: 6, isPrecise: true, isMomentum: false)
            == ScrollAccumulator.Detents(vertical: 0, horizontal: 1))
        #expect(accumulator.add(deltaX: 0, deltaY: 6, isPrecise: true, isMomentum: false)
            == ScrollAccumulator.Detents(vertical: 1, horizontal: 0))
    }

    @Test("Reset clears both remainders")
    func resetClears() {
        var accumulator = ScrollAccumulator()
        _ = accumulator.add(deltaX: 11, deltaY: 11, isPrecise: true, isMomentum: false)
        accumulator.reset()
        #expect(accumulator.add(deltaX: 1, deltaY: 1, isPrecise: true, isMomentum: false) == .none)
    }
}
