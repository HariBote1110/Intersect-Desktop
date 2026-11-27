import Dispatch
import Foundation
import Testing

@testable import SecantCore

// Host side stress test for the NVMe I/O path. It drives the controller the way
// a Windows guest does: four I/O queue pairs, one MSI-X vector per pair, up to
// 32 outstanding 128 KiB transfers per queue on scattered PRP pages, and the
// controller's own executor or a test pool. Each driver thread waits for the
// MSI-X callback of its own vector, consumes completion entries by phase bit
// and writes the completion head doorbell. A queue that makes no progress for
// the stall limit fails the run instead of hanging it.

/// Shape of one stress run.
private struct StressShape {
    var workers: Int
    var completionEntries: Int
    var rounds: Int = 2
    var queues: Int = 4
    var depth: Int = 32
    var commandsPerQueue: Int = 128
    var submissionEntries: Int = 64
    /// Uses the controller's own executor instead of the test pool.
    var defaultExecutor = false
    /// How long a queue may wait without an interrupt before the run fails.
    var stallLimit: TimeInterval = 10
    /// Pages per transfer: PRP1 plus a PRP list. 32 is 128 KiB, 128 is 512 KiB.
    var pagesPerTransfer: Int = 32
    /// Status every completion must carry; 0 means success with data checked.
    var expectedStatus: UInt32 = 0
}

private let stressPageSize = 4096
private let stressBlockSize = 512
private let stressWordsPerPage = stressPageSize / 8
private let stressDeadline: TimeInterval = 60

/// Guest physical offsets used by the stress test.
private enum StressLayout {
    static let adminSubmission = 0x1000
    static let adminCompletion = 0x2000
    /// Per queue: submission ring page, then completion ring page.
    static let queueRegions = 0x3000
    /// Identify Controller data (one page), clear of the queue regions.
    static let identifyBuffer = 0xC000
    static let dataRegion = 0x10_0000
}

/// Outcome of one queue in one phase. Written only by the driver thread that
/// owns the queue, and read after the phase has finished.
private final class StressDriverResult: @unchecked Sendable {
    var counts: [Int] = []
    var failures: [String] = []
    var stalled = false
}

/// Guest RAM with 8-byte and 4-byte accessors addressed by guest physical address.
private final class StressRAM: @unchecked Sendable {
    static let base: UInt64 = 0x4000_0000

    let size: Int
    let pointer: UnsafeMutableRawPointer
    let memory: GuestMemory

    init(size: Int) {
        self.size = size
        pointer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: stressPageSize)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        memory = GuestMemory(base: Self.base, pointer: pointer, size: size)
    }

    deinit {
        pointer.deallocate()
    }

    private func offset(_ address: UInt64) -> Int {
        Int(address - Self.base)
    }

    func store32(_ value: UInt32, at address: UInt64) {
        pointer.storeBytes(of: value.littleEndian, toByteOffset: offset(address), as: UInt32.self)
    }

    func load32(at address: UInt64) -> UInt32 {
        UInt32(littleEndian: pointer.load(fromByteOffset: offset(address), as: UInt32.self))
    }

    func store64(_ value: UInt64, at address: UInt64) {
        pointer.storeBytes(of: value.littleEndian, toByteOffset: offset(address), as: UInt64.self)
    }

    func load64(at address: UInt64) -> UInt64 {
        UInt64(littleEndian: pointer.load(fromByteOffset: offset(address), as: UInt64.self))
    }

    func load8(at address: UInt64) -> UInt8 {
        pointer.load(fromByteOffset: offset(address), as: UInt8.self)
    }
}

/// A sparse backing file of the requested size, removed when the run ends.
private final class StressDisk: @unchecked Sendable {
    let path: String
    let fd: Int32

    init(bytes: Int) throws {
        let template = NSTemporaryDirectory() + "vmm-nvme-stress-XXXXXX"
        var templateBytes = Array(template.utf8CString)
        let descriptor = mkstemp(&templateBytes)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        path = String(cString: templateBytes)
        fd = descriptor
        guard ftruncate(descriptor, off_t(bytes)) == 0 else {
            close(descriptor)
            unlink(path)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    deinit {
        close(fd)
        unlink(path)
    }
}

/// Deterministic test pattern: every 8-byte word depends on the seed and index.
private func patternWord(seed: UInt64, index: Int) -> UInt64 {
    var value = (seed &* 0x9E37_79B9_7F4A_7C15) ^ (UInt64(index) &* 0xBF58_476D_1CE4_E5B9)
    value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
    value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
    return value ^ (value >> 31)
}

/// The driver side ring positions of one queue pair.
private final class QueueCursor: @unchecked Sendable {
    var sqTail = 0
    var sqHeadKnown = 0
    var cqHead = 0
    var phase = true
}

/// Owns the controller, the guest memory and the driver side layout.
private final class StressHarness: @unchecked Sendable {
    let shape: StressShape
    let ram: StressRAM
    let disk: StressDisk
    let pool: OperationQueue
    let controller: NVMeController
    /// One semaphore per MSI-X vector, signalled by the controller's message.
    let semaphores: [DispatchSemaphore]
    /// Guest addresses of each slot's data pages, in transfer order.
    private(set) var slotPages: [[UInt64]] = []
    /// Guest address of each slot's PRP list page.
    private(set) var slotLists: [UInt64] = []

    private var adminTail = 0
    private var adminHead = 0
    private var adminPhase = true
    private let cursors: [QueueCursor]

    private var totalCommands: Int { shape.queues * shape.commandsPerQueue }
    /// Blocks per transfer: 512 bytes each, so a page is eight blocks.
    private var transferBlocks: UInt32 { UInt32(shape.pagesPerTransfer * stressPageSize / stressBlockSize) }
    /// Pages per slot: the data pages followed by the PRP list page.
    private var pagesPerSlot: Int { shape.pagesPerTransfer + 1 }

    init(shape: StressShape) throws {
        self.shape = shape
        let slots = shape.queues * shape.depth
        let totalPages = slots * (shape.pagesPerTransfer + 1)
        ram = StressRAM(size: StressLayout.dataRegion + totalPages * stressPageSize)
        disk = try StressDisk(
            bytes: shape.queues * shape.commandsPerQueue * shape.pagesPerTransfer * stressPageSize
        )

        let pool = OperationQueue()
        pool.name = "vmm.nvme.stress"
        pool.maxConcurrentOperationCount = shape.workers
        self.pool = pool

        let executor: NVMeController.IOExecutor? = shape.defaultExecutor
            ? nil
            : { work in pool.addOperation { work() } }
        controller = try NVMeController(
            fileDescriptor: disk.fd,
            readOnly: false,
            memory: ram.memory,
            serial: "stress",
            ioExecutor: executor
        )
        let semaphores = (0..<16).map { _ in DispatchSemaphore(value: 0) }
        self.semaphores = semaphores
        cursors = (0..<shape.queues).map { _ in QueueCursor() }
        controller.connectMSI { _, data in
            let vector = Int(data) - 0x40
            guard (0..<16).contains(vector) else { return }
            semaphores[vector].signal()
        }

        // Scatter the pages: a seeded shuffle of the data region, so that the
        // PRP entries of one transfer are not contiguous in guest memory.
        let perSlot = shape.pagesPerTransfer + 1
        var order = Array(0..<totalPages)
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        for index in stride(from: totalPages - 1, to: 0, by: -1) {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let other = Int((state >> 11) % UInt64(index + 1))
            order.swapAt(index, other)
        }
        for slot in 0..<slots {
            let pages = (0..<perSlot).map { position in
                StressRAM.base + UInt64(StressLayout.dataRegion)
                    + UInt64(order[slot * perSlot + position] * stressPageSize)
            }
            slotPages.append(Array(pages.prefix(shape.pagesPerTransfer)))
            slotLists.append(pages[shape.pagesPerTransfer])
            for index in 1..<shape.pagesPerTransfer {
                ram.store64(pages[index], at: pages[shape.pagesPerTransfer] + UInt64((index - 1) * 8))
            }
        }
    }

    deinit {
        // Operations still queued would touch guest RAM after it is freed.
        pool.waitUntilAllOperationsAreFinished()
    }

    // MARK: - Driver side register access

    func ring(offset: Int, value: Int) {
        controller.barWrite(bar: 0, offset: UInt64(offset), size: 4, value: UInt64(value))
    }

    func writeWords(_ words: [UInt32], at address: UInt64) {
        for (index, word) in words.enumerated() {
            ram.store32(word, at: address + UInt64(index * 4))
        }
    }

    func submissionAddress(_ queue: Int) -> UInt64 {
        StressRAM.base + UInt64(StressLayout.queueRegions + queue * 0x2000)
    }

    func completionAddress(_ queue: Int) -> UInt64 {
        submissionAddress(queue) + 0x1000
    }

    /// Enables the controller and creates the queue pairs the way the driver
    /// does: completion queue first, then the submission queue.
    func bringUp() throws {
        for queue in 0..<shape.queues {
            let vector = queue + 1
            let base = UInt64(0x2000 + vector * 16)
            controller.barWrite(bar: 0, offset: base, size: 4, value: 0xFEE0_0000)
            controller.barWrite(bar: 0, offset: base + 4, size: 4, value: 0)
            controller.barWrite(bar: 0, offset: base + 8, size: 4, value: UInt64(0x40 + vector))
            controller.barWrite(bar: 0, offset: base + 12, size: 4, value: 0)
        }
        controller.capabilityWrite(capabilityIndex: 0, offset: 0, size: 2, value: 0x8000)

        let adminBase = StressRAM.base + UInt64(StressLayout.adminSubmission)
        controller.barWrite(bar: 0, offset: 0x24, size: 4, value: 7 | (7 << 16))
        controller.barWrite(bar: 0, offset: 0x28, size: 4, value: adminBase & 0xFFFF_FFFF)
        controller.barWrite(bar: 0, offset: 0x2C, size: 4, value: adminBase >> 32)
        let adminCompletion = StressRAM.base + UInt64(StressLayout.adminCompletion)
        controller.barWrite(bar: 0, offset: 0x30, size: 4, value: adminCompletion & 0xFFFF_FFFF)
        controller.barWrite(bar: 0, offset: 0x34, size: 4, value: adminCompletion >> 32)
        // EN, IOSQES = 6, IOCQES = 4.
        controller.barWrite(bar: 0, offset: 0x14, size: 4, value: 1 | (6 << 16) | (4 << 20))

        for queue in 0..<shape.queues {
            let qid = queue + 1
            let completionStatus = try adminCommand([
                0x05 | (1 << 16), 0, 0, 0, 0, 0,
                UInt32(completionAddress(queue) & 0xFFFF_FFFF), UInt32(completionAddress(queue) >> 32),
                0, 0,
                UInt32(shape.completionEntries - 1) << 16 | UInt32(qid),
                UInt32(qid) << 16 | 0b11,
            ])
            guard completionStatus == 0 else {
                throw StressSetupError.adminFailed(opcode: 0x05, status: completionStatus)
            }
            let submissionStatus = try adminCommand([
                0x01 | (2 << 16), 0, 0, 0, 0, 0,
                UInt32(submissionAddress(queue) & 0xFFFF_FFFF), UInt32(submissionAddress(queue) >> 32),
                0, 0,
                UInt32(shape.submissionEntries - 1) << 16 | UInt32(qid),
                UInt32(qid) << 16 | 0b1,
            ])
            guard submissionStatus == 0 else {
                throw StressSetupError.adminFailed(opcode: 0x01, status: submissionStatus)
            }
        }
    }

    enum StressSetupError: Error {
        case adminFailed(opcode: UInt8, status: UInt32)
    }

    /// Reads the Identify Controller data (CNS 1) and returns its MDTS byte.
    func identifyMDTS() throws -> UInt8 {
        let buffer = StressRAM.base + UInt64(StressLayout.identifyBuffer)
        let status = try adminCommand([
            0x06 | (3 << 16), 0, 0, 0, 0, 0,
            UInt32(buffer & 0xFFFF_FFFF), UInt32(buffer >> 32),
            0, 0, 1,
        ])
        guard status == 0 else {
            throw StressSetupError.adminFailed(opcode: 0x06, status: status)
        }
        return ram.load8(at: buffer + 0x4D)
    }

    /// Submits one admin command, waits for its completion (the controller
    /// posts admin completions inside the doorbell write) and acknowledges it.
    private func adminCommand(_ words: [UInt32]) throws -> UInt32 {
        writeWords(words, at: StressRAM.base + UInt64(StressLayout.adminSubmission + adminTail * 64))
        adminTail = (adminTail + 1) % 8
        ring(offset: 0x1000, value: adminTail)

        let statusWord = ram.load32(at: StressRAM.base + UInt64(StressLayout.adminCompletion + adminHead * 16 + 12))
        guard (statusWord & 0x10000 != 0) == adminPhase else {
            throw StressSetupError.adminFailed(opcode: UInt8(words[0] & 0xFF), status: 0xFFFF)
        }
        adminHead = (adminHead + 1) % 8
        if adminHead == 0 { adminPhase.toggle() }
        ring(offset: 0x1004, value: adminHead)
        return (statusWord >> 17) & 0x7FFF
    }

    // MARK: - Data

    func fill(slot: Int, seed: UInt64) {
        for (index, page) in slotPages[slot].enumerated() {
            for word in 0..<stressWordsPerPage {
                ram.store64(
                    patternWord(seed: seed, index: index * stressWordsPerPage + word),
                    at: page + UInt64(word * 8)
                )
            }
        }
    }

    /// Returns the first mismatching word, or nil when the slot holds the pattern.
    func firstMismatch(slot: Int, seed: UInt64) -> Int? {
        for (index, page) in slotPages[slot].enumerated() {
            for word in 0..<stressWordsPerPage {
                let expected = patternWord(seed: seed, index: index * stressWordsPerPage + word)
                if ram.load64(at: page + UInt64(word * 8)) != expected {
                    return index * stressWordsPerPage + word
                }
            }
        }
        return nil
    }

    // MARK: - Phases

    /// Runs one write or read phase over every command, one driver thread per
    /// queue, and returns the per queue outcome.
    func runPhase(write: Bool, round: Int) -> [StressDriverResult] {
        let group = DispatchGroup()
        let results = (0..<shape.queues).map { _ in StressDriverResult() }
        for queue in 0..<shape.queues {
            group.enter()
            let thread = Thread { [self] in
                drive(queue: queue, write: write, round: round, result: results[queue])
                group.leave()
            }
            thread.stackSize = 1 << 20
            thread.start()
        }
        group.wait()
        return results
    }

    /// The guest driver for one queue pair: submits while slots and submission
    /// ring space are free, consumes completions by phase, rings both doorbells
    /// and sleeps on its MSI-X vector when nothing is ready.
    private func drive(queue: Int, write: Bool, round: Int, result: StressDriverResult) {
        let qid = queue + 1
        let sqBase = submissionAddress(queue)
        let cqBase = completionAddress(queue)
        let sqEntries = shape.submissionEntries
        let cqEntries = shape.completionEntries
        let deadline = Date().addingTimeInterval(stressDeadline)

        // The ring positions outlive the phase: the controller keeps its own.
        let cursor = cursors[queue]
        var sqTail = cursor.sqTail
        var sqHeadKnown = cursor.sqHeadKnown
        var cqHead = cursor.cqHead
        var phase = cursor.phase
        defer {
            cursor.sqTail = sqTail
            cursor.sqHeadKnown = sqHeadKnown
            cursor.cqHead = cqHead
            cursor.phase = phase
        }
        var freeSlots = Array(0..<shape.depth)
        // Local command index in flight under each slot identifier, or -1.
        var slotCommand = [Int](repeating: -1, count: shape.depth)
        var nextIndex = 0
        var completed = 0
        result.counts = [Int](repeating: 0, count: shape.commandsPerQueue)

        while completed < shape.commandsPerQueue {
            guard Date() < deadline else {
                result.failures.append("deadline passed with \(completed) completions")
                result.stalled = true
                return
            }

            var submitted = false
            while nextIndex < shape.commandsPerQueue, !freeSlots.isEmpty,
                  (sqTail + 1) % sqEntries != sqHeadKnown {
                let slot = freeSlots.removeLast()
                let local = nextIndex
                nextIndex += 1
                let command = round * totalCommands + queue * shape.commandsPerQueue + local
                let global = queue * shape.depth + slot
                let seed = UInt64(command + 1)
                if write {
                    fill(slot: global, seed: seed)
                }

                let blockOffset = UInt64(queue * shape.commandsPerQueue + local) * UInt64(transferBlocks)
                var words = [UInt32](repeating: 0, count: 16)
                words[0] = (write ? 0x01 : 0x02) | (UInt32(slot) << 16)
                words[1] = 1
                let prp1 = slotPages[global][0]
                let list = slotLists[global]
                words[6] = UInt32(truncatingIfNeeded: prp1)
                words[7] = UInt32(prp1 >> 32)
                words[8] = UInt32(truncatingIfNeeded: list)
                words[9] = UInt32(list >> 32)
                words[10] = UInt32(truncatingIfNeeded: blockOffset)
                words[11] = UInt32(blockOffset >> 32)
                words[12] = transferBlocks - 1
                writeWords(words, at: sqBase + UInt64(sqTail * 64))

                sqTail = (sqTail + 1) % sqEntries
                slotCommand[slot] = local
                submitted = true
            }
            if submitted {
                ring(offset: 0x1000 + qid * 8, value: sqTail)
            }

            var consumed = 0
            while true {
                let entry = cqBase + UInt64(cqHead * 16)
                let statusWord = ram.load32(at: entry + 12)
                guard (statusWord & 0x10000 != 0) == phase else { break }
                let lower = ram.load32(at: entry + 8)
                let completionQueue = Int(lower >> 16)
                sqHeadKnown = Int(lower & 0xFFFF)
                let commandID = Int(statusWord & 0xFFFF)
                let status = (statusWord >> 17) & 0x7FFF

                cqHead = (cqHead + 1) % cqEntries
                if cqHead == 0 { phase.toggle() }
                consumed += 1

                guard commandID < shape.depth, slotCommand[commandID] >= 0 else {
                    result.failures.append("queue \(qid): completion for idle identifier \(commandID)")
                    continue
                }
                let local = slotCommand[commandID]
                slotCommand[commandID] = -1
                freeSlots.append(commandID)
                completed += 1
                result.counts[local] += 1

                if completionQueue != qid {
                    result.failures.append("queue \(qid): completion names queue \(completionQueue)")
                }
                if status != shape.expectedStatus {
                    result.failures.append(
                        "queue \(qid): command \(local) status \(status), expected \(shape.expectedStatus)"
                    )
                }
                if !write, status == 0, shape.expectedStatus == 0 {
                    let global = queue * shape.depth + commandID
                    let command = round * totalCommands + queue * shape.commandsPerQueue + local
                    if let mismatch = firstMismatch(slot: global, seed: UInt64(command + 1)) {
                        result.failures.append("queue \(qid): command \(local) data mismatch at word \(mismatch)")
                    }
                }
            }
            if consumed > 0 {
                ring(offset: 0x1000 + qid * 8 + 4, value: cqHead)
                continue
            }

            // Nothing to consume: sleep until this queue's MSI-X vector fires.
            if semaphores[qid].wait(timeout: .now() + shape.stallLimit) == .timedOut {
                result.failures.append(
                    "queue \(qid) stalled: \(completed) of \(shape.commandsPerQueue) completed,"
                    + " no interrupt for \(shape.stallLimit) s"
                )
                result.stalled = true
                return
            }
        }
    }
}

/// Runs the write and read phases for every round and returns the failures.
private func runStress(_ shape: StressShape) throws -> [String] {
    let harness = try StressHarness(shape: shape)
    try harness.bringUp()

    var failures: [String] = []
    for round in 0..<shape.rounds {
        for write in [true, false] {
            let label = "round \(round) \(write ? "write" : "read")"
            let results = harness.runPhase(write: write, round: round)
            for (queue, result) in results.enumerated() {
                failures += result.failures.map { "\(label) queue \(queue + 1): \($0)" }
                let wrong = result.counts.filter { $0 != 1 }.count
                if wrong > 0 {
                    failures.append("\(label) queue \(queue + 1): \(wrong) commands did not complete exactly once")
                }
            }
            if !failures.isEmpty {
                return failures
            }
        }
    }
    return failures
}

/// One queue, a few commands, and transfers of the given size.
private func singleQueueShape(pagesPerTransfer: Int, expectedStatus: UInt32 = 0) -> StressShape {
    var shape = StressShape(workers: 8, completionEntries: 64)
    shape.queues = 1
    shape.depth = 4
    shape.commandsPerQueue = 8
    shape.rounds = 1
    shape.pagesPerTransfer = pagesPerTransfer
    shape.expectedStatus = expectedStatus
    return shape
}

/// The runs are timing sensitive (a queue must see an interrupt within the
/// stall limit), so they never share the machine with each other.
@Suite(.serialized)
struct NVMeConcurrencyStressTests {
    @Test func eightWorkersDeepCompletionQueue() throws {
        let failures = try runStress(StressShape(workers: 8, completionEntries: 64))
        #expect(failures.isEmpty, "\(failures.prefix(5).joined(separator: "; "))")
    }

    @Test func thirtyTwoWorkersDeepCompletionQueue() throws {
        let failures = try runStress(StressShape(workers: 32, completionEntries: 64))
        #expect(failures.isEmpty, "\(failures.prefix(5).joined(separator: "; "))")
    }

    @Test func thirtyTwoWorkersShallowCompletionQueue() throws {
        let failures = try runStress(StressShape(workers: 32, completionEntries: 16))
        #expect(failures.isEmpty, "\(failures.prefix(5).joined(separator: "; "))")
    }

    /// The I/O path must not depend on the shared GCD pool. Blocking work
    /// occupies that pool first; the commands must still complete.
    @Test func ioCompletesWhileGlobalPoolIsBlocked() throws {
        let release = DispatchSemaphore(value: 0)
        let started = DispatchSemaphore(value: 0)
        let blockers = 64
        for _ in 0..<blockers {
            DispatchQueue.global().async {
                started.signal()
                release.wait()
            }
        }
        // Wait until the pool is saturated: as many blockers as it will run.
        var blocked = 0
        let until = Date().addingTimeInterval(2)
        while blocked < blockers, Date() < until, started.wait(timeout: .now() + 0.1) == .success {
            blocked += 1
        }
        defer {
            for _ in 0..<blockers { release.signal() }
        }

        let shape = StressShape(
            workers: 8, completionEntries: 64, rounds: 1, defaultExecutor: true, stallLimit: 3
        )
        let failures = try runStress(shape)
        #expect(blocked > 0)
        #expect(failures.isEmpty, "blocked \(blocked): \(failures.prefix(5).joined(separator: "; "))")
    }

    /// Identify Controller reports the largest transfer as 2^MDTS pages.
    @Test func identifyReportsMaximumTransferOf512KiB() throws {
        let harness = try StressHarness(shape: singleQueueShape(pagesPerTransfer: 32))
        try harness.bringUp()
        let mdts = try harness.identifyMDTS()
        #expect(mdts == 7, "MDTS is \(mdts), expected 7 (512 KiB)")
    }

    /// A 512 KiB transfer on scattered pages, through a PRP list, round trips.
    @Test func transferOf512KiBRoundTrips() throws {
        let failures = try runStress(singleQueueShape(pagesPerTransfer: 128))
        #expect(failures.isEmpty, "\(failures.prefix(5).joined(separator: "; "))")
    }

    /// Above 512 KiB the controller still refuses the transfer.
    @Test func transferAbove512KiBIsRejected() throws {
        let shape = singleQueueShape(pagesPerTransfer: 160, expectedStatus: 0x0002)
        let failures = try runStress(shape)
        #expect(failures.isEmpty, "\(failures.prefix(5).joined(separator: "; "))")
    }
}
