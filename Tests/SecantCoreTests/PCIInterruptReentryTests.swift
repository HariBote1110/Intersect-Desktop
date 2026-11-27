import Foundation
import Testing

@testable import SecantCore

/// Records the SPI edges the host bridge reports.
private final class SPIRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [(spi: UInt32, level: Bool)] = []

    var recorded: [(spi: UInt32, level: Bool)] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    func record(_ spi: UInt32, _ level: Bool) {
        lock.lock()
        events.append((spi, level))
        lock.unlock()
    }
}

/// Guest RAM for the re-entry tests, large enough for the NVMe queues and the
/// xHCI event ring.
private final class GuestRAM {
    let base: UInt64 = 0x4000_0000
    let size = 0x2_0000

    let pointer: UnsafeMutableRawPointer
    let memory: GuestMemory

    init() {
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

    func writeDoubleWord(_ value: UInt64, at offset: Int) {
        pointer.storeBytes(of: value.littleEndian, toByteOffset: offset, as: UInt64.self)
    }
}

/// A temporary disk image removed when the test ends.
private final class TempDisk {
    let path: String
    let fd: Int32

    init(content: [UInt8]) throws {
        enum Failure: Error { case createFailed, writeFailed }
        let template = NSTemporaryDirectory() + "vmm-pci-reentry-XXXXXX"
        var templateBytes = Array(template.utf8CString)
        let descriptor = mkstemp(&templateBytes)
        guard descriptor >= 0 else { throw Failure.createFailed }
        path = String(cString: templateBytes)
        fd = descriptor

        let written = content.withUnsafeBytes { buffer in
            pwrite(descriptor, buffer.baseAddress!, buffer.count, 0)
        }
        guard written == content.count else { throw Failure.writeFailed }
    }

    deinit {
        close(fd)
        unlink(path)
    }
}

private struct ReentryHarness {
    static let ecamBase: UInt64 = 0x3F00_0000
    static let barBase: UInt64 = 0x1000_0000

    let bridge: PCIHostBridge
    let recorder: SPIRecorder

    init() {
        let recorder = SPIRecorder()
        self.recorder = recorder
        bridge = PCIHostBridge(
            ecamBase: Self.ecamBase,
            busCount: 16,
            mmioWindow: Self.barBase..<Self.ecamBase,
            spiForSlotPin: { _, _ in 35 },
            raiseSPI: { recorder.record($0, $1) }
        )
    }

    static func configAddress(slot: Int, register: Int) -> UInt64 {
        ecamBase | (UInt64(slot) << 15) | UInt64(register)
    }

    func configWrite(slot: Int, register: Int, size: Int = 4, value: UInt64) {
        _ = bridge.mmioWrite(
            address: Self.configAddress(slot: slot, register: register),
            size: size,
            value: value
        )
    }

    /// Assigns BAR 0 of the slot and enables Memory Space, as a guest does.
    func assignBAR(slot: Int) {
        configWrite(slot: slot, register: 0x10, value: 0xFFFF_FFFF)
        configWrite(slot: slot, register: 0x10, value: Self.barBase)
        configWrite(slot: slot, register: 0x04, size: 2, value: 0x2)
    }

    func barWrite(_ offset: Int, _ value: UInt64, size: Int = 4) {
        _ = bridge.mmioWrite(address: Self.barBase + UInt64(offset), size: size, value: value)
    }

    /// Runs an ECAM write on another thread and requires it to finish within
    /// two seconds. A function that raises or lowers its INTx line from
    /// `capabilityWrite` re-enters the bridge while the write still holds the
    /// bridge's non-recursive lock; without a fix the writing thread waits for
    /// ever and the wait below times out instead of hanging the test run.
    func writeMessageControlOnThread(slot: Int, value: UInt16) -> Bool {
        let finished = DispatchSemaphore(value: 0)
        let bridge = self.bridge
        // A dedicated thread, like a vCPU thread: the GCD pool may be saturated by
        // other tests running in parallel.
        Thread {
            _ = bridge.mmioWrite(
                address: Self.configAddress(slot: slot, register: 0x42),
                size: 2,
                value: UInt64(value)
            )
            finished.signal()
        }.start()
        return finished.wait(timeout: .now() + 2) == .success
    }
}

@Suite("PCI ECAM interrupt re-entry")
struct PCIInterruptReentryTests {
    @Test("Enabling NVMe MSI-X through the ECAM lowers INTx without taking the bridge lock twice")
    func nvmeMessageControlEnable() throws {
        let ram = GuestRAM()
        let disk = try TempDisk(content: [UInt8](repeating: 0, count: 1024))
        let harness = ReentryHarness()
        let controller = try NVMeController(
            fileDescriptor: disk.fd,
            readOnly: false,
            memory: ram.memory,
            serial: "reentry"
        )
        harness.bridge.attach(controller, slot: 1)
        harness.assignBAR(slot: 1)

        // Bring the controller up with MSI-X disabled, so the admin queue's
        // completion asserts the INTx line.
        let adminSubmission = ram.address(0x1000)
        let adminCompletion = ram.address(0x2000)
        harness.barWrite(0x24, UInt64(7 | (7 << 16)))          // AQA
        harness.barWrite(0x28, adminSubmission, size: 8)       // ASQ
        harness.barWrite(0x30, adminCompletion, size: 8)       // ACQ
        harness.barWrite(0x14, UInt64(1 | (6 << 16) | (4 << 20)))  // CC: EN, IOSQES, IOCQES

        // One Identify command; its completion stays unconsumed, so the line
        // is high when the guest touches the MSI-X capability.
        let identify = ram.address(0x8000)
        let words: [UInt32] = [
            0x06 | (1 << 16), 1, 0, 0, 0, 0,
            UInt32(identify & 0xFFFF_FFFF), UInt32(identify >> 32),
            0, 0, 1,
        ]
        for index in 0..<16 {
            ram.writeWord(index < words.count ? words[index] : 0, at: 0x1000 + index * 4)
        }
        harness.barWrite(0x1000, 1)   // admin submission tail doorbell
        #expect(harness.recorder.recorded.map { $0.level } == [true])

        // MSI-X Enable (Message Control bit 15) through the ECAM: the line
        // goes low inside capabilityWrite, which notifies the bridge.
        #expect(harness.writeMessageControlOnThread(slot: 1, value: 0x8000))
        #expect(harness.recorder.recorded.map { $0.level } == [true, false])
    }

    @Test("Enabling xHCI MSI-X through the ECAM lowers INTx without taking the bridge lock twice")
    func xhciMessageControlEnable() {
        let ram = GuestRAM()
        let harness = ReentryHarness()
        let controller = XHCIController(memory: ram.memory)
        harness.bridge.attach(controller, slot: 1)
        harness.assignBAR(slot: 1)

        // Program the event ring and start the controller with both interrupt
        // gates open (USBCMD.INTE and IMAN.IE), MSI-X still disabled.
        let segment = ram.address(0x1000)
        let erst = ram.address(0x2000)
        ram.writeDoubleWord(segment, at: 0x2000)
        ram.writeWord(16, at: 0x2008)
        harness.barWrite(0x1030, erst, size: 8)   // ERSTBA
        harness.barWrite(0x1028, 1)               // ERSTSZ
        harness.barWrite(0x1038, segment, size: 8)  // ERDP
        harness.barWrite(0x0040, 0x1 | 0x4)       // USBCMD: RUN | INTE
        harness.barWrite(0x1020, 0x2)             // IMAN: IE

        // A device attached after RUN places a Port Status Change Event, which
        // sets IMAN.IP and raises the INTx line.
        controller.attach(USBKeyboard(), port: 1)
        #expect(harness.recorder.recorded.map { $0.level } == [true])

        // MSI-X Enable through the ECAM: the message goes out, IP clears and
        // the line goes low inside capabilityWrite.
        #expect(harness.writeMessageControlOnThread(slot: 1, value: 0x8000))
        #expect(harness.recorder.recorded.map { $0.level } == [true, false])
    }
}
