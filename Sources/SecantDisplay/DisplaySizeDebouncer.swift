import Dispatch
import Foundation

/// Passes on a window size once it has stopped changing for a quiet period. A live resize
/// or a fullscreen change reports many sizes in a row; only the last one is delivered, after
/// the period has passed with no further change.
///
/// The clock is injected: `schedule` runs `work` after `delay` seconds and returns a closure
/// that cancels it. The default is the main dispatch queue (see `mainQueueScheduler`).
final class DisplaySizeDebouncer {
    typealias Scheduler = (_ delay: TimeInterval, _ work: @escaping () -> Void) -> () -> Void

    /// The quiet period: 300 ms.
    static let defaultDelay: TimeInterval = 0.3

    private let delay: TimeInterval
    private let schedule: Scheduler
    private let deliver: (_ width: Int, _ height: Int) -> Void
    /// Changes every time a size arrives. A delivery runs only if no later size has arrived,
    /// even when the scheduler ignores its cancel closure.
    private var generation = 0
    private var cancelPending: (() -> Void)?

    init(delay: TimeInterval = DisplaySizeDebouncer.defaultDelay,
         schedule: @escaping Scheduler = DisplaySizeDebouncer.mainQueueScheduler,
         deliver: @escaping (_ width: Int, _ height: Int) -> Void) {
        self.delay = delay
        self.schedule = schedule
        self.deliver = deliver
    }

    /// Records a size. Restarts the quiet period, so the size is delivered only if no other
    /// size arrives within `delay` seconds.
    func sizeChanged(width: Int, height: Int) {
        generation += 1
        let current = generation
        cancelPending?()
        cancelPending = schedule(delay) { [weak self] in
            guard let self, self.generation == current else { return }
            self.cancelPending = nil
            self.deliver(width, height)
        }
    }

    /// Runs the work on the main queue after the delay. The returned closure cancels it.
    static func mainQueueScheduler(_ delay: TimeInterval, _ work: @escaping () -> Void) -> () -> Void {
        let item = DispatchWorkItem(block: work)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return { item.cancel() }
    }
}
