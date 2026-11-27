import Foundation
import Testing

@testable import SecantCore

/// Records the read-array mode transitions the flash reports.
private final class ModeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Bool] = []

    /// The mode reported, in the order the callbacks arrived.
    var changes: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func record(_ mode: Bool) {
        lock.lock()
        stored.append(mode)
        lock.unlock()
    }
}

/// Command words of the Intel/P30 command set, duplicated into both halves.
private enum Command {
    static let readMode: UInt64 = 0x00FF_00FF
    static let readStatus: UInt64 = 0x0070_0070
    static let clearStatus: UInt64 = 0x0050_0050
    static let readID: UInt64 = 0x0090_0090
    static let cfiQuery: UInt64 = 0x0098_0098
    static let program: UInt64 = 0x0040_0040
    static let bufferedProgram: UInt64 = 0x00E8_00E8
    static let erase: UInt64 = 0x0020_0020
    static let confirm: UInt64 = 0x00D0_00D0
    static let ready: UInt64 = 0x0080_0080
}

@Suite("CFIFlashDirectMap")
struct CFIFlashDirectMapTests {
    /// The mapping granularity: one page is 16 KiB.
    private static let pageSize = 16 * 1024

    /// Loads `count` bytes from the mapped host memory.
    private func mappedBytes(
        _ pointer: UnsafeMutableRawPointer, offset: Int, count: Int
    ) -> [UInt8] {
        (0..<count).map { pointer.load(fromByteOffset: offset + $0, as: UInt8.self) }
    }

    private func mappedWord(_ pointer: UnsafeMutableRawPointer, at offset: Int) -> UInt32 {
        pointer.load(fromByteOffset: offset, as: UInt32.self)
    }

    // MARK: - The mapped image

    @Test("The pointer is page aligned and the size is rounded up to 16 KiB")
    func pageAlignment() {
        let contents = (0..<100).map { UInt8($0 % 251) }
        let flash = CFIFlash(contents: contents, windowSize: 0x1_0000)

        let address = UInt(bitPattern: flash.mappablePointer)
        #expect(address % UInt(Self.pageSize) == 0)
        #expect(flash.mappableSize == Self.pageSize)
        #expect(flash.contents.count == contents.count)
    }

    @Test("The size rounds up to a whole number of pages")
    func sizeRounding() {
        // Five bytes past two pages: the third page is only partly used.
        let count = 2 * Self.pageSize + 5
        let contents = [UInt8](repeating: 0x5A, count: count)
        let flash = CFIFlash(contents: contents, windowSize: UInt64(count) + 0x1000)

        #expect(flash.mappableSize == 3 * Self.pageSize)
    }

    @Test("Empty contents map no bytes at all")
    func emptyContents() {
        // Nothing needs mapping, so the size is zero; the pointer stays valid
        // (one page is always allocated) but must not be read from.
        let flash = CFIFlash(contents: [], windowSize: 0x1000)

        #expect(flash.mappableSize == 0)
        #expect(flash.contents.isEmpty)
        #expect(flash.mappablePointer != nil)
    }

    @Test("The mapped image holds the contents and pads the tail with 0xFF")
    func mappedImageMatchesContents() {
        let count = 3 * Self.pageSize + 7
        let contents = (0..<count).map { UInt8($0 & 0xFF) }
        let flash = CFIFlash(contents: contents, windowSize: UInt64(4 * Self.pageSize))

        let pointer = flash.mappablePointer
        #expect(flash.mappableSize == 4 * Self.pageSize)
        #expect(mappedBytes(pointer, offset: 0, count: count) == contents)

        let padding = mappedBytes(
            pointer, offset: count, count: flash.mappableSize - count
        )
        #expect(padding.allSatisfy { $0 == 0xFF })
    }

    // MARK: - Writes reach the mapped image

    @Test("A single word programme is visible in the mapped image at once")
    func programReachesMapping() {
        let count = Self.pageSize
        let flash = CFIFlash(
            contents: [UInt8](repeating: 0xFF, count: count),
            windowSize: UInt64(count)
        )

        flash.write(offset: 0x10, size: 4, value: Command.program)
        #expect(flash.write(offset: 0x10, size: 4, value: 0xFFFF_FF00) == 0x10..<0x14)

        let pointer = flash.mappablePointer
        #expect(mappedWord(pointer, at: 0x10) == 0xFFFF_FF00)
        #expect(mappedWord(pointer, at: 0x14) == 0xFFFF_FFFF)
        #expect(flash.contents.count == count)
    }

    @Test("A buffered programme is visible in the mapped image at once")
    func bufferedProgramReachesMapping() {
        let count = Self.pageSize
        let flash = CFIFlash(
            contents: [UInt8](repeating: 0xFF, count: count),
            windowSize: UInt64(count)
        )

        flash.write(offset: 0x20, size: 4, value: Command.bufferedProgram)
        flash.write(offset: 0x20, size: 4, value: 0x0001_0001)  // two words
        flash.write(offset: 0x20, size: 4, value: 0xFFFF_FFFE)
        flash.write(offset: 0x24, size: 4, value: 0xFFFF_FFFD)
        #expect(flash.write(offset: 0x20, size: 4, value: Command.confirm) == 0x20..<0x28)

        let pointer = flash.mappablePointer
        #expect(mappedWord(pointer, at: 0x20) == 0xFFFF_FFFE)
        #expect(mappedWord(pointer, at: 0x24) == 0xFFFF_FFFD)
        #expect(flash.contents.count == count)
    }

    @Test("A block erase is visible in the mapped image at once")
    func eraseReachesMapping() {
        let count = 2 * CFIFlash.blockSize
        let flash = CFIFlash(
            contents: [UInt8](repeating: 0x00, count: count),
            windowSize: UInt64(count)
        )

        flash.write(offset: 0x1234, size: 4, value: Command.erase)
        #expect(flash.write(offset: 0x1234, size: 4, value: Command.confirm) == 0..<CFIFlash.blockSize)

        let pointer = flash.mappablePointer
        let erased = mappedBytes(pointer, offset: 0, count: CFIFlash.blockSize)
        #expect(erased.allSatisfy { $0 == 0xFF })

        let untouched = mappedBytes(
            pointer, offset: CFIFlash.blockSize, count: CFIFlash.blockSize
        )
        #expect(untouched.allSatisfy { $0 == 0x00 })
        #expect(flash.contents.count == count)
    }

    // MARK: - Read-array mode

    @Test("The model starts in read-array mode and leaves it for a status read")
    func readArrayModeFollowsCommands() {
        let flash = CFIFlash(contents: [UInt8](repeating: 0xAA, count: 64), windowSize: 0x100)

        #expect(flash.isInReadArrayMode)

        // A status read makes the next read report the status register.
        flash.write(offset: 0, size: 4, value: Command.readStatus)
        #expect(!flash.isInReadArrayMode)
        #expect(flash.read(offset: 0, size: 4) == Command.ready)
        #expect(flash.isInReadArrayMode)

        // So does a programme command, until its data has arrived.
        flash.write(offset: 0, size: 4, value: Command.program)
        #expect(!flash.isInReadArrayMode)
        flash.write(offset: 0, size: 4, value: 0xFFFF_FFFF)
        #expect(flash.isInReadArrayMode)

        // The ID read, the CFI query and the erase sequence leave it too.
        flash.write(offset: 0, size: 4, value: Command.readID)
        #expect(!flash.isInReadArrayMode)
        flash.read(offset: 0, size: 4)
        #expect(flash.isInReadArrayMode)

        flash.write(offset: 0, size: 4, value: Command.cfiQuery)
        #expect(!flash.isInReadArrayMode)
        flash.read(offset: 0, size: 4)
        #expect(flash.isInReadArrayMode)

        flash.write(offset: 0, size: 4, value: Command.erase)
        #expect(!flash.isInReadArrayMode)
        flash.write(offset: 0, size: 4, value: Command.confirm)
        #expect(flash.isInReadArrayMode)
        #expect(flash.contents.count == 64)
    }

    @Test("The read mode command returns to read-array mode")
    func readModeCommandReturnsToReadArray() {
        let flash = CFIFlash(contents: [UInt8](repeating: 0x00, count: 16), windowSize: 0x100)

        flash.write(offset: 0, size: 4, value: Command.readStatus)
        #expect(!flash.isInReadArrayMode)

        flash.write(offset: 0, size: 4, value: Command.readMode)
        #expect(flash.isInReadArrayMode)
    }

    @Test("A status clear keeps read-array mode")
    func statusClearKeepsReadArrayMode() {
        let flash = CFIFlash(contents: [UInt8](repeating: 0x00, count: 16), windowSize: 0x100)

        flash.write(offset: 0, size: 4, value: Command.clearStatus)
        #expect(flash.isInReadArrayMode)
    }

    // MARK: - Notifications

    @Test("The callback sees one new state per transition")
    func modeChangeCallback() {
        let recorder = ModeRecorder()
        let flash = CFIFlash(contents: [UInt8](repeating: 0x00, count: 16), windowSize: 0x100)
        flash.onReadArrayModeChange = { recorder.record($0) }

        flash.write(offset: 0, size: 4, value: Command.readStatus)
        #expect(recorder.changes == [false])

        flash.read(offset: 0, size: 4)
        #expect(recorder.changes == [false, true])

        // Already in read-array mode: no further notification.
        flash.write(offset: 0, size: 4, value: Command.readMode)
        flash.write(offset: 0, size: 4, value: Command.clearStatus)
        #expect(recorder.changes == [false, true])

        // A buffered programme reports the two edges only, not each step.
        flash.write(offset: 0, size: 4, value: Command.bufferedProgram)
        flash.read(offset: 0, size: 4)
        flash.write(offset: 0, size: 4, value: 0x0000_0000)  // one word
        flash.write(offset: 0, size: 4, value: 0xFFFF_FFFE)
        flash.write(offset: 0, size: 4, value: Command.confirm)
        #expect(recorder.changes == [false, true, false, true])
    }

    @Test("The callback may read the model without deadlocking")
    func callbackReentrancy() {
        let flash = CFIFlash(contents: [UInt8](repeating: 0x00, count: 16), windowSize: 0x100)

        let seen = ModeRecorder()
        flash.onReadArrayModeChange = { mode in
            // Every one of these takes the lock; none may block.
            _ = flash.isInReadArrayMode
            _ = flash.contents.count
            // A read is only harmless once the model is back in read-array
            // mode, so it is exercised on the way in.
            if mode {
                _ = flash.read(offset: 0, size: 1)
            }
            seen.record(mode)
        }

        flash.write(offset: 0, size: 4, value: Command.readStatus)
        let status = flash.read(offset: 0, size: 4)
        #expect(status == Command.ready)
        #expect(seen.changes == [false, true])
        #expect(flash.isInReadArrayMode)
    }
}
