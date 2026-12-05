#if !DEBUG
import Darwin
import Foundation
import Testing

@testable import SecantMachine

/// Release-mode benchmarks for SecantMachine hot paths (Phase 0 baseline).
/// Run with: `swift test -c release --filter GamePerfMachineBenchmark`
@Suite("GamePerfMachineBenchmark", .serialized)
struct GamePerfMachineBenchmark {

    @Test("Control + MMIOStatistics (disabled) multi-vCPU hot exit path (4 and 8 threads)")
    func multiVCPUExitOverhead() {
        for cpuCount in [4, 8] {
            let control = Control()
            control.configure(cpuCount: cpuCount)
            let stats = MMIOStatistics() // disabled (default)
            let iterations = 200_000
            let group = DispatchGroup()

            let t0 = DispatchTime.now().uptimeNanoseconds
            for index in 0..<cpuCount {
                group.enter()
                DispatchQueue.global(qos: .userInteractive).async {
                    for i in 0..<iterations {
                        if control.shouldExit { break }
                        if control.isResetRequested { break }
                        control.countDataAbort(index)
                        stats.record(0x1004_3000 &+ UInt64(i & 0xF), isWrite: true)
                    }
                    group.leave()
                }
            }
            group.wait()
            let elapsed = DispatchTime.now().uptimeNanoseconds &- t0
            let totalOps = cpuCount * iterations
            let nsPerExit = Double(elapsed) / Double(totalOps)
            let mops = Double(totalOps) / (Double(elapsed) / 1_000_000_000.0) / 1_000_000.0
            print(String(format: "[perf] %-42@ %.1f ns/exit (%.2f M/s, total %.2f ms)",
                         "Control+MMIOStats(off) \(cpuCount) vCPUs" as NSString,
                         nsPerExit, mops, Double(elapsed) / 1_000_000.0))
            #expect(elapsed > 0)
        }
    }

    @Test("dataAbortLock contention under 4 concurrent vCPUs with 2 us MMIO body")
    func dataAbortLockContention() {
        let lock = Mutex()
        let threads = 4
        let iterations = 10_000
        let group = DispatchGroup()
        let resultsLock = NSLock()
        var waitSamples: [UInt64] = []
        waitSamples.reserveCapacity(threads * iterations)

        let t0 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<threads {
            group.enter()
            DispatchQueue.global(qos: .userInteractive).async {
                var localWaits: [UInt64] = []
                localWaits.reserveCapacity(iterations)
                for _ in 0..<iterations {
                    let w0 = DispatchTime.now().uptimeNanoseconds
                    lock.withLock {
                        let w1 = DispatchTime.now().uptimeNanoseconds
                        localWaits.append(w1 &- w0)
                        // Simulate ~2 us device MMIO work
                        let end = w1 &+ 2_000
                        while DispatchTime.now().uptimeNanoseconds < end {}
                    }
                }
                resultsLock.lock()
                waitSamples.append(contentsOf: localWaits)
                resultsLock.unlock()
                group.leave()
            }
        }
        group.wait()
        let elapsed = DispatchTime.now().uptimeNanoseconds &- t0
        let sorted = waitSamples.sorted()
        let p50 = Double(sorted[sorted.count / 2]) / 1_000.0
        let p99 = Double(sorted[(sorted.count * 99) / 100]) / 1_000.0
        let maxUs = Double(sorted.last ?? 0) / 1_000.0
        print(String(format: "[perf] %-42@ wait p50=%6.2f us  p99=%6.2f us  max=%7.2f us  total=%7.2f ms",
                     "dataAbortLock(Mutex) 4x2us MMIO" as NSString, p50, p99, maxUs, Double(elapsed) / 1_000_000.0))
        #expect(!sorted.isEmpty)

        // Compare against the new RWLock shared read path used by normal MMIO exits.
        let rwLock = RWLock()
        var rwSamples: [UInt64] = []
        rwSamples.reserveCapacity(threads * iterations)
        let rwT0 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<threads {
            group.enter()
            DispatchQueue.global(qos: .userInteractive).async {
                var localWaits: [UInt64] = []
                localWaits.reserveCapacity(iterations)
                for _ in 0..<iterations {
                    let w0 = DispatchTime.now().uptimeNanoseconds
                    rwLock.withReadLock {
                        let w1 = DispatchTime.now().uptimeNanoseconds
                        localWaits.append(w1 &- w0)
                        let end = w1 &+ 2_000
                        while DispatchTime.now().uptimeNanoseconds < end {}
                    }
                }
                resultsLock.lock()
                rwSamples.append(contentsOf: localWaits)
                resultsLock.unlock()
                group.leave()
            }
        }
        group.wait()
        let rwElapsed = DispatchTime.now().uptimeNanoseconds &- rwT0
        let rwSorted = rwSamples.sorted()
        let rwP50 = Double(rwSorted[rwSorted.count / 2]) / 1_000.0
        let rwP99 = Double(rwSorted[(rwSorted.count * 99) / 100]) / 1_000.0
        let rwMax = Double(rwSorted.last ?? 0) / 1_000.0
        print(String(format: "[perf] %-42@ wait p50=%6.2f us  p99=%6.2f us  max=%7.2f us  total=%7.2f ms",
                     "dataAbortLock(RWLock) 4x2us MMIO" as NSString, rwP50, rwP99, rwMax, Double(rwElapsed) / 1_000_000.0))
        #expect(!rwSorted.isEmpty)
    }

    @Test("startThread default QoS class check")
    func startThreadQoSBaseline() throws {
        let semaphore = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var qos: qos_class_t = QOS_CLASS_UNSPECIFIED }
        let box = Box()
        let thread = try startThread {
            box.qos = qos_class_self()
            semaphore.signal()
        }
        semaphore.wait()
        pthread_join(thread, nil)
        print(String(format: "[perf] %-42@ qos_class=0x%02x (USER_INTERACTIVE=0x21, USER_INITIATED=0x19, DEFAULT=0x15)",
                     "startThread current QoS" as NSString, box.qos.rawValue))
        #expect(box.qos != QOS_CLASS_UNSPECIFIED)
    }
}
#endif
