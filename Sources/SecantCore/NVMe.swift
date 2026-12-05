import Foundation
import Synchronization

/// NVMe controller on a single 32-bit MMIO BAR (NVM Express Base 1.4, parts of
/// sections 3, 4 and 5).
///
/// The controller serves the admin queue and up to fifteen I/O queue pairs. It
/// is deliberately small: one namespace, 512 byte logical blocks, PRP data
/// transfers without SGLs, and MSI-X with sixteen vectors. The model follows the
/// same shape as the virtio-pci transport: the vCPU thread performs the BAR
/// accesses under a lock, and the interrupt callbacks are invoked after the lock
/// has been released.
public final class NVMeController: PCIDevice, @unchecked Sendable {
    /// Errors raised while creating the controller.
    public enum StartError: Error, Equatable {
        /// The file status could not be read, so the capacity is unknown.
        case fileStatusFailed
    }

    /// Runs one backing-file command. The controller hands each I/O command to
    /// the executor and then returns; the closure it receives must be run
    /// exactly once, on any thread, and must not be run while the controller
    /// lock is held.
    public typealias IOExecutor = (@escaping @Sendable () -> Void) -> Void

    // MARK: - Constants

    /// Size of the BAR exposed by the controller.
    public static let barSize: UInt64 = 0x4000

    private static let pageSize = 4096
    private static let blockSize = 512
    private static let namespaceID: UInt32 = 1
    /// MQES + 1: the largest queue the controller advertises in CAP, and the
    /// limit that applies to the admin queue as well.
    private static let maximumQueueEntries = 256
    private static let maximumIOQueues = 15
    private static let msixVectorCount = 16
    private static let maximumDataTransfer: UInt64 = 2 * 1024 * 1024
    /// Vectors accepted by one `preadv` or `pwritev` call (IOV_MAX on Darwin).
    private static let maximumIOVectors = 1024
    /// Chunk size for Write Zeroes, kept at 512 KiB to bound static memory use.
    private static let zeroChunkSize = 512 * 1024
    /// Zero bytes written in chunks by Write Zeroes.
    private static let zeroBlock = [UInt8](repeating: 0, count: zeroChunkSize)
    private static let maximumEventRequests = 4

    private enum Region {
        static let registers: UInt64 = 0x0000
        static let doorbells: UInt64 = 0x1000
        static let msixTable: UInt64 = 0x2000
        static let pba: UInt64 = 0x3000
    }

    /// Offsets of the controller registers (NVMe 1.4, figure 40).
    private enum Register {
        static let capabilities: Int = 0x00
        static let version: Int = 0x08
        static let interruptMaskSet: Int = 0x0C
        static let interruptMaskClear: Int = 0x10
        static let controllerConfiguration: Int = 0x14
        static let controllerStatus: Int = 0x1C
        static let adminQueueAttributes: Int = 0x24
        static let adminSubmissionQueue: Int = 0x28
        static let adminCompletionQueue: Int = 0x30
    }

    /// Completion status field values: status code in bits 7:0 and the status
    /// code type in bits 10:8.
    private enum Status {
        static let success: UInt16 = 0x0000
        static let invalidOpcode: UInt16 = 0x0001
        static let invalidField: UInt16 = 0x0002
        static let dataTransferError: UInt16 = 0x0004
        static let lbaOutOfRange: UInt16 = 0x0180
        static let writeToReadOnlyRange: UInt16 = 0x0182
        static let invalidNamespace: UInt16 = 0x000B
        /// Status Code Type 0 (generic), status code 0x0C.
        static let commandSequenceError: UInt16 = 0x000C
        /// Status Code Type 1 (command specific), status code 0x09.
        static let invalidLogPage: UInt16 = 0x0109
    }

    /// Feature identifiers (NVMe 1.4 §5.21); the ones the controller implements.
    private enum Feature {
        static let arbitration: UInt8 = 0x01
        static let powerManagement: UInt8 = 0x02
        static let temperatureThreshold: UInt8 = 0x04
        static let volatileWriteCache: UInt8 = 0x06
        static let numberOfQueues: UInt8 = 0x07
        static let interruptCoalescing: UInt8 = 0x08
        static let interruptVectorConfiguration: UInt8 = 0x09
        static let writeAtomicity: UInt8 = 0x0A
        static let asynchronousEventConfiguration: UInt8 = 0x0B

        /// Identifiers the controller implements.
        static let known: Set<UInt8> = [
            arbitration, powerManagement, temperatureThreshold, volatileWriteCache,
            numberOfQueues, interruptCoalescing, interruptVectorConfiguration,
            writeAtomicity, asynchronousEventConfiguration,
        ]
    }

    /// Log page identifiers (NVMe 1.4 §5.14.1.1) the controller answers.
    private enum LogPage {
        static let errorInformation: UInt8 = 0x01
        static let smartHealth: UInt8 = 0x02
        static let firmwareSlot: UInt8 = 0x03

        static let known: Set<UInt8> = [errorInformation, smartHealth, firmwareSlot]
    }

    private enum AdminOpcode {
        static let deleteSubmissionQueue: UInt8 = 0x00
        static let createSubmissionQueue: UInt8 = 0x01
        static let getLogPage: UInt8 = 0x02
        static let deleteCompletionQueue: UInt8 = 0x04
        static let createCompletionQueue: UInt8 = 0x05
        static let identify: UInt8 = 0x06
        static let abort: UInt8 = 0x08
        static let setFeatures: UInt8 = 0x09
        static let getFeatures: UInt8 = 0x0A
        static let asynchronousEventRequest: UInt8 = 0x0C
    }

    private enum IOOpcode {
        static let flush: UInt8 = 0x00
        static let write: UInt8 = 0x01
        static let read: UInt8 = 0x02
        static let writeZeroes: UInt8 = 0x08
        static let datasetManagement: UInt8 = 0x09
    }

    /// One queue pair as configured by the driver.
    private struct Queue {
        /// Number of entries in the submission ring.
        var submissionEntries: Int
        /// Number of entries in the completion ring.
        var completionEntries: Int
        /// Submission queue base address.
        var submission: UInt64
        /// Completion queue base address.
        var completion: UInt64
        /// Submission queue head the controller will fetch next.
        var submissionHead = 0
        /// Submission queue tail published through the doorbell.
        var submissionTail = 0
        /// Completion queue head the driver published through the doorbell.
        var completionHead = 0
        /// Completion queue tail the controller will write next.
        var completionTail = 0
        /// Phase tag written into the next completion entry.
        var phase = true
        /// Interrupt vector named when the queue was created.
        var vector = 0
        /// Interrupts enabled for this completion queue.
        var interrupts = false
        /// Changes whenever the queue is created or deleted, so that a command
        /// still running on a worker is dropped if its queue has gone away.
        var epoch: UInt64 = 0
    }

    /// A finished I/O command waiting for a free completion queue slot.
    private struct PendingCompletion {
        var submissionHead: Int
        var commandID: UInt16
        var status: UInt16
        var value: UInt32
    }

    /// Interrupt work collected under the lock and performed after it is
    /// released.
    private struct Effects {
        var line: Bool?
        var messages: [(address: UInt64, data: UInt32)] = []
        /// I/O commands to hand to the executor once the lock is released.
        var jobs: [@Sendable () -> Void] = []
    }

    /// One MSI-X table entry (NVMe uses the standard PCI MSI-X layout).
    private struct MSIXEntry {
        var address: UInt64 = 0
        var data: UInt32 = 0
        var masked = false
    }

    // MARK: - State

    private let fileDescriptor: Int32
    private let readOnly: Bool
    private let memory: GuestMemory
    private let serial: [UInt8]
    private let capacity: UInt64

    private let lock = NSLock()

    private var interruptHandler: ((Bool) -> Void)?
    private var msiSignal: ((UInt64, UInt32) -> Void)?
    private var lineActive = false

    /// Raw bytes of the writable registers without their computed overlays.
    private var registers = [UInt8](repeating: 0, count: 0x1000)
    /// `CSTS`, kept outside the raw file because every bit is device owned.
    private var status: UInt16 = 0
    /// Interrupt mask bits from `INTMS`; a set bit hides the queue.
    private var interruptMask: UInt32 = 0

    private var queues = [Queue?](repeating: nil, count: NVMeController.msixVectorCount)

    /// Message Control: table size minus one in bits 10:0, then the
    /// Function Mask and Enable bits.
    private var msixControl: UInt16 = UInt16(NVMeController.msixVectorCount - 1)
    private var msixTable = [MSIXEntry](repeating: MSIXEntry(), count: NVMeController.msixVectorCount)
    private var pendingVectors: UInt32 = 0

    private var features: [UInt8: UInt32] = [:]
    /// Asynchronous event requests waiting for a completion.
    private var pendingEventRequests = 0
    /// `CC.SHN` as written by the host, so that only a 0b00 → non-zero
    /// transition is treated as a shutdown request (NVMe 1.4 §3.1.4).
    private var shutdownNotification: UInt32 = 0
    /// Runs the backing-file commands of the I/O queues; nil uses the pool.
    private let ioExecutor: IOExecutor
    /// Finished I/O commands per queue, waiting for a completion ring slot.
    private var pendingCompletions = [[PendingCompletion]](
        repeating: [], count: NVMeController.msixVectorCount
    )
    private var epochCounter: UInt64 = 0
    /// Lock-free count of backing-file syscalls across all worker threads.
    private let backingFileCalls = Atomic<Int>(0)

    /// Threads that run the backing-file commands: at most eight at once. They
    /// are dedicated threads, not GCD workers, so that a blocked `pread` or
    /// `pwrite` cannot take a worker away from the rest of the VMM.
    private static let ioThreadCount = 8
    /// Owns the I/O threads; they stop when the controller is freed.
    private let workerPool: NVMeWorkerPool

    public init(
        fileDescriptor: Int32, readOnly: Bool, memory: GuestMemory, serial: String,
        ioExecutor: IOExecutor? = nil
    ) throws {
        var fileStatus = stat()
        guard fstat(fileDescriptor, &fileStatus) == 0, fileStatus.st_size >= 0 else {
            throw StartError.fileStatusFailed
        }

        self.fileDescriptor = fileDescriptor
        self.readOnly = readOnly
        self.memory = memory
        self.serial = Array(serial.utf8.prefix(20))
        self.capacity = UInt64(fileStatus.st_size) / UInt64(Self.blockSize)
        let workers = NVMeWorkerPool(threadCount: Self.ioThreadCount)
        self.workerPool = workers
        self.ioExecutor = ioExecutor ?? { work in workers.submit(work) }
    }

    /// Installs the MSI-X delivery callback; `data` is the INTID.
    public func connectMSI(_ signal: @escaping (_ address: UInt64, _ data: UInt32) -> Void) {
        lock.lock()
        msiSignal = signal
        lock.unlock()
    }

    // MARK: - PCI identity

    public var vendorID: UInt16 { 0x1AF4 }
    public var deviceID: UInt16 { 0x1101 }
    public var revisionID: UInt8 { 0 }
    /// Base class 0x01 (mass storage), subclass 0x08 (non-volatile memory),
    /// programming interface 0x02 (NVM Express).
    public var classCode: UInt32 { 0x01_08_02 }
    public var subsystemVendorID: UInt16 { 0x1AF4 }
    public var subsystemID: UInt16 { 0x1101 }
    public var interruptPin: UInt8 { 1 }

    public var bars: [PCIBar?] {
        var bars: [PCIBar?] = [PCIBar(size: Self.barSize)]
        bars.append(contentsOf: Array(repeating: nil, count: 5))
        return bars
    }

    public var capabilities: [PCICapability] {
        lock.lock()
        let body = msixCapabilityBodyLocked()
        lock.unlock()
        return [PCICapability(id: 0x11, body: body)]
    }

    public func connectInterrupt(_ setLevel: @escaping (Bool) -> Void) {
        lock.lock()
        interruptHandler = setLevel
        lock.unlock()
    }

    // MARK: - Capability access

    /// Body of the MSI-X capability, without the `id` and `next` bytes.
    private func msixCapabilityBodyLocked() -> [UInt8] {
        var body: [UInt8] = []
        append16(&body, msixControl)
        append32(&body, UInt32(Region.msixTable))
        append32(&body, UInt32(Region.pba))
        return body
    }

    public func capabilityBody(capabilityIndex: Int) -> [UInt8] {
        guard capabilityIndex == 0 else { return [] }
        lock.lock()
        defer { lock.unlock() }
        return msixCapabilityBodyLocked()
    }

    public func capabilityWrite(capabilityIndex: Int, offset: Int, size: Int, value: UInt32) {
        guard capabilityIndex == 0, size > 0 else { return }

        var effects = Effects()
        lock.lock()
        if offset < 2 {
            // Message Control: the table size in bits 10:0 is read-only and so
            // are the reserved bits; only the Function Mask (bit 14) and
            // Enable (bit 15) are writable.
            let shift = UInt32(offset * 8)
            let width = UInt32(min(size, 2 - offset) * 8)
            let fieldMask = ((UInt32(1) << width) - 1) << shift
            let writable = UInt32(0xC000) & fieldMask
            let insertion = (value << shift) & writable
            let wasEnabled = msixEnabled
            let updated = (UInt32(msixControl) & ~writable) | insertion
            // The table size field is read only and stays as it was.
            msixControl = UInt16(truncatingIfNeeded: updated)
            if wasEnabled && !msixEnabled {
                // MSI-X gave way to INTx, so held messages are dropped.
                pendingVectors = 0
            }
            effects.messages = deliverPendingLocked()
            effects.line = updateLineLocked()
        }
        lock.unlock()
        apply(effects)
    }

    // MARK: - BAR access

    public func barRead(bar: Int, offset: UInt64, size: Int) -> UInt64 {
        guard bar == 0, size > 0, offset < Self.barSize else { return 0 }

        lock.lock()
        let value = readLocked(offset: offset, size: size)
        lock.unlock()
        return value
    }

    public func barWrite(bar: Int, offset: UInt64, size: Int, value: UInt64) {
        guard bar == 0, size > 0, offset < Self.barSize else { return }

        var effects = Effects()
        lock.lock()
        switch offset {
        case Region.registers..<Region.doorbells:
            effects = writeRegistersLocked(offset: Int(offset), size: size, value: value)
        case Region.doorbells..<Region.msixTable:
            effects = writeDoorbellLocked(offset: Int(offset), value: UInt32(truncatingIfNeeded: value))
        case Region.msixTable..<Region.pba:
            effects = writeMSIXTableLocked(
                offset: Int(offset - Region.msixTable), size: size, value: value
            )
        default:
            // The PBA is read only.
            break
        }
        lock.unlock()
        apply(effects)
    }

    private func readLocked(offset: UInt64, size: Int) -> UInt64 {
        switch offset {
        case Region.registers..<Region.doorbells:
            let bytes = registerBytesLocked()
            return extract(bytes, offset: Int(offset), size: size)

        case Region.doorbells..<Region.msixTable:
            return 0

        case Region.msixTable..<Region.pba:
            return extract(msixTableBytesLocked(), offset: Int(offset - Region.msixTable), size: size)

        default:
            let bytes = pbaBytesLocked()
            return extract(bytes, offset: Int(offset - Region.pba), size: size)
        }
    }

    // MARK: - Registers

    private func registerBytesLocked() -> [UInt8] {
        var bytes = registers
        store64(&bytes, at: Register.capabilities, capabilitiesValue())
        store32(&bytes, at: Register.version, 0x0001_0400)
        store16(&bytes, at: Register.controllerStatus, status)
        for index in Register.interruptMaskClear..<(Register.interruptMaskClear + 4) {
            bytes[index] = 0
        }
        return bytes
    }

    private func capabilitiesValue() -> UInt64 {
        // MQES 255, CQR, TO 20 (10 s), DSTRD 0, CSS bit 37 (NVM).
        var value: UInt64 = UInt64(Self.maximumQueueEntries - 1)
        value |= UInt64(1) << 16
        value |= UInt64(20) << 24
        value |= UInt64(1) << 37
        return value
    }

    /// Applies a register write and returns the interrupt work it caused.
    private func writeRegistersLocked(offset: Int, size: Int, value: UInt64) -> Effects {
        let wasEnabled = controllerEnabled
        let wasMask = interruptMask

        for index in 0..<size {
            let register = offset + index
            let byte = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index)))
            writeRegisterByteLocked(register, byte)
        }

        sanitiseControllerConfigurationLocked()

        let isEnabled = controllerEnabled
        let notification = controllerConfiguration >> 14 & 0x3
        let previousNotification = shutdownNotification
        shutdownNotification = notification

        if !wasEnabled && isEnabled {
            return enableLocked()
        }
        if wasEnabled && !isEnabled {
            return disableLocked()
        }
        // A shutdown notification stops the queues and reports completion
        // (NVMe 1.4 §3.1.4). Only the 0b00 → non-zero transition is a request:
        // once SHST reports 10b the host clears SHN, so a later CC write that
        // still carries the same value must not repeat the shutdown.
        if isEnabled, notification != 0, previousNotification == 0 {
            return shutdownLocked()
        }

        var effects = Effects()
        if interruptMask != wasMask {
            effects.line = updateLineLocked()
        }
        return effects
    }

    private func writeRegisterByteLocked(_ register: Int, _ value: UInt8) {
        switch register {
        case Register.interruptMaskSet..<(Register.interruptMaskSet + 4):
            registers[register] = value
            let shift = UInt32((register - Register.interruptMaskSet) * 8)
            interruptMask = (interruptMask & ~(UInt32(0xFF) << shift))
                | (UInt32(value) << shift)

        case Register.interruptMaskClear..<(Register.interruptMaskClear + 4):
            // Write only: a set bit clears the matching mask bit.
            let shift = UInt32((register - Register.interruptMaskClear) * 8)
            interruptMask &= ~(UInt32(value) << shift)

        case Register.controllerConfiguration..<(Register.controllerConfiguration + 4):
            registers[register] = value

        case Register.adminQueueAttributes..<(Register.adminQueueAttributes + 20):
            // AQA (0x24), ASQ (0x28) and ACQ (0x30) are only writable while
            // the controller is disabled (NVMe 1.4 §3.1.4); a write with
            // EN = 1 is ignored.
            guard !controllerEnabled else { return }
            registers[register] = value

        default:
            // CAP, VS, CSTS, INTMC and every reserved register are read only.
            break
        }
    }

    private var controllerConfiguration: UInt32 {
        load32(registers, at: Register.controllerConfiguration)
    }

    private var controllerEnabled: Bool {
        controllerConfiguration & 1 != 0
    }

    private func sanitiseControllerConfigurationLocked() {
        var value = controllerConfiguration
        // Only the NVM command set, 4 KiB pages and the round robin arbitration
        // are offered, so those fields read back as zero.
        value &= ~UInt32(0x0E)      // CSS bits 3:1
        value &= ~UInt32(0x70)      // MPS bits 6:4
        value &= ~UInt32(0x780)     // AMS bits 10:7
        store32(&registers, at: Register.controllerConfiguration, value)
    }

    private var adminQueueSize: Int {
        Int(load32(registers, at: Register.adminQueueAttributes) & 0x0FFF) + 1
    }

    private var adminCompletionQueueSize: Int {
        Int((load32(registers, at: Register.adminQueueAttributes) >> 16) & 0x0FFF) + 1
    }

    private var adminSubmissionAddress: UInt64 {
        load64(registers, at: Register.adminSubmissionQueue)
    }

    private var adminCompletionAddress: UInt64 {
        load64(registers, at: Register.adminCompletionQueue)
    }

    // MARK: - Controller enable and reset

    private func enableLocked() -> Effects {
        var effects = Effects()
        clearQueuesLocked()
        pendingVectors = 0
        pendingEventRequests = 0

        let entries = adminQueueSize
        let completionEntries = adminCompletionQueueSize
        let submission = adminSubmissionAddress
        let completion = adminCompletionAddress

        guard entries >= 2, entries <= Self.maximumQueueEntries,
              completionEntries >= 2, completionEntries <= Self.maximumQueueEntries,
              submission != 0, completion != 0,
              submission & 0xFFF == 0, completion & 0xFFF == 0,
              memory.contains(submission, length: entries * 64),
              memory.contains(completion, length: completionEntries * 16) else {
            status = 0b10 // CFS
            effects.line = updateLineLocked()
            return effects
        }

        // NVMe 1.0: the admin queue pair has no Create I/O Completion Queue
        // behind it, so its interrupts are bound to MSI-X vector 0. A driver
        // that waits for the admin completion by interrupt (Linux) hangs
        // without the message.
        var queue = Queue(
            submissionEntries: entries,
            completionEntries: completionEntries,
            submission: submission,
            completion: completion
        )
        queue.interrupts = true
        queue.vector = 0
        queues[0] = queue
        status = 0b01 // RDY
        effects.line = updateLineLocked()
        return effects
    }

    /// Deletes every queue and forgets the completions waiting for a slot.
    private func clearQueuesLocked() {
        queues = [Queue?](repeating: nil, count: Self.msixVectorCount)
        pendingCompletions = [[PendingCompletion]](repeating: [], count: Self.msixVectorCount)
    }

    private func nextEpochLocked() -> UInt64 {
        epochCounter &+= 1
        return epochCounter
    }

    // MARK: - Warm reset

    /// Returns the controller to the state it had before the driver touched it.
    ///
    /// Every queue is deleted, `CC`, `CSTS`, `AQA`, `ASQ`, `ACQ` and the
    /// interrupt mask read as zero, the MSI-X table, its pending bits, the
    /// message control word and the saved features go back to their initial
    /// values, and a raised INTx line is lowered. The backing file is left
    /// alone: the disk image is the one thing that must survive a reset.
    public func reset() {
        lock.lock()
        registers = [UInt8](repeating: 0, count: registers.count)
        interruptMask = 0
        shutdownNotification = 0
        msixControl = UInt16(Self.msixVectorCount - 1)
        msixTable = [MSIXEntry](repeating: MSIXEntry(), count: Self.msixVectorCount)
        features = [:]
        // disableLocked deletes the queues, drops the pending vectors and event
        // requests, clears CSTS and recomputes the INTx line last.
        let effects = disableLocked()
        lock.unlock()
        apply(effects)
    }

    private func disableLocked() -> Effects {
        clearQueuesLocked()
        pendingVectors = 0
        pendingEventRequests = 0
        // Clearing EN is a reset: RDY, CFS and SHST all return to zero
        // (NVMe 1.4 §3.1.4).
        status = 0
        var effects = Effects()
        effects.line = updateLineLocked()
        return effects
    }

    /// Handles a shutdown notification (CC.SHN ≠ 0) while EN stays set.
    ///
    /// NVMe 1.4 §3.1.4: the controller stops processing commands and deletes
    /// every I/O queue, then reports shutdown complete. EN is not touched.
    private func shutdownLocked() -> Effects {
        clearQueuesLocked()
        pendingVectors = 0
        pendingEventRequests = 0
        status = 0b01 | 0b1000 // RDY = 1, SHST = 2 (complete)
        var effects = Effects()
        effects.line = updateLineLocked()
        return effects
    }

    // MARK: - Doorbells

    private func writeDoorbellLocked(offset: Int, value: UInt32) -> Effects {
        let index = (offset - Int(Region.doorbells)) / 4
        let queueIndex = index / 2
        guard queues.indices.contains(queueIndex), var queue = queues[queueIndex] else {
            return Effects()
        }

        if index % 2 == 0 {
            // A submission queue only exists once its ring has a size; a
            // doorbell for a half-created pair is ignored.
            guard queue.submissionEntries > 0, queue.completionEntries > 0 else {
                return Effects()
            }
            queue.submissionTail = Int(value) % queue.submissionEntries
            queues[queueIndex] = queue
            return processSubmissionQueueLocked(queueIndex)
        }

        guard queue.completionEntries > 0 else { return Effects() }
        queue.completionHead = Int(value) % queue.completionEntries
        queues[queueIndex] = queue

        // A freed slot lets the completions held back by a full ring post now,
        // and lets an admin command that was waiting for room run.
        var effects = drainPendingCompletionsLocked(queueIndex)
        let resumed = processSubmissionQueueLocked(queueIndex)
        effects.messages.append(contentsOf: resumed.messages)
        effects.jobs.append(contentsOf: resumed.jobs)
        // The line is recomputed last; the transitions made above are kept.
        effects.line = updateLineLocked() ?? resumed.line ?? effects.line
        return effects
    }

    // MARK: - Command processing

    private func processSubmissionQueueLocked(_ queueIndex: Int) -> Effects {
        var effects = Effects()
        while let queue = queues[queueIndex], queue.submissionHead != queue.submissionTail {
            // A full admin completion ring keeps the command in the submission
            // queue until a head doorbell frees a slot (NVMe 1.4 §4.1). I/O
            // commands are always fetched: their completions wait in
            // `pendingCompletions` for room instead.
            if queueIndex == 0 {
                guard hasCompletionRoom(queue) else { break }
            }

            let address = queue.submission + UInt64(queue.submissionHead * 64)
            guard memory.contains(address, length: 64) else {
                // A submission entry outside guest RAM stops the queue.
                queues[queueIndex]?.submissionHead = queue.submissionTail
                break
            }

            let command = readSubmissionEntryLocked(address: address)
            let nextHead = (queue.submissionHead + 1) % queue.submissionEntries
            queues[queueIndex]?.submissionHead = nextHead

            if queueIndex != 0 {
                // The backing-file access runs on a worker, outside the lock.
                let epoch = queue.epoch
                effects.jobs.append { [self] in
                    runIOCommand(command, queueIndex: queueIndex, epoch: epoch, submissionHead: nextHead)
                }
                continue
            }

            let result = executeAdminLocked(command: command)
            guard !result.held else { continue }
            let completionEffects = completeLocked(
                queueIndex: queueIndex,
                submissionHead: nextHead,
                commandID: command.identifier,
                status: result.status,
                result: result.value
            )
            effects.messages.append(contentsOf: completionEffects.messages)
            effects.line = completionEffects.line ?? effects.line
        }
        return effects
    }

    /// True while the completion ring has a free slot for the next entry.
    private func hasCompletionRoom(_ queue: Queue) -> Bool {
        guard queue.completionEntries > 0 else { return false }
        return (queue.completionTail + 1) % queue.completionEntries != queue.completionHead
    }

    private struct CommandWords {
        var cdw10: UInt32
        var cdw11: UInt32
        var cdw12: UInt32
        var cdw13: UInt32
        var cdw14: UInt32
        var cdw15: UInt32

        subscript(index: Int) -> UInt32 {
            switch index {
            case 0: cdw10
            case 1: cdw11
            case 2: cdw12
            case 3: cdw13
            case 4: cdw14
            case 5: cdw15
            default: 0
            }
        }
    }

    private struct SubmissionEntry {
        var opcode: UInt8
        var identifier: UInt16
        var namespace: UInt32
        var prp1: UInt64
        var prp2: UInt64
        var commandWords: CommandWords
    }

    private struct CommandResult {
        var status: UInt16
        var value: UInt32 = 0
        /// True for a command the controller keeps pending instead of
        /// completing (asynchronous event requests).
        var held = false
    }

    private func readSubmissionEntryLocked(address: UInt64) -> SubmissionEntry {
        // NVMe 1.4 §4.3 (command format): CDW0 at byte 0, NSID at 4,
        // reserved at 8, MPTR at 12, reserved at 20, PRP1 at 24, PRP2 at 32
        // and the command specific dword 10 at byte 40.
        if let pointer = memory.pointer(at: address, length: 64) {
            let cdw0 = UInt32(littleEndian: pointer.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            let nsid = UInt32(littleEndian: pointer.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
            let prp1Low = UInt32(littleEndian: pointer.loadUnaligned(fromByteOffset: 24, as: UInt32.self))
            let prp1High = UInt32(littleEndian: pointer.loadUnaligned(fromByteOffset: 28, as: UInt32.self))
            let prp2Low = UInt32(littleEndian: pointer.loadUnaligned(fromByteOffset: 32, as: UInt32.self))
            let prp2High = UInt32(littleEndian: pointer.loadUnaligned(fromByteOffset: 36, as: UInt32.self))
            return SubmissionEntry(
                opcode: UInt8(truncatingIfNeeded: cdw0 & 0xFF),
                identifier: UInt16(truncatingIfNeeded: cdw0 >> 16),
                namespace: nsid,
                prp1: UInt64(prp1Low) | (UInt64(prp1High) << 32),
                prp2: UInt64(prp2Low) | (UInt64(prp2High) << 32),
                commandWords: CommandWords(
                    cdw10: UInt32(littleEndian: pointer.loadUnaligned(fromByteOffset: 40, as: UInt32.self)),
                    cdw11: UInt32(littleEndian: pointer.loadUnaligned(fromByteOffset: 44, as: UInt32.self)),
                    cdw12: UInt32(littleEndian: pointer.loadUnaligned(fromByteOffset: 48, as: UInt32.self)),
                    cdw13: UInt32(littleEndian: pointer.loadUnaligned(fromByteOffset: 52, as: UInt32.self)),
                    cdw14: UInt32(littleEndian: pointer.loadUnaligned(fromByteOffset: 56, as: UInt32.self)),
                    cdw15: UInt32(littleEndian: pointer.loadUnaligned(fromByteOffset: 60, as: UInt32.self))
                )
            )
        }

        let cdw0 = memory.read32(address) ?? 0
        let nsid = memory.read32(address + 4) ?? 0
        let prp1Low = memory.read32(address + 24) ?? 0
        let prp1High = memory.read32(address + 28) ?? 0
        let prp2Low = memory.read32(address + 32) ?? 0
        let prp2High = memory.read32(address + 36) ?? 0
        return SubmissionEntry(
            opcode: UInt8(truncatingIfNeeded: cdw0 & 0xFF),
            identifier: UInt16(truncatingIfNeeded: cdw0 >> 16),
            namespace: nsid,
            prp1: UInt64(prp1Low) | (UInt64(prp1High) << 32),
            prp2: UInt64(prp2Low) | (UInt64(prp2High) << 32),
            commandWords: CommandWords(
                cdw10: memory.read32(address + 40) ?? 0,
                cdw11: memory.read32(address + 44) ?? 0,
                cdw12: memory.read32(address + 48) ?? 0,
                cdw13: memory.read32(address + 52) ?? 0,
                cdw14: memory.read32(address + 56) ?? 0,
                cdw15: memory.read32(address + 60) ?? 0
            )
        )
    }

    /// Runs one I/O command on a worker thread and posts its completion.
    private func runIOCommand(
        _ command: SubmissionEntry, queueIndex: Int, epoch: UInt64, submissionHead: Int
    ) {
        // Without the lock: this reads only the backing file descriptor, the
        // capacity and the read-only flag, which never change, and guest memory.
        let result = executeIOCommand(command: command)

        lock.lock()
        guard queues[queueIndex]?.epoch == epoch else {
            // The queue was deleted, recreated or reset meanwhile, so the guest
            // no longer expects this completion.
            lock.unlock()
            return
        }
        pendingCompletions[queueIndex].append(PendingCompletion(
            submissionHead: submissionHead,
            commandID: command.identifier,
            status: result.status,
            value: result.value
        ))
        let effects = drainPendingCompletionsLocked(queueIndex)
        lock.unlock()
        apply(effects)
    }

    /// Posts pending completions of one queue while its ring has room.
    private func drainPendingCompletionsLocked(_ queueIndex: Int) -> Effects {
        var effects = Effects()
        while let queue = queues[queueIndex], hasCompletionRoom(queue),
              !pendingCompletions[queueIndex].isEmpty {
            let item = pendingCompletions[queueIndex].removeFirst()
            let completed = completeLocked(
                queueIndex: queueIndex,
                submissionHead: item.submissionHead,
                commandID: item.commandID,
                status: item.status,
                result: item.value
            )
            effects.messages.append(contentsOf: completed.messages)
            effects.line = completed.line ?? effects.line
        }
        return effects
    }

    // MARK: - Admin commands

    private func executeAdminLocked(command: SubmissionEntry) -> CommandResult {
        switch command.opcode {
        case AdminOpcode.identify:
            return identifyLocked(command: command)
        case AdminOpcode.createCompletionQueue:
            return createCompletionQueueLocked(command: command)
        case AdminOpcode.createSubmissionQueue:
            return createSubmissionQueueLocked(command: command)
        case AdminOpcode.deleteSubmissionQueue:
            return deleteSubmissionQueueLocked(command: command)
        case AdminOpcode.deleteCompletionQueue:
            return deleteCompletionQueueLocked(command: command)
        case AdminOpcode.setFeatures:
            return setFeaturesLocked(command: command)
        case AdminOpcode.getFeatures:
            return getFeaturesLocked(command: command)
        case AdminOpcode.getLogPage:
            return getLogPageLocked(command: command)
        case AdminOpcode.asynchronousEventRequest:
            // Events are never reported, so the request stays pending. At most
            // four may be outstanding.
            guard pendingEventRequests < Self.maximumEventRequests else {
                return CommandResult(status: Status.invalidField)
            }
            pendingEventRequests += 1
            return CommandResult(status: Status.success, held: true)
        case AdminOpcode.abort:
            return CommandResult(status: Status.success)
        default:
            return CommandResult(status: Status.invalidOpcode)
        }
    }

    private func identifyLocked(command: SubmissionEntry) -> CommandResult {
        let cns = UInt8(truncatingIfNeeded: command.commandWords[0] & 0xFF)
        guard let chunks = transferChunksLocked(command: command, length: Self.pageSize) else {
            return CommandResult(status: Status.invalidField)
        }

        switch cns {
        case 0:
            guard command.namespace == Self.namespaceID
                    || command.namespace == UInt32.max else {
                return CommandResult(status: Status.invalidNamespace)
            }
            write(chunks: chunks, bytes: identifyNamespace())

        case 1:
            write(chunks: chunks, bytes: identifyController())

        case 2:
            var list = [UInt8](repeating: 0, count: Self.pageSize)
            store32(&list, at: 0, Self.namespaceID)
            write(chunks: chunks, bytes: list)

        case 3:
            // No NGUID or EUI64 is offered, so the descriptors are empty.
            write(chunks: chunks, bytes: [UInt8](repeating: 0, count: Self.pageSize))

        default:
            return CommandResult(status: Status.invalidField)
        }
        return CommandResult(status: Status.success)
    }

    private func createCompletionQueueLocked(command: SubmissionEntry) -> CommandResult {
        let identifier = Int(command.commandWords[0] & 0xFFFF)
        let entries = Int((command.commandWords[0] >> 16) & 0xFFFF) + 1
        let flags = command.commandWords[1]
        let physicallyContiguous = flags & 1 != 0
        let interrupts = flags & 0b10 != 0
        let vector = Int((flags >> 16) & 0xFFFF)

        guard identifier >= 1, identifier <= Self.maximumIOQueues else {
            return CommandResult(status: Status.invalidField)
        }
        guard physicallyContiguous else {
            return CommandResult(status: Status.invalidField)
        }
        guard entries >= 2, entries <= Self.maximumQueueEntries else {
            return CommandResult(status: Status.invalidField)
        }
        guard vector < Self.msixVectorCount else {
            return CommandResult(status: Status.invalidField)
        }
        if let existing = queues[identifier], existing.completion != 0 {
            return CommandResult(status: Status.invalidField)
        }
        guard command.prp1 != 0, command.prp1 & 0xFFF == 0,
              memory.contains(command.prp1, length: entries * 16) else {
            return CommandResult(status: Status.invalidField)
        }

        var queue = queues[identifier]
            ?? Queue(submissionEntries: 0, completionEntries: entries, submission: 0, completion: 0)
        queue.completionEntries = entries
        queue.completion = command.prp1
        queue.completionHead = 0
        queue.completionTail = 0
        queue.phase = true
        queue.vector = vector
        queue.interrupts = interrupts
        queue.epoch = nextEpochLocked()
        pendingCompletions[identifier].removeAll()
        queues[identifier] = queue
        return CommandResult(status: Status.success)
    }

    private func createSubmissionQueueLocked(command: SubmissionEntry) -> CommandResult {
        let identifier = Int(command.commandWords[0] & 0xFFFF)
        let entries = Int((command.commandWords[0] >> 16) & 0xFFFF) + 1
        let flags = command.commandWords[1]
        let physicallyContiguous = flags & 1 != 0
        let completionIdentifier = Int((flags >> 16) & 0xFFFF)

        guard identifier >= 1, identifier <= Self.maximumIOQueues else {
            return CommandResult(status: Status.invalidField)
        }
        guard physicallyContiguous else {
            return CommandResult(status: Status.invalidField)
        }
        guard entries >= 2, entries <= Self.maximumQueueEntries else {
            return CommandResult(status: Status.invalidField)
        }
        guard completionIdentifier >= 1, completionIdentifier <= Self.maximumIOQueues,
              let completion = queues[completionIdentifier], completion.completion != 0 else {
            return CommandResult(status: Status.invalidField)
        }
        if let existing = queues[identifier], existing.submission != 0 {
            return CommandResult(status: Status.invalidField)
        }
        guard command.prp1 != 0, command.prp1 & 0xFFF == 0,
              memory.contains(command.prp1, length: entries * 64) else {
            return CommandResult(status: Status.invalidField)
        }

        var queue = queues[identifier]
            ?? Queue(submissionEntries: entries, completionEntries: 0, submission: 0, completion: 0)
        queue.submissionEntries = entries
        queue.submission = command.prp1
        queue.submissionHead = 0
        queue.submissionTail = 0
        queue.epoch = nextEpochLocked()
        queues[identifier] = queue
        return CommandResult(status: Status.success)
    }

    private func deleteSubmissionQueueLocked(command: SubmissionEntry) -> CommandResult {
        let identifier = Int(command.commandWords[0] & 0xFFFF)
        guard identifier >= 1, identifier <= Self.maximumIOQueues,
              var queue = queues[identifier] else {
            return CommandResult(status: Status.invalidField)
        }
        queue.submission = 0
        queue.submissionHead = 0
        queue.submissionTail = 0
        queue.epoch = nextEpochLocked()
        if queue.completion == 0 {
            queues[identifier] = nil
        } else {
            queues[identifier] = queue
        }
        return CommandResult(status: Status.success)
    }

    private func deleteCompletionQueueLocked(command: SubmissionEntry) -> CommandResult {
        let identifier = Int(command.commandWords[0] & 0xFFFF)
        guard identifier >= 1, identifier <= Self.maximumIOQueues,
              var queue = queues[identifier] else {
            return CommandResult(status: Status.invalidField)
        }
        queue.completion = 0
        queue.completionHead = 0
        queue.completionTail = 0
        queue.epoch = nextEpochLocked()
        pendingCompletions[identifier].removeAll()
        if queue.submission == 0 {
            queues[identifier] = nil
        } else {
            queues[identifier] = queue
        }
        return CommandResult(status: Status.success)
    }

    /// True once any I/O submission or completion queue has been created.
    ///
    /// Queue 0 is the admin queue pair, created by the enable sequence rather
    /// than by a Create command, so it does not count.
    private var hasIOQueuesLocked: Bool {
        queues.dropFirst().contains { queue in
            guard let queue else { return false }
            return queue.submission != 0 || queue.completion != 0
        }
    }

    private func setFeaturesLocked(command: SubmissionEntry) -> CommandResult {
        let identifier = UInt8(truncatingIfNeeded: command.commandWords[0] & 0xFF)
        let value = command.commandWords[1]

        switch identifier {
        case Feature.numberOfQueues:
            // A Set Features for this identifier is only valid before any I/O
            // queue exists: afterwards the queue counts are fixed and the
            // request fails with Command Sequence Error (NVMe 1.4 §5.21.1.7).
            guard !hasIOQueuesLocked else {
                return CommandResult(status: Status.commandSequenceError)
            }
            // NSQR / NCQR hold the requested count minus one; the reply is
            // also zero based and no larger than the fifteen queues offered
            // (NVMe 1.4 §5.21.1.4).
            let submissionQueues = min(Int(value & 0xFFFF) + 1, Self.maximumIOQueues)
            let completionQueues = min(Int((value >> 16) & 0xFFFF) + 1, Self.maximumIOQueues)
            let granted = UInt32(submissionQueues - 1) | (UInt32(completionQueues - 1) << 16)
            features[identifier] = granted
            return CommandResult(status: Status.success, value: granted)

        case Feature.volatileWriteCache:
            features[identifier] = 1
            return CommandResult(status: Status.success, value: 1)

        case Feature.arbitration, Feature.powerManagement, Feature.temperatureThreshold,
             Feature.interruptCoalescing, Feature.interruptVectorConfiguration,
             Feature.writeAtomicity, Feature.asynchronousEventConfiguration:
            // Accepted, and the last value is remembered for Get Features.
            features[identifier] = value
            return CommandResult(status: Status.success, value: value)

        default:
            return CommandResult(status: Status.invalidField)
        }
    }

    private func getFeaturesLocked(command: SubmissionEntry) -> CommandResult {
        let identifier = UInt8(truncatingIfNeeded: command.commandWords[0] & 0xFF)
        guard Feature.known.contains(identifier) else {
            return CommandResult(status: Status.invalidField)
        }
        if identifier == Feature.volatileWriteCache {
            return CommandResult(status: Status.success, value: features[identifier] ?? 1)
        }
        return CommandResult(status: Status.success, value: features[identifier] ?? 0)
    }

    private func getLogPageLocked(command: SubmissionEntry) -> CommandResult {
        // LID is CDW10 bits 7:0; NUMDL is CDW10 bits 31:16 and NUMDU is CDW11
        // bits 15:0. The count is one based and measured in double words.
        let identifier = UInt8(truncatingIfNeeded: command.commandWords[0] & 0xFF)
        guard LogPage.known.contains(identifier) else {
            return CommandResult(status: Status.invalidLogPage)
        }

        let low = (command.commandWords[0] >> 16) & 0xFFFF
        let high = command.commandWords[1] & 0xFFFF
        let length = (Int(high) << 16 | Int(low)) + 1
        let bytes = Int(length) * 4

        guard let chunks = transferChunksLocked(command: command, length: bytes) else {
            return CommandResult(status: Status.invalidField)
        }
        var content = [UInt8](repeating: 0, count: bytes)
        if identifier == LogPage.smartHealth {
            // The fixed values of the SMART / Health Information log
            // (NVMe 1.4 §5.14.1.2, figure 205).
            writeHealth(&content)
        }
        write(chunks: chunks, bytes: content)
        return CommandResult(status: Status.success)
    }

    /// Fills the part of the SMART / Health log this controller reports.
    private func writeHealth(_ bytes: inout [UInt8]) {
        guard bytes.count > 5 else { return }
        bytes[0] = 0                                 // Critical Warning
        store16(&bytes, at: 1, 300)                  // Composite Temperature, K
        bytes[3] = 100                               // Available Spare, %
        bytes[4] = 10                                // Available Spare Threshold
        bytes[5] = 0                                 // Percentage Used
    }

    // MARK: - I/O commands

    private func executeIOCommand(command: SubmissionEntry) -> CommandResult {
        if command.opcode == IOOpcode.flush {
            guard fsync(fileDescriptor) == 0 else {
                return CommandResult(status: Status.dataTransferError)
            }
            return CommandResult(status: Status.success)
        }

        guard command.namespace == Self.namespaceID else {
            return CommandResult(status: Status.invalidNamespace)
        }

        let startingBlock = UInt64(command.commandWords[0]) | (UInt64(command.commandWords[1]) << 32)
        let blockCount = UInt64(command.commandWords[2] & 0xFFFF) + 1

        switch command.opcode {
        case IOOpcode.read, IOOpcode.write:
            let bytes = blockCount * UInt64(Self.blockSize)
            guard bytes <= Self.maximumDataTransfer else {
                return CommandResult(status: Status.invalidField)
            }
            guard startingBlock < capacity, blockCount <= capacity - startingBlock else {
                return CommandResult(status: Status.lbaOutOfRange)
            }
            guard let chunks = transferChunksLocked(command: command, length: Int(bytes)) else {
                return CommandResult(status: Status.invalidField)
            }
            let offset = Int64(startingBlock * UInt64(Self.blockSize))

            if command.opcode == IOOpcode.read {
                guard read(chunks: chunks, at: offset) else {
                    return CommandResult(status: Status.dataTransferError)
                }
            } else {
                guard !readOnly else {
                    return CommandResult(status: Status.writeToReadOnlyRange)
                }
                guard write(chunks: chunks, at: offset) else {
                    return CommandResult(status: Status.dataTransferError)
                }
            }
            return CommandResult(status: Status.success)

        case IOOpcode.writeZeroes:
            // The range is checked exactly like Read and Write; the data is
            // written as zeroes rather than copied from the guest.
            guard blockCount * UInt64(Self.blockSize) <= Self.maximumDataTransfer else {
                return CommandResult(status: Status.invalidField)
            }
            guard startingBlock < capacity, blockCount <= capacity - startingBlock else {
                return CommandResult(status: Status.lbaOutOfRange)
            }
            guard !readOnly else {
                return CommandResult(status: Status.writeToReadOnlyRange)
            }
            let offset = Int64(startingBlock * UInt64(Self.blockSize))
            guard fillZeroes(at: offset, length: Int(blockCount) * Self.blockSize) else {
                return CommandResult(status: Status.dataTransferError)
            }
            return CommandResult(status: Status.success)

        case IOOpcode.datasetManagement:
            return deallocateLocked(command: command)

        default:
            return CommandResult(status: Status.invalidOpcode)
        }
    }

    /// Checks the range descriptors of a Dataset Management command. The
    /// controller reports DLFEAT = 0, so a deallocated range keeps its contents
    /// and no block is written.
    private func deallocateLocked(command: SubmissionEntry) -> CommandResult {
        // NDR is CDW10 bits 7:0 (zero based); each descriptor is 16 bytes:
        // context attributes, zero based block count and the starting LBA.
        let ranges = Int(command.commandWords[0] & 0xFF) + 1
        let descriptorBytes = ranges * 16
        guard let chunks = transferChunksLocked(command: command, length: descriptorBytes) else {
            return CommandResult(status: Status.invalidField)
        }

        var descriptor = [UInt8](repeating: 0, count: descriptorBytes)
        read(chunks: chunks, into: &descriptor)

        for index in 0..<ranges {
            let base = index * 16
            let count = UInt64(load32(descriptor, at: base + 4)) + 1
            let startingBlock = load64(descriptor, at: base + 8)
            guard startingBlock < capacity, count <= capacity - startingBlock else {
                return CommandResult(status: Status.lbaOutOfRange)
            }
        }
        return CommandResult(status: Status.success)
    }

    /// Copies guest memory described by `chunks` into `bytes`.
    private func read(chunks: [(UInt64, Int)], into bytes: inout [UInt8]) {
        var offset = 0
        for chunk in chunks where chunk.1 > 0 {
            guard offset < bytes.count,
                  let source = memory.pointer(at: chunk.0, length: chunk.1) else {
                return
            }
            let count = min(chunk.1, bytes.count - offset)
            bytes.withUnsafeMutableBytes { destination in
                destination.baseAddress!.advanced(by: offset)
                    .copyMemory(from: UnsafeRawPointer(source), byteCount: count)
            }
            offset += count
        }
    }

    /// Writes `length` zero bytes at `offset` in the backing file in chunks of
    /// `zeroBlock.count` bytes.
    private func fillZeroes(at offset: Int64, length: Int) -> Bool {
        let block = NVMeController.zeroBlock
        let chunkSize = block.count
        var position = offset
        var remaining = length
        while remaining > 0 {
            let count = min(chunkSize, remaining)
            let written: Int = block.withUnsafeBytes { buffer in
                var done = 0
                while done < count {
                    countBackingFileCall()
                    let result = pwrite(
                        fileDescriptor,
                        buffer.baseAddress!.advanced(by: done),
                        count - done,
                        off_t(position + Int64(done))
                    )
                    if result < 0 {
                        if errno == EINTR { continue }
                        return -1
                    }
                    if result == 0 { return -1 }
                    done += result
                }
                return done
            }
            guard written == count else { return false }
            position += Int64(count)
            remaining -= count
        }
        return true
    }

    // MARK: - Completions

    private func completeLocked(
        queueIndex: Int,
        submissionHead: Int,
        commandID: UInt16,
        status: UInt16,
        result: UInt32
    ) -> Effects {
        guard var queue = queues[queueIndex] else { return Effects() }

        let address = queue.completion + UInt64(queue.completionTail * 16)
        let queueWord = UInt32(submissionHead & 0xFFFF) | (UInt32(queueIndex) << 16)
        var statusWord = UInt32(commandID)
        if queue.phase {
            statusWord |= 1 << 16
        }
        statusWord |= UInt32(status) << 17

        if let destination = memory.pointer(at: address, length: 16) {
            let entry = (
                result.littleEndian,
                UInt32(0),
                queueWord.littleEndian,
                statusWord.littleEndian
            )
            withUnsafeBytes(of: entry) { source in
                destination.copyMemory(from: source.baseAddress!, byteCount: 16)
            }
        }

        queue.completionTail += 1
        if queue.completionTail == queue.completionEntries {
            queue.completionTail = 0
            queue.phase.toggle()
        }
        queues[queueIndex] = queue

        var effects = Effects()
        guard queue.interrupts else { return effects }

        if msixEnabled {
            if !msixFunctionMasked && !msixTable[queue.vector].masked {
                effects.messages.append(
                    (msixTable[queue.vector].address, msixTable[queue.vector].data)
                )
            } else {
                pendingVectors |= 1 << UInt32(queue.vector)
            }
            effects.line = updateLineLocked()
        } else {
            effects.line = updateLineLocked()
        }
        return effects
    }

    // MARK: - MSI-X

    private var msixEnabled: Bool {
        msixControl & 0x8000 != 0
    }

    private var msixFunctionMasked: Bool {
        msixControl & 0x4000 != 0
    }

    private func msixTableBytesLocked() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: Self.msixVectorCount * 16)
        for (index, entry) in msixTable.enumerated() {
            let base = index * 16
            store64(&bytes, at: base, entry.address)
            store32(&bytes, at: base + 8, entry.data)
            store32(&bytes, at: base + 12, entry.masked ? 1 : 0)
        }
        return bytes
    }

    private func pbaBytesLocked() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: Self.msixVectorCount / 8)
        let value = pendingVectors
        for index in 0..<bytes.count {
            bytes[index] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index)))
        }
        return bytes
    }

    private func writeMSIXTableLocked(offset: Int, size: Int, value: UInt64) -> Effects {
        for index in 0..<size {
            let position = offset + index
            guard position < Self.msixVectorCount * 16 else { break }
            let entryIndex = position / 16
            let fieldOffset = position % 16
            let byte = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index)))

            switch fieldOffset {
            case 0..<8:
                let shift = UInt64(fieldOffset * 8)
                var address = msixTable[entryIndex].address
                address &= ~(UInt64(0xFF) << shift)
                address |= UInt64(byte) << shift
                msixTable[entryIndex].address = address
            case 8..<12:
                let shift = UInt32((fieldOffset - 8) * 8)
                var data = msixTable[entryIndex].data
                data &= ~(UInt32(0xFF) << shift)
                data |= UInt32(byte) << shift
                msixTable[entryIndex].data = data
            default:
                if fieldOffset == 12 {
                    msixTable[entryIndex].masked = byte & 1 != 0
                }
            }
        }
        return Effects(messages: deliverPendingLocked())
    }

    /// Sends every pending vector that is no longer masked, and clears its PBA
    /// bit.
    private func deliverPendingLocked() -> [(address: UInt64, data: UInt32)] {
        guard msixEnabled, !msixFunctionMasked else { return [] }
        var messages: [(address: UInt64, data: UInt32)] = []
        for vector in 0..<Self.msixVectorCount {
            let bit = UInt32(1) << UInt32(vector)
            guard pendingVectors & bit != 0, !msixTable[vector].masked else { continue }
            pendingVectors &= ~bit
            messages.append((msixTable[vector].address, msixTable[vector].data))
        }
        return messages
    }

    // MARK: - Interrupt line

    /// Recomputes the level triggered INTx line from the completion queues.
    private func updateLineLocked() -> Bool? {
        var pending = false
        if !msixEnabled {
            for queue in queues {
                guard let queue, queue.completionEntries > 0 else { continue }
                // A queue created without interrupts (IEN = 0) never asserts
                // INTx; the admin queue is created with interrupts on.
                guard queue.interrupts else { continue }
                guard queue.completionHead != queue.completionTail else { continue }
                guard interruptMask & (UInt32(1) << UInt32(queue.vector)) == 0 else { continue }
                pending = true
                break
            }
        }

        guard pending != lineActive else { return nil }
        lineActive = pending
        return pending
    }

    // MARK: - PRP transfers

    /// Splits a command's data transfer into guest memory chunks.
    ///
    /// The first chunk starts at `PRP1` and stops at the end of its page. A
    /// transfer that fits in one page needs nothing else. Otherwise `PRP2` is
    /// either the second page (when one page is enough) or a page aligned PRP
    /// list; list chaining is followed through the last valid entry.
    private func transferChunksLocked(command: SubmissionEntry, length: Int) -> [(UInt64, Int)]? {
        guard length >= 0 else { return nil }
        guard UInt64(length) <= Self.maximumDataTransfer else { return nil }
        guard length > 0 else { return [] }
        guard command.prp1 != 0 else { return nil }

        var remaining = length
        var chunks: [(UInt64, Int)] = []

        let firstLength = min(remaining, Self.pageSize - Int(command.prp1 & 0xFFF))
        chunks.append((command.prp1, firstLength))
        remaining -= firstLength
        guard remaining > 0 else { return chunks }

        guard command.prp2 != 0, command.prp2 & 0xFFF == 0 else { return nil }

        if remaining <= Self.pageSize {
            chunks.append((command.prp2, remaining))
            return validated(chunks)
        }

        var listAddress = command.prp2
        var listEntry = 0
        while remaining > 0 {
            guard listEntry < Self.pageSize / 8 else { break }
            guard let entry = memory.read64(listAddress + UInt64(listEntry * 8)),
                  entry & 0xFFF == 0, entry != 0 else {
                return nil
            }

            if remaining <= Self.pageSize {
                chunks.append((entry, remaining))
                remaining = 0
            } else if listEntry == Self.pageSize / 8 - 1 {
                // The last entry of a full list points at the next list.
                listAddress = entry
                listEntry = 0
            } else {
                chunks.append((entry, Self.pageSize))
                remaining -= Self.pageSize
                listEntry += 1
            }
        }
        guard remaining == 0 else { return nil }
        return validated(chunks)
    }

    /// Checks every chunk against guest RAM.
    private func validated(_ chunks: [(UInt64, Int)]) -> [(UInt64, Int)]? {
        for chunk in chunks where !memory.contains(chunk.0, length: chunk.1) {
            return nil
        }
        return chunks
    }

    private func write(chunks: [(UInt64, Int)], bytes: [UInt8]) {
        var offset = 0
        for chunk in chunks where chunk.1 > 0 {
            guard offset < bytes.count,
                  let destination = memory.pointer(at: chunk.0, length: chunk.1) else {
                return
            }
            let count = min(chunk.1, bytes.count - offset)
            bytes.withUnsafeBytes { source in
                destination.copyMemory(from: source.baseAddress!.advanced(by: offset), byteCount: count)
            }
            offset += count
        }
    }

    /// Number of `pread`, `pwrite` and related calls made on the backing file.
    /// The tests use it to count the system calls a command needs; the
    /// controller does not depend on it.
    internal var backingFileCallCount: Int {
        backingFileCalls.load(ordering: .relaxed)
    }

    private func countBackingFileCall() {
        backingFileCalls.wrappingAdd(1, ordering: .relaxed)
    }

    /// Reads the backing file at `offset` into the guest pages in `chunks`
    /// with a single `preadv`, so a command costs one system call however many
    /// pages it spans.
    private func read(chunks: [(UInt64, Int)], at offset: Int64) -> Bool {
        guard var vectors = iovecs(for: chunks) else { return false }
        return transfer(&vectors, at: offset, writing: false)
    }

    /// Writes the guest pages in `chunks` to the backing file at `offset` with
    /// a single `pwritev`.
    private func write(chunks: [(UInt64, Int)], at offset: Int64) -> Bool {
        guard var vectors = iovecs(for: chunks) else { return false }
        return transfer(&vectors, at: offset, writing: true)
    }

    /// Turns guest memory chunks into iovecs, merging neighbours that are
    /// adjacent in host memory. Returns nil when a chunk is outside guest RAM.
    private func iovecs(for chunks: [(UInt64, Int)]) -> [iovec]? {
        var vectors: [iovec] = []
        for chunk in chunks where chunk.1 > 0 {
            guard let base = memory.pointer(at: chunk.0, length: chunk.1) else {
                return nil
            }
            if let last = vectors.last, last.iov_base! + last.iov_len == base {
                vectors[vectors.count - 1].iov_len += chunk.1
            } else {
                vectors.append(iovec(iov_base: base, iov_len: chunk.1))
            }
        }
        return vectors
    }

    /// Moves the bytes described by `vectors` to or from the backing file,
    /// starting at `offset`. Each call covers up to `maximumIOVectors` vectors.
    /// A short transfer resumes where it stopped, and `EINTR` is retried.
    private func transfer(_ vectors: inout [iovec], at offset: Int64, writing: Bool) -> Bool {
        var position = offset
        var first = 0
        while first < vectors.count {
            let batch = min(vectors.count - first, Self.maximumIOVectors)
            countBackingFileCall()
            let result: Int = vectors.withUnsafeMutableBufferPointer { buffer in
                let start = buffer.baseAddress! + first
                return writing
                    ? pwritev(fileDescriptor, start, Int32(batch), off_t(position))
                    : preadv(fileDescriptor, start, Int32(batch), off_t(position))
            }
            if result < 0 {
                if errno == EINTR { continue }
                return false
            }
            if result == 0 { return false }
            position += Int64(result)

            // Retire the vectors that were fully moved. A partly moved vector
            // keeps its unmoved tail for the next call.
            var moved = result
            while moved > 0 {
                let length = vectors[first].iov_len
                if moved < length {
                    vectors[first].iov_base = vectors[first].iov_base!.advanced(by: moved)
                    vectors[first].iov_len = length - moved
                    break
                }
                moved -= length
                first += 1
            }
        }
        return true
    }

    // MARK: - Identify data

    private func identifyController() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: Self.pageSize)
        store16(&bytes, at: 0x00, 0x1AF4)                    // VID
        store16(&bytes, at: 0x02, 0x1AF4)                    // SSVID
        copy(serial, into: &bytes, at: 0x04)                 // SN (20)
        copy(Array("Intersect NVMe".utf8), into: &bytes, at: 0x18) // MN (40)
        copy(Array("0.1".utf8), into: &bytes, at: 0x40)      // FR (8)
        // The textual fields are left aligned and padded with spaces
        // (NVMe 1.4 §5.15.2.2, figures 249 to 251).
        padWithSpaces(&bytes, at: 0x04, length: 20)
        padWithSpaces(&bytes, at: 0x18, length: 40)
        padWithSpaces(&bytes, at: 0x40, length: 8)
        bytes[0x4D] = 9                                      // MDTS: 2 MiB
        store32(&bytes, at: 0x50, 0x0001_0400)               // VER
        bytes[0x200] = 0x66                                  // SQES: 64 bytes
        bytes[0x201] = 0x44                                  // CQES: 16 bytes
        store32(&bytes, at: 0x204, 1)                        // NN
        store16(&bytes, at: 0x208, 0x000C)                   // ONCS: Write Zeroes, DSM
        bytes[0x20E] = 1                                     // VWC
        // AERL holds the base 2 logarithm of the number of Asynchronous Event
        // Requests the controller keeps pending. Four are accepted, so the
        // field reads 3 (NVMe 1.4 §5.15.2.2; a value of 3 covers eight AERs in
        // the specification's encoding, which is wider than this model).
        bytes[0x20F] = 3
        return bytes
    }

    /// Replaces the zeroes after the text with spaces up to `length` bytes.
    private func padWithSpaces(_ bytes: inout [UInt8], at offset: Int, length: Int) {
        let end = min(offset + length, bytes.count)
        guard offset < end else { return }
        for index in offset..<end where bytes[index] == 0 {
            bytes[index] = 0x20
        }
    }

    private func identifyNamespace() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: Self.pageSize)
        store64(&bytes, at: 0x00, capacity)                  // NSZE
        store64(&bytes, at: 0x08, capacity)                  // NCAP
        store64(&bytes, at: 0x10, capacity)                  // NUSE
        bytes[0x19] = 0                                      // NLBAF
        bytes[0x1A] = 0                                      // FLBAS
        store32(&bytes, at: 0x80, UInt32(9) << 16)           // LBAF0: LBADS = 9
        return bytes
    }

    // MARK: - Effects

    private func apply(_ effects: Effects) {
        for message in effects.messages {
            msiSignal?(message.address, message.data)
        }
        if let line = effects.line {
            interruptHandler?(line)
        }
        for job in effects.jobs {
            ioExecutor(job)
        }
    }

    // MARK: - Byte helpers

    private func copy(_ source: [UInt8], into bytes: inout [UInt8], at offset: Int) {
        let count = min(source.count, bytes.count - offset)
        guard count > 0 else { return }
        bytes.replaceSubrange(offset..<(offset + count), with: source.prefix(count))
    }

    private func extract(_ bytes: [UInt8], offset: Int, size: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<size {
            let position = offset + index
            guard position < bytes.count else { break }
            value |= UInt64(bytes[position]) << (8 * UInt64(index))
        }
        return value
    }

    private func load32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(truncatingIfNeeded: extract(bytes, offset: offset, size: 4))
    }

    private func load64(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        extract(bytes, offset: offset, size: 8)
    }

    private func store16(_ bytes: inout [UInt8], at offset: Int, _ value: UInt16) {
        for index in 0..<2 {
            bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index)))
        }
    }

    private func store32(_ bytes: inout [UInt8], at offset: Int, _ value: UInt32) {
        for index in 0..<4 {
            bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index)))
        }
    }

    private func store64(_ bytes: inout [UInt8], at offset: Int, _ value: UInt64) {
        for index in 0..<8 {
            bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index)))
        }
    }

    private func append16(_ bytes: inout [UInt8], _ value: UInt16) {
        for index in 0..<2 {
            bytes.append(UInt8(truncatingIfNeeded: value >> (8 * UInt64(index))))
        }
    }

    private func append32(_ bytes: inout [UInt8], _ value: UInt32) {
        for index in 0..<4 {
            bytes.append(UInt8(truncatingIfNeeded: value >> (8 * UInt64(index))))
        }
    }
}
