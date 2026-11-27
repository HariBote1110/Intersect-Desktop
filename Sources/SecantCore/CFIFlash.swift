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

    /// Mapping granularity of the host memory: one page is 16 KiB.
    private static let pageSize = 16 * 1024

    private let lock = NSLock()
    private let windowSize: UInt64
    /// Number of bytes the device holds, as given to `init(contents:windowSize:)`.
    private let contentCount: Int
    /// Page aligned host memory holding the contents; the tail of the last page
    /// reads as 0xFF. At least one page is allocated so the pointer is always
    /// valid, even for empty contents.
    private let storage: UnsafeMutableRawPointer
    /// Bytes allocated at `storage`.
    private let storageSize: Int
    private var state: State = .readMode
    /// The read-array mode last reported to `onReadArrayModeChange`.
    private var reportedReadArrayMode = true

    /// Creates a flash model.
    /// - Parameters:
    ///   - contents: initial contents. Reads past the end of this array, and
    ///     within the window, return 0xFF; writes there are ignored.
    ///   - windowSize: size of the MMIO window, which must be at least
    ///     `contents.count`.
    public init(contents: [UInt8], windowSize: UInt64) {
        self.windowSize = windowSize
        self.contentCount = contents.count
        let mapped = Self.roundedUpToPage(contents.count)
        self.storageSize = max(mapped, Self.pageSize)
        self.storage = UnsafeMutableRawPointer.allocate(
            byteCount: storageSize, alignment: Self.pageSize
        )
        storage.initializeMemory(as: UInt8.self, repeating: 0xFF, count: storageSize)
        if !contents.isEmpty {
            contents.withUnsafeBytes { source in
                storage.copyMemory(from: source.baseAddress!, byteCount: contents.count)
            }
        }
    }

    deinit {
        storage.deallocate()
    }

    /// Receives a warning for every unexpected command or access.
    public var onWarning: ((String) -> Void)?

    /// Receives the new read-array mode whenever the model enters or leaves it.
    /// Called after the lock has been released, so it may read the model. The
    /// initial state is not reported.
    public var onReadArrayModeChange: ((Bool) -> Void)?

    /// The current contents, `contents.count` bytes long.
    public var contents: [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        return (0..<contentCount).map { byte(at: $0) }
    }

    /// Page aligned host memory whose first `contents.count` bytes are the
    /// contents; the rest of `mappableSize` reads as 0xFF. Valid for the
    /// lifetime of the model and updated in place by writes.
    public var mappablePointer: UnsafeMutableRawPointer {
        storage
    }

    /// `contents.count` rounded up to a multiple of 16 KiB. Zero when the
    /// contents are empty.
    public var mappableSize: Int {
        Self.roundedUpToPage(contentCount)
    }

    /// Whether the part is in read-array mode, where reads see the contents.
    public var isInReadArrayMode: Bool {
        lock.lock()
        defer { lock.unlock() }
        return readArrayMode
    }

    /// Abandons whatever command is in flight and returns to read-array mode.
    ///
    /// The contents are untouched: every path that changes them needs a
    /// confirm, and the confirm is discarded along with the command. The
    /// read-array mode change is reported through `onReadArrayModeChange` only
    /// when the mode actually changed, and always after the lock is released.
    public func reset() {
        lock.lock()
        state = .readMode
        let transition = takeReadArrayModeChange()
        lock.unlock()

        if let transition {
            onReadArrayModeChange?(transition)
        }
    }

    // MARK: - Bus access

    /// Reads `size` bytes from the window. `size` is 1, 2, 4 or 8 and the
    /// result is little endian. Bytes outside the window or past the end of the
    /// contents read as 0xFF.
    public func read(offset: UInt64, size: Int) -> UInt64 {
        lock.lock()

        let value = readLocked(offset: offset, size: size)
        let transition = takeReadArrayModeChange()

        lock.unlock()

        if let transition {
            onReadArrayModeChange?(transition)
        }
        return value
    }

    private func readLocked(offset: UInt64, size: Int) -> UInt64 {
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
            if position < windowSize, position < UInt64(contentCount) {
                byte = self.byte(at: Int(position))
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
        let transition = takeReadArrayModeChange()
        lock.unlock()

        if let warning {
            handler?(warning)
        }
        if let transition {
            onReadArrayModeChange?(transition)
        }
        return changed
    }

    // MARK: - Locked helpers

    /// The byte at `position`, which must be within `contents.count`.
    private func byte(at position: Int) -> UInt8 {
        storage.load(fromByteOffset: position, as: UInt8.self)
    }

    private func store(_ byte: UInt8, at position: Int) {
        storage.storeBytes(of: byte, toByteOffset: position, as: UInt8.self)
    }

    /// Whether the part currently answers reads from the array.
    private var readArrayMode: Bool {
        if case .readMode = state { return true }
        return false
    }

    /// Returns the mode to report, or `nil` when it has not changed since the
    /// last report. Must be called with the lock held, and the result reported
    /// after the lock has been released.
    private func takeReadArrayModeChange() -> Bool? {
        let mode = readArrayMode
        guard mode != reportedReadArrayMode else { return nil }
        reportedReadArrayMode = mode
        return mode
    }

    private static func roundedUpToPage(_ count: Int) -> Int {
        let page = pageSize
        return (count + page - 1) / page * page
    }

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
        let limit = Int(min(windowSize, UInt64(contentCount)))
        let start = Int(min(base, UInt64(limit)))
        let end = min(start + size, limit)
        guard start < end else { return nil }

        var changed = false
        for position in start..<end {
            let data = UInt8(truncatingIfNeeded: value >> (8 * (position - start)))
            let programmed = byte(at: position) & data
            if programmed != byte(at: position) {
                store(programmed, at: position)
                changed = true
            }
        }

        return changed ? start..<end : nil
    }

    /// ANDs the collected words into the contents at `base`. Returns the span
    /// of the write when any byte changed.
    private func commitBuffered(base: UInt64, words: [UInt32]) -> Range<Int>? {
        let limit = Int(min(windowSize, UInt64(contentCount)))
        let start = Int(min(base, UInt64(limit)))
        let end = min(start + 4 * words.count, limit)
        guard start < end else { return nil }

        var changed = false
        for position in start..<end {
            let index = position - start
            let data = UInt8(truncatingIfNeeded: words[index / 4] >> (8 * (index % 4)))
            let programmed = byte(at: position) & data
            if programmed != byte(at: position) {
                store(programmed, at: position)
                changed = true
            }
        }

        return changed ? start..<end : nil
    }

    /// Erases the 256 KiB block that contains `offset`. Returns the span of the
    /// erase when any byte changed.
    private func eraseBlock(containing offset: UInt64) -> Range<Int>? {
        let start = offset - offset % UInt64(Self.blockSize)
        let limit = Int(min(windowSize, UInt64(contentCount)))
        let end = min(Int(start) + Self.blockSize, limit)
        guard Int(start) < end else { return nil }

        var changed = false
        for position in Int(start)..<end where byte(at: position) != 0xFF {
            store(0xFF, at: position)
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
