import Dispatch
import Synchronization
import Testing

@testable import SecantCore

@Test func freshSignalFlagHasNoRequest() {
    let flag = PendingSignalFlag()
    let pending = flag.consume()
    #expect(!pending)
}

@Test func raisedSignalFlagIsConsumedOnce() {
    let flag = PendingSignalFlag()
    flag.raise()
    let first = flag.consume()
    let second = flag.consume()
    #expect(first)
    #expect(!second)
}

@Test func repeatedSignalRaisesCoalesce() {
    let flag = PendingSignalFlag()
    for _ in 0..<8 { flag.raise() }
    let first = flag.consume()
    let second = flag.consume()
    #expect(first)
    #expect(!second)
}

@Test func concurrentSignalRaisesAndConsumes() {
    let flag = PendingSignalFlag()
    let producerDone = Atomic(false)
    let workers = DispatchGroup()
    DispatchQueue.global().async(group: workers) {
        for _ in 0..<100_000 { flag.raise() }
        producerDone.store(true, ordering: .releasing)
    }

    var sawRequest = false
    while !producerDone.load(ordering: .acquiring) {
        if flag.consume() { sawRequest = true }
    }
    // Drain a request that arrived after the consumer's last loop iteration.
    if flag.consume() { sawRequest = true }
    workers.wait()

    #expect(sawRequest)
    let pending = flag.consume()
    #expect(!pending)
}
