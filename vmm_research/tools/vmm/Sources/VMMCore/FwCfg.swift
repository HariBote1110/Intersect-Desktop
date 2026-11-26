import Foundation

/// Model of the QEMU firmware configuration device (fw_cfg) on an MMIO bus.
///
/// The register layout follows the public specification in QEMU
/// `docs/specs/fw_cfg.rst`, Arm flavour: a 64 bit string-preserving data register
/// at +0, a 16 bit big-endian selector at +8, and a 64 bit big-endian DMA address
/// register at +16. The model provides the items edk2 needs (signature, feature
/// bitmap, file directory) plus any file the caller registers, and implements the
/// DMA interface (SELECT, READ, SKIP and WRITE) so the firmware does not have to
/// fall back to byte-wise data register reads.
///
/// Item contents are kept in memory. A writable file reports its new contents
/// through the closure passed to `addFile`, which is invoked after the lock has
/// been released, so the caller may re-enter the model from the callback.
///
/// The model is thread safe: the vCPU thread calls `read`/`write` while files may
/// be registered from the machine set-up thread.
public final class FwCfg: @unchecked Sendable {
    /// Size of the MMIO window: data (8), selector (2), padding, DMA address (8).
    public static let registerSize: UInt64 = 0x18

    // Register offsets from the standard MMIO layout.
    private enum Register {
        static let data: UInt64 = 0x00
        static let selector: UInt64 = 0x08
        static let dmaAddress: UInt64 = 0x10
        /// Least significant half of the DMA address register.
        static let dmaAddressLower: UInt64 = 0x14
    }

    // Selectors of the items the device builds itself.
    private enum Item {
        static let signature: UInt16 = 0x0000
        static let features: UInt16 = 0x0001
        /// The first selector `setItem` may fill (boot menu flag, etc.).
        static let firstNumbered: UInt16 = 0x0002
        /// The last selector `setItem` may fill; `0x0019` is the file directory.
        static let lastNumbered: UInt16 = 0x0018
        static let fileDirectory: UInt16 = 0x0019
        /// Files registered with `addFile` start here.
        static let firstFile: UInt16 = 0x0020
    }

    // Feature bitmap bits.
    private enum Feature {
        static let traditional: UInt32 = 1 << 0
        static let dma: UInt32 = 1 << 1
    }

    // Control bits of the DMA access structure.
    private enum DMAControl {
        static let error: UInt32 = 1 << 0
        static let read: UInt32 = 1 << 1
        static let skip: UInt32 = 1 << 2
        static let select: UInt32 = 1 << 3
        static let write: UInt32 = 1 << 4
    }

    /// The DMA address register reads as "QEMU CFG" (little-endian byte order).
    private static let dmaMagic: UInt64 = 0x4746_4320_554D_4551

    /// Size of the DMA access structure in guest RAM.
    private static let dmaAccessSize = 16

    /// Length of a directory entry: size (4), selector (2), reserved (2), name (56).
    private static let directoryEntrySize = 64
    private static let directoryNameSize = 56

    /// One registered file, addressed by the selector it was given.
    private struct File {
        var name: String
        var contents: [UInt8]
        var writable: Bool
        var onWrite: (([UInt8]) -> Void)?
    }

    /// A completed DMA write, reported to the caller after the lock is released.
    private struct WriteReport {
        var contents: [UInt8]
        var onWrite: (([UInt8]) -> Void)?
    }

    private let lock = NSLock()
    private let memory: GuestMemory

    private var files: [File] = []

    /// Contents of the numbered items (selectors `0x0002`...`0x0018`) the caller
    /// set with `setItem`. A selector that is absent reads nothing, as before.
    private var numberedItems: [UInt16: [UInt8]] = [:]

    /// The file directory item, kept in step with `files`.
    private var directory: [UInt8] = []

    /// The item the data register currently reads from.
    private var selector: UInt16 = Item.signature

    /// How far into the selected item the data register has read.
    private var dataOffset = 0

    /// Most significant half of the DMA address register, kept between the two
    /// halves of a split write.
    private var dmaAddressUpper: UInt32 = 0

    /// Creates a firmware configuration device backed by guest RAM.
    /// - Parameter memory: guest RAM, which holds the DMA access structures and
    ///   the buffers the DMA interface transfers to and from.
    public init(memory: GuestMemory) {
        self.memory = memory
    }

    // MARK: - Files

    /// Sets a numbered item (a selector between `0x0002` and `0x0018`) so it
    /// reads `contents` through both the data register and DMA, like a file, but
    /// without appearing in the file directory.
    ///
    /// The selectors the device owns itself (signature, feature bitmap, file
    /// directory) and every selector outside `0x0002`...`0x0018` (including the
    /// file range from `0x0020`) cannot be overwritten; those selectors refuse the call and keep their existing behaviour.
    ///
    /// - Parameters:
    ///   - selector: the item's selector, in `0x0002`...`0x0018`.
    ///   - contents: the bytes of the item.
    /// - Returns: whether the item was set.
    @discardableResult
    public func setItem(_ selector: UInt16, contents: [UInt8]) -> Bool {
        guard selector >= Item.firstNumbered, selector <= Item.lastNumbered else {
            return false
        }
        lock.lock()
        numberedItems[selector] = contents
        lock.unlock()
        return true
    }

    /// Adds a file, which takes the next selector from `0x0020` upwards.
    ///
    /// - Parameters:
    ///   - name: name reported in the file directory. It is truncated to the 56
    ///     bytes the directory entry reserves.
    ///   - contents: the bytes of the item.
    ///   - writable: whether a DMA WRITE may replace the contents.
    ///   - onWrite: called with the whole new contents after a DMA WRITE has
    ///     changed the file. Only writable files ever call it.
    public func addFile(
        _ name: String,
        contents: [UInt8],
        writable: Bool = false,
        onWrite: ((_ contents: [UInt8]) -> Void)? = nil
    ) {
        lock.lock()
        files.append(
            File(
                name: name,
                contents: contents,
                writable: writable,
                onWrite: writable ? onWrite : nil
            )
        )
        directory = buildDirectory()
        lock.unlock()
    }

    /// The current contents of a registered file, or `nil` when no file has that
    /// name.
    public func fileContents(_ name: String) -> [UInt8]? {
        lock.lock()
        defer { lock.unlock() }
        return files.first { $0.name == name }?.contents
    }

    /// Replaces the contents of a writable file with zeroes, keeping its length.
    ///
    /// This is the "the guest has not configured this yet" state: the fw_cfg
    /// item stays the same size and selectable, so the firmware may fill it in
    /// again on the next boot. The file's `onWrite` closure is not called,
    /// because nothing was written through the DMA interface. Returns whether a
    /// writable file of that name was found.
    @discardableResult
    public func clearFile(_ name: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let index = files.firstIndex(where: { $0.name == name && $0.writable }) else {
            return false
        }
        files[index].contents = [UInt8](repeating: 0, count: files[index].contents.count)
        return true
    }

    // MARK: - Warm reset

    /// Returns the register state to its power-on values.
    ///
    /// The signature is selected again, the data register is rewound and a
    /// half written DMA address is dropped. The registered files, their
    /// contents and the directory are untouched: they are the configuration the
    /// next boot reads.
    public func reset() {
        lock.lock()
        selector = Item.signature
        dataOffset = 0
        dmaAddressUpper = 0
        lock.unlock()
    }

    // MARK: - Bus access

    /// Reads `size` bytes of the register block.
    ///
    /// The data register returns the next bytes of the selected item, packed
    /// little endian, and zeros once the item is exhausted. The DMA address
    /// register returns the "QEMU CFG" magic.
    public func read(offset: UInt64, size: Int) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }

        switch offset {
        case Register.data:
            return readData(size: size)

        case Register.dmaAddress:
            return mask(Self.dmaMagic, size: size)

        case Register.dmaAddressLower:
            return mask(Self.dmaMagic >> 32, size: size)

        default:
            // The selector is write only; every other offset is unimplemented.
            return 0
        }
    }

    /// Writes `size` bytes of the register block.
    ///
    /// Selecting an item resets the data offset. A DMA address written in one
    /// 64 bit store, or as an upper and then a lower half, runs one operation;
    /// only the store to the lower half executes, so a 32 bit address works with
    /// a single table write.
    public func write(offset: UInt64, size: Int, value: UInt64) {
        var report: WriteReport?

        lock.lock()
        switch offset {
        case Register.selector where size == 2:
            // The guest stores the selector big endian.
            select(UInt16(truncatingIfNeeded: value).byteSwapped)

        case Register.dmaAddress where size == 8:
            let address = value.byteSwapped
            report = executeDMA(address: address)
            // The register reads as zero between operations, so a later 32 bit
            // write must not inherit this address's upper half.
            dmaAddressUpper = 0

        case Register.dmaAddress where size == 4:
            // Only the upper half arrived; the lower half executes the transfer.
            dmaAddressUpper = UInt32(truncatingIfNeeded: value).byteSwapped

        case Register.dmaAddressLower where size == 4:
            let lower = UInt32(truncatingIfNeeded: value).byteSwapped
            let address = UInt64(dmaAddressUpper) << 32 | UInt64(lower)
            report = executeDMA(address: address)
            dmaAddressUpper = 0

        default:
            // The data register ignores writes; everything else is unimplemented.
            break
        }
        let completed = report
        lock.unlock()

        if let completed {
            completed.onWrite?(completed.contents)
        }
    }

    // MARK: - Item selection

    /// Selects an item and rewinds the data register.
    private func select(_ item: UInt16) {
        selector = item
        dataOffset = 0
    }

    /// The bytes of an item, or `nil` when the selector addresses nothing.
    private func item(_ selector: UInt16) -> [UInt8]? {
        switch selector {
        case Item.signature:
            return Array("QEMU".utf8)

        case Item.features:
            let features = Feature.traditional | Feature.dma
            return [
                UInt8(truncatingIfNeeded: features),
                UInt8(truncatingIfNeeded: features >> 8),
                UInt8(truncatingIfNeeded: features >> 16),
                UInt8(truncatingIfNeeded: features >> 24),
            ]

        case Item.fileDirectory:
            return directory

        default:
            if let contents = numberedItems[selector] {
                return contents
            }
            guard selector >= Item.firstFile else { return nil }
            let index = Int(selector - Item.firstFile)
            guard index < files.count else { return nil }
            return files[index].contents
        }
    }

    /// Whether a selector addresses a registered file that may be written.
    private func writableFileIndex(_ selector: UInt16) -> Int? {
        guard selector >= Item.firstFile else { return nil }
        let index = Int(selector - Item.firstFile)
        guard index < files.count, files[index].writable else { return nil }
        return index
    }

    // MARK: - Data register

    /// Reads `size` bytes of the selected item and advances the data offset.
    private func readData(size: Int) -> UInt64 {
        let width = max(0, min(size, 8))
        let contents = item(selector) ?? []

        // Clamping the base to the item length means an offset past the end needs
        // no separate case and cannot overflow while it is advanced by `index`.
        let base = min(dataOffset, contents.count)

        var value: UInt64 = 0
        for index in 0..<width {
            let position = base + index
            let byte = position < contents.count ? contents[position] : 0
            value |= UInt64(byte) << (8 * index)
        }

        dataOffset = saturatingAdd(dataOffset, width)
        return value
    }

    /// Adds `amount` to `offset` without ever wrapping or overflowing.
    private func saturatingAdd(_ offset: Int, _ amount: Int) -> Int {
        guard amount > 0 else { return offset }
        return offset > Int.max - amount ? Int.max : offset + amount
    }

    /// The file directory item: a big-endian count followed by one 64 byte entry
    /// per file.
    private func buildDirectory() -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(4 + files.count * Self.directoryEntrySize)

        appendBigEndian(UInt32(files.count), to: &bytes)
        for (index, file) in files.enumerated() {
            appendBigEndian(UInt32(file.contents.count), to: &bytes)
            appendBigEndian(Item.firstFile + UInt16(index), to: &bytes)
            appendBigEndian(UInt16(0), to: &bytes)  // Reserved.

            let name = Array(file.name.utf8.prefix(Self.directoryNameSize))
            bytes.append(contentsOf: name)
            bytes.append(contentsOf: [UInt8](repeating: 0, count: Self.directoryNameSize - name.count))
        }
        return bytes
    }

    private func appendBigEndian<T: FixedWidthInteger>(_ value: T, to bytes: inout [UInt8]) {
        let big = value.bigEndian
        withUnsafeBytes(of: big) { bytes.append(contentsOf: $0) }
    }

    // MARK: - DMA

    /// Runs one operation described by the 16 byte structure at `address` and
    /// writes the result back into its control word.
    ///
    /// If the structure itself lies outside guest RAM there is nowhere to report
    /// the failure, so the write is ignored.
    private func executeDMA(address: UInt64) -> WriteReport? {
        guard let access = memory.pointer(at: address, length: Self.dmaAccessSize) else {
            return nil
        }

        let control = UInt32(bigEndian: access.loadUnaligned(as: UInt32.self))
        let length = UInt32(bigEndian: access.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
        let target = UInt64(bigEndian: access.loadUnaligned(fromByteOffset: 8, as: UInt64.self))

        // SELECT comes first, so the rest of the operation works on its item.
        if control & DMAControl.select != 0 {
            select(UInt16(truncatingIfNeeded: control >> 16))
        }

        var report: WriteReport?
        var failed = false

        // A selector with no item is not an error on the read and skip paths:
        // QEMU answers both with success, filling a read with zeros. edk2 relies
        // on that for items this machine does not provide (FW_CFG_SETUP_SIZE,
        // 0x17, among others) and dead-loops on a completion word of ERROR. Only
        // a write needs a place to put the data, so only a write fails.

        if control & DMAControl.read != 0 {
            failed = !dmaRead(length: length, address: target)
        } else if control & DMAControl.skip != 0 {
            dataOffset = saturatingAdd(dataOffset, Int(length))
        } else if control & DMAControl.write != 0 {
            let result = dmaWrite(length: length, address: target)
            failed = result.failed
            report = result.report
        }

        storeDMA(control: failed ? DMAControl.error : 0, at: access)
        return report
    }

    /// Copies `length` bytes of the item to `address`, zero filling past its end.
    private func dmaRead(length: UInt32, address: UInt64) -> Bool {
        let count = Int(length)
        guard let destination = memory.pointer(at: address, length: count) else { return false }

        let contents = item(selector) ?? []
        let base = min(dataOffset, contents.count)
        for index in 0..<count {
            let position = base + index
            let byte = position < contents.count ? contents[position] : 0
            destination.storeBytes(of: byte, toByteOffset: index, as: UInt8.self)
        }

        dataOffset = saturatingAdd(dataOffset, count)
        return true
    }

    /// Copies `length` bytes from `address` into the writable item at the current
    /// offset, dropping the part that would run past the end of the item.
    ///
    /// A write that cannot land at all (the offset is already at or past the end,
    /// or the item is not writable) fails.
    private func dmaWrite(length: UInt32, address: UInt64) -> (failed: Bool, report: WriteReport?) {
        guard let index = writableFileIndex(selector) else { return (true, nil) }

        let requested = Int(length)
        guard requested > 0 else { return (false, nil) }

        let available = files[index].contents.count - min(dataOffset, files[index].contents.count)
        guard available > 0 else { return (true, nil) }

        let count = min(requested, available)
        guard let source = memory.pointer(at: address, length: count) else { return (true, nil) }

        for offset in 0..<count {
            files[index].contents[dataOffset + offset] = source.loadUnaligned(
                fromByteOffset: offset, as: UInt8.self
            )
        }
        dataOffset += count

        return (
            false,
            WriteReport(contents: files[index].contents, onWrite: files[index].onWrite)
        )
    }

    /// Writes the completion word back into the DMA access structure.
    private func storeDMA(control: UInt32, at access: UnsafeMutableRawPointer) {
        access.storeBytes(of: control.bigEndian, toByteOffset: 0, as: UInt32.self)
    }

    // MARK: - Helpers

    /// Truncates a register value to an access of `size` bytes.
    private func mask(_ value: UInt64, size: Int) -> UInt64 {
        switch size {
        case 1: return value & 0xFF
        case 2: return value & 0xFFFF
        case 4: return value & 0xFFFF_FFFF
        default: return value
        }
    }
}
