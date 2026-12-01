import Foundation
import Testing

@testable import SecantDisplay

/// A clock the tests move by hand: work scheduled on it runs when `advance` passes its due time.
private final class ManualClock {
    private struct Pending {
        let due: TimeInterval
        let work: () -> Void
        var cancelled = false
        var ran = false
    }

    private(set) var now: TimeInterval = 0
    private var pending: [Pending] = []

    /// The scheduler the debouncer receives: returns the cancel closure of the work item.
    func schedule(_ delay: TimeInterval, _ work: @escaping () -> Void) -> () -> Void {
        let index = pending.count
        pending.append(Pending(due: now + delay, work: work))
        return { [weak self] in self?.pending[index].cancelled = true }
    }

    /// Moves the clock on and runs every item that has come due, in the order they were scheduled.
    /// The small tolerance keeps sums of decimal steps from missing a deadline by rounding.
    func advance(by seconds: TimeInterval) {
        now += seconds
        var index = 0
        while index < pending.count {
            if !pending[index].cancelled, !pending[index].ran, pending[index].due <= now + 1e-9 {
                pending[index].ran = true
                let work = pending[index].work
                work()
            }
            index += 1
        }
    }
}

/// Collects the sizes a debouncer delivers.
private final class DeliveryLog {
    private(set) var sizes: [[Int]] = []

    func record(width: Int, height: Int) {
        sizes.append([width, height])
    }
}

@Suite("Display size debouncer")
struct DisplaySizeDebouncerTests {
    @Test("A single size is delivered once, when the 300 ms quiet period has passed")
    func singleSizeAfterQuietPeriod() {
        let clock = ManualClock()
        let log = DeliveryLog()
        let debouncer = DisplaySizeDebouncer(schedule: clock.schedule, deliver: log.record)

        debouncer.sizeChanged(width: 800, height: 600)
        clock.advance(by: 0.2)
        #expect(log.sizes.isEmpty)

        clock.advance(by: 0.1)
        #expect(log.sizes == [[800, 600]])

        clock.advance(by: 1)
        #expect(log.sizes == [[800, 600]])
    }

    @Test("Several rapid sizes make one call with the last size, 300 ms after the last change")
    func rapidSizesDeliverLastOnce() {
        let clock = ManualClock()
        let log = DeliveryLog()
        let debouncer = DisplaySizeDebouncer(schedule: clock.schedule, deliver: log.record)

        debouncer.sizeChanged(width: 800, height: 600)
        clock.advance(by: 0.1)
        debouncer.sizeChanged(width: 900, height: 700)
        clock.advance(by: 0.2)
        debouncer.sizeChanged(width: 1000, height: 800)
        clock.advance(by: 0.2)
        #expect(log.sizes.isEmpty)

        clock.advance(by: 0.1)
        #expect(log.sizes == [[1000, 800]])
    }

    @Test("A size that goes away and comes back inside the quiet period is delivered as the final size")
    func backAndForthDeliversFinal() {
        let clock = ManualClock()
        let log = DeliveryLog()
        let debouncer = DisplaySizeDebouncer(schedule: clock.schedule, deliver: log.record)

        debouncer.sizeChanged(width: 1280, height: 720)
        clock.advance(by: 0.1)
        debouncer.sizeChanged(width: 1600, height: 900)
        clock.advance(by: 0.1)
        debouncer.sizeChanged(width: 1280, height: 720)
        clock.advance(by: 0.3)
        #expect(log.sizes == [[1280, 720]])
    }

    @Test("A change after a delivery starts a new quiet period")
    func newChangeAfterDelivery() {
        let clock = ManualClock()
        let log = DeliveryLog()
        let debouncer = DisplaySizeDebouncer(schedule: clock.schedule, deliver: log.record)

        debouncer.sizeChanged(width: 800, height: 600)
        clock.advance(by: 0.3)
        #expect(log.sizes == [[800, 600]])

        debouncer.sizeChanged(width: 1024, height: 768)
        clock.advance(by: 0.2)
        #expect(log.sizes == [[800, 600]])

        clock.advance(by: 0.1)
        #expect(log.sizes == [[800, 600], [1024, 768]])
    }
}
