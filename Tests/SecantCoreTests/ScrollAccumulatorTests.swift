import Testing

@testable import SecantCore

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

    /// With a high-resolution multiplier one 12-point detent is 120 units.
    @Test("High-resolution mode turns 12 points into 120 units")
    func highResolutionDetent() {
        var accumulator = ScrollAccumulator()
        #expect(accumulator.add(deltaX: 0, deltaY: 12, isPrecise: true, isMomentum: false,
                                verticalUnitsPerDetent: 120).vertical == 120)
    }

    /// Ten steps of 1.3 points are 13 points, which is 130 units. The expected
    /// value comes from the formula, not from a hand count.
    @Test("Fine deltas carry a fractional remainder in units")
    func highResolutionCarries() {
        var accumulator = ScrollAccumulator()
        var total = 0
        for _ in 0..<10 {
            total += accumulator.add(deltaX: 0, deltaY: 1.3, isPrecise: true, isMomentum: false,
                                     verticalUnitsPerDetent: 120).vertical
        }
        let expected = Int((10 * 1.3 / ScrollAccumulator.pointsPerDetent * 120).rounded())
        #expect(expected == 130)
        #expect(total == expected)
    }

    @Test("High-resolution mode passes momentum through, detent mode still ignores it")
    func momentumPassedInUnits() {
        var fine = ScrollAccumulator()
        #expect(fine.add(deltaX: 0, deltaY: 12, isPrecise: true, isMomentum: true,
                         verticalUnitsPerDetent: 120).vertical == 120)

        var coarse = ScrollAccumulator()
        #expect(coarse.add(deltaX: 0, deltaY: 100, isPrecise: true, isMomentum: true) == .none)
    }

    /// The remainder after 0.15 points is 0.05 points (half a unit). Reversing by
    /// 0.1 points must start afresh: a kept 0.05 gives -0.5 and truncates to 0,
    /// a reset gives -1 unit.
    @Test("A sign change drops the remainder in high-resolution mode too")
    func signChangeInUnits() {
        var accumulator = ScrollAccumulator()
        #expect(accumulator.add(deltaX: 0, deltaY: 0.15, isPrecise: true, isMomentum: false,
                                verticalUnitsPerDetent: 120).vertical == 1)
        #expect(accumulator.add(deltaX: 0, deltaY: -0.1, isPrecise: true, isMomentum: false,
                                verticalUnitsPerDetent: 120).vertical == -1)
    }

    @Test("Line deltas give the units of one detent per line in high-resolution mode")
    func linesInUnits() {
        var accumulator = ScrollAccumulator()
        #expect(accumulator.add(deltaX: 0, deltaY: 1, isPrecise: false, isMomentum: false,
                                verticalUnitsPerDetent: 120).vertical == 120)
        #expect(accumulator.add(deltaX: 0, deltaY: -2.6, isPrecise: false, isMomentum: false,
                                verticalUnitsPerDetent: 120).vertical == -360)
    }

    @Test("Each axis uses its own units per detent")
    func perAxisUnits() {
        var accumulator = ScrollAccumulator()
        #expect(accumulator.add(deltaX: 12, deltaY: 12, isPrecise: true, isMomentum: false,
                                horizontalUnitsPerDetent: 120, verticalUnitsPerDetent: 1)
            == ScrollAccumulator.Detents(vertical: 1, horizontal: 120))
    }

    @Test("Reset clears both remainders")
    func resetClears() {
        var accumulator = ScrollAccumulator()
        _ = accumulator.add(deltaX: 11, deltaY: 11, isPrecise: true, isMomentum: false)
        accumulator.reset()
        #expect(accumulator.add(deltaX: 1, deltaY: 1, isPrecise: true, isMomentum: false) == .none)
    }

    /// Twenty events of (dx 1, dy -3) in units mode: the vertical total is the
    /// formula Σdy / 12 * 120, the horizontal drift is dropped.
    @Test("A vertical gesture locks to the vertical rail and sends no horizontal")
    func verticalGestureLocks() {
        var accumulator = ScrollAccumulator()
        var vertical = 0
        var horizontal = 0
        for index in 0..<20 {
            let units = accumulator.add(deltaX: 1, deltaY: -3, isPrecise: true, isMomentum: false,
                                        horizontalUnitsPerDetent: 120, verticalUnitsPerDetent: 120,
                                        gestureBegan: index == 0)
            vertical += units.vertical
            horizontal += units.horizontal
        }
        let expected = Int((20 * -3 / ScrollAccumulator.pointsPerDetent * 120).rounded())
        #expect(expected == -600)
        #expect(vertical == expected)
        #expect(horizontal == 0)
        #expect(accumulator.rail == .vertical)
    }

    @Test("A horizontal gesture locks to the horizontal rail and sends no vertical")
    func horizontalGestureLocks() {
        var accumulator = ScrollAccumulator()
        var vertical = 0
        var horizontal = 0
        for index in 0..<20 {
            let units = accumulator.add(deltaX: 3, deltaY: -1, isPrecise: true, isMomentum: false,
                                        horizontalUnitsPerDetent: 120, verticalUnitsPerDetent: 120,
                                        gestureBegan: index == 0)
            vertical += units.vertical
            horizontal += units.horizontal
        }
        let expected = Int((20 * 3 / ScrollAccumulator.pointsPerDetent * 120).rounded())
        #expect(expected == 600)
        #expect(horizontal == expected)
        #expect(vertical == 0)
        #expect(accumulator.rail == .horizontal)
    }

    @Test("A diagonal gesture stays free and passes both axes")
    func diagonalStaysFree() {
        var accumulator = ScrollAccumulator()
        var vertical = 0
        var horizontal = 0
        for index in 0..<20 {
            let units = accumulator.add(deltaX: 2, deltaY: -3, isPrecise: true, isMomentum: false,
                                        horizontalUnitsPerDetent: 120, verticalUnitsPerDetent: 120,
                                        gestureBegan: index == 0)
            vertical += units.vertical
            horizontal += units.horizontal
        }
        #expect(vertical == Int((20 * -3 / ScrollAccumulator.pointsPerDetent * 120).rounded()))
        #expect(horizontal == Int((20 * 2 / ScrollAccumulator.pointsPerDetent * 120).rounded()))
        #expect(accumulator.rail == .free)
    }

    /// Before the gesture is decided only the larger axis passes. Here dy is
    /// larger after the first event (travel 3, undecided), so dx is dropped.
    /// The second event brings travel to 4 with equal axes, which is free.
    @Test("Before the gesture is decided only the larger axis passes")
    func undecidedPassesDominantAxis() {
        var accumulator = ScrollAccumulator()
        let first = accumulator.add(deltaX: 1, deltaY: -2, isPrecise: true, isMomentum: false,
                                    horizontalUnitsPerDetent: 120, verticalUnitsPerDetent: 120,
                                    gestureBegan: true)
        #expect(first == ScrollAccumulator.Detents(vertical: -20, horizontal: 0))
        #expect(accumulator.rail == .undecided)

        let second = accumulator.add(deltaX: 1, deltaY: 0, isPrecise: true, isMomentum: false,
                                     horizontalUnitsPerDetent: 120, verticalUnitsPerDetent: 120)
        #expect(second == ScrollAccumulator.Detents(vertical: 0, horizontal: 10))
        #expect(accumulator.rail == .free)
    }

    @Test("Momentum after a vertical lock carries no horizontal")
    func momentumFollowsRail() {
        var accumulator = ScrollAccumulator()
        _ = accumulator.add(deltaX: 1, deltaY: -3, isPrecise: true, isMomentum: false,
                            horizontalUnitsPerDetent: 120, verticalUnitsPerDetent: 120,
                            gestureBegan: true)
        let momentum = accumulator.add(deltaX: 5, deltaY: -5, isPrecise: true, isMomentum: true,
                                       horizontalUnitsPerDetent: 120, verticalUnitsPerDetent: 120)
        #expect(momentum == ScrollAccumulator.Detents(vertical: -50, horizontal: 0))
    }

    @Test("A new gesture began resets the rail")
    func gestureBeganResetsRail() {
        var accumulator = ScrollAccumulator()
        _ = accumulator.add(deltaX: 1, deltaY: -3, isPrecise: true, isMomentum: false,
                            horizontalUnitsPerDetent: 120, verticalUnitsPerDetent: 120,
                            gestureBegan: true)
        #expect(accumulator.rail == .vertical)
        let units = accumulator.add(deltaX: 3, deltaY: -1, isPrecise: true, isMomentum: false,
                                    horizontalUnitsPerDetent: 120, verticalUnitsPerDetent: 120,
                                    gestureBegan: true)
        #expect(units == ScrollAccumulator.Detents(vertical: 0, horizontal: 30))
        #expect(accumulator.rail == .horizontal)
    }

    /// A remainder of 11 points is kept. A new gesture drops it, so 1 more point
    /// is not a detent (12 would be).
    @Test("A new gesture began drops both remainders")
    func gestureBeganDropsRemainders() {
        var accumulator = ScrollAccumulator()
        #expect(accumulator.add(deltaX: 0, deltaY: 11, isPrecise: true, isMomentum: false,
                                gestureBegan: true).vertical == 0)
        #expect(accumulator.add(deltaX: 0, deltaY: 1, isPrecise: true, isMomentum: false,
                                gestureBegan: true).vertical == 0)
    }

    @Test("Mouse wheel line events ignore the rail")
    func lineEventsIgnoreRail() {
        var accumulator = ScrollAccumulator()
        _ = accumulator.add(deltaX: 1, deltaY: -3, isPrecise: true, isMomentum: false,
                            horizontalUnitsPerDetent: 120, verticalUnitsPerDetent: 120,
                            gestureBegan: true)
        let units = accumulator.add(deltaX: 1, deltaY: 0, isPrecise: false, isMomentum: false,
                                    horizontalUnitsPerDetent: 120, verticalUnitsPerDetent: 120)
        #expect(units == ScrollAccumulator.Detents(vertical: 0, horizontal: 120))
    }

    /// Without `gestureBegan` the rail stays free, so both axes pass as before.
    @Test("Without a gesture signal both axes pass as before")
    func noGestureSignalKeepsBothAxes() {
        var accumulator = ScrollAccumulator()
        var vertical = 0
        var horizontal = 0
        for _ in 0..<20 {
            let units = accumulator.add(deltaX: 1, deltaY: -3, isPrecise: true, isMomentum: false,
                                        horizontalUnitsPerDetent: 120, verticalUnitsPerDetent: 120)
            vertical += units.vertical
            horizontal += units.horizontal
        }
        #expect(vertical == Int((20 * -3 / ScrollAccumulator.pointsPerDetent * 120).rounded()))
        #expect(horizontal == Int((20 * 1 / ScrollAccumulator.pointsPerDetent * 120).rounded()))
        #expect(accumulator.rail == .free)
    }
}
