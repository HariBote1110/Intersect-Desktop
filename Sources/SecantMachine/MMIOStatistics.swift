import Foundation
import Synchronization

/// Per-address MMIO access counts, collected only when `--trace-mmio-stats` is
/// given. One entry per guest physical address keeps the table small: the guest
/// only exposes a handful of registers.
package final class MMIOStatistics: @unchecked Sendable {
    package struct Entry {
        package var reads = 0
        package var writes = 0
        package var total: Int { reads + writes }
    }

    private let mutex = Mutex()
    private let enabledFlag = Atomic<Bool>(false)

    package init() {}
    private var entries: [UInt64: Entry] = [:]

    package var isEnabled: Bool { enabledFlag.load(ordering: .acquiring) }

    package func enable() { enabledFlag.store(true, ordering: .releasing) }

    package func record(_ address: UInt64, isWrite: Bool) {
        guard enabledFlag.load(ordering: .relaxed) else { return }
        mutex.withLock {
            var entry = entries[address] ?? Entry()
            if isWrite { entry.writes += 1 } else { entry.reads += 1 }
            entries[address] = entry
        }
    }

    /// The most frequently accessed addresses, highest count first.
    package func top(_ limit: Int) -> [(address: UInt64, entry: Entry)] {
        mutex.withLock {
            entries.sorted { first, second in
                if first.value.total != second.value.total { return first.value.total > second.value.total }
                return first.key < second.key
            }
            .prefix(limit)
            .map { (address: $0.key, entry: $0.value) }
        }
    }

    package func totalAccesses() -> Int {
        mutex.withLock { entries.values.reduce(0) { $0 + $1.total } }
    }

    package func distinctAddresses() -> Int {
        mutex.withLock { entries.count }
    }

    /// V4e: drops every counter at a warm-reset boundary, so the end-of-run
    /// summary describes the boot that is running, not the sum of all of them.
    package func clear() {
        mutex.withLock { entries.removeAll(keepingCapacity: true) }
    }
}
