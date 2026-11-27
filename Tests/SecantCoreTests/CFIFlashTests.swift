import Foundation
import Testing

@testable import SecantCore

/// Records the warnings the flash model reports.
private final class WarningRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    var warnings: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    var count: Int { warnings.count }

    func record(_ warning: String) {
        lock.lock()
        stored.append(warning)
        lock.unlock()
    }
}

/// Records the read-array mode transitions the flash reports.
private final class ModeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Bool] = []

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

/// Command words of the Intel/P30 command set. Every command arrives as a
/// 32 bit duplicated value (`command << 16 | command`).
private enum Command {
    static let readMode: UInt64 = 0x00FF_00FF
    static let readStatus: UInt64 = 0x0070_0070
    static let clearStatus: UInt64 = 0x0050_0050
    static let readID: UInt64 = 0x0090_0090
    static let cfiQuery: UInt64 = 0x0098_0098
    static let program: UInt64 = 0x0040_0040
    static let programAlternate: UInt64 = 0x0010_0010
    static let bufferedProgram: UInt64 = 0x00E8_00E8
    static let erase: UInt64 = 0x0020_0020
    static let unlock: UInt64 = 0x0060_0060
    static let confirm: UInt64 = 0x00D0_00D0
    static let lock: UInt64 = 0x0001_0001

    /// Value the status register reads as while the device is ready.
    static let ready: UInt64 = 0x0080_0080
}

private struct Harness {
    let flash: CFIFlash
    let warnings: WarningRecorder

    init(contents: [UInt8], windowSize: UInt64? = nil) {
        let recorder = WarningRecorder()
        self.warnings = recorder
        self.flash = CFIFlash(
            contents: contents,
            windowSize: windowSize ?? max(UInt64(contents.count), 0x1000)
        )
        flash.onWarning = { recorder.record($0) }
    }

    /// Writes a 32 bit command word at `offset`.
    @discardableResult
    func command(_ value: UInt64, at offset: UInt64 = 0) -> Range<Int>? {
        flash.write(offset: offset, size: 4, value: value)
    }
}

@Suite("CFIFlash")
struct CFIFlashTests {
    // MARK: - Plain reads and the window

    @Test("Reads return the backing bytes little endian at widths 1, 2, 4 and 8")
    func readWidths() {
        let harness = Harness(contents: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])

        #expect(harness.flash.read(offset: 0, size: 1) == 0x00)
        #expect(harness.flash.read(offset: 1, size: 1) == 0x11)
        #expect(harness.flash.read(offset: 0, size: 2) == 0x1100)
        #expect(harness.flash.read(offset: 2, size: 2) == 0x3322)
        #expect(harness.flash.read(offset: 0, size: 4) == 0x3322_1100)
        #expect(harness.flash.read(offset: 4, size: 4) == 0x7766_5544)
        #expect(harness.flash.read(offset: 0, size: 8) == 0x7766_5544_3322_1100)
    }

    @Test("Reads past the contents return 0xFF")
    func readBeyondContents() {
        let harness = Harness(contents: [UInt8](repeating: 0, count: 8), windowSize: 0x100)

        #expect(harness.flash.read(offset: 6, size: 4) == 0xFFFF_0000)
        #expect(harness.flash.read(offset: 8, size: 1) == 0xFF)
        #expect(harness.flash.read(offset: 0x40, size: 4) == 0xFFFF_FFFF)
        #expect(harness.flash.read(offset: 0, size: 8) == 0)
    }

    @Test("Accesses outside the window read as 0xFF and change nothing")
    func outsideWindow() {
        let harness = Harness(contents: [UInt8](repeating: 0x00, count: 16), windowSize: 0x10)

        #expect(harness.flash.read(offset: 0x10, size: 4) == 0xFFFF_FFFF)
        #expect(harness.flash.read(offset: 0x1_0000, size: 1) == 0xFF)

        // A complete programme sequence whose data lies outside the window.
        harness.command(Command.program, at: 0x10)
        #expect(harness.flash.write(offset: 0x10, size: 4, value: 0) == nil)

        // An erase of a block that starts outside the window.
        harness.command(Command.erase, at: 0x4_0000)
        #expect(harness.command(Command.confirm, at: 0x4_0000) == nil)

        #expect(harness.flash.contents == [UInt8](repeating: 0x00, count: 16))
    }

    // MARK: - Read mode commands

    @Test("The status read command reports ready and returns to read mode")
    func statusRead() {
        let harness = Harness(contents: [UInt8](repeating: 0x00, count: 16))

        harness.command(Command.readStatus, at: 4)
        #expect(harness.flash.read(offset: 4, size: 4) == Command.ready)
        #expect(harness.flash.read(offset: 4, size: 4) == 0)

        harness.command(Command.readStatus, at: 0)
        #expect(harness.flash.read(offset: 0, size: 2) == 0x0080)
        #expect(harness.flash.read(offset: 0, size: 2) == 0)

        harness.command(Command.readStatus, at: 0)
        #expect(harness.flash.read(offset: 0, size: 8) == Command.ready)
    }

    @Test("The status clear command keeps read mode")
    func statusClear() {
        let harness = Harness(contents: [UInt8](repeating: 0xAA, count: 8))

        #expect(harness.command(Command.clearStatus, at: 0) == nil)
        #expect(harness.flash.read(offset: 0, size: 4) == 0xAAAA_AAAA)
        #expect(harness.warnings.count == 0)
    }

    @Test("The ID read command returns zero and then read mode")
    func readID() {
        let harness = Harness(contents: [UInt8](repeating: 0xAA, count: 8))

        harness.command(Command.readID, at: 0)
        #expect(harness.flash.read(offset: 0, size: 4) == 0)
        #expect(harness.flash.read(offset: 0, size: 4) == 0xAAAA_AAAA)
    }

    @Test("The CFI query returns zero and warns")
    func cfiQuery() {
        let harness = Harness(contents: [UInt8](repeating: 0xAA, count: 8))

        harness.command(Command.cfiQuery, at: 0)
        #expect(harness.warnings.count == 1)
        #expect(harness.flash.read(offset: 0, size: 4) == 0)
        #expect(harness.flash.read(offset: 0, size: 4) == 0xAAAA_AAAA)
    }

    @Test("The read mode command cancels a pending status read")
    func readModeCommand() {
        let harness = Harness(contents: [UInt8](repeating: 0x00, count: 8))

        harness.command(Command.readStatus, at: 0)
        harness.command(Command.readMode, at: 0)
        #expect(harness.flash.read(offset: 0, size: 4) == 0)
    }

    @Test("A write in read mode that is no command is ignored")
    func unknownValueInReadMode() {
        let harness = Harness(contents: [UInt8](repeating: 0xFF, count: 8))

        #expect(harness.command(0x1234_5678, at: 0) == nil)
        #expect(harness.command(Command.confirm, at: 0) == nil)
        #expect(harness.flash.read(offset: 0, size: 4) == 0xFFFF_FFFF)
        #expect(harness.warnings.count == 0)
    }

    // MARK: - Single word programme

    @Test(
        "A single word programme clears bits only",
        arguments: [Command.program, Command.programAlternate]
    )
    func singleWordProgram(command: UInt64) {
        let harness = Harness(contents: [UInt8](repeating: 0xFF, count: 16))

        harness.command(command, at: 4)
        #expect(harness.flash.write(offset: 4, size: 4, value: 0xFFFF_FF00) == 4..<8)
        #expect(harness.flash.read(offset: 4, size: 4) == 0xFFFF_FF00)

        // Setting a bit back to one is impossible: the data is ANDed in.
        harness.command(command, at: 4)
        #expect(harness.flash.write(offset: 4, size: 4, value: 0xFFFF_FFFF) == nil)
        #expect(harness.flash.read(offset: 4, size: 4) == 0xFFFF_FF00)

        harness.command(command, at: 4)
        #expect(harness.flash.write(offset: 4, size: 4, value: 0x0000_0000) == 4..<8)
        #expect(harness.flash.read(offset: 4, size: 4) == 0)

        // The neighbouring words are untouched.
        #expect(harness.flash.read(offset: 0, size: 4) == 0xFFFF_FFFF)
        #expect(harness.flash.read(offset: 8, size: 4) == 0xFFFF_FFFF)
    }

    // MARK: - Buffered programme

    @Test("The buffered programme follows the edk2 sequence")
    func bufferedProgram() {
        let harness = Harness(
            contents: [UInt8](repeating: 0xFF, count: 0x100),
            windowSize: 0x400
        )

        // The command is written at the destination A.
        #expect(harness.command(Command.bufferedProgram, at: 0x10) == nil)
        // Reading A reports that the device is ready; the sequence stays open.
        #expect(harness.flash.read(offset: 0x10, size: 4) == Command.ready)

        // Word count minus one, duplicated: four words.
        #expect(harness.command(0x0003_0003, at: 0x10) == nil)

        // The data words are written in order.
        let data: [UInt64] = [0xFFFF_FFFE, 0xFFFF_FFFD, 0xFFFF_FFFB, 0xFFFF_FFF7]
        for (index, word) in data.enumerated() {
            #expect(harness.flash.write(offset: 0x10 + UInt64(4 * index), size: 4, value: word) == nil)
        }

        // The confirm ANDs the collected words into A upwards.
        #expect(harness.command(Command.confirm, at: 0x10) == 0x10..<0x20)
        #expect(harness.flash.read(offset: 0x10, size: 4) == 0xFFFF_FFFE)
        #expect(harness.flash.read(offset: 0x14, size: 4) == 0xFFFF_FFFD)
        #expect(harness.flash.read(offset: 0x18, size: 4) == 0xFFFF_FFFB)
        #expect(harness.flash.read(offset: 0x1C, size: 4) == 0xFFFF_FFF7)
        #expect(harness.flash.read(offset: 0x20, size: 4) == 0xFFFF_FFFF)
        #expect(harness.warnings.count == 0)
    }

    @Test("A buffered programme rejects a word count that is not duplicated")
    func bufferedCountNotDuplicated() {
        let harness = Harness(contents: [UInt8](repeating: 0xFF, count: 0x100))

        harness.command(Command.bufferedProgram, at: 0)
        #expect(harness.command(0x0003_0002, at: 0) == nil)
        #expect(harness.warnings.count == 1)

        // The sequence was abandoned: the next write is no programme data.
        #expect(harness.flash.write(offset: 0, size: 4, value: 0xFFFF_FFFE) == nil)
        #expect(harness.flash.read(offset: 0, size: 4) == 0xFFFF_FFFF)
    }

    // MARK: - Block erase

    @Test("Erasing clears the whole 256 KiB block that contains the address")
    func eraseBlock() {
        let harness = Harness(
            contents: [UInt8](repeating: 0x00, count: 2 * CFIFlash.blockSize),
            windowSize: 0x800_000
        )

        harness.command(Command.erase, at: 0x1234)
        #expect(harness.command(Command.confirm, at: 0x1234) == 0..<CFIFlash.blockSize)

        let contents = harness.flash.contents
        #expect(contents[0..<CFIFlash.blockSize].allSatisfy { $0 == 0xFF })
        #expect(contents[CFIFlash.blockSize...].allSatisfy { $0 == 0x00 })
        #expect(harness.flash.read(offset: 0, size: 4) == 0xFFFF_FFFF)
        #expect(harness.flash.read(offset: UInt64(CFIFlash.blockSize), size: 4) == 0)
    }

    @Test("The block boundary picks the block that contains the address")
    func eraseBlockBoundary() {
        let harness = Harness(
            contents: [UInt8](repeating: 0x00, count: 2 * CFIFlash.blockSize),
            windowSize: 0x800_000
        )

        // 0x3FFFF is the last address of block 0.
        harness.command(Command.erase, at: 0x3_FFFF)
        #expect(harness.command(Command.confirm, at: 0x3_FFFF) == 0..<CFIFlash.blockSize)
        #expect(harness.flash.read(offset: 0x3_FFFC, size: 4) == 0xFFFF_FFFF)
        #expect(harness.flash.read(offset: 0x4_0000, size: 4) == 0)

        // 0x40000 is the first address of block 1.
        harness.command(Command.erase, at: 0x4_0000)
        #expect(
            harness.command(Command.confirm, at: 0x4_0000)
                == CFIFlash.blockSize..<(2 * CFIFlash.blockSize)
        )
        #expect(harness.flash.read(offset: 0x7_FFFC, size: 4) == 0xFFFF_FFFF)
    }

    @Test("Erasing a blank block reports no change")
    func eraseBlankBlock() {
        let harness = Harness(contents: [UInt8](repeating: 0xFF, count: CFIFlash.blockSize))

        harness.command(Command.erase, at: 0)
        #expect(harness.command(Command.confirm, at: 0) == nil)
        #expect(harness.warnings.count == 0)
        #expect(harness.flash.contents.allSatisfy { $0 == 0xFF })
    }

    // MARK: - Locking and unexpected values

    @Test("Unlock and lock commands change nothing")
    func unlockAndLock() {
        let harness = Harness(contents: [UInt8](repeating: 0x00, count: 8))

        #expect(harness.command(Command.unlock, at: 0) == nil)
        #expect(harness.command(Command.confirm, at: 0) == nil)

        #expect(harness.command(Command.unlock, at: 0) == nil)
        #expect(harness.command(Command.lock, at: 0) == nil)

        #expect(harness.flash.read(offset: 0, size: 4) == 0)
        #expect(harness.warnings.count == 0)
    }

    @Test("An unexpected value while an operation is pending warns and returns to read mode")
    func unexpectedWhilePending() {
        let harness = Harness(contents: [UInt8](repeating: 0x00, count: 8))

        harness.command(Command.erase, at: 0)
        #expect(harness.command(Command.program, at: 0) == nil)
        #expect(harness.warnings.count == 1)

        // Back in read mode the block is intact, and a lone confirm does nothing.
        #expect(harness.flash.read(offset: 0, size: 4) == 0)
        #expect(harness.command(Command.confirm, at: 0) == nil)
        #expect(harness.warnings.count == 1)
        #expect(harness.flash.read(offset: 0, size: 4) == 0)
    }

    // MARK: - Warm reset (V4e)

    @Test("Reset from read mode keeps the contents and reports no mode change")
    func resetInReadMode() {
        let harness = Harness(contents: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77])
        let modes = ModeRecorder()
        harness.flash.onReadArrayModeChange = { modes.record($0) }

        harness.flash.reset()

        #expect(harness.flash.isInReadArrayMode)
        #expect(harness.flash.contents == [0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77])
        #expect(modes.changes.isEmpty)
    }

    @Test("Reset abandons a pending single word programme without changing the contents")
    func resetDuringProgram() {
        let original: [UInt8] = [UInt8](repeating: 0xFF, count: 16)
        let harness = Harness(contents: original)
        let modes = ModeRecorder()

        harness.command(Command.program, at: 4)
        // Only the transition caused by the reset is of interest here.
        harness.flash.onReadArrayModeChange = { modes.record($0) }
        harness.flash.reset()

        #expect(harness.flash.isInReadArrayMode)
        // The data word that followed the abandoned command is not programme data.
        #expect(harness.flash.write(offset: 4, size: 4, value: 0x0000_0000) == nil)
        #expect(harness.flash.contents == original)
        #expect(harness.warnings.count == 0)
        #expect(modes.changes == [true])
    }

    @Test("Reset abandons a buffered programme before its confirm")
    func resetDuringBufferedProgram() {
        let original: [UInt8] = [UInt8](repeating: 0xFF, count: 0x100)
        let harness = Harness(contents: original, windowSize: 0x400)
        let modes = ModeRecorder()

        harness.command(Command.bufferedProgram, at: 0x10)
        harness.command(0x0003_0003, at: 0x10)
        _ = harness.flash.write(offset: 0x10, size: 4, value: 0xFFFF_FFFE)
        harness.flash.onReadArrayModeChange = { modes.record($0) }
        harness.flash.reset()

        #expect(harness.flash.isInReadArrayMode)
        // The confirm is meaningless now: nothing was programmed.
        #expect(harness.command(Command.confirm, at: 0x10) == nil)
        #expect(harness.flash.contents == original)
        #expect(harness.warnings.count == 0)
        #expect(modes.changes == [true])
    }

    @Test("Reset abandons a pending erase without erasing the block")
    func resetDuringErase() {
        let original: [UInt8] = [UInt8](repeating: 0x00, count: 0x1000)
        let harness = Harness(contents: original, windowSize: 0x1_0000)
        let modes = ModeRecorder()

        harness.command(Command.erase, at: 0)
        harness.flash.onReadArrayModeChange = { modes.record($0) }
        harness.flash.reset()

        #expect(harness.flash.isInReadArrayMode)
        #expect(harness.command(Command.confirm, at: 0) == nil)
        #expect(harness.flash.contents == original)
        #expect(harness.warnings.count == 0)
        #expect(modes.changes == [true])
    }

    @Test("Reset abandons a pending status read and reports the mode change once")
    func resetDuringStatusRead() {
        let harness = Harness(contents: [UInt8](repeating: 0xAA, count: 16))
        let modes = ModeRecorder()

        harness.command(Command.readStatus, at: 0)
        #expect(!harness.flash.isInReadArrayMode)
        harness.flash.onReadArrayModeChange = { modes.record($0) }

        harness.flash.reset()

        #expect(harness.flash.isInReadArrayMode)
        // The first read now returns the array word, not the ready status.
        #expect(harness.flash.read(offset: 0, size: 4) == 0xAAAA_AAAA)
        #expect(modes.changes == [true])
    }

    @Test("The read-array transition is reported after the reset released the lock")
    func resetNotifiesOutsideTheLock() {
        let harness = Harness(contents: [UInt8](repeating: 0x5A, count: 16))
        let modes = ModeRecorder()

        // Leave read-array mode first, then observe only the transition that
        // the reset itself reports.
        harness.command(Command.readStatus, at: 0)
        #expect(!harness.flash.isInReadArrayMode)

        // A callback that re-enters the model would deadlock if the reset held
        // the lock, so reading the mode from inside it proves the ordering.
        var modeSeenFromCallback: Bool?
        harness.flash.onReadArrayModeChange = { mode in
            modes.record(mode)
            modeSeenFromCallback = harness.flash.isInReadArrayMode
        }

        harness.flash.reset()

        #expect(modeSeenFromCallback == true)
        #expect(modes.changes == [true])
    }

    @Test("Reset twice reports the mode change only on the first transition")
    func resetIsIdempotent() {
        let harness = Harness(contents: [UInt8](repeating: 0x5A, count: 16))
        let modes = ModeRecorder()

        harness.command(Command.readID, at: 0)
        harness.flash.onReadArrayModeChange = { modes.record($0) }
        harness.flash.reset()
        harness.flash.reset()

        #expect(modes.changes == [true])
        #expect(harness.flash.contents == [UInt8](repeating: 0x5A, count: 16))
    }
}
