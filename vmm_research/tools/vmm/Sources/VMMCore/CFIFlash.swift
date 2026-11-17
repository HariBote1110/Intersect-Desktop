import Foundation

/// Model of a CFI NOR flash with the Intel/P30 command set.
///
/// The part is modelled as two 16 bit chips in parallel, giving a 32 bit wide
/// window. Commands arrive as 32 bit duplicated values (`command << 16 |
/// command`) and are recognised by value alone; an address only selects the
/// word or block that is programmed or erased.
///
/// The model keeps the whole contents in memory. A change is reported to the
/// caller as a byte range so the integration layer can write it back to the
/// backing file; the model never touches the file itself.
///
/// The model is thread safe: all state is guarded by a lock and the warning
/// callback is invoked after the lock has been released.
public final class CFIFlash: @unchecked Sendable {
    /// Size of an erase block: 256 KiB.
    public static let blockSize = 0x40000

    // Command words, already duplicated into both halves.
    private enum Command {
        static let readMode: UInt32 = 0x00FF_00FF
        static let statusRead: UInt32 = 0x0070_0070
        static let statusClear: UInt32 = 0x0050_0050
        static let idRead: UInt32 = 0x0090_0090
        static let cfiQuery: UInt32 = 0x0098_0098
        static let program: UInt32 = 0x0040_0040
        static let programAlternate: UInt32 = 0x0010_0010
        static let bufferedProgram: UInt32 = 0x00E8_00E8
        static let erase: UInt32 = 0x0020_0020
        static let unlock: UInt32 = 0x0060_0060
        static let confirm: UInt32 = 0x00D0_00D0
        static let lock: UInt32 = 0x0001_0001

        /// Value the status register reads as while the device is ready.
        static let ready: UInt32 = 0x0080_0080
    }

    /// The one operation that may be in flight.
    private enum State {
        case readMode
        /// The next read returns the ready status and drops back to read mode.
        case awaitingStatusRead
        /// The next read returns zero (the device is not write protected).
        case awaitingIDRead
        /// The next read returns zero; edk2 never asks for the CFI table.
        case awaitingCFIQueryRead
        /// The next 32 bit write is the data of a single word programme.
        case programReady(offset: UInt64)
        /// The next read returns the ready status; the next write is the word
        /// count of a buffered programme.
        case bufferedReady(offset: UInt64)
        /// Collecting the data of a buffered programme; the confirm follows.
        case bufferedData(offset: UInt64, words: Int, collected: [UInt32])
        /// The next write must confirm a block erase.
        case eraseReady(offset: UInt64)
        /// The next write must finish the unlock sequence.
        case unlockReady
    }

    /// Largest buffered programme accepted; far above what edk2 writes.
    private static let maximumBufferedWords = 0x1000

    private let lock = NSLock()
    private let windowSize: UInt64
    private var backing: [UInt8]
    private var state: State = .readMode

    /// Creates a flash model.
    /// - Parameters:
    ///   - contents: initial contents. Reads past the end of this array, and
    ///     within the window, return 0xFF; writes there are ignored.
    ///   - windowSize: size of the MMIO window, which must be at least
    ///     `contents.count`.
    public init(contents: [UInt8], windowSize: UInt64) {
        self.backing = contents
        self.windowSize = windowSize
    }

    /// Receives a warning for every unexpected command or access.
    public var onWarning: ((String) -> Void)?

    /// The current contents, `contents.count` bytes long.
    public var contents: [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        return backing
    }

    // MARK: - Bus access

    /// Reads `size` bytes from the window. `size` is 1, 2, 4 or 8 and the
    /// result is little endian. Bytes outside the window or past the end of the
    /// contents read as 0xFF.
    public func read(offset: UInt64, size: Int) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }

        switch state {
        case .awaitingStatusRead:
            state = .readMode
            return mask(UInt64(Command.ready), size: size)
        case .awaitingIDRead, .awaitingCFIQueryRead:
            state = .readMode
            return 0
        case .bufferedReady:
            // A read of the destination reports that the device is ready and
            // keeps the buffered sequence open for the word count.
            return mask(UInt64(Command.ready), size: size)
        default:
            break
        }

        var value: UInt64 = 0
        for index in 0..<max(size, 0) {
            let position = offset &+ UInt64(index)
            let byte: UInt8
            if position < windowSize, position < UInt64(backing.count) {
                byte = backing[Int(position)]
            } else {
                byte = 0xFF
            }
            value |= UInt64(byte) << (8 * index)
        }
        return value
    }

    /// Writes to the window. Returns the byte range whose contents changed, or
    /// `nil` when nothing changed or the write was ignored.
    ///
    /// Writes that reach past the window are ignored entirely; the state
    /// machine only advances for addresses the part would see.
    @discardableResult
    public func write(offset: UInt64, size: Int, value: UInt64) -> Range<Int>? {
        guard size > 0, offset < windowSize, offset &+ UInt64(size) <= windowSize else {
            return nil
        }

        var warning: String?
        var changed: Range<Int>?

        lock.lock()
        changed = writeLocked(offset: offset, size: size, value: value, warning: &warning)
        let handler = onWarning
        lock.unlock()

        if let warning {
            handler?(warning)
        }
        return changed
    }

    // MARK: - Locked helpers

    private func writeLocked(
        offset: UInt64, size: Int, value: UInt64, warning: inout String?
    ) -> Range<Int>? {
        let word = UInt32(truncatingIfNeeded: value)

        switch state {
        case .readMode:
            warning = handleReadModeCommand(word: word, offset: offset)
            return nil

        case .awaitingStatusRead, .awaitingIDRead, .awaitingCFIQueryRead:
            state = .readMode
            if word == Command.readMode {
                return nil
            }
            warning = unexpected(word: word, while: "the status read")
            return nil

        case .programReady(let base):
            // The data word cannot be told apart from a command, so every write
            // here is programme data.
            state = .readMode
            return applyAND(base: base, size: size, value: value)

        case .bufferedReady(let base):
            if word == Command.readMode {
                state = .readMode
                return nil
            }
            guard isDuplicated(word) else {
                state = .readMode
                warning = unexpected(word: word, while: "the buffered programme word count")
                return nil
            }
            let words = Int(word & 0xFFFF) + 1
            guard words <= Self.maximumBufferedWords else {
                state = .readMode
                warning = "CFI flash: buffered programme of \(words) words is too large"
                return nil
            }
            state = .bufferedData(offset: base, words: words, collected: [])
            return nil

        case .bufferedData(let base, let words, var collected):
            // Every write before the count is exhausted is programme data, even
            // one whose value happens to look like a command.
            guard collected.count >= words else {
                collected.append(word)
                state = .bufferedData(offset: base, words: words, collected: collected)
                return nil
            }
            guard word == Command.confirm else {
                state = .readMode
                warning = unexpected(word: word, while: "the buffered programme confirm")
                return nil
            }
            state = .readMode
            return commitBuffered(base: base, words: collected)

        case .eraseReady(let base):
            if word == Command.readMode {
                state = .readMode
                return nil
            }
            guard word == Command.confirm else {
                state = .readMode
                warning = unexpected(word: word, while: "the block erase confirm")
                return nil
            }
            state = .readMode
            return eraseBlock(containing: base)

        case .unlockReady:
            state = .readMode
            let accepted = word == Command.confirm || word == Command.lock
                || word == Command.readMode
            if !accepted {
                warning = unexpected(word: word, while: "the unlock sequence")
            }
            return nil
        }
    }

    /// Handles a write received in read mode. Returns a warning, if any.
    private func handleReadModeCommand(word: UInt32, offset: UInt64) -> String? {
        switch word {
        case Command.readMode:
            state = .readMode
        case Command.statusRead:
            state = .awaitingStatusRead
        case Command.statusClear:
            state = .readMode
        case Command.idRead:
            state = .awaitingIDRead
        case Command.cfiQuery:
            state = .awaitingCFIQueryRead
            return "CFI flash: the CFI query table is not modelled"
        case Command.program, Command.programAlternate:
            state = .programReady(offset: offset)
        case Command.bufferedProgram:
            state = .bufferedReady(offset: offset)
        case Command.erase:
            state = .eraseReady(offset: offset)
        case Command.unlock:
            state = .unlockReady
        case Command.lock:
            // The part is never locked, so locking is a no-op.
            state = .readMode
        case Command.confirm:
            // A stray confirm in read mode does nothing.
            state = .readMode
        default:
            // A plain write in read mode is not a command; the flash ignores it.
            break
        }
        return nil
    }

    /// ANDs the low bytes of `value` into the contents at `base`. Returns the
    /// span of the write when any byte changed.
    private func applyAND(base: UInt64, size: Int, value: UInt64) -> Range<Int>? {
        let limit = Int(min(windowSize, UInt64(backing.count)))
        let start = Int(min(base, UInt64(limit)))
        let end = min(start + size, limit)
        guard start < end else { return nil }

        var changed = false
        for position in start..<end {
            let data = UInt8(truncatingIfNeeded: value >> (8 * (position - start)))
            let programmed = backing[position] & data
            if programmed != backing[position] {
                backing[position] = programmed
                changed = true
            }
        }

        return changed ? start..<end : nil
    }

    /// ANDs the collected words into the contents at `base`. Returns the span
    /// of the write when any byte changed.
    private func commitBuffered(base: UInt64, words: [UInt32]) -> Range<Int>? {
        let limit = Int(min(windowSize, UInt64(backing.count)))
        let start = Int(min(base, UInt64(limit)))
        let end = min(start + 4 * words.count, limit)
        guard start < end else { return nil }

        var changed = false
        for position in start..<end {
            let index = position - start
            let data = UInt8(truncatingIfNeeded: words[index / 4] >> (8 * (index % 4)))
            let programmed = backing[position] & data
            if programmed != backing[position] {
                backing[position] = programmed
                changed = true
            }
        }

        return changed ? start..<end : nil
    }

    /// Erases the 256 KiB block that contains `offset`. Returns the span of the
    /// erase when any byte changed.
    private func eraseBlock(containing offset: UInt64) -> Range<Int>? {
        let start = offset - offset % UInt64(Self.blockSize)
        let limit = Int(min(windowSize, UInt64(backing.count)))
        let end = min(Int(start) + Self.blockSize, limit)
        guard Int(start) < end else { return nil }

        var changed = false
        for position in Int(start)..<end where backing[position] != 0xFF {
            backing[position] = 0xFF
            changed = true
        }

        return changed ? Int(start)..<end : nil
    }

    // MARK: - Helpers

    private func isDuplicated(_ word: UInt32) -> Bool {
        word >> 16 == word & 0xFFFF
    }

    private func unexpected(word: UInt32, while operation: String) -> String {
        let hex = String(format: "%08X", word)
        return "CFI flash: unexpected value 0x\(hex) while \(operation) was pending"
    }

    /// Truncates a read result to an access of `size` bytes.
    private func mask(_ value: UInt64, size: Int) -> UInt64 {
        switch size {
        case 1: return value & 0xFF
        case 2: return value & 0xFFFF
        case 4: return value & 0xFFFF_FFFF
        default: return value
        }
    }
}
