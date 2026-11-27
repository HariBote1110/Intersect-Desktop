import Foundation

/// Turns host scroll deltas into whole wheel detents for the guest.
///
/// Trackpad deltas (precise, in points) are summed per axis: every
/// `pointsPerDetent` points is one detent, and the remainder is carried to the
/// next event. A sign change on an axis drops that axis's remainder, so a
/// reversal starts from zero. Mouse wheel deltas (lines) give one detent per
/// line, at least one for a non-zero delta, and keep no remainder.
///
/// Momentum-phase events are ignored in detent mode: after the fingers lift, the
/// system keeps sending deltas, and passing them on runs away in the guest. In
/// high-resolution mode (an axis whose guest multiplier is above 1) momentum is
/// passed through, because fine units make the continued motion smooth.
///
/// Pure value logic with no AppKit, so it is unit tested directly.
public struct ScrollAccumulator: Equatable, Sendable {
    /// Points of trackpad travel that make one wheel detent.
    public static let pointsPerDetent: Double = 12

    /// Whole detents for each axis. Positive is up (vertical) and right
    /// (horizontal), the direction of a positive HID wheel or AC Pan value.
    public struct Detents: Equatable, Sendable {
        public var vertical: Int
        public var horizontal: Int

        public init(vertical: Int, horizontal: Int) {
            self.vertical = vertical
            self.horizontal = horizontal
        }

        public static let none = Detents(vertical: 0, horizontal: 0)
    }

    /// Whole wheel units for each axis. When one detent is one unit this is a
    /// count of detents.
    public typealias Units = Detents

    /// Which axes a trackpad gesture may move, as macOS locks a scroll to one
    /// axis. `undecided` until the gesture has travelled enough to tell, then
    /// `vertical`, `horizontal`, or `free` (both axes pass).
    public enum Rail: Equatable, Sendable {
        case undecided
        case vertical
        case horizontal
        case free
    }

    /// Points of travel after which a gesture's rail is decided.
    public static let lockTravel: Double = 4

    /// The rail of the current gesture. Starts `free`, so a caller that never
    /// signals `gestureBegan` gets both axes, as before.
    public private(set) var rail: Rail = .free

    /// Trackpad distance not yet turned into a detent or unit, in points.
    private var remainderX: Double = 0
    private var remainderY: Double = 0

    /// Sum of |dx| and |dy| for the precise, non-momentum events of this gesture.
    private var travelX: Double = 0
    private var travelY: Double = 0

    public init() {}

    /// Adds one scroll event and returns the whole units it completes on each
    /// axis.
    ///
    /// `horizontalUnitsPerDetent` and `verticalUnitsPerDetent` are the guest's
    /// units per detent for each axis: 1 for a classic wheel, 120 once the guest
    /// has set its resolution multiplier. An axis at 1 gives detents as before,
    /// with momentum ignored. An axis above 1 is high-resolution: precise deltas
    /// give `points / 12 * unitsPerDetent` units, line deltas give
    /// `lines * unitsPerDetent`, and momentum passes through.
    ///
    /// `gestureBegan` marks the first event of a new trackpad gesture. It starts
    /// the rail over and drops both remainders. Precise events then follow the
    /// rail (see `Rail`); line events never do.
    public mutating func add(deltaX: Double, deltaY: Double,
                             isPrecise: Bool, isMomentum: Bool,
                             horizontalUnitsPerDetent: Int = 1,
                             verticalUnitsPerDetent: Int = 1,
                             gestureBegan: Bool = false) -> Units {
        if gestureBegan {
            reset()
            rail = .undecided
        }
        var passesVertical = true
        var passesHorizontal = true
        if isPrecise {
            if !isMomentum {
                travelX += abs(deltaX)
                travelY += abs(deltaY)
            }
            if rail == .undecided, travelX + travelY >= Self.lockTravel {
                rail = Self.classify(travelX: travelX, travelY: travelY)
            }
            switch rail {
            case .undecided:
                // Before the decision only the larger axis passes; a tie is vertical.
                passesVertical = travelY >= travelX
                passesHorizontal = !passesVertical
            case .vertical:
                passesHorizontal = false
            case .horizontal:
                passesVertical = false
            case .free:
                break
            }
        }
        let vertical = Self.axis(passesVertical ? deltaY : 0, remainder: &remainderY,
                                 isPrecise: isPrecise, isMomentum: isMomentum,
                                 unitsPerDetent: verticalUnitsPerDetent)
        let horizontal = Self.axis(passesHorizontal ? deltaX : 0, remainder: &remainderX,
                                   isPrecise: isPrecise, isMomentum: isMomentum,
                                   unitsPerDetent: horizontalUnitsPerDetent)
        return Units(vertical: vertical, horizontal: horizontal)
    }

    /// Drops both remainders and the gesture's travel, for example when the
    /// window loses focus. The rail returns to `free`, as on a new accumulator.
    public mutating func reset() {
        remainderX = 0
        remainderY = 0
        travelX = 0
        travelY = 0
        rail = .free
    }

    /// A gesture is vertical when its vertical travel is at least twice its
    /// horizontal travel, horizontal in the mirror case, and free otherwise.
    private static func classify(travelX: Double, travelY: Double) -> Rail {
        if travelY >= 2 * travelX { return .vertical }
        if travelX >= 2 * travelY { return .horizontal }
        return .free
    }

    /// One axis of `add`. Detent mode (`unitsPerDetent` 1) is the original
    /// behaviour; high-resolution mode scales the points into units.
    private static func axis(_ delta: Double, remainder: inout Double, isPrecise: Bool,
                             isMomentum: Bool, unitsPerDetent: Int) -> Int {
        if unitsPerDetent > 1 {
            guard isPrecise else { return lines(delta) * unitsPerDetent }
            return preciseUnits(delta, remainder: &remainder, unitsPerDetent: unitsPerDetent)
        }
        guard !isMomentum else { return 0 }
        return isPrecise ? precise(delta, remainder: &remainder) : lines(delta)
    }

    /// Converts points to units and returns the whole units. The fraction is
    /// kept in points, so a change of multiplier mid-gesture stays consistent.
    /// A total within 1e-9 of a whole unit counts as that unit, so that
    /// floating-point rounding cannot lose one.
    private static func preciseUnits(_ delta: Double, remainder: inout Double,
                                     unitsPerDetent: Int) -> Int {
        if remainder * delta < 0 {
            remainder = 0
        }
        let pointsPerUnit = pointsPerDetent / Double(unitsPerDetent)
        let total = remainder + delta
        let exact = total / pointsPerUnit
        let nearest = exact.rounded()
        let units = abs(exact - nearest) < 1e-9 ? nearest : exact.rounded(.towardZero)
        remainder = total - units * pointsPerUnit
        return Int(units)
    }

    private static func precise(_ delta: Double, remainder: inout Double) -> Int {
        if remainder * delta < 0 {
            remainder = 0
        }
        remainder += delta
        let detents = (remainder / pointsPerDetent).rounded(.towardZero)
        remainder -= detents * pointsPerDetent
        return Int(detents)
    }

    private static func lines(_ delta: Double) -> Int {
        guard delta != 0 else { return 0 }
        let count = max(1, Int(abs(delta).rounded()))
        return delta > 0 ? count : -count
    }
}
