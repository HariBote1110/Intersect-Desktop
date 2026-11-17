import Foundation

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

    // MARK: - Constants

    /// Size of the BAR exposed by the controller.
    public static let barSize: UInt64 = 0x4000

    private static let pageSize = 4096
    private static let blockSize = 512
    private static let namespaceID: UInt32 = 1
    private static let maximumQueueEntries = 256
    private static let maximumAdminEntries = 4096
    private static let maximumIOQueues = 15
    private static let msixVectorCount = 16
    private static let maximumDataTransfer: UInt64 = 128 * 1024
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
    }

    private enum Feature {
        static let volatileWriteCache: UInt8 = 0x06
        static let numberOfQueues: UInt8 = 0x07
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
    }

    /// Interrupt work collected under the lock and performed after it is
    /// released.
    private struct Effects {
        var line: Bool?
        var messages: [(address: UInt64, data: UInt32)] = []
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

    public init(fileDescriptor: Int32, readOnly: Bool, memory: GuestMemory, serial: String) throws {
        var fileStatus = stat()
        guard fstat(fileDescriptor, &fileStatus) == 0, fileStatus.st_size >= 0 else {
            throw StartError.fileStatusFailed
        }

        self.fileDescriptor = fileDescriptor
        self.readOnly = readOnly
        self.memory = memory
        self.serial = Array(serial.utf8.prefix(20))
        self.capacity = UInt64(fileStatus.st_size) / UInt64(Self.blockSize)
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
            // Message Control: the table size in bits 10:0 is read-only, the
            // Function Mask (bit 14) and Enable (bit 15) are writable.
            let shift = UInt32(offset * 8)
            let width = UInt32(min(size, 2 - offset) * 8)
            let fieldMask = ((UInt32(1) << width) - 1) << shift
            let insertion = (value << shift) & fieldMask
            let wasEnabled = msixEnabled
            let updated = (UInt32(msixControl) & ~fieldMask) | insertion
            msixControl = UInt16(truncatingIfNeeded: updated) | (msixControl & 0x07FF)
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
        // The shutdown notification has to be captured before the write clears
        // the controller configuration register.
        let shutdown = controllerConfiguration >> 14 & 0x3

        for index in 0..<size {
            let register = offset + index
            let byte = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index)))
            writeRegisterByteLocked(register, byte)
        }

        sanitiseControllerConfigurationLocked()

        let isEnabled = controllerEnabled
        if !wasEnabled && isEnabled {
            return enableLocked()
        }
        if wasEnabled && !isEnabled {
            return disableLocked(shutdown: shutdown)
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

        case Register.adminQueueAttributes..<(Register.adminQueueAttributes + 4):
            registers[register] = value

        case Register.adminSubmissionQueue..<(Register.adminSubmissionQueue + 16):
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
        queues = [Queue?](repeating: nil, count: Self.msixVectorCount)
        pendingVectors = 0
        pendingEventRequests = 0

        let entries = adminQueueSize
        let completionEntries = adminCompletionQueueSize
        let submission = adminSubmissionAddress
        let completion = adminCompletionAddress

        guard entries >= 2, entries <= Self.maximumAdminEntries,
              completionEntries >= 2, completionEntries <= Self.maximumAdminEntries,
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

    private func disableLocked(shutdown: UInt32) -> Effects {
        queues = [Queue?](repeating: nil, count: Self.msixVectorCount)
        pendingVectors = 0
        pendingEventRequests = 0
        status = 0
        if shutdown != 0 {
            status |= 0b1000 // SHST = 2 (complete)
        }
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
            queue.submissionTail = Int(value) % queue.submissionEntries
            queues[queueIndex] = queue
            return processSubmissionQueueLocked(queueIndex)
        }

        queue.completionHead = Int(value) % queue.completionEntries
        queues[queueIndex] = queue
        return Effects(line: updateLineLocked())
    }

    // MARK: - Command processing

    private func processSubmissionQueueLocked(_ queueIndex: Int) -> Effects {
        var effects = Effects()
        while let queue = queues[queueIndex], queue.submissionHead != queue.submissionTail {
            let address = queue.submission + UInt64(queue.submissionHead * 64)
            guard memory.contains(address, length: 64) else {
                // A submission entry outside guest RAM stops the queue.
                queues[queueIndex]?.submissionHead = queue.submissionTail
                break
            }

            let command = readSubmissionEntryLocked(address: address)
            let nextHead = (queue.submissionHead + 1) % queue.submissionEntries
            queues[queueIndex]?.submissionHead = nextHead

            let result = executeLocked(command: command, queueIndex: queueIndex)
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

    private struct SubmissionEntry {
        var opcode: UInt8
        var identifier: UInt16
        var namespace: UInt32
        var prp1: UInt64
        var prp2: UInt64
        var commandWords: [UInt32]
    }

    private struct CommandResult {
        var status: UInt16
        var value: UInt32 = 0
        /// True for a command the controller keeps pending instead of
        /// completing (asynchronous event requests).
        var held = false
    }

    private func readSubmissionEntryLocked(address: UInt64) -> SubmissionEntry {
        let words = (0..<16).map { memory.read32(address + UInt64($0 * 4)) ?? 0 }
        // NVMe 1.4 §4.3 (command format): CDW0 at byte 0, NSID at 4,
        // reserved at 8, MPTR at 12, reserved at 20, PRP1 at 24, PRP2 at 32
        // and the command specific dword 10 at byte 40.
        return SubmissionEntry(
            opcode: UInt8(truncatingIfNeeded: words[0] & 0xFF),
            identifier: UInt16(truncatingIfNeeded: words[0] >> 16),
            namespace: words[1],
            prp1: UInt64(words[6]) | (UInt64(words[7]) << 32),
            prp2: UInt64(words[8]) | (UInt64(words[9]) << 32),
            commandWords: Array(words[10..<16])
        )
    }

    private func executeLocked(command: SubmissionEntry, queueIndex: Int) -> CommandResult {
        if queueIndex == 0 {
            return executeAdminLocked(command: command)
        }
        return executeIOCommandLocked(command: command)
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
        if queue.submission == 0 {
            queues[identifier] = nil
        } else {
            queues[identifier] = queue
        }
        return CommandResult(status: Status.success)
    }

    private func setFeaturesLocked(command: SubmissionEntry) -> CommandResult {
        let identifier = UInt8(truncatingIfNeeded: command.commandWords[0] & 0xFF)
        let value = command.commandWords[1]

        switch identifier {
        case Feature.numberOfQueues:
            let submissionQueues = min(Int(value & 0xFFFF), Self.maximumIOQueues)
            let completionQueues = min(Int((value >> 16) & 0xFFFF), Self.maximumIOQueues)
            let granted = UInt32(submissionQueues) | (UInt32(completionQueues) << 16)
            features[identifier] = granted
            return CommandResult(status: Status.success, value: granted)

        case Feature.volatileWriteCache:
            features[identifier] = 1
            return CommandResult(status: Status.success, value: 1)

        default:
            // Every other feature only remembers the value it was given.
            features[identifier] = value
            return CommandResult(status: Status.success, value: value)
        }
    }

    private func getFeaturesLocked(command: SubmissionEntry) -> CommandResult {
        let identifier = UInt8(truncatingIfNeeded: command.commandWords[0] & 0xFF)
        switch identifier {
        case Feature.volatileWriteCache:
            return CommandResult(status: Status.success, value: features[identifier] ?? 1)
        case Feature.numberOfQueues:
            return CommandResult(status: Status.success, value: features[identifier] ?? 0)
        default:
            return CommandResult(status: Status.success, value: features[identifier] ?? 0)
        }
    }

    private func getLogPageLocked(command: SubmissionEntry) -> CommandResult {
        // NUMDL is CDW10 bits 31:16 and NUMDU is CDW11 bits 15:0; the count is
        // one based and measured in double words.
        let low = (command.commandWords[0] >> 16) & 0xFFFF
        let high = command.commandWords[1] & 0xFFFF
        let length = (Int(high) << 16 | Int(low)) + 1
        let bytes = Int(length) * 4

        guard let chunks = transferChunksLocked(command: command, length: bytes) else {
            return CommandResult(status: Status.invalidField)
        }
        write(chunks: chunks, bytes: [UInt8](repeating: 0, count: bytes))
        return CommandResult(status: Status.success)
    }

    // MARK: - I/O commands

    private func executeIOCommandLocked(command: SubmissionEntry) -> CommandResult {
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
        let bytes = blockCount * UInt64(Self.blockSize)

        switch command.opcode {
        case IOOpcode.read, IOOpcode.write:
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

        case IOOpcode.writeZeroes, IOOpcode.datasetManagement:
            // Both are accepted without changing the backing file.
            return CommandResult(status: Status.success)

        default:
            return CommandResult(status: Status.invalidOpcode)
        }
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
        var entry = [UInt8](repeating: 0, count: 16)
        store32(&entry, at: 0, result)
        store32(&entry, at: 4, 0)
        store32(&entry, at: 8, UInt32(submissionHead & 0xFFFF) | (UInt32(queueIndex) << 16))
        var statusWord = UInt32(commandID)
        if queue.phase {
            statusWord |= 1 << 16
        }
        statusWord |= UInt32(status) << 17
        store32(&entry, at: 12, statusWord)

        if let destination = memory.pointer(at: address, length: 16) {
            entry.withUnsafeBytes { source in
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
            for (index, queue) in queues.enumerated() {
                guard let queue, queue.completionHead != queue.completionTail else { continue }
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

    private func read(chunks: [(UInt64, Int)], at offset: Int64) -> Bool {
        var position = offset
        for chunk in chunks where chunk.1 > 0 {
            guard let destination = memory.pointer(at: chunk.0, length: chunk.1) else {
                return false
            }
            var remaining = chunk.1
            var target = destination
            while remaining > 0 {
                let result = pread(fileDescriptor, target, remaining, off_t(position))
                if result < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if result == 0 { return false }
                remaining -= result
                target = target.advanced(by: result)
                position += Int64(result)
            }
        }
        return true
    }

    private func write(chunks: [(UInt64, Int)], at offset: Int64) -> Bool {
        var position = offset
        for chunk in chunks where chunk.1 > 0 {
            guard let source = memory.pointer(at: chunk.0, length: chunk.1) else {
                return false
            }
            var remaining = chunk.1
            var target = UnsafeRawPointer(source)
            while remaining > 0 {
                let result = pwrite(fileDescriptor, target, remaining, off_t(position))
                if result < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if result == 0 { return false }
                remaining -= result
                target = target.advanced(by: result)
                position += Int64(result)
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
        copy(Array("Intersect NVMe".utf8), into: &bytes, at: 0x14) // MN (40)
        copy(Array("0.1".utf8), into: &bytes, at: 0x24)      // FR (8)
        bytes[0x4D] = 5                                      // MDTS: 128 KiB
        store32(&bytes, at: 0x50, 0x0001_0400)               // VER
        bytes[0x200] = 0x66                                  // SQES: 64 bytes
        bytes[0x201] = 0x44                                  // CQES: 16 bytes
        store32(&bytes, at: 0x204, 1)                        // NN
        store16(&bytes, at: 0x208, 0x000C)                   // ONCS: Write Zeroes, DSM
        bytes[0x20E] = 1                                     // VWC
        return bytes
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
