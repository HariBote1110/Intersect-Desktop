import Foundation

/// Turns host scroll deltas into whole wheel detents for the guest.
///
/// Trackpad deltas (precise, in points) are summed per axis: every
/// `pointsPerDetent` points is one detent, and the remainder is carried to the
/// next event. A sign change on an axis drops that axis's remainder, so a
/// reversal starts from zero. Mouse wheel deltas (lines) give one detent per
/// line, at least one for a non-zero delta, and keep no remainder.
///
/// Momentum-phase events are ignored: after the fingers lift, the system keeps
/// sending deltas, and passing them on runs away in the guest.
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

    /// Trackpad distance not yet turned into a detent, in points.
    private var remainderX: Double = 0
    private var remainderY: Double = 0

    public init() {}

    /// Adds one scroll event and returns the detents it completes.
    public mutating func add(deltaX: Double, deltaY: Double,
                             isPrecise: Bool, isMomentum: Bool) -> Detents {
        guard !isMomentum else { return .none }
        if isPrecise {
            let vertical = Self.precise(deltaY, remainder: &remainderY)
            let horizontal = Self.precise(deltaX, remainder: &remainderX)
            return Detents(vertical: vertical, horizontal: horizontal)
        }
        return Detents(vertical: Self.lines(deltaY), horizontal: Self.lines(deltaX))
    }

    /// Drops both remainders, for example when the window loses focus.
    public mutating func reset() {
        remainderX = 0
        remainderY = 0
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
