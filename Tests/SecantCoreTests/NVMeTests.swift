import Foundation
import Testing

@testable import SecantCore

private let blockSize = 512

/// Guest RAM for the NVMe tests. The region is large enough to hold both queue
/// pairs, a PRP list, the identify buffer and several data pages.
private final class GuestRAM {
    let base: UInt64 = 0x4000_0000
    let size: Int

    let pointer: UnsafeMutableRawPointer
    let memory: GuestMemory

    init(size: Int = 0x20_0000) {
        self.size = size
        let allocated = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        allocated.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        pointer = allocated
        memory = GuestMemory(base: base, pointer: allocated, size: size)
    }

    deinit {
        pointer.deallocate()
    }

    func address(_ offset: Int) -> UInt64 {
        base + UInt64(offset)
    }

    func writeWord(_ value: UInt32, at offset: Int) {
        pointer.storeBytes(of: value.littleEndian, toByteOffset: offset, as: UInt32.self)
    }

    func writeBytes(_ bytes: [UInt8], at offset: Int) {
        guard !bytes.isEmpty else { return }
        bytes.withUnsafeBytes { source in
            pointer.advanced(by: offset).copyMemory(from: source.baseAddress!, byteCount: bytes.count)
        }
    }

    func readBytes(at offset: Int, count: Int) -> [UInt8] {
        Array(UnsafeRawBufferPointer(start: UnsafeRawPointer(pointer.advanced(by: offset)), count: count))
    }

    func readWord(at offset: Int) -> UInt32 {
        UInt32(littleEndian: pointer.load(fromByteOffset: offset, as: UInt32.self))
    }
}

/// A temporary file created with `mkstemp` and removed when the test ends.
private final class TempDisk {
    enum Failure: Error {
        case createFailed
        case openFailed
        case writeFailed
    }

    let path: String
    private(set) var fd: Int32

    init(content: [UInt8], readOnly: Bool = false) throws {
        let template = NSTemporaryDirectory() + "vmm-nvme-XXXXXX"
        var templateBytes = Array(template.utf8CString)
        let writable = mkstemp(&templateBytes)
        guard writable >= 0 else { throw Failure.createFailed }
        path = String(cString: templateBytes)
        fd = writable

        var written = 0
        try content.withUnsafeBytes { buffer in
            while written < content.count {
                let result = pwrite(
                    writable,
                    buffer.baseAddress!.advanced(by: written),
                    content.count - written,
                    off_t(written)
                )
                if result <= 0 { throw Failure.writeFailed }
                written += result
            }
        }

        if readOnly {
            close(writable)
            fd = open(path, O_RDONLY)
            guard fd >= 0 else {
                unlink(path)
                throw Failure.openFailed
            }
        }
    }

    deinit {
        if fd >= 0 { close(fd) }
        unlink(path)
    }

    func contents() -> [UInt8] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return [] }
        return Array(data)
    }
}

private final class LineRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [Bool] = []

    var recorded: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    /// Discards what has been recorded so far, so that a test on one queue
    /// can ignore the chatter of another.
    func reset() {
        lock.lock()
        events.removeAll()
        lock.unlock()
    }

    var level: Bool? {
        recorded.last
    }

    func record(_ level: Bool) {
        lock.lock()
        events.append(level)
        lock.unlock()
    }
}

private final class MSIRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [(address: UInt64, data: UInt32)] = []

    var recorded: [(address: UInt64, data: UInt32)] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    /// Discards what has been recorded so far. A test that is not about the
    /// admin queue silences the bring-up chatter with this.
    func reset() {
        lock.lock()
        events.removeAll()
        lock.unlock()
    }

    func record(_ address: UInt64, _ data: UInt32) {
        lock.lock()
        events.append((address, data))
        lock.unlock()
    }
}

/// A decoded completion queue entry.
private struct Completion {
    var result: UInt32
    var submissionHead: UInt16
    var submissionQueue: UInt16
    var commandID: UInt16
    var phase: Bool
    /// Status code type and status code, without the phase bit.
    var status: UInt16

    var succeeded: Bool { status == 0 }
}

/// One queue pair as the guest driver sees it.
private struct QueueDriver {
    let index: Int
    let submission: UInt64
    let completion: UInt64
    let size: Int
    var submissionHead = 0
}

/// The controller attached to a host bridge, plus the driver side helpers that
/// reproduce the sequence the NVMe driver performs.
private final class NVMeHarness {
    static let ecamBase: UInt64 = 0x3F00_0000
    static let barBase: UInt64 = 0x1000_0000
    static let mmioWindow: Range<UInt64> = 0x1000_0000..<0x3F00_0000

    /// Guest RAM offsets used by the tests.
    enum Layout {
        static let adminSubmission = 0x1000
        static let adminCompletion = 0x2000
        static let ioSubmission = 0x3000
        static let ioCompletion = 0x4000
        static let prpList = 0x5000
        static let identify = 0x6000
        static let pageA = 0x8000
        static let pageB = 0x9000
        static let pageC = 0xA000
        static let pageD = 0xB000
        /// A second I/O queue pair, used by the interrupt tests.
        static let secondSubmission = 0x1_0000
        static let secondCompletion = 0x1_1000
    }

    enum Register {
        static let capabilities: Int = 0x00
        static let version: Int = 0x08
        static let interruptMaskSet: Int = 0x0C
        static let interruptMaskClear: Int = 0x10
        static let configuration: Int = 0x14
        static let status: Int = 0x1C
        static let adminQueueAttributes: Int = 0x24
        static let adminSubmission: Int = 0x28
        static let adminCompletion: Int = 0x30
    }

    enum QueueOffset {
        static let doorbells: Int = 0x1000
        static let msixTable: Int = 0x2000
        static let pba: Int = 0x3000
    }

    let ram: GuestRAM
    let disk: TempDisk
    let controller: NVMeController
    let bridge: PCIHostBridge
    let lines: LineRecorder
    let msi: MSIRecorder

    /// The admin queue pair; its driver side cursor advances as commands are
    /// submitted.
    private(set) var adminQueue: QueueDriver
    /// Next completion queue slot the driver will read.
    private var adminCompletionIndex = 0

    init(
        content: [UInt8], readOnly: Bool = false, serial: String = "intersect-nvme",
        ramSize: Int = 0x20_0000,
        ioExecutor: NVMeController.IOExecutor? = nil
    ) throws {
        ram = GuestRAM(size: ramSize)
        disk = try TempDisk(content: content, readOnly: readOnly)
        lines = LineRecorder()
        msi = MSIRecorder()

        let lines = lines
        let msi = msi
        bridge = PCIHostBridge(
            ecamBase: Self.ecamBase,
            busCount: 16,
            mmioWindow: Self.mmioWindow,
            spiForSlotPin: { _, _ in 35 },
            raiseSPI: { _, level in lines.record(level) }
        )
        controller = try NVMeController(
            fileDescriptor: disk.fd,
            readOnly: readOnly,
            memory: ram.memory,
            serial: serial,
            // Inline by default: the backing-file command finishes inside the
            // doorbell write, as the existing tests expect.
            ioExecutor: ioExecutor ?? { $0() }
        )
        controller.connectInterrupt { lines.record($0) }
        controller.connectMSI { address, data in msi.record(address, data) }
        bridge.attach(controller, slot: 1)

        adminQueue = QueueDriver(
            index: 0,
            submission: ram.address(Layout.adminSubmission),
            completion: ram.address(Layout.adminCompletion),
            size: 8
        )

        assignBAR()
    }

    // MARK: - Configuration space

    private static func configAddress(register: Int) -> UInt64 {
        ecamBase | (UInt64(1) << 15) | UInt64(register)
    }

    func configRead(register: Int, size: Int = 4) -> UInt64 {
        bridge.mmioRead(address: Self.configAddress(register: register), size: size) ?? 0
    }

    func configWrite(register: Int, size: Int = 4, value: UInt64) {
        _ = bridge.mmioWrite(
            address: Self.configAddress(register: register), size: size, value: value
        )
    }

    /// Writes the MSI-X message control word through the capability body.
    func writeMessageControl(_ value: UInt16) {
        configWrite(register: 0x42, size: 2, value: UInt64(value))
    }

    func readMessageControl() -> UInt16 {
        UInt16(truncatingIfNeeded: configRead(register: 0x42, size: 2))
    }

    private func assignBAR() {
        configWrite(register: 0x10, value: 0xFFFF_FFFF)
        configWrite(register: 0x10, value: Self.barBase)
        configWrite(register: 0x04, size: 2, value: 0x2) // Memory Space Enable
    }

    // MARK: - BAR access

    func read(_ offset: Int, size: Int = 4) -> UInt64 {
        bridge.mmioRead(address: Self.barBase + UInt64(offset), size: size) ?? 0
    }

    func write(_ offset: Int, _ value: UInt64, size: Int = 4) {
        _ = bridge.mmioWrite(
            address: Self.barBase + UInt64(offset), size: size, value: value
        )
    }

    func readStatus() -> UInt16 {
        UInt16(truncatingIfNeeded: read(Register.status, size: 2))
    }

    var isReady: Bool { readStatus() & 1 != 0 }

    // MARK: - Controller bring-up

    /// Steps 1 to 3 of the driver sequence: disable, program the admin queues,
    /// then enable the controller and wait for `CSTS.RDY`.
    func bringUp(adminEntries: Int = 8, shutdown: UInt32 = 0) {
        let attributes = UInt32(adminEntries - 1) | (UInt32(adminEntries - 1) << 16)
        write(Register.adminQueueAttributes, UInt64(attributes))
        write(Register.adminSubmission, adminQueue.submission)
        write(Register.adminCompletion, adminQueue.completion)
        enable(shutdown: shutdown)
    }

    func enable(shutdown: UInt32 = 0) {
        // The controller starts the admin queue pair at slot 0 every time EN
        // goes from zero to one, so the driver side cursors follow.
        adminQueue.submissionHead = 0
        adminCompletionIndex = 0
        // EN, IOSQES = 6 (64 bytes), IOCQES = 4 (16 bytes), SHN in bits 15:14.
        let configuration: UInt32 = 1 | (6 << 16) | (4 << 20) | (shutdown << 14)
        write(Register.configuration, UInt64(configuration))
    }

    func disable() {
        write(Register.configuration, 0)
    }

    // MARK: - Submitting commands

    /// Writes a 64 byte command into the next submission slot and rings the
    /// submission tail doorbell.
    func submit(_ words: [UInt32], to queue: inout QueueDriver) {
        let slot = queue.submissionHead
        let base = Int(queue.submission - ram.base) + slot * 64
        for index in 0..<16 {
            let word = index < words.count ? words[index] : 0
            ram.writeWord(word, at: base + index * 4)
        }
        queue.submissionHead = (slot + 1) % queue.size
        write(QueueOffset.doorbells + queue.index * 8, UInt64(queue.submissionHead))
    }

    /// Reads the completion entry at `index`, without consuming it.
    func completion(of queue: QueueDriver, at index: Int) -> Completion {
        let base = Int(queue.completion - ram.base) + index * 16
        let statusWord = ram.readWord(at: base + 12)
        let lower = ram.readWord(at: base + 8)
        return Completion(
            result: ram.readWord(at: base),
            submissionHead: UInt16(truncatingIfNeeded: lower & 0xFFFF),
            submissionQueue: UInt16(truncatingIfNeeded: lower >> 16),
            commandID: UInt16(truncatingIfNeeded: statusWord & 0xFFFF),
            phase: statusWord & (1 << 16) != 0,
            status: UInt16(truncatingIfNeeded: (statusWord >> 17) & 0x7FF)
        )
    }

    /// Publishes a completion queue head pointer, acknowledging entries.
    /// Writes several submission entries, then rings the doorbell once.
    func submitBatch(_ commands: [[UInt32]], to queue: inout QueueDriver) {
        for words in commands {
            let slot = queue.submissionHead
            let base = Int(queue.submission - ram.base) + slot * 64
            for index in 0..<16 {
                ram.writeWord(index < words.count ? words[index] : 0, at: base + index * 4)
            }
            queue.submissionHead = (slot + 1) % queue.size
        }
        write(QueueOffset.doorbells + queue.index * 8, UInt64(queue.submissionHead))
    }

    func ringCompletionHead(_ head: Int, on queue: QueueDriver) {
        write(QueueOffset.doorbells + queue.index * 8 + 4, UInt64(head))
    }

    // MARK: - Common commands

    /// Writes one command into the admin queue and rings its tail doorbell.
    func submitAdmin(_ words: [UInt32]) {
        submit(words, to: &adminQueue)
    }

    /// Sends a plain admin command, consumes its completion and acknowledges it.
    @discardableResult
    func adminCommand(_ words: [UInt32]) -> Completion {
        submit(words, to: &adminQueue)
        return consumeAdminCompletion()
    }

    /// Reads the completion the controller wrote for the most recent command and
    /// advances the completion queue head past it.
    @discardableResult
    func consumeAdminCompletion() -> Completion {
        let entry = completion(of: adminQueue, at: adminCompletionIndex)
        adminCompletionIndex = (adminCompletionIndex + 1) % adminQueue.size
        ringCompletionHead(adminCompletionIndex, on: adminQueue)
        return entry
    }

    /// Command identifier of the next admin command.
    var nextAdminCommandID: UInt32 {
        UInt32(adminQueue.submissionHead == 0 ? adminQueue.size : adminQueue.submissionHead)
    }

    @discardableResult
    func identify(cns: UInt32, namespace: UInt32 = 1, buffer: Int) -> Completion {
        let identifier = nextAdminCommandID
        return adminCommand([
            0x06 | (identifier << 16),
            namespace,
            0,
            0,
            0,
            0,
            UInt32(ram.address(buffer) & 0xFFFF_FFFF),
            UInt32(ram.address(buffer) >> 32),
            0,
            0,
            cns,
        ])
    }

    /// Creates the I/O queue pair the way the driver does: completion queue
    /// first, then the submission queue.
    @discardableResult
    func createIOQueues(
        index: Int = 1,
        entries: Int = 8,
        vector: Int = 0,
        interrupts: Bool = true,
        completionOffset: Int = NVMeHarness.Layout.ioCompletion,
        submissionOffset: Int = NVMeHarness.Layout.ioSubmission
    ) -> (submission: QueueDriver, completion: Completion, submissionCompletion: Completion) {
        let completionQueue = ram.address(completionOffset)
        let submissionQueue = ram.address(submissionOffset)
        let count = UInt32(entries - 1)

        let createCompletion: UInt32 = 0x05
            | (nextAdminCommandID << 16)
        let completionFlags: UInt32 = 1 | (interrupts ? 2 : 0) | (UInt32(vector) << 16)

        submit([
            createCompletion,
            0,
            0, 0, 0, 0,
            UInt32(completionQueue & 0xFFFF_FFFF),
            UInt32(completionQueue >> 32),
            0,
            0,
            UInt32(index) | (count << 16),
            completionFlags,
        ], to: &adminQueue)
        let cqCompletion = consumeAdminCompletion()

        let createSubmission: UInt32 = 0x01 | (nextAdminCommandID << 16)
        submit([
            createSubmission,
            0,
            0, 0, 0, 0,
            UInt32(submissionQueue & 0xFFFF_FFFF),
            UInt32(submissionQueue >> 32),
            0,
            0,
            UInt32(index) | (count << 16),
            UInt32(1) | (UInt32(index) << 16),
        ], to: &adminQueue)
        let sqCompletion = consumeAdminCompletion()

        return (
            QueueDriver(
                index: index,
                submission: submissionQueue,
                completion: completionQueue,
                size: entries
            ),
            cqCompletion,
            sqCompletion
        )
    }

    // MARK: - I/O helpers

    func readBlocks(commandID: UInt32, block: UInt64, count: UInt16, prp1: UInt64, prp2: UInt64 = 0) -> [UInt32] {
        [
            0x02 | (commandID << 16),
            1,
            0, 0, 0, 0,
            UInt32(prp1 & 0xFFFF_FFFF),
            UInt32(prp1 >> 32),
            UInt32(prp2 & 0xFFFF_FFFF),
            UInt32(prp2 >> 32),
            UInt32(truncatingIfNeeded: block),
            UInt32(truncatingIfNeeded: block >> 32),
            UInt32(count - 1),
        ]
    }

    func writeBlocks(commandID: UInt32, block: UInt64, count: UInt16, prp1: UInt64, prp2: UInt64 = 0) -> [UInt32] {
        var words = readBlocks(commandID: commandID, block: block, count: count, prp1: prp1, prp2: prp2)
        words[0] = 0x01 | (commandID << 16)
        return words
    }

    func flush(commandID: UInt32 = 1) -> [UInt32] {
        [0x00 | (commandID << 16), 1]
    }

    /// Write Zeroes names a block range in CDW10, CDW11 and CDW12 and carries no
    /// data.
    func writeZeroes(commandID: UInt32, block: UInt64, count: UInt16) -> [UInt32] {
        [
            0x08 | (commandID << 16),
            1,
            0, 0, 0, 0, 0, 0, 0, 0,
            UInt32(truncatingIfNeeded: block),
            UInt32(truncatingIfNeeded: block >> 32),
            UInt32(count - 1),
        ]
    }

    /// Dataset Management with a data buffer of `ranges` 16 byte range
    /// descriptors (NVMe 1.4 §6.7: attributes, zero based block count, LBA).
    func datasetManagement(commandID: UInt32, ranges: UInt32, prp1: UInt64) -> [UInt32] {
        [
            0x09 | (commandID << 16),
            1,
            0, 0, 0, 0,
            UInt32(prp1 & 0xFFFF_FFFF),
            UInt32(prp1 >> 32),
            0, 0,
            ranges - 1,   // NDR: number of ranges minus one
            0,
        ]
    }

    /// Writes one Dataset Management range descriptor.
    func writeRangeDescriptor(at offset: Int, block: UInt64, count: UInt32) {
        ram.pointer.storeBytes(of: UInt32(0).littleEndian, toByteOffset: offset, as: UInt32.self)
        ram.pointer.storeBytes(
            of: (count - 1).littleEndian, toByteOffset: offset + 4, as: UInt32.self
        )
        ram.pointer.storeBytes(of: block.littleEndian, toByteOffset: offset + 8, as: UInt64.self)
    }

    /// Get Log Page with `doubleWords` of output in `buffer`.
    @discardableResult
    func getLogPage(lid: UInt32, doubleWords: UInt32, buffer: Int) -> Completion {
        adminCommand([
            0x02 | (nextAdminCommandID << 16), 1,
            0, 0, 0, 0,
            UInt32(ram.address(buffer) & 0xFFFF_FFFF),
            UInt32(ram.address(buffer) >> 32),
            0, 0,
            ((doubleWords - 1) << 16) | (lid & 0xFF),
            0,
        ])
    }

    /// Submits an I/O command to queue 1 and reads the matching completion.
    func submitIO(_ words: [UInt32], queue: inout QueueDriver, completionIndex: Int) -> Completion {
        submit(words, to: &queue)
        return completion(of: queue, at: completionIndex)
    }

    /// Sets one MSI-X table entry through the BAR.
    func setMSIXEntry(vector: Int, address: UInt64, data: UInt32, masked: Bool) {
        let base = QueueOffset.msixTable + vector * 16
        write(base, address, size: 8)
        write(base + 8, UInt64(data))
        write(base + 12, masked ? 1 : 0)
    }

    func pendingBits() -> UInt64 {
        read(QueueOffset.pba, size: 8)
    }

    /// Offset of an I/O queue doorbell inside the BAR.
    static func doorbell(submissionQueue index: Int) -> Int {
        QueueOffset.doorbells + index * 8
    }

    static func doorbell(completionQueue index: Int) -> Int {
        QueueOffset.doorbells + index * 8 + 4
    }
}

private func makePattern(count: Int, seed: UInt8 = 5) -> [UInt8] {
    (0..<count).map { UInt8(truncatingIfNeeded: Int($0) * 11 + Int(seed)) }
}

private func string(from bytes: ArraySlice<UInt8>) -> String {
    // The controller pads the textual fields with spaces (NVMe 1.4 §5.15.2.2),
    // so only the padding at the end is dropped.
    var trimmed = ArraySlice(bytes)
    while let last = trimmed.last, last == 0 || last == 0x20 {
        trimmed = trimmed.dropLast()
    }
    return String(decoding: trimmed, as: UTF8.self)
}

@Suite("NVMe controller")
struct NVMeTests {
    // MARK: - PCI identity and capabilities

    @Test("PCI identity and MSI-X capability describe the controller")
    func pciIdentity() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize * 4))

        #expect(harness.configRead(register: 0x00, size: 2) == 0x1AF4)
        #expect(harness.configRead(register: 0x02, size: 2) == 0x1101)
        #expect(harness.configRead(register: 0x08, size: 1) == 0)
        // Class 0x010802: revision byte first, then progIF, subclass, class.
        #expect(harness.configRead(register: 0x09, size: 1) == 0x02)
        #expect(harness.configRead(register: 0x0A, size: 1) == 0x08)
        #expect(harness.configRead(register: 0x0B, size: 1) == 0x01)
        #expect(harness.configRead(register: 0x2C, size: 2) == 0x1AF4)
        #expect(harness.configRead(register: 0x2E, size: 2) == 0x1101)
        #expect(harness.configRead(register: 0x3D, size: 1) == 1)

        // One 16 KiB BAR in slot 0; a probe reports ~(size - 1).
        harness.configWrite(register: 0x10, value: 0xFFFF_FFFF)
        #expect(harness.configRead(register: 0x10) == 0xFFFF_C000)
        harness.configWrite(register: 0x10, value: NVMeHarness.barBase)

        // The capability list holds one MSI-X capability.
        #expect(harness.configRead(register: 0x34, size: 1) == 0x40)
        #expect(harness.configRead(register: 0x40, size: 1) == 0x11)
        #expect(harness.configRead(register: 0x41, size: 1) == 0)
        // Table size minus one = 15, table at 0x2000, PBA at 0x3000.
        #expect(harness.readMessageControl() & 0x07FF == 15)
        #expect(harness.configRead(register: 0x44) == 0x2000)
        #expect(harness.configRead(register: 0x48) == 0x3000)
    }

    @Test("Message Control only keeps the Enable and Function Mask bits")
    func messageControlReservedBits() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))

        // Bit 13 and every other reserved bit must read back as zero; the table
        // size in bits 10:0 is not affected either.
        harness.writeMessageControl(0xE000)
        #expect(harness.readMessageControl() == 0xC00F)

        harness.writeMessageControl(0x8000)
        #expect(harness.readMessageControl() == 0x800F)

        harness.writeMessageControl(0xC000)
        #expect(harness.readMessageControl() == 0xC00F)

        harness.writeMessageControl(0)
        #expect(harness.readMessageControl() == 0x000F)
    }

    @Test("CAP reports the queue limits, the NVM command set and the timeout")
    func capabilities() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        let value = harness.read(NVMeHarness.Register.capabilities, size: 8)

        #expect(value & 0xFFFF == 255)                  // MQES
        #expect(value & (1 << 16) != 0)                 // CQR
        #expect((value >> 24) & 0xFF == 20)             // TO
        #expect((value >> 32) & 0xF == 0)               // DSTRD
        #expect(value & (1 << 37) != 0)                 // CSS: NVM
        #expect((value >> 48) & 0xF == 0)               // MPSMIN
        #expect((value >> 52) & 0xF == 0)               // MPSMAX
        #expect(harness.read(NVMeHarness.Register.version, size: 4) == 0x0001_0400)
    }

    // MARK: - Bring-up

    @Test("The controller reports RDY after the admin queues are programmed")
    func enableSequence() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))

        #expect(harness.readStatus() == 0)
        harness.bringUp()
        #expect(harness.isReady)
        // CFS stays clear on a successful enable.
        #expect(harness.readStatus() & 0b10 == 0)
        // RDY only appears when EN is set.
        #expect(harness.read(NVMeHarness.Register.configuration) & 1 == 1)
    }

    @Test("An enable without valid admin queues reports a controller fatal status")
    func enableWithoutQueues() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.write(NVMeHarness.Register.adminQueueAttributes, 7 | (7 << 16))
        harness.enable()
        #expect(!harness.isReady)
        #expect(harness.readStatus() & 0b10 != 0)
    }

    // MARK: - Identify

    @Test("Identify Controller reports the device fields")
    func identifyController() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize), serial: "test-serial")
        harness.bringUp()

        let completion = harness.identify(cns: 1, namespace: 0, buffer: NVMeHarness.Layout.identify)
        #expect(completion.succeeded)

        let bytes = harness.ram.readBytes(at: NVMeHarness.Layout.identify, count: 4096)
        #expect(UInt16(bytes[0]) | UInt16(bytes[1]) << 8 == 0x1AF4)
        #expect(UInt16(bytes[2]) | UInt16(bytes[3]) << 8 == 0x1AF4)
        #expect(string(from: bytes[4..<24]) == "test-serial")
        #expect(string(from: bytes[0x18..<0x40]) == "Intersect NVMe")
        #expect(string(from: bytes[0x40..<0x48]) == "0.1")
        #expect(bytes[0x4D] == 9)

        func word(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset])
                | UInt32(bytes[offset + 1]) << 8
                | UInt32(bytes[offset + 2]) << 16
                | UInt32(bytes[offset + 3]) << 24
        }
        #expect(word(0x50) == 0x0001_0400)
        #expect(bytes[0x200] == 0x66)
        #expect(bytes[0x201] == 0x44)
        #expect(word(0x204) == 1)
        #expect(UInt16(bytes[0x208]) | UInt16(bytes[0x209]) << 8 == 0x000C)
        #expect(bytes[0x20E] == 1)
        // AERL is the log2 of the maximum number of AERs (four are accepted):
        // NVMe 1.4 §5.15.2.2, figure 251.
        #expect(bytes[0x20F] & 0x07 == 3)
        // SN, MN and FR are padded with spaces, not zero bytes.
        #expect(bytes[4..<24].allSatisfy { $0 != 0 })
        #expect(bytes[0x18..<0x40].allSatisfy { $0 != 0 })
        #expect(bytes[0x40..<0x48].allSatisfy { $0 != 0 })
        #expect(bytes[23] == 0x20)
        #expect(bytes[0x3F] == 0x20)
        #expect(bytes[0x47] == 0x20)
    }

    @Test("The admin queue may grow to MQES + 1 entries")
    func adminQueueSizeFollowsCap() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        let cap = harness.read(NVMeHarness.Register.capabilities, size: 8)
        #expect((cap & 0xFFFF) + 1 == 256)   // MQES + 1
        // The CAP limit is now the admin queue limit as well, so 256 entries
        // (which the old 4096 limit also allowed) must still be accepted and
        // 257 must not be.
        harness.bringUp(adminEntries: 256)
        #expect(harness.isReady)
        #expect(harness.readStatus() & 0b10 == 0)

        let tooLarge = try NVMeHarness(content: makePattern(count: blockSize))
        tooLarge.bringUp(adminEntries: 257)
        #expect(!tooLarge.isReady)
        #expect(tooLarge.readStatus() & 0b10 != 0)
    }

    @Test("A submission entry follows the NVMe 1.4 byte layout")
    func submissionEntryLayout() throws {
        // NVMe 1.4 Figure 130: byte 0 CDW0, 4 NSID, 8 reserved, 12 MPTR,
        // 20 reserved, 24 PRP1, 32 PRP2, 40 CDW10. A real driver (edk2
        // NvmExpressDxe, observed on the machine) puts the identify buffer
        // in PRP1 at byte 24; the model used to read it from byte 8.
        let harness = try NVMeHarness(content: makePattern(count: blockSize), serial: "layout")
        harness.bringUp()

        let identifier = harness.nextAdminCommandID
        let words: [UInt32] = [
            0x06 | (identifier << 16),   // CDW0: Identify, CID
            0,                           // NSID
            0, 0, 0, 0,                  // reserved, MPTR, reserved
            UInt32(harness.ram.address(NVMeHarness.Layout.identify) & 0xFFFF_FFFF),
            UInt32(harness.ram.address(NVMeHarness.Layout.identify) >> 32),
            0, 0,                        // PRP2
            1,                           // CDW10: CNS = identify controller
        ]
        harness.submitAdmin(words)
        let completion = harness.consumeAdminCompletion()
        #expect(completion.succeeded)
        let bytes = harness.ram.readBytes(at: NVMeHarness.Layout.identify, count: 4096)
        #expect(UInt16(bytes[0]) | UInt16(bytes[1]) << 8 == 0x1AF4)
    }

    @Test("Identify Namespace reports the capacity and the LBA format")
    func identifyNamespace() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize * 8))
        harness.bringUp()

        let completion = harness.identify(cns: 0, buffer: NVMeHarness.Layout.identify)
        #expect(completion.succeeded)

        let bytes = harness.ram.readBytes(at: NVMeHarness.Layout.identify, count: 4096)
        func doubleWord(_ offset: Int) -> UInt64 {
            (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[offset + $1]) << (8 * UInt64($1)) }
        }
        #expect(doubleWord(0x00) == 8)   // NSZE
        #expect(doubleWord(0x08) == 8)   // NCAP
        #expect(doubleWord(0x10) == 8)   // NUSE
        #expect(bytes[0x19] == 0)        // NLBAF
        #expect(bytes[0x1A] == 0)        // FLBAS
        #expect(bytes[0x82] == 9)        // LBAF0: LBADS in bits 23:16
    }

    @Test("Identify with an unsupported CNS fails with Invalid Field")
    func identifyInvalidCNS() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.bringUp()
        let completion = harness.identify(cns: 9, buffer: NVMeHarness.Layout.identify)
        #expect(!completion.succeeded)
        #expect(completion.status == 0x002)
    }

    @Test("Identify with the active namespace list returns namespace 1")
    func identifyNamespaceList() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.bringUp()
        #expect(harness.identify(cns: 2, namespace: 0, buffer: NVMeHarness.Layout.identify).succeeded)
        let bytes = harness.ram.readBytes(at: NVMeHarness.Layout.identify, count: 8)
        #expect(bytes[0] == 1 && bytes[1] == 0 && bytes[2] == 0 && bytes[3] == 0)
        #expect(bytes[4...] == [0, 0, 0, 0])
    }

    // MARK: - Features

    @Test("Set Features reports the queue counts zero based, capped at fourteen")
    func numberOfQueues() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.bringUp()

        // NVMe 1.4 §5.21.1.4: NSQR / NCQR and NSQA / NCQA are both the queue
        // count minus one. Fifteen I/O queues are offered, so the largest value
        // the controller may return is 14.
        let granted = harness.adminCommand([
            0x09 | (1 << 16), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x07, 4 | (4 << 16),
        ])
        #expect(granted.succeeded)
        #expect(granted.result == 4 | (4 << 16))

        let capped = harness.adminCommand([
            0x09 | (2 << 16), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x07, 40 | (40 << 16),
        ])
        #expect(capped.result == 14 | (14 << 16))

        // Get Features repeats the same zero based count.
        let readBack = harness.adminCommand([
            0x0A | (3 << 16), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x07,
        ])
        #expect(readBack.result == 14 | (14 << 16))
    }

    @Test("Set Features Number of Queues fails once a queue has been created")
    func numberOfQueuesAfterQueueCreation() throws {
        // NVMe 1.4 §5.21.1.7: a Set Features for the number of queues after any
        // I/O submission or completion queue has been created fails with
        // Command Sequence Error (SCT 0, SC 0Ch).
        let pair = try NVMeHarness(content: makePattern(count: blockSize))
        pair.bringUp()
        // A Set Features before any queue exists is accepted and remembered.
        let initial = pair.adminCommand([
            0x09 | (1 << 16), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x07, 2 | (2 << 16),
        ])
        #expect(initial.succeeded)
        #expect(initial.result == 2 | (2 << 16))
        #expect(pair.createIOQueues().submissionCompletion.succeeded)
        let rejected = pair.adminCommand([
            0x09 | (2 << 16), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x07, 4 | (4 << 16),
        ])
        #expect(!rejected.succeeded)
        #expect(rejected.status == 0x00C)

        // The refused request leaves the stored count alone.
        let readBack = pair.adminCommand([
            0x0A | (3 << 16), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x07,
        ])
        #expect(readBack.succeeded)
        #expect(readBack.result == 2 | (2 << 16))

        // A completion queue on its own is enough to reject the request: the
        // rule covers submission and completion queues alike.
        let single = try NVMeHarness(content: makePattern(count: blockSize))
        single.bringUp()
        let created = single.adminCommand([
            0x05 | (1 << 16), 0,
            0, 0, 0, 0,
            UInt32(single.ram.address(NVMeHarness.Layout.ioCompletion)),
            UInt32(single.ram.address(NVMeHarness.Layout.ioCompletion) >> 32),
            0, 0,
            1 | (7 << 16),
            1,
        ])
        #expect(created.succeeded)
        let alsoRejected = single.adminCommand([
            0x09 | (2 << 16), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x07, 0,
        ])
        #expect(!alsoRejected.succeeded)
        #expect(alsoRejected.status == 0x00C)
    }

    @Test("Set Features rejects the identifiers the controller does not implement")
    func unsupportedFeatureIdentifiers() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.bringUp()

        for identifier in [UInt32(0x00), 0x03, 0x05, 0x0C, 0x0D, 0x0F, 0x10, 0x11, 0x7F] {
            let completion = harness.adminCommand([
                0x09 | (identifier << 16), 0, 0, 0, 0, 0, 0, 0, 0, 0, identifier, 1,
            ])
            #expect(!completion.succeeded, "feature 0x\(String(identifier, radix: 16))")
            #expect(completion.status == 0x002)
        }

        // Arbitration, Power Management, Temperature Threshold, Volatile Write
        // Cache, Number of Queues, Interrupt Coalescing, Interrupt Vector
        // Configuration, Write Atomicity and Async Event Configuration are the
        // identifiers the controller accepts.
        for identifier in [UInt32(0x01), 0x02, 0x04, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B] {
            let completion = harness.adminCommand([
                0x09 | (identifier << 16), 0, 0, 0, 0, 0, 0, 0, 0, 0, identifier, 1,
            ])
            #expect(completion.succeeded, "feature 0x\(String(identifier, radix: 16))")
        }
    }

    @Test("An unsupported log page fails with Invalid Log Page")
    func unsupportedLogPage() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.bringUp()
        let completion = harness.getLogPage(
            lid: 4, doubleWords: 16, buffer: NVMeHarness.Layout.identify
        )
        #expect(!completion.succeeded)
        // Status Code Type 1 (command specific), status code 0x09.
        #expect(completion.status == 0x109)
    }

    @Test("The SMART / Health log reports the fixed controller values")
    func smartHealthLog() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.bringUp()
        harness.ram.writeBytes(
            [UInt8](repeating: 0xFF, count: 512), at: NVMeHarness.Layout.identify
        )

        let completion = harness.getLogPage(
            lid: 2, doubleWords: 128, buffer: NVMeHarness.Layout.identify
        )
        #expect(completion.succeeded)

        let bytes = harness.ram.readBytes(at: NVMeHarness.Layout.identify, count: 512)
        #expect(bytes[0] == 0)                                    // Critical Warning
        // Composite Temperature, in kelvin, in bytes 1:2.
        #expect(UInt16(bytes[1]) | UInt16(bytes[2]) << 8 == 300)
        #expect(bytes[3] == 100)                                  // Available Spare
        #expect(bytes[4] == 10)                                   // Spare Threshold
        #expect(bytes[5] == 0)                                    // Percentage Used
        #expect(Array(bytes[6...]) == [UInt8](repeating: 0, count: 506))
    }

    @Test("The error and firmware log pages are empty")
    func errorAndFirmwareLogs() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.bringUp()

        for lid in [UInt32(1), 3] {
            harness.ram.writeBytes(
                [UInt8](repeating: 0xFF, count: 64), at: NVMeHarness.Layout.identify
            )
            let completion = harness.getLogPage(
                lid: lid, doubleWords: 16, buffer: NVMeHarness.Layout.identify
            )
            #expect(completion.succeeded, "log page \(lid)")
            #expect(harness.ram.readBytes(at: NVMeHarness.Layout.identify, count: 64)
                    == [UInt8](repeating: 0, count: 64))
        }
    }

    @Test("Get Features reports the volatile write cache as enabled")
    func volatileWriteCache() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.bringUp()
        let completion = harness.adminCommand([
            0x0A | (1 << 16), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x06,
        ])
        #expect(completion.succeeded)
        #expect(completion.result == 1)
    }

    @Test("Get Log Page fills the requested length with zeroes")
    func logPage() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.bringUp()
        harness.ram.writeBytes([0xFF, 0xFF, 0xFF, 0xFF], at: NVMeHarness.Layout.identify)

        // 16 double words = 64 bytes from the Error Information log (LID 1),
        // which this controller reports as empty.
        let completion = harness.getLogPage(
            lid: 1, doubleWords: 16, buffer: NVMeHarness.Layout.identify
        )
        #expect(completion.succeeded)
        #expect(harness.ram.readBytes(at: NVMeHarness.Layout.identify, count: 64)
                == [UInt8](repeating: 0, count: 64))
    }

    @Test("An unknown admin opcode fails with Invalid Opcode")
    func invalidAdminOpcode() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.bringUp()
        let completion = harness.adminCommand([0x7F | (1 << 16)])
        #expect(completion.status == 0x001)
    }

    @Test("An asynchronous event request stays pending and Abort succeeds")
    func asynchronousEventsAndAbort() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.bringUp()

        // The request consumes its submission entry but writes no completion.
        harness.submitAdmin([0x0C | (1 << 16)])
        #expect(harness.ram.readBytes(at: NVMeHarness.Layout.adminCompletion, count: 16)
                == [UInt8](repeating: 0, count: 16))

        // Abort is answered with success.
        let abort = harness.adminCommand([0x08 | (2 << 16), 0, 1])
        #expect(abort.succeeded)
    }

    @Test("Deleting an I/O queue pair succeeds once both halves exist")
    func deleteQueues() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.bringUp()
        #expect(harness.createIOQueues().submissionCompletion.succeeded)

        let deleteSubmission = harness.adminCommand([0x00 | (5 << 16), 0, 0, 0, 0, 0, 0, 0, 0, 0, 1])
        #expect(deleteSubmission.succeeded)
        let deleteCompletion = harness.adminCommand([0x04 | (6 << 16), 0, 0, 0, 0, 0, 0, 0, 0, 0, 1])
        #expect(deleteCompletion.succeeded)
    }

    // MARK: - I/O queues

    @Test("Create I/O CQ then SQ succeeds and commands are served")
    func createQueues() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize * 4))
        harness.bringUp()

        let queues = harness.createIOQueues()
        #expect(queues.completion.succeeded)
        #expect(queues.submissionCompletion.succeeded)
        #expect(queues.completion.submissionQueue == 0)

        var io = queues.submission
        harness.ram.writeBytes([UInt8](repeating: 0, count: 4), at: NVMeHarness.Layout.pageA)
        let completion = harness.submitIO(
            harness.readBlocks(
                commandID: 1, block: 1, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &io,
            completionIndex: 0
        )
        #expect(completion.succeeded)
        #expect(completion.submissionQueue == 1)
        #expect(completion.commandID == 1)
    }

    @Test("A queue without physically contiguous pages is rejected")
    func nonContiguousQueue() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.bringUp()

        let completion = harness.adminCommand([
            0x05 | (1 << 16), 0,
            UInt32(harness.ram.address(NVMeHarness.Layout.ioCompletion)),
            UInt32(harness.ram.address(NVMeHarness.Layout.ioCompletion) >> 32),
            0, 0, 0, 0, 0, 0,
            1 | (7 << 16),
            0,   // PC clear
        ])
        #expect(!completion.succeeded)
        #expect(completion.status == 0x002)
    }

    // MARK: - Doorbell robustness

    @Test("A doorbell for a half-created queue pair is ignored")
    func doorbellOnHalfQueue() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize * 4))
        harness.bringUp()

        // Completion queue 1 without its submission queue: ringing the SQ tail
        // must not trap (there is no ring to divide by).
        let completionQueue = harness.ram.address(NVMeHarness.Layout.ioCompletion)
        let createCompletion = harness.adminCommand([
            0x05 | (1 << 16), 0,
            0, 0, 0, 0,
            UInt32(completionQueue & 0xFFFF_FFFF),
            UInt32(completionQueue >> 32),
            0, 0,
            1 | (7 << 16),
            1 | 2,
        ])
        #expect(createCompletion.succeeded)

        harness.write(NVMeHarness.doorbell(submissionQueue: 1), 1)
        harness.write(NVMeHarness.doorbell(completionQueue: 1), 0)
        #expect(harness.isReady)

        // Submission queue 2 without its completion queue: ringing the CQ head
        // must be ignored as well.
        let submissionQueue = harness.ram.address(NVMeHarness.Layout.ioSubmission)
        let createSubmission = harness.adminCommand([
            0x01 | (2 << 16), 0,
            0, 0, 0, 0,
            UInt32(submissionQueue & 0xFFFF_FFFF),
            UInt32(submissionQueue >> 32),
            0, 0,
            2 | (7 << 16),
            1 | (1 << 16),
        ])
        #expect(createSubmission.succeeded)

        harness.write(NVMeHarness.doorbell(completionQueue: 2), 0)
        harness.write(NVMeHarness.doorbell(submissionQueue: 2), 1)
        // The submission had no completion queue, so nothing was served.
        #expect(harness.ram.readBytes(at: NVMeHarness.Layout.ioCompletion, count: 16)
                == [UInt8](repeating: 0, count: 16))
        #expect(harness.isReady)
    }

    @Test("AQA, ASQ and ACQ are read only while the controller is enabled")
    func adminQueueRegistersAfterEnable() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize * 4))
        harness.bringUp()

        // Point the admin queue somewhere else while EN = 1. NVMe 1.4 §3.1.4:
        // these registers are only writable while the controller is disabled.
        let originalSubmission = harness.read(NVMeHarness.Register.adminSubmission, size: 8)
        let originalCompletion = harness.read(NVMeHarness.Register.adminCompletion, size: 8)
        let originalAttributes = harness.read(NVMeHarness.Register.adminQueueAttributes)
        harness.write(NVMeHarness.Register.adminQueueAttributes, 3 | (3 << 16))
        harness.write(
            NVMeHarness.Register.adminSubmission,
            harness.ram.address(NVMeHarness.Layout.pageA)
        )
        harness.write(
            NVMeHarness.Register.adminCompletion,
            harness.ram.address(NVMeHarness.Layout.pageB)
        )
        #expect(harness.read(NVMeHarness.Register.adminSubmission, size: 8) == originalSubmission)
        #expect(harness.read(NVMeHarness.Register.adminCompletion, size: 8) == originalCompletion)
        #expect(harness.read(NVMeHarness.Register.adminQueueAttributes) == originalAttributes)

        // The original admin queue still serves commands.
        #expect(harness.identify(cns: 1, buffer: NVMeHarness.Layout.identify).succeeded)
    }
}


/// The data path, error statuses, interrupts and controller reset.
@Suite("NVMe data path")
struct NVMeDataPathTests {
    /// A ready controller with one I/O queue pair, plus the queue cursor.
    private func ready(
        content: [UInt8], readOnly: Bool = false, entries: Int = 8, ramSize: Int = 0x20_0000
    ) throws -> (NVMeHarness, QueueDriver) {
        let harness = try NVMeHarness(content: content, readOnly: readOnly, ramSize: ramSize)
        harness.bringUp()
        let queues = harness.createIOQueues(entries: entries)
        #expect(queues.completion.succeeded)
        #expect(queues.submissionCompletion.succeeded)
        return (harness, queues.submission)
    }

    /// Keeps the backing-file work handed to the executor until a test runs it.
    private final class DeferredIO: @unchecked Sendable {
        private(set) var jobs: [() -> Void] = []

        var executor: NVMeController.IOExecutor {
            { [self] job in jobs.append(job) }
        }

        /// Runs every job collected so far, in the given order.
        func run(reversed: Bool = false) {
            let pending = jobs
            jobs = []
            for job in reversed ? pending.reversed() : pending {
                job()
            }
        }
    }

    @Test("An I/O doorbell hands its commands to the executor and returns before they run")
    func ioDoorbellReturnsBeforeIOCompletes() throws {
        let deferred = DeferredIO()
        let harness = try NVMeHarness(content: [UInt8](repeating: 0, count: 4096), ioExecutor: deferred.executor)
        harness.bringUp()
        let created = harness.createIOQueues(entries: 8)
        #expect(created.completion.succeeded && created.submissionCompletion.succeeded)
        var queue = created.submission

        let commands = (1...4).map {
            harness.writeZeroes(commandID: UInt32($0), block: UInt64($0 - 1), count: 1)
        }
        harness.submitBatch(commands, to: &queue)
        // The doorbell has returned, but no backing-file command has run yet.
        #expect(deferred.jobs.count == 4)
        #expect(harness.completion(of: queue, at: 0).phase == false)

        // Completions may arrive out of order: run the last command first.
        deferred.run(reversed: true)
        #expect(harness.completion(of: queue, at: 0).commandID == 4)
        #expect(harness.completion(of: queue, at: 3).commandID == 1)
        for index in 0..<4 {
            #expect(harness.completion(of: queue, at: index).succeeded)
        }
    }

    @Test("A full completion queue holds finished I/O until the head moves")
    func asyncFullCompletionQueue() throws {
        let deferred = DeferredIO()
        let harness = try NVMeHarness(content: [UInt8](repeating: 0, count: 8 * 512), ioExecutor: deferred.executor)
        harness.bringUp()
        let created = harness.createIOQueues(entries: 8)
        var queue = created.submission

        // Seven commands fill the seven usable slots of the completion ring.
        let batch = (1...7).map {
            harness.writeZeroes(commandID: UInt32($0), block: UInt64($0 - 1), count: 1)
        }
        harness.submitBatch(batch, to: &queue)
        #expect(deferred.jobs.count == 7)
        deferred.run()
        #expect(harness.completion(of: queue, at: 6).commandID == 7)
        #expect(harness.completion(of: queue, at: 7).phase == false)

        // The eighth command is still executed, but its completion is held.
        harness.submit(harness.writeZeroes(commandID: 8, block: 7, count: 1), to: &queue)
        #expect(deferred.jobs.count == 1)
        deferred.run()
        #expect(harness.completion(of: queue, at: 7).phase == false)

        harness.ringCompletionHead(1, on: queue)
        #expect(harness.completion(of: queue, at: 7).commandID == 8)
        #expect(harness.completion(of: queue, at: 7).succeeded)
    }

    @Test("Resetting the controller drops I/O that was still in flight")
    func resetDropsInFlightIO() throws {
        let deferred = DeferredIO()
        let harness = try NVMeHarness(content: [UInt8](repeating: 0, count: 4096), ioExecutor: deferred.executor)
        harness.bringUp()
        let created = harness.createIOQueues(entries: 8)
        var queue = created.submission

        harness.submit(harness.writeZeroes(commandID: 1, block: 0, count: 1), to: &queue)
        #expect(deferred.jobs.count == 1)

        harness.controller.reset()
        let settled = harness.lines.recorded
        deferred.run()
        // The queue is gone, so the late completion must not be written and
        // must not raise the interrupt line.
        #expect(harness.completion(of: queue, at: 0).phase == false)
        #expect(harness.lines.recorded == settled)
    }

    // MARK: - Read

    @Test("Read with PRP1 only copies one block into guest RAM")
    func readWithPrp1() throws {
        let content = makePattern(count: blockSize * 4)
        let (harness, base) = try ready(content: content)
        var queue = base

        let completion = harness.submitIO(
            harness.readBlocks(
                commandID: 1, block: 2, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(completion.succeeded)
        #expect(completion.submissionQueue == 1)
        // The head in the completion entry points at the next free slot.
        #expect(completion.submissionHead == 1)
        #expect(completion.commandID == 1)
        #expect(completion.phase)
        #expect(harness.ram.readBytes(at: NVMeHarness.Layout.pageA, count: blockSize)
                == Array(content[blockSize * 2..<blockSize * 3]))
    }

    @Test("Read across a page boundary uses PRP2 as the second page")
    func readWithPrp2() throws {
        let content = makePattern(count: blockSize * 8, seed: 9)
        let (harness, base) = try ready(content: content)
        var queue = base

        // The data buffer starts eight bytes into a page and spans two blocks,
        // so 504 bytes land in PRP1 and the remaining 520 need two more pages.
        let offset = NVMeHarness.Layout.pageA + 8
        let prp1 = harness.ram.address(offset)
        let prp2 = harness.ram.address(NVMeHarness.Layout.pageB)
        let completion = harness.submitIO(
            harness.readBlocks(commandID: 1, block: 0, count: 1, prp1: prp1, prp2: prp2),
            queue: &queue, completionIndex: 0
        )
        #expect(completion.succeeded)
        #expect(harness.ram.readBytes(at: offset, count: blockSize)
                == Array(content[0..<blockSize]))

        // A single block that starts eight bytes before the end of a page moves
        // the last eight bytes through PRP2.
        let nearEnd = NVMeHarness.Layout.pageC + 4096 - 8
        let second = harness.submitIO(
            harness.readBlocks(
                commandID: 2, block: 1, count: 1,
                prp1: harness.ram.address(nearEnd),
                prp2: harness.ram.address(NVMeHarness.Layout.pageD)
            ),
            queue: &queue, completionIndex: 1
        )
        #expect(second.succeeded)
        #expect(harness.ram.readBytes(at: nearEnd, count: 8)
                == Array(content[blockSize..<(blockSize + 8)]))
        #expect(harness.ram.readBytes(at: NVMeHarness.Layout.pageD, count: blockSize - 8)
                == Array(content[(blockSize + 8)..<(blockSize * 2)]))
    }

    @Test("Read of four pages follows the PRP list")
    func readWithPrpList() throws {
        let content = makePattern(count: blockSize * 32, seed: 21)
        let (harness, base) = try ready(content: content)
        var queue = base

        // PRP1 holds one page, PRP2 points at a list of further pages.
        let prp1 = harness.ram.address(NVMeHarness.Layout.pageA)
        let list = harness.ram.address(NVMeHarness.Layout.prpList)
        let pages = [
            NVMeHarness.Layout.pageB,
            NVMeHarness.Layout.pageC,
            NVMeHarness.Layout.pageD,
        ].map { harness.ram.address($0) }
        for (index, page) in pages.enumerated() {
            harness.ram.pointer.storeBytes(
                of: page.littleEndian, toByteOffset: NVMeHarness.Layout.prpList + index * 8, as: UInt64.self
            )
        }

        let completion = harness.submitIO(
            harness.readBlocks(commandID: 1, block: 0, count: 32, prp1: prp1, prp2: list),
            queue: &queue, completionIndex: 0
        )
        #expect(completion.succeeded)

        var expected: [UInt8] = []
        for (index, layout) in [
            NVMeHarness.Layout.pageA, NVMeHarness.Layout.pageB,
            NVMeHarness.Layout.pageC, NVMeHarness.Layout.pageD,
        ].enumerated() {
            let copied = harness.ram.readBytes(at: layout, count: 4096)
            #expect(copied == Array(content[index * 4096..<(index + 1) * 4096]))
            expected.append(contentsOf: copied)
        }
        #expect(expected == Array(content[0..<16384]))
    }

    // MARK: - Write

    @Test("Write stores the guest buffer in the backing file")
    func writeBlocks() throws {
        let original = makePattern(count: blockSize * 4, seed: 3)
        let (harness, base) = try ready(content: original)
        var queue = base

        let replacement = makePattern(count: blockSize * 2, seed: 200)
        harness.ram.writeBytes(replacement, at: NVMeHarness.Layout.pageA)

        let completion = harness.submitIO(
            harness.writeBlocks(
                commandID: 7, block: 1, count: 2,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(completion.succeeded)
        #expect(completion.commandID == 7)

        let stored = harness.disk.contents()
        #expect(Array(stored[0..<blockSize]) == Array(original[0..<blockSize]))
        #expect(Array(stored[blockSize..<(blockSize * 3)]) == replacement)
        #expect(Array(stored[(blockSize * 3)..<(blockSize * 4)])
                == Array(original[(blockSize * 3)..<(blockSize * 4)]))
    }

    /// A guest data buffer whose pages are far apart in guest RAM. `prp1` and
    /// `prp2` describe it as a command would; `runs` lists the guest bytes in
    /// buffer order.
    private struct ScatteredBuffer {
        let prp1: UInt64
        let prp2: UInt64
        let runs: [(address: UInt64, length: Int)]
    }

    /// Lays `length` bytes over pages that are not adjacent in guest RAM, with
    /// the first page starting `firstOffset` bytes in, and writes the PRP list
    /// that the buffer needs.
    private func scatter(_ ram: GuestRAM, pageBase: Int, firstOffset: Int, length: Int) -> ScatteredBuffer {
        func page(_ index: Int) -> UInt64 {
            ram.address(pageBase + index * 0x2000)
        }

        var runs: [(address: UInt64, length: Int)] = []
        let firstLength = min(length, 4096 - firstOffset)
        runs.append((page(0) + UInt64(firstOffset), firstLength))

        var remaining = length - firstLength
        var entries: [UInt64] = []
        while remaining > 0 {
            let count = min(remaining, 4096)
            let address = page(entries.count + 1)
            entries.append(address)
            runs.append((address, count))
            remaining -= count
        }
        for (index, entry) in entries.enumerated() {
            ram.pointer.storeBytes(
                of: entry.littleEndian,
                toByteOffset: NVMeHarness.Layout.prpList + index * 8,
                as: UInt64.self
            )
        }

        let prp2: UInt64
        switch entries.count {
        case 0: prp2 = 0
        case 1: prp2 = entries[0]
        default: prp2 = ram.address(NVMeHarness.Layout.prpList)
        }
        return ScatteredBuffer(prp1: page(0) + UInt64(firstOffset), prp2: prp2, runs: runs)
    }

    private func fill(_ ram: GuestRAM, _ buffer: ScatteredBuffer, with bytes: [UInt8]) {
        var cursor = 0
        for run in buffer.runs {
            ram.writeBytes(
                Array(bytes[cursor..<(cursor + run.length)]),
                at: Int(run.address - ram.base)
            )
            cursor += run.length
        }
    }

    private func gather(_ ram: GuestRAM, _ buffer: ScatteredBuffer) -> [UInt8] {
        buffer.runs.flatMap { run in
            ram.readBytes(at: Int(run.address - ram.base), count: run.length)
        }
    }

    @Test("A 128 KiB write from scattered pages reaches the file in one system call")
    func writeScatteredInOneCall() throws {
        let (harness, base) = try ready(content: [UInt8](repeating: 0, count: 256 * 1024))
        var queue = base
        let length = 128 * 1024
        let data = makePattern(count: length, seed: 41)
        let buffer = scatter(harness.ram, pageBase: 0x10_0000, firstOffset: 0x200, length: length)
        fill(harness.ram, buffer, with: data)

        let before = harness.controller.backingFileCallCount
        let completion = harness.submitIO(
            harness.writeBlocks(commandID: 1, block: 0, count: 256, prp1: buffer.prp1, prp2: buffer.prp2),
            queue: &queue, completionIndex: 0
        )
        #expect(completion.succeeded)
        #expect(harness.controller.backingFileCallCount - before == 1)
        #expect(Array(harness.disk.contents()[0..<length]) == data)
    }

    @Test("A 128 KiB read into scattered pages returns the file bytes in order in one system call")
    func readScatteredInOneCall() throws {
        let content = makePattern(count: 256 * 1024, seed: 13)
        let (harness, base) = try ready(content: content)
        var queue = base
        let length = 128 * 1024
        let buffer = scatter(harness.ram, pageBase: 0x18_0000, firstOffset: 0x200, length: length)

        let before = harness.controller.backingFileCallCount
        let completion = harness.submitIO(
            harness.readBlocks(commandID: 1, block: 16, count: 256, prp1: buffer.prp1, prp2: buffer.prp2),
            queue: &queue, completionIndex: 0
        )
        #expect(completion.succeeded)
        #expect(harness.controller.backingFileCallCount - before == 1)
        #expect(gather(harness.ram, buffer) == Array(content[(16 * blockSize)..<(16 * blockSize + length)]))
    }

    @Test("A 2 MiB aligned write and read across 512 scattered pages each complete in one system call")
    func writeAndReadTwoMiBAligned() throws {
        let length = 2 * 1024 * 1024
        let blockCount = UInt16(length / blockSize)
        let (harness, base) = try ready(
            content: [UInt8](repeating: 0, count: length + blockSize * 4),
            ramSize: 0x60_0000
        )
        var queue = base

        let data = makePattern(count: length, seed: 53)
        let buffer = scatter(harness.ram, pageBase: 0x10_0000, firstOffset: 0, length: length)
        #expect(buffer.runs.count == 512)
        fill(harness.ram, buffer, with: data)

        let beforeWrite = harness.controller.backingFileCallCount
        let writeCompletion = harness.submitIO(
            harness.writeBlocks(
                commandID: 1, block: 2, count: blockCount, prp1: buffer.prp1, prp2: buffer.prp2
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(writeCompletion.succeeded)
        #expect(harness.controller.backingFileCallCount - beforeWrite == 1)
        #expect(Array(harness.disk.contents()[(2 * blockSize)..<(2 * blockSize + length)]) == data)

        // Clear the scattered pages, then read the 2 MiB back.
        fill(harness.ram, buffer, with: [UInt8](repeating: 0, count: length))
        let beforeRead = harness.controller.backingFileCallCount
        let readCompletion = harness.submitIO(
            harness.readBlocks(
                commandID: 2, block: 2, count: blockCount, prp1: buffer.prp1, prp2: buffer.prp2
            ),
            queue: &queue, completionIndex: 1
        )
        #expect(readCompletion.succeeded)
        #expect(harness.controller.backingFileCallCount - beforeRead == 1)
        #expect(gather(harness.ram, buffer) == data)
    }

    @Test("A 2 MiB unaligned write and read across 513 scattered pages each complete in one system call")
    func writeAndReadTwoMiBUnaligned() throws {
        let length = 2 * 1024 * 1024
        let blockCount = UInt16(length / blockSize)
        let (harness, base) = try ready(
            content: [UInt8](repeating: 0, count: length + blockSize * 4),
            ramSize: 0x60_0000
        )
        var queue = base

        // Non-page-aligned PRP1 spans 513 pages (1 in PRP1 + 512 entries in the
        // PRP list, with the final 512th entry used as a data page pointer).
        let data = makePattern(count: length, seed: 71)
        let buffer = scatter(harness.ram, pageBase: 0x10_0000, firstOffset: 0x200, length: length)
        #expect(buffer.runs.count == 513)
        fill(harness.ram, buffer, with: data)

        let beforeWrite = harness.controller.backingFileCallCount
        let writeCompletion = harness.submitIO(
            harness.writeBlocks(
                commandID: 1, block: 1, count: blockCount, prp1: buffer.prp1, prp2: buffer.prp2
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(writeCompletion.succeeded)
        #expect(harness.controller.backingFileCallCount - beforeWrite == 1)
        #expect(Array(harness.disk.contents()[blockSize..<(blockSize + length)]) == data)

        fill(harness.ram, buffer, with: [UInt8](repeating: 0, count: length))
        let beforeRead = harness.controller.backingFileCallCount
        let readCompletion = harness.submitIO(
            harness.readBlocks(
                commandID: 2, block: 1, count: blockCount, prp1: buffer.prp1, prp2: buffer.prp2
            ),
            queue: &queue, completionIndex: 1
        )
        #expect(readCompletion.succeeded)
        #expect(harness.controller.backingFileCallCount - beforeRead == 1)
        #expect(gather(harness.ram, buffer) == data)
    }

    @Test("Transfers larger than the 2 MiB MDTS limit fail with Invalid Field")
    func transferAboveMaximumDataTransferRejected() throws {
        let length = 2 * 1024 * 1024 + blockSize
        let blockCount = UInt16(length / blockSize) // 4097 blocks
        let (harness, base) = try ready(content: [UInt8](repeating: 0, count: length))
        var queue = base

        let prp1 = harness.ram.address(NVMeHarness.Layout.pageA)
        let prp2 = harness.ram.address(NVMeHarness.Layout.prpList)

        let readOver = harness.submitIO(
            harness.readBlocks(commandID: 1, block: 0, count: blockCount, prp1: prp1, prp2: prp2),
            queue: &queue, completionIndex: 0
        )
        #expect(readOver.status == 0x002)

        let writeOver = harness.submitIO(
            harness.writeBlocks(commandID: 2, block: 0, count: blockCount, prp1: prp1, prp2: prp2),
            queue: &queue, completionIndex: 1
        )
        #expect(writeOver.status == 0x002)

        let zeroesOver = harness.submitIO(
            harness.writeZeroes(commandID: 3, block: 0, count: blockCount),
            queue: &queue, completionIndex: 2
        )
        #expect(zeroesOver.status == 0x002)
    }

    @Test("A 2 MiB Write Zeroes succeeds in 512 KiB chunks without touching neighbouring blocks")
    func writeZeroesTwoMiBUsesChunks() throws {
        let length = 2 * 1024 * 1024
        let blockCount = UInt16(length / blockSize)
        let original = makePattern(count: length + blockSize * 2, seed: 31)
        let (harness, base) = try ready(content: original)
        var queue = base

        let before = harness.controller.backingFileCallCount
        let completion = harness.submitIO(
            harness.writeZeroes(commandID: 1, block: 1, count: blockCount),
            queue: &queue, completionIndex: 0
        )
        #expect(completion.succeeded)
        #expect(harness.controller.backingFileCallCount - before == 4)

        let stored = harness.disk.contents()
        #expect(Array(stored[0..<blockSize]) == Array(original[0..<blockSize]))
        #expect(Array(stored[blockSize..<(blockSize + length)]) == [UInt8](repeating: 0, count: length))
        #expect(Array(stored[(blockSize + length)...]) == Array(original[(blockSize + length)...]))
    }

    @Test("Write to a read-only disk fails with Write to Read Only Range")
    func writeToReadOnlyDisk() throws {
        let original = makePattern(count: blockSize * 2)
        let (harness, base) = try ready(content: original, readOnly: true)
        var queue = base

        harness.ram.writeBytes(makePattern(count: blockSize, seed: 77), at: NVMeHarness.Layout.pageA)
        let completion = harness.submitIO(
            harness.writeBlocks(
                commandID: 1, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(completion.status == 0x182)
        #expect(harness.disk.contents() == original)
    }

    // MARK: - Errors

    @Test("A read beyond the end of the namespace reports LBA Out of Range")
    func lbaOutOfRange() throws {
        let (harness, base) = try ready(content: makePattern(count: blockSize * 4))
        var queue = base

        let justOutside = harness.submitIO(
            harness.readBlocks(
                commandID: 1, block: 4, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(justOutside.status == 0x180)

        // A block count that runs off the end fails the same way.
        let overshoot = harness.submitIO(
            harness.readBlocks(
                commandID: 2, block: 3, count: 2,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 1
        )
        #expect(overshoot.status == 0x180)

        // The last block is still readable.
        let last = harness.submitIO(
            harness.readBlocks(
                commandID: 3, block: 3, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 2
        )
        #expect(last.succeeded)
    }

    @Test("An unknown I/O opcode fails with Invalid Opcode")
    func invalidIOOpcode() throws {
        let (harness, base) = try ready(content: makePattern(count: blockSize * 2))
        var queue = base

        let completion = harness.submitIO(
            [0x7F | (1 << 16), 1, UInt32(harness.ram.address(NVMeHarness.Layout.pageA)),
             UInt32(harness.ram.address(NVMeHarness.Layout.pageA) >> 32)],
            queue: &queue, completionIndex: 0
        )
        #expect(completion.status == 0x001)
    }

    @Test("Flush succeeds and Dataset Management leaves the data alone")
    func maintenanceCommands() throws {
        let original = makePattern(count: blockSize * 2)
        let (harness, base) = try ready(content: original)
        var queue = base

        let flush = harness.submitIO(harness.flush(), queue: &queue, completionIndex: 0)
        #expect(flush.succeeded)

        // Dataset Management (deallocate) is accepted and writes nothing back:
        // the namespace reports DLFEAT = 0, so deallocated blocks keep their
        // contents.
        harness.writeRangeDescriptor(at: NVMeHarness.Layout.prpList, block: 0, count: 1)
        let dataset = harness.submitIO(
            harness.datasetManagement(
                commandID: 3, ranges: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.prpList)
            ),
            queue: &queue, completionIndex: 1
        )
        #expect(dataset.succeeded)

        #expect(harness.disk.contents() == original)
    }

    @Test("Write Zeroes stores zeroes in the named block range")
    func writeZeroesWritesZeroes() throws {
        let original = makePattern(count: blockSize * 4, seed: 12)
        let (harness, base) = try ready(content: original)
        var queue = base

        let completion = harness.submitIO(
            harness.writeZeroes(commandID: 1, block: 1, count: 2),
            queue: &queue, completionIndex: 0
        )
        #expect(completion.succeeded)

        let stored = harness.disk.contents()
        #expect(Array(stored[0..<blockSize]) == Array(original[0..<blockSize]))
        #expect(Array(stored[blockSize..<(blockSize * 3)])
                == [UInt8](repeating: 0, count: blockSize * 2))
        #expect(Array(stored[(blockSize * 3)..<(blockSize * 4)])
                == Array(original[(blockSize * 3)..<(blockSize * 4)]))
    }

    @Test("Write Zeroes outside the namespace reports LBA Out of Range")
    func writeZeroesOutOfRange() throws {
        let original = makePattern(count: blockSize * 4)
        let (harness, base) = try ready(content: original)
        var queue = base

        let beyond = harness.submitIO(
            harness.writeZeroes(commandID: 1, block: 4, count: 1),
            queue: &queue, completionIndex: 0
        )
        #expect(beyond.status == 0x180)

        let overshoot = harness.submitIO(
            harness.writeZeroes(commandID: 2, block: 3, count: 2),
            queue: &queue, completionIndex: 1
        )
        #expect(overshoot.status == 0x180)

        #expect(harness.disk.contents() == original)
    }

    @Test("Write Zeroes on a read-only disk fails with Write to Read Only Range")
    func writeZeroesReadOnly() throws {
        let original = makePattern(count: blockSize * 2)
        let (harness, base) = try ready(content: original, readOnly: true)
        var queue = base

        let completion = harness.submitIO(
            harness.writeZeroes(commandID: 1, block: 0, count: 1),
            queue: &queue, completionIndex: 0
        )
        #expect(completion.status == 0x182)
        #expect(harness.disk.contents() == original)
    }

    @Test("Dataset Management ranges are checked against the namespace")
    func datasetManagementRange() throws {
        let original = makePattern(count: blockSize * 2)
        let (harness, base) = try ready(content: original)
        var queue = base

        let descriptor = NVMeHarness.Layout.prpList
        // One descriptor: attributes, zero based block count, starting LBA.
        harness.writeRangeDescriptor(at: descriptor, block: 2, count: 1)
        let beyond = harness.submitIO(
            harness.datasetManagement(
                commandID: 1, ranges: 1, prp1: harness.ram.address(descriptor)
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(beyond.status == 0x180)

        // A range that only touches the last block is fine.
        harness.writeRangeDescriptor(at: descriptor, block: 1, count: 1)
        let last = harness.submitIO(
            harness.datasetManagement(
                commandID: 2, ranges: 1, prp1: harness.ram.address(descriptor)
            ),
            queue: &queue, completionIndex: 1
        )
        #expect(last.succeeded)

        // A block count that runs off the end is rejected too.
        harness.writeRangeDescriptor(at: descriptor, block: 1, count: 2)
        let overshoot = harness.submitIO(
            harness.datasetManagement(
                commandID: 3, ranges: 1, prp1: harness.ram.address(descriptor)
            ),
            queue: &queue, completionIndex: 2
        )
        #expect(overshoot.status == 0x180)

        // Deallocate does not change the backing file (DLFEAT stays 0).
        #expect(harness.disk.contents() == original)
    }

    // MARK: - Phase

    @Test("The phase tag flips each time the completion ring wraps")
    func phaseWrap() throws {
        let (harness, base) = try ready(content: makePattern(count: blockSize * 2), entries: 4)
        var queue = base

        // Four entries fill the ring before it wraps. Each completion is
        // acknowledged straight away, because a full ring would otherwise hold
        // the next completion back (NVMe 1.4 §4.1).
        for index in 0..<4 {
            let completion = harness.submitIO(
                harness.readBlocks(
                    commandID: UInt32(index + 1), block: 0, count: 1,
                    prp1: harness.ram.address(NVMeHarness.Layout.pageA)
                ),
                queue: &queue, completionIndex: index
            )
            #expect(completion.phase)
            #expect(completion.commandID == UInt16(index + 1))
            harness.ringCompletionHead((index + 1) % queue.size, on: queue)
        }

        // The fifth entry reuses slot 0 with the inverted phase.
        let wrapped = harness.submitIO(
            harness.readBlocks(
                commandID: 5, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(!wrapped.phase)
        #expect(wrapped.commandID == 5)
    }

    // MARK: - MSI-X

    @Test("A completion sends the configured MSI-X message")
    func msixMessage() throws {
        let (harness, base) = try ready(content: makePattern(count: blockSize * 2))
        var queue = base

        harness.setMSIXEntry(vector: 0, address: 0x0802_0000, data: 81, masked: false)
        harness.writeMessageControl(0x8000)
        #expect(harness.readMessageControl() & 0x8000 != 0)
        // Drop the admin queue's chatter: the bring-up ran with INTx, and
        // from here MSI-X carries everything.
        harness.lines.reset()
        harness.msi.reset()

        let completion = harness.submitIO(
            harness.readBlocks(
                commandID: 1, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(completion.succeeded)
        #expect(harness.msi.recorded.count == 1)
        #expect(harness.msi.recorded.first?.address == 0x0802_0000)
        #expect(harness.msi.recorded.first?.data == 81)
        // No INTx while MSI-X is enabled.
        #expect(harness.lines.recorded.isEmpty)
        #expect(harness.pendingBits() == 0)
    }

    @Test("A masked vector holds the message in the PBA until it is unmasked")
    func maskedVector() throws {
        let (harness, base) = try ready(content: makePattern(count: blockSize * 2))
        var queue = base

        harness.setMSIXEntry(vector: 0, address: 0x0802_0000, data: 81, masked: true)
        harness.writeMessageControl(0x8000)

        let first = harness.submitIO(
            harness.readBlocks(
                commandID: 1, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(first.succeeded)
        #expect(harness.msi.recorded.isEmpty)
        #expect(harness.pendingBits() & 1 == 1)

        // Unmasking the vector delivers the held message and clears the bit.
        harness.setMSIXEntry(vector: 0, address: 0x0802_0000, data: 81, masked: false)
        #expect(harness.msi.recorded.count == 1)
        #expect(harness.msi.recorded.first?.data == 81)
        #expect(harness.pendingBits() & 1 == 0)
    }

    @Test("The function mask holds every vector's message")
    func functionMask() throws {
        let (harness, base) = try ready(content: makePattern(count: blockSize * 2))
        var queue = base

        harness.setMSIXEntry(vector: 0, address: 0x0802_0000, data: 81, masked: false)
        harness.setMSIXEntry(vector: 1, address: 0x0802_0000, data: 82, masked: false)
        harness.writeMessageControl(0xC000) // Enable + Function Mask

        let completion = harness.submitIO(
            harness.readBlocks(
                commandID: 1, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(completion.succeeded)
        #expect(harness.msi.recorded.isEmpty)
        #expect(harness.pendingBits() & 1 == 1)

        // Lifting the function mask releases the held message.
        harness.writeMessageControl(0x8000)
        #expect(harness.msi.recorded.count == 1)
        #expect(harness.msi.recorded.first?.data == 81)
        #expect(harness.pendingBits() & 1 == 0)
    }

    @Test("The completion queue's interrupt vector selects the MSI-X entry")
    func interruptVectorSelection() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize * 2))
        harness.bringUp()
        let queues = harness.createIOQueues(vector: 1, interrupts: true)
        #expect(queues.completion.succeeded)
        #expect(queues.submissionCompletion.succeeded)
        var queue = queues.submission

        harness.setMSIXEntry(vector: 0, address: 0x0802_0000, data: 80, masked: false)
        harness.setMSIXEntry(vector: 1, address: 0x0802_0000, data: 81, masked: false)
        harness.writeMessageControl(0x8000)

        let completion = harness.submitIO(
            harness.readBlocks(
                commandID: 1, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(completion.succeeded)
        #expect(harness.msi.recorded.map { $0.data } == [81])
        #expect(harness.pendingBits() == 0)
    }

    @Test("An admin completion sends the MSI-X message of vector 0")
    func adminCompletionSignalsVectorZero() throws {
        // The admin queue has no Create I/O Completion Queue behind it, so
        // NVMe 1.0 binds its interrupts to MSI-X vector 0. A driver that
        // polls the admin queue by interrupt (Linux) hangs without this.
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.setMSIXEntry(vector: 0, address: 0x0802_0000, data: 81, masked: false)
        harness.writeMessageControl(0x8000)
        harness.bringUp()

        let before = harness.msi.recorded.count
        let completion = harness.identify(cns: 1, buffer: NVMeHarness.Layout.pageA)
        #expect(completion.succeeded)
        #expect(harness.msi.recorded.count == before + 1)
        #expect(harness.msi.recorded.first?.address == 0x0802_0000)
        #expect(harness.msi.recorded.first?.data == 81)
        #expect(harness.pendingBits() == 0)
    }

    @Test("Interrupts disabled when the queue was created send nothing")
    func queueWithoutInterrupts() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize * 2))
        harness.bringUp()
        let queues = harness.createIOQueues(interrupts: false)
        #expect(queues.completion.succeeded)
        var queue = queues.submission

        harness.setMSIXEntry(vector: 0, address: 0x0802_0000, data: 81, masked: false)
        harness.writeMessageControl(0x8000)
        // The admin queue interrupts too (vector 0), so its bring-up chatter
        // is dropped before the I/O queue is examined.
        harness.lines.reset()
        harness.msi.reset()

        let completion = harness.submitIO(
            harness.readBlocks(
                commandID: 1, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(completion.succeeded)
        #expect(harness.msi.recorded.isEmpty)
        #expect(harness.pendingBits() == 0)
        #expect(harness.lines.recorded.isEmpty)
    }

    // MARK: - INTx

    @Test("With MSI-X disabled the completion raises and the doorbell lowers INTx")
    func intxLevel() throws {
        let (harness, base) = try ready(content: makePattern(count: blockSize * 2))
        var queue = base

        // Drop the admin queue's INTx chatter; this test watches one I/O
        // completion only.
        harness.lines.reset()

        let completion = harness.submitIO(
            harness.readBlocks(
                commandID: 1, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(completion.succeeded)
        #expect(harness.lines.recorded == [true])

        // Advancing the completion head consumes the entry and deasserts.
        harness.ringCompletionHead(1, on: queue)
        #expect(harness.lines.recorded == [true, false])

        // A second round asserts again.
        let next = harness.submitIO(
            harness.readBlocks(
                commandID: 2, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 1
        )
        #expect(next.succeeded)
        #expect(harness.lines.recorded == [true, false, true])
    }

    @Test("INTMS hides the line and INTMC releases it once pending entries run out")
    func interruptMaskRegisters() throws {
        let (harness, base) = try ready(content: makePattern(count: blockSize * 2))
        var queue = base

        // Drop the admin queue's chatter; this test watches the I/O queue.
        harness.lines.reset()

        harness.write(NVMeHarness.Register.interruptMaskSet, 1)
        let completion = harness.submitIO(
            harness.readBlocks(
                commandID: 1, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(completion.succeeded)
        #expect(harness.lines.recorded.isEmpty)

        // Unmasking with an unconsumed entry raises the line.
        harness.write(NVMeHarness.Register.interruptMaskClear, 1)
        #expect(harness.lines.recorded == [true])

        harness.ringCompletionHead(1, on: queue)
        #expect(harness.lines.recorded == [true, false])
    }

    @Test("INTx follows the interrupt enable bit of each completion queue")
    func intxIgnoresQueuesWithoutInterrupts() throws {
        // NVMe over PCIe 1.4 §3.5: pin based interrupts are only asserted for
        // completions in a queue with IEN = 1. A completion in a queue created
        // with IEN = 0 must leave the line quiet; the same command in a queue
        // with IEN = 1 asserts it.
        let harness = try NVMeHarness(content: makePattern(count: blockSize * 4))
        harness.bringUp()
        let quiet = harness.createIOQueues(
            index: 1, interrupts: false,
            completionOffset: NVMeHarness.Layout.ioCompletion,
            submissionOffset: NVMeHarness.Layout.ioSubmission
        )
        #expect(quiet.completion.succeeded)
        let loud = harness.createIOQueues(
            index: 2, interrupts: true,
            completionOffset: NVMeHarness.Layout.secondCompletion,
            submissionOffset: NVMeHarness.Layout.secondSubmission
        )
        #expect(loud.completion.succeeded)

        // Drain the admin completions so only I/O traffic is observed.
        harness.lines.reset()

        var quietQueue = quiet.submission
        let quietCompletion = harness.submitIO(
            harness.readBlocks(
                commandID: 1, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &quietQueue, completionIndex: 0
        )
        #expect(quietCompletion.succeeded)
        #expect(harness.lines.recorded.isEmpty)
        #expect(harness.msi.recorded.isEmpty)

        // The entry stays unread, so the line is recomputed whenever the mask
        // changes; IEN = 0 still keeps it low (NVMe 1.4 §3.1.3.2).
        harness.write(NVMeHarness.Register.interruptMaskSet, 1)
        harness.write(NVMeHarness.Register.interruptMaskClear, 1)
        #expect(harness.lines.recorded.isEmpty)

        // The same command on a queue with IEN = 1 does assert the line.
        harness.lines.reset()
        var loudQueue = loud.submission
        let loudCompletion = harness.submitIO(
            harness.readBlocks(
                commandID: 2, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &loudQueue, completionIndex: 0
        )
        #expect(loudCompletion.succeeded)
        #expect(harness.lines.recorded.last == true)
    }

    @Test("A full completion queue holds further completions until the head moves")
    func fullCompletionQueue() throws {
        let (harness, base) = try ready(content: makePattern(count: blockSize * 2), entries: 4)
        var queue = base

        // Four entries hold three completions while the driver's head is still
        // at zero: the next tail would catch the head, so the ring is full.
        for index in 0..<3 {
            let completion = harness.submitIO(
                harness.readBlocks(
                    commandID: UInt32(index + 1), block: 0, count: 1,
                    prp1: harness.ram.address(NVMeHarness.Layout.pageA)
                ),
                queue: &queue, completionIndex: index
            )
            #expect(completion.succeeded)
            #expect(completion.commandID == UInt16(index + 1))
            // The first pass through the ring carries the initial phase tag.
            #expect(completion.phase)
            #expect(completion.submissionHead == UInt16(index + 1))
            #expect(completion.submissionQueue == 1)
        }

        let full = harness.ram.readBytes(
            at: NVMeHarness.Layout.ioCompletion, count: 4 * 16
        )

        // The fourth command is not completed: the whole ring must stay exactly
        // as the driver left it, so the unread entries are never overwritten.
        let held = harness.submitIO(
            harness.readBlocks(
                commandID: 4, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(held.commandID == 1)
        #expect(held.phase)
        #expect(harness.completion(of: queue, at: 3).commandID == 0)
        #expect(harness.completion(of: queue, at: 3).phase == false)
        #expect(harness.ram.readBytes(at: NVMeHarness.Layout.ioCompletion + 3 * 16, count: 16)
                == [UInt8](repeating: 0, count: 16))
        #expect(harness.ram.readBytes(at: NVMeHarness.Layout.ioCompletion, count: 4 * 16) == full)

        // Acknowledging the first entry frees a slot, so the held command is
        // completed without another submission, in order and with its own
        // identifier.
        harness.ringCompletionHead(1, on: queue)
        let released = harness.completion(of: queue, at: 3)
        #expect(released.commandID == 4)
        #expect(released.succeeded)
        #expect(released.phase)
        // The submission head wrapped back to slot 0 after four commands.
        #expect(released.submissionHead == 0)
        #expect(released.submissionQueue == 1)

        // The earlier entries keep their contents and phase after the release.
        for index in 0..<3 {
            let kept = harness.completion(of: queue, at: index)
            #expect(kept.commandID == UInt16(index + 1))
            #expect(kept.submissionHead == UInt16(index + 1))
            #expect(kept.phase)
            #expect(kept.succeeded)
        }
        #expect(harness.ram.readBytes(
            at: NVMeHarness.Layout.ioCompletion, count: 3 * 16
        ) == Array(full[0..<(3 * 16)]))

        // The ring now wraps: the next command lands in slot 0 with the
        // inverted phase, and only that one slot changes.
        harness.ringCompletionHead(2, on: queue)
        let wrapped = harness.submitIO(
            harness.readBlocks(
                commandID: 5, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(wrapped.commandID == 5)
        #expect(!wrapped.phase)
        #expect(harness.completion(of: queue, at: 1).commandID == 2)
        #expect(harness.completion(of: queue, at: 1).phase)
        #expect(harness.completion(of: queue, at: 3).commandID == 4)
        #expect(harness.completion(of: queue, at: 3).phase)
    }

    // MARK: - Reset

    @Test("Clearing CC.EN deletes the queues, clears RDY and stops interrupts")
    func controllerReset() throws {
        let (harness, base) = try ready(content: makePattern(count: blockSize * 2))
        var queue = base

        let completion = harness.submitIO(
            harness.readBlocks(
                commandID: 1, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(completion.succeeded)

        harness.disable()
        #expect(harness.readStatus() == 0)
        #expect(harness.lines.recorded.last == false)

        // The I/O doorbell no longer reaches a queue, so no further completion
        // entry appears.
        let before = harness.ram.readBytes(at: NVMeHarness.Layout.ioCompletion, count: 32)
        _ = harness.submitIO(
            harness.readBlocks(
                commandID: 2, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 1
        )
        #expect(harness.ram.readBytes(at: NVMeHarness.Layout.ioCompletion, count: 32) == before)

        // A fresh bring-up works again.
        harness.bringUp()
        #expect(harness.isReady)
    }

    @Test("A shutdown request stops the queues and reports SHST = 2 with EN still set")
    func shutdownNotification() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.bringUp()

        // SHN = normal shutdown (1) while EN stays 1. NVMe 1.4 §3.1.4: the
        // controller stops processing commands and reports shutdown complete in
        // CSTS.SHST, but EN is left alone.
        harness.write(NVMeHarness.Register.configuration, UInt64(1 | (1 << 14) | (6 << 16) | (4 << 20)))
        #expect(harness.read(NVMeHarness.Register.configuration) & 1 == 1)
        #expect(harness.readStatus() & 0b11 == 0b01)
        #expect((harness.readStatus() >> 2) & 0x3 == 2)

        // The admin queue is gone, so an identify command no longer completes.
        let before = harness.ram.readBytes(at: NVMeHarness.Layout.adminCompletion, count: 16)
        harness.submitAdmin([0x06 | (1 << 16), 1, 0, 0, 0, 0,
                             UInt32(harness.ram.address(NVMeHarness.Layout.identify)),
                             UInt32(harness.ram.address(NVMeHarness.Layout.identify) >> 32),
                             0, 0, 1])
        #expect(harness.ram.readBytes(at: NVMeHarness.Layout.adminCompletion, count: 16) == before)

        // Clearing EN clears RDY and SHST.
        harness.disable()
        #expect(harness.readStatus() & 1 == 0)
        #expect((harness.readStatus() >> 2) & 0x3 == 0)
    }

    @Test("An abort shutdown request also reports SHST = 2")
    func abortShutdownNotification() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.bringUp()

        // SHN = abort (2).
        harness.write(NVMeHarness.Register.configuration, UInt64(1 | (2 << 14) | (6 << 16) | (4 << 20)))
        #expect((harness.readStatus() >> 2) & 0x3 == 2)
        #expect(harness.readStatus() & 1 == 1)
    }

    @Test("Shutdown runs only when SHN changes from zero to a non-zero value")
    func shutdownOnlyOnTransition() throws {
        // NVMe 1.4 §3.1.4: CC.SHN requests a shutdown. Once the controller has
        // reported SHST = 10b the host clears SHN, so a write that leaves SHN
        // at a non-zero value is not a new request. The controller therefore
        // processes a shutdown only on the 0b00 → non-zero transition.
        let harness = try NVMeHarness(content: makePattern(count: blockSize * 2))
        harness.bringUp()
        #expect(harness.readStatus() == 0b01)

        let queues = harness.createIOQueues()
        #expect(queues.submissionCompletion.succeeded)

        // 00b → 01b is the transition that performs the shutdown.
        harness.write(
            NVMeHarness.Register.configuration, UInt64(1 | (1 << 14) | (6 << 16) | (4 << 20))
        )
        #expect((harness.readStatus() >> 2) & 0x3 == 2)
        #expect(harness.isReady)
        // The admin queue went away with the shutdown, so Identify no longer
        // completes.
        let beforeIdentify = harness.ram.readBytes(
            at: NVMeHarness.Layout.adminCompletion, count: 16
        )
        _ = harness.identify(cns: 1, buffer: NVMeHarness.Layout.identify)
        #expect(harness.ram.readBytes(at: NVMeHarness.Layout.adminCompletion, count: 16)
                == beforeIdentify)

        // The host takes EN to zero but leaves SHN at 01b.
        harness.write(NVMeHarness.Register.configuration, UInt64(1 << 14))
        #expect(harness.readStatus() == 0)

        // Re-enabling with SHN still 01b is not a 0b00 → non-zero transition,
        // so no shutdown runs: the admin queue comes back and the controller
        // stays at SHST = 00b.
        harness.enable(shutdown: 1)
        #expect(harness.readStatus() == 0b01)
        let identify = harness.identify(cns: 1, buffer: NVMeHarness.Layout.identify)
        #expect(identify.succeeded)

        // Queues can be created again and they survive a later configuration
        // write that keeps SHN non-zero.
        let recreated = harness.createIOQueues()
        #expect(recreated.submissionCompletion.succeeded)
        var recreatedQueue = recreated.submission
        harness.write(
            NVMeHarness.Register.configuration, UInt64(1 | (1 << 14) | (6 << 16) | (4 << 20))
        )
        #expect(harness.readStatus() == 0b01)
        let completion = harness.submitIO(
            harness.readBlocks(
                commandID: 1, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &recreatedQueue, completionIndex: 0
        )
        #expect(completion.succeeded)

        // Clearing SHN and setting it again is a fresh request, so the shutdown
        // runs and the queues are deleted.
        harness.write(NVMeHarness.Register.configuration, UInt64(1 | (6 << 16) | (4 << 20)))
        #expect(harness.readStatus() == 0b01)
        harness.write(
            NVMeHarness.Register.configuration, UInt64(1 | (1 << 14) | (6 << 16) | (4 << 20))
        )
        #expect((harness.readStatus() >> 2) & 0x3 == 2)

        let before = harness.ram.readBytes(at: NVMeHarness.Layout.ioCompletion, count: 32)
        _ = harness.submitIO(
            harness.readBlocks(
                commandID: 2, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &recreatedQueue, completionIndex: 1
        )
        #expect(harness.ram.readBytes(at: NVMeHarness.Layout.ioCompletion, count: 32) == before)
    }

    @Test("A non-zero SHN written over another non-zero SHN is not a new request")
    func shutdownIgnoresShnChange() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.bringUp()

        // 00b → 01b shuts down.
        harness.write(NVMeHarness.Register.configuration, UInt64(1 | (1 << 14) | (6 << 16) | (4 << 20)))
        #expect((harness.readStatus() >> 2) & 0x3 == 2)

        // 01b → 10b does not start from 00b, so it is not a shutdown request and
        // the completed state is left as it is.
        harness.write(NVMeHarness.Register.configuration, UInt64(1 | (2 << 14) | (6 << 16) | (4 << 20)))
        #expect((harness.readStatus() >> 2) & 0x3 == 2)
        #expect(harness.isReady)
    }

    // MARK: - Warm reset (V4e)

    @Test("The public reset clears the queues, CSTS and the controller configuration")
    func resetClearsControllerState() throws {
        let (harness, _) = try ready(content: makePattern(count: blockSize * 2))

        harness.controller.reset()

        #expect(harness.readStatus() == 0)
        #expect(harness.read(NVMeHarness.Register.configuration) == 0)
        // AQA, ASQ and ACQ are writable again only while the controller is
        // disabled, and all three read back as zero.
        #expect(harness.read(NVMeHarness.Register.adminQueueAttributes) == 0)
        #expect(harness.read(NVMeHarness.Register.adminSubmission) == 0)
        #expect(harness.read(NVMeHarness.Register.adminCompletion) == 0)
        #expect(harness.read(NVMeHarness.Register.interruptMaskSet) == 0)
    }

    @Test("The public reset deletes every queue so an old doorbell is ignored")
    func resetDeletesQueues() throws {
        let (harness, base) = try ready(content: makePattern(count: blockSize * 2))
        var queue = base
        let before = harness.ram.readBytes(at: NVMeHarness.Layout.ioCompletion, count: 32)

        harness.controller.reset()

        _ = harness.submitIO(
            harness.readBlocks(
                commandID: 1, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(harness.ram.readBytes(at: NVMeHarness.Layout.ioCompletion, count: 32) == before)

        // The admin queue is gone too: a submission before the next bring-up
        // produces no completion.
        let adminBefore = harness.ram.readBytes(at: NVMeHarness.Layout.adminCompletion, count: 16)
        harness.submitAdmin([0x06 | (1 << 16), 1, 0, 0, 0, 0,
                             UInt32(harness.ram.address(NVMeHarness.Layout.identify)),
                             UInt32(harness.ram.address(NVMeHarness.Layout.identify) >> 32),
                             0, 0, 1])
        #expect(harness.ram.readBytes(at: NVMeHarness.Layout.adminCompletion, count: 16) == adminBefore)
    }

    @Test("The public reset deasserts INTx")
    func resetDeassertsINTx() throws {
        let (harness, base) = try ready(content: makePattern(count: blockSize * 2))
        var queue = base
        harness.lines.reset()

        let completion = harness.submitIO(
            harness.readBlocks(
                commandID: 1, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(completion.succeeded)
        #expect(harness.lines.recorded == [true])

        harness.controller.reset()

        #expect(harness.lines.recorded == [true, false])
    }

    @Test("The public reset clears the MSI-X table, the PBA and the message control")
    func resetClearsMSIX() throws {
        let (harness, _) = try ready(content: makePattern(count: blockSize * 2))
        harness.setMSIXEntry(vector: 0, address: 0x0802_0000, data: 81, masked: true)
        harness.setMSIXEntry(vector: 1, address: 0x0802_1000, data: 82, masked: true)
        harness.writeMessageControl(0xC000)

        harness.controller.reset()

        for offset in [0x2000, 0x2010] {
            for index in 0..<16 {
                #expect(harness.read(offset + index, size: 1) == 0)
            }
        }
        #expect(harness.pendingBits() == 0)
        // Table size minus one, with the Enable and Function Mask bits clear.
        #expect(harness.readMessageControl() == 0x000F)
    }

    @Test("The public reset clears the features the host had set")
    func resetClearsFeatures() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.bringUp()
        let granted = harness.adminCommand([
            0x09 | (1 << 16), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x07, 4 | (4 << 16),
        ])
        #expect(granted.result == 4 | (4 << 16))

        harness.controller.reset()
        harness.bringUp()

        let readBack = harness.adminCommand([
            0x0A | (1 << 16), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x07,
        ])
        #expect(readBack.succeeded)
        #expect(readBack.result == 0)
    }

    @Test("The public reset leaves the disk contents alone and the controller usable")
    func resetKeepsDiskContents() throws {
        let content = makePattern(count: blockSize * 4)
        let (harness, base) = try ready(content: content)
        var queue = base

        // Overwrite block 0 with a recognisable pattern.
        let replacement = (0..<blockSize).map { UInt8(truncatingIfNeeded: $0 ^ 0x5A) }
        harness.ram.writeBytes(replacement, at: NVMeHarness.Layout.pageA)
        let write = harness.submitIO(
            harness.writeBlocks(
                commandID: 1, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageA)
            ),
            queue: &queue, completionIndex: 0
        )
        #expect(write.succeeded)

        harness.controller.reset()
        harness.bringUp()
        let fresh = harness.createIOQueues()
        #expect(fresh.completion.succeeded && fresh.submissionCompletion.succeeded)
        var recreated = fresh.submission

        // The block written before the reset is still on the disk.
        let read = harness.submitIO(
            harness.readBlocks(
                commandID: 2, block: 0, count: 1,
                prp1: harness.ram.address(NVMeHarness.Layout.pageB)
            ),
            queue: &recreated, completionIndex: 0
        )
        #expect(read.succeeded)
        #expect(harness.ram.readBytes(at: NVMeHarness.Layout.pageB, count: blockSize) == replacement)
    }

    @Test("Reset on a freshly created controller changes nothing")
    func resetIsIdempotent() throws {
        let harness = try NVMeHarness(content: makePattern(count: blockSize))
        harness.controller.reset()
        harness.controller.reset()

        #expect(harness.readStatus() == 0)
        #expect(harness.read(NVMeHarness.Register.configuration) == 0)
        #expect(harness.lines.recorded.isEmpty)

        harness.bringUp()
        #expect(harness.isReady)
    }
}

