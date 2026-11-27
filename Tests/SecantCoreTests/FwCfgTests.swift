import Foundation
import Testing

@testable import SecantCore

/// Offsets of the memory mapped fw_cfg registers (QEMU `docs/specs/fw_cfg.rst`).
private enum Reg {
    static let data: UInt64 = 0x00
    static let selector: UInt64 = 0x08
    static let dmaAddress: UInt64 = 0x10
    /// Most significant half of the DMA address register.
    static let dmaAddressUpper: UInt64 = 0x10
    /// Least significant half; a write here runs the operation.
    static let dmaAddressLower: UInt64 = 0x14
}

/// Selectors of the items the device provides without any file.
private enum Item {
    static let signature: UInt16 = 0x0000
    static let features: UInt16 = 0x0001
    /// edk2's QemuFwCfgItemBootMenu: 1 means the boot menu is enabled.
    static let bootMenu: UInt16 = 0x000e
    static let fileDirectory: UInt16 = 0x0019
    static let firstFile: UInt16 = 0x0020
}

/// Name of the file edk2 reads the boot menu wait (milliseconds) from.
private let bootMenuWaitFile = "etc/boot-menu-wait"

/// Bit 0 of the feature bitmap is the traditional interface, bit 1 is DMA.
private enum Feature {
    static let traditional: UInt32 = 1 << 0
    static let dma: UInt32 = 1 << 1
}

/// Control bits of the DMA access structure.
private enum DMAControl {
    static let error: UInt32 = 1 << 0
    static let read: UInt32 = 1 << 1
    static let skip: UInt32 = 1 << 2
    static let select: UInt32 = 1 << 3
    static let write: UInt32 = 1 << 4

    /// The selector occupies the upper half of `control`.
    static func selector(_ value: UInt16) -> UInt32 {
        UInt32(value) << 16
    }
}

/// Owns the host allocation that backs guest RAM for one test.
private final class MemoryOwner {
    let pointer: UnsafeMutableRawPointer
    let memory: GuestMemory

    init(base: UInt64, size: Int) {
        pointer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        memory = GuestMemory(base: base, pointer: pointer, size: size)
    }

    deinit {
        pointer.deallocate()
    }
}

/// Records the contents handed to a `onWrite` closure.
private final class WriteRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [[UInt8]] = []

    var contents: [[UInt8]] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    var count: Int { contents.count }

    func record(_ contents: [UInt8]) {
        lock.lock()
        stored.append(contents)
        lock.unlock()
    }
}

/// The test stands in for edk2: the selector and the DMA address register are
/// big endian, so every store carries a byte-swapped value.
private struct Harness {
    static let ramBase: UInt64 = 0x4000_0000
    static let ramSize = 0x1_0000

    /// Where the guest puts the 16 byte DMA access structure.
    static let dmaAccess = ramBase + 0x7000
    /// Where the guest puts buffers for DMA transfers.
    static let buffer = ramBase + 0x8000

    let owner: MemoryOwner
    let fwcfg: FwCfg
    let writes: WriteRecorder

    init() {
        let owner = MemoryOwner(base: Self.ramBase, size: Self.ramSize)
        self.owner = owner
        self.fwcfg = FwCfg(memory: owner.memory)
        self.writes = WriteRecorder()
    }

    var memory: GuestMemory { owner.memory }

    // MARK: - Register access

    /// Selects an item the way edk2 does: the stored value is byte-swapped.
    func select(_ selector: UInt16) {
        fwcfg.write(offset: Reg.selector, size: 2, value: UInt64(selector.byteSwapped))
    }

    func readData(size: Int) -> UInt64 {
        fwcfg.read(offset: Reg.data, size: size)
    }

    // MARK: - Files

    func addFile(
        _ name: String,
        _ contents: [UInt8],
        writable: Bool = false,
        onWrite: (([UInt8]) -> Void)? = nil
    ) {
        fwcfg.addFile(name, contents: contents, writable: writable, onWrite: onWrite)
    }

    func addWritableFile(_ name: String, _ contents: [UInt8]) {
        fwcfg.addFile(name, contents: contents, writable: true, onWrite: { writes.record($0) })
    }

    /// Sets a numbered item (a selector below the file range).
    @discardableResult
    func setItem(_ selector: UInt16, _ contents: [UInt8]) -> Bool {
        fwcfg.setItem(selector, contents: contents)
    }

    // MARK: - Reading the file directory like edk2's QemuFwCfgFindFile

    struct DirectoryEntry: Equatable {
        var size: UInt32
        var selector: UInt16
        var name: String
    }

    /// Parses the file directory through the data register, one field at a time.
    func readDirectory() -> [DirectoryEntry] {
        select(Item.fileDirectory)
        let count = UInt32(truncatingIfNeeded: readData(size: 4)).byteSwapped

        var entries: [DirectoryEntry] = []
        for _ in 0..<count {
            let size = UInt32(truncatingIfNeeded: readData(size: 4)).byteSwapped
            let selector = UInt16(truncatingIfNeeded: readData(size: 2)).byteSwapped
            _ = readData(size: 2)  // Reserved.

            var name: [UInt8] = []
            for _ in 0..<56 {
                name.append(UInt8(truncatingIfNeeded: readData(size: 1)))
            }
            let terminated = name.prefix { $0 != 0 }
            entries.append(
                DirectoryEntry(
                    size: size,
                    selector: selector,
                    name: String(decoding: terminated, as: UTF8.self)
                )
            )
        }
        return entries
    }

    /// Looks an item up by name exactly as `QemuFwCfgFindFile` does.
    func findFile(_ name: String) -> (selector: UInt16, size: UInt32)? {
        guard let entry = readDirectory().first(where: { $0.name == name }) else { return nil }
        return (entry.selector, entry.size)
    }

    /// Reads a whole item through the data register, `width` bytes per access.
    func readItem(selector: UInt16, length: Int, width: Int = 1) -> [UInt8] {
        select(selector)
        var bytes: [UInt8] = []
        while bytes.count < length {
            let remaining = length - bytes.count
            let access = min(width, remaining)
            let value = readData(size: access)
            for index in 0..<access {
                bytes.append(UInt8(truncatingIfNeeded: value >> (8 * index)))
            }
        }
        return bytes
    }

    // MARK: - DMA

    /// Writes a big endian DMA structure into guest RAM and returns its address.
    @discardableResult
    func stageDMA(control: UInt32, length: UInt32, address: UInt64) -> UInt64 {
        let gpa = Self.dmaAccess
        memory.write32(gpa, control.byteSwapped)
        memory.write32(gpa + 4, length.byteSwapped)
        memory.write32(gpa + 8, UInt32(truncatingIfNeeded: address >> 32).byteSwapped)
        memory.write32(gpa + 12, UInt32(truncatingIfNeeded: address).byteSwapped)
        return gpa
    }

    /// Runs one operation with a single 64 bit store and returns the control word
    /// the device wrote back.
    func runDMA(control: UInt32, length: UInt32, address: UInt64) -> UInt32 {
        let gpa = stageDMA(control: control, length: length, address: address)
        fwcfg.write(offset: Reg.dmaAddress, size: 8, value: gpa.byteSwapped)
        return memory.read32(gpa)?.byteSwapped ?? 0xFFFF_FFFF
    }

    /// Runs one operation with a store to each half and returns the control word.
    func runDMASplit(control: UInt32, length: UInt32, address: UInt64) -> UInt32 {
        let gpa = stageDMA(control: control, length: length, address: address)
        let upper = UInt32(truncatingIfNeeded: gpa >> 32).byteSwapped
        let lower = UInt32(truncatingIfNeeded: gpa).byteSwapped
        fwcfg.write(offset: Reg.dmaAddressUpper, size: 4, value: UInt64(upper))
        fwcfg.write(offset: Reg.dmaAddressLower, size: 4, value: UInt64(lower))
        return memory.read32(gpa)?.byteSwapped ?? 0xFFFF_FFFF
    }

    // MARK: - Guest memory helpers

    func put(_ bytes: [UInt8], at gpa: UInt64) {
        guard let destination = memory.pointer(at: gpa, length: bytes.count) else { return }
        for (index, byte) in bytes.enumerated() {
            destination.storeBytes(of: byte, toByteOffset: index, as: UInt8.self)
        }
    }

    func bytes(at gpa: UInt64, count: Int) -> [UInt8] {
        guard let source = memory.pointer(at: gpa, length: count) else { return [] }
        return (0..<count).map { source.loadUnaligned(fromByteOffset: $0, as: UInt8.self) }
    }
}

/// Deterministic contents that make a mis-ordered byte obvious.
private func sampleBytes(_ count: Int, seed: UInt8 = 0x10) -> [UInt8] {
    (0..<count).map { UInt8(truncatingIfNeeded: Int(seed) + $0) }
}

@Suite("FwCfg")
struct FwCfgTests {
    // MARK: - Signature

    @Test("The signature reads QEMU one byte at a time and then zero")
    func signatureByteReads() {
        let harness = Harness()
        harness.select(Item.signature)

        #expect(harness.readData(size: 1) == 0x51)  // 'Q'
        #expect(harness.readData(size: 1) == 0x45)  // 'E'
        #expect(harness.readData(size: 1) == 0x4D)  // 'M'
        #expect(harness.readData(size: 1) == 0x55)  // 'U'

        // Past the end of the item every read returns zero.
        #expect(harness.readData(size: 1) == 0)
        #expect(harness.readData(size: 4) == 0)
    }

    @Test("Word and double word reads pack the item bytes little endian")
    func signatureWideReads() {
        let harness = Harness()

        harness.select(Item.signature)
        #expect(harness.readData(size: 4) == 0x554D_4551)

        harness.select(Item.signature)
        #expect(harness.readData(size: 2) == 0x4551)
        #expect(harness.readData(size: 2) == 0x554D)

        harness.select(Item.signature)
        #expect(harness.readData(size: 8) == 0x0000_0000_554D_4551)
        #expect(harness.readData(size: 8) == 0)
    }

    @Test("Selecting an item resets the data offset")
    func selectorResetsOffset() {
        let harness = Harness()

        harness.select(Item.signature)
        #expect(harness.readData(size: 2) == 0x4551)

        harness.select(Item.signature)
        #expect(harness.readData(size: 4) == 0x554D_4551)
    }

    @Test("The register block is 24 bytes long")
    func registerSize() {
        #expect(FwCfg.registerSize == 0x18)
    }

    // MARK: - Feature bitmap

    @Test("The feature bitmap reports the traditional interface and DMA")
    func featureBitmap() {
        let harness = Harness()
        harness.select(Item.features)

        let features = UInt32(truncatingIfNeeded: harness.readData(size: 4))
        #expect(features & Feature.traditional != 0)
        #expect(features & Feature.dma != 0)
        #expect(features == 3)
    }

    @Test("The feature bitmap is little endian")
    func featureBitmapIsLittleEndian() {
        let harness = Harness()
        harness.select(Item.features)

        #expect(harness.readData(size: 1) == 0x03)
        #expect(harness.readData(size: 1) == 0x00)
    }

    // MARK: - File directory

    @Test("The file directory lists the files in the order they were added")
    func fileDirectory() {
        let harness = Harness()
        harness.addFile("etc/acpi/rsdp", sampleBytes(4))
        harness.addFile("etc/table-loader", sampleBytes(8))
        harness.addFile("etc/ramfb", sampleBytes(12), writable: true)

        let entries = harness.readDirectory()
        #expect(entries == [
            .init(size: 4, selector: Item.firstFile + 0, name: "etc/acpi/rsdp"),
            .init(size: 8, selector: Item.firstFile + 1, name: "etc/table-loader"),
            .init(size: 12, selector: Item.firstFile + 2, name: "etc/ramfb"),
        ])
    }

    @Test("An empty directory reports a count of zero")
    func emptyFileDirectory() {
        let harness = Harness()
        #expect(harness.readDirectory().isEmpty)
    }

    @Test("A file is found by name through the directory")
    func findFileByName() {
        let harness = Harness()
        let rsdp = sampleBytes(36, seed: 0x01)
        let loader = sampleBytes(128, seed: 0x40)
        harness.addFile("etc/acpi/rsdp", rsdp)
        harness.addFile("etc/table-loader", loader)

        let found = harness.findFile("etc/table-loader")
        #expect(found?.selector == Item.firstFile + 1)
        #expect(found?.size == 128)

        #expect(harness.findFile("etc/does-not-exist") == nil)
    }

    @Test("A found file is read back one byte at a time")
    func readFoundFileByByte() throws {
        let harness = Harness()
        let rsdp = sampleBytes(36, seed: 0x01)
        harness.addFile("etc/acpi/rsdp", rsdp)

        let found = try #require(harness.findFile("etc/acpi/rsdp"))
        let read = harness.readItem(selector: found.selector, length: Int(found.size), width: 1)
        #expect(read == rsdp)
    }

    @Test("A found file is read back eight bytes at a time")
    func readFoundFileByDoubleWord() throws {
        let harness = Harness()
        let loader = sampleBytes(128, seed: 0x40)
        harness.addFile("etc/table-loader", loader)

        let found = try #require(harness.findFile("etc/table-loader"))
        let read = harness.readItem(selector: found.selector, length: Int(found.size), width: 8)
        #expect(read == loader)
    }

    @Test("A data register write is ignored")
    func dataRegisterWritesAreIgnored() {
        let harness = Harness()
        harness.select(Item.signature)
        harness.fwcfg.write(offset: Reg.data, size: 4, value: 0xDEAD_BEEF)

        #expect(harness.readData(size: 4) == 0x554D_4551)
    }

    @Test("The contents of an unknown name are not reported")
    func unknownFileContents() {
        let harness = Harness()
        harness.addFile("etc/acpi/rsdp", sampleBytes(4))

        #expect(harness.fwcfg.fileContents("etc/acpi/rsdp") == sampleBytes(4))
        #expect(harness.fwcfg.fileContents("etc/ramfb") == nil)
    }

    // MARK: - DMA register

    @Test("The DMA address register reads the QEMU CFG magic")
    func dmaAddressRegisterMagic() {
        let harness = Harness()

        #expect(harness.fwcfg.read(offset: Reg.dmaAddress, size: 8) == 0x4746_4320_554D_4551)
        #expect(harness.fwcfg.read(offset: Reg.dmaAddressUpper, size: 4) == 0x554D_4551)
        #expect(harness.fwcfg.read(offset: Reg.dmaAddressLower, size: 4) == 0x4746_4320)
    }

    @Test("A transfer leaves the DMA address register reading the magic")
    func dmaAddressRegisterAfterTransfer() throws {
        let harness = Harness()
        let contents = sampleBytes(4)
        harness.addFile("etc/acpi/rsdp", contents)

        let selector = try #require(harness.findFile("etc/acpi/rsdp")).selector
        let control = harness.runDMA(
            control: DMAControl.select | DMAControl.read | DMAControl.selector(selector),
            length: 4,
            address: Harness.buffer
        )
        #expect(control == 0)
        #expect(harness.fwcfg.read(offset: Reg.dmaAddress, size: 8) == 0x4746_4320_554D_4551)
    }

    // MARK: - DMA read

    @Test("A DMA read copies the item into guest RAM and clears control")
    func dmaRead() throws {
        let harness = Harness()
        let contents = sampleBytes(36, seed: 0x01)
        harness.addFile("etc/acpi/rsdp", contents)

        let selector = try #require(harness.findFile("etc/acpi/rsdp")).selector
        let control = harness.runDMA(
            control: DMAControl.select | DMAControl.read | DMAControl.selector(selector),
            length: UInt32(contents.count),
            address: Harness.buffer
        )

        #expect(control == 0)
        #expect(harness.bytes(at: Harness.buffer, count: contents.count) == contents)
    }

    @Test("A DMA read past the end of an item fills zeros")
    func dmaReadPastEnd() throws {
        let harness = Harness()
        let contents = sampleBytes(4)
        harness.addFile("etc/acpi/rsdp", contents)

        let selector = try #require(harness.findFile("etc/acpi/rsdp")).selector
        let control = harness.runDMA(
            control: DMAControl.select | DMAControl.read | DMAControl.selector(selector),
            length: 8,
            address: Harness.buffer
        )

        #expect(control == 0)
        #expect(harness.bytes(at: Harness.buffer, count: 8) == contents + [0, 0, 0, 0])
    }

    @Test("A DMA read continues from the offset the previous transfer left")
    func dmaReadContinuesAtOffset() throws {
        let harness = Harness()
        let contents = sampleBytes(16, seed: 0x20)
        harness.addFile("etc/table-loader", contents)

        let selector = try #require(harness.findFile("etc/table-loader")).selector
        _ = harness.runDMA(
            control: DMAControl.select | DMAControl.read | DMAControl.selector(selector),
            length: 6,
            address: Harness.buffer
        )

        let control = harness.runDMA(control: DMAControl.read, length: 4, address: Harness.buffer + 0x100)
        #expect(control == 0)
        #expect(harness.bytes(at: Harness.buffer, count: 6) == Array(contents[0..<6]))
        #expect(harness.bytes(at: Harness.buffer + 0x100, count: 4) == Array(contents[6..<10]))
    }

    @Test("A DMA skip advances the item offset")
    func dmaSkip() throws {
        let harness = Harness()
        let contents = sampleBytes(16, seed: 0x20)
        harness.addFile("etc/table-loader", contents)

        let selector = try #require(harness.findFile("etc/table-loader")).selector
        let skipped = harness.runDMA(
            control: DMAControl.select | DMAControl.skip | DMAControl.selector(selector),
            length: 8,
            address: 0
        )
        #expect(skipped == 0)

        let read = harness.runDMA(control: DMAControl.read, length: 4, address: Harness.buffer)
        #expect(read == 0)
        #expect(harness.bytes(at: Harness.buffer, count: 4) == Array(contents[8..<12]))
    }

    @Test("A write to the upper half alone does not run a transfer")
    func dmaAddressUpperHalfAlone() throws {
        let harness = Harness()
        let contents = sampleBytes(4)
        harness.addFile("etc/acpi/rsdp", contents)
        let selector = try #require(harness.findFile("etc/acpi/rsdp")).selector

        let gpa = harness.stageDMA(
            control: DMAControl.read | DMAControl.selector(selector),
            length: 4,
            address: Harness.buffer
        )
        harness.fwcfg.write(
            offset: Reg.dmaAddressUpper,
            size: 4,
            value: UInt64(UInt32(truncatingIfNeeded: gpa >> 32).byteSwapped)
        )

        #expect(harness.memory.read32(gpa)?.byteSwapped == DMAControl.read | DMAControl.selector(selector))
        #expect(harness.bytes(at: Harness.buffer, count: 4) == [0, 0, 0, 0])
    }

    @Test("A split upper and lower write runs the transfer on the lower store")
    func dmaAddressSplitWrite() throws {
        let harness = Harness()
        let contents = sampleBytes(18, seed: 0x33)
        harness.addFile("etc/acpi/rsdp", contents)
        let selector = try #require(harness.findFile("etc/acpi/rsdp")).selector

        let control = harness.runDMASplit(
            control: DMAControl.select | DMAControl.read | DMAControl.selector(selector),
            length: UInt32(contents.count),
            address: Harness.buffer
        )

        #expect(control == 0)
        #expect(harness.bytes(at: Harness.buffer, count: contents.count) == contents)
    }

    // MARK: - DMA write

    @Test("A DMA write replaces the contents of a writable file and reports them")
    func dmaWriteToWritableFile() throws {
        let harness = Harness()
        let payload = sampleBytes(28, seed: 0x60)
        harness.addWritableFile("etc/ramfb", [UInt8](repeating: 0, count: 28))
        harness.put(payload, at: Harness.buffer)

        let selector = try #require(harness.findFile("etc/ramfb")).selector
        let control = harness.runDMA(
            control: DMAControl.select | DMAControl.write | DMAControl.selector(selector),
            length: 28,
            address: Harness.buffer
        )

        #expect(control == 0)
        #expect(harness.fwcfg.fileContents("etc/ramfb") == payload)
        #expect(harness.writes.contents == [payload])
    }

    @Test("A DMA write past the end of an item is truncated")
    func dmaWriteIsTruncated() throws {
        let harness = Harness()
        let payload = sampleBytes(12, seed: 0x60)
        harness.addWritableFile("etc/ramfb", [UInt8](repeating: 0, count: 8))
        harness.put(payload, at: Harness.buffer)

        let selector = try #require(harness.findFile("etc/ramfb")).selector
        let control = harness.runDMA(
            control: DMAControl.select | DMAControl.write | DMAControl.selector(selector),
            length: 12,
            address: Harness.buffer
        )

        #expect(control == 0)
        #expect(harness.fwcfg.fileContents("etc/ramfb") == Array(payload[0..<8]))
        #expect(harness.writes.contents == [Array(payload[0..<8])])
    }

    @Test("A DMA write that starts at the end of an item fails")
    func dmaWriteAtEndFails() throws {
        let harness = Harness()
        harness.addWritableFile("etc/ramfb", sampleBytes(8, seed: 0x70))
        harness.put([0xAA], at: Harness.buffer)

        let selector = try #require(harness.findFile("etc/ramfb")).selector
        // Move the item offset to the very end without changing anything.
        let skipped = harness.runDMA(
            control: DMAControl.select | DMAControl.skip | DMAControl.selector(selector),
            length: 8,
            address: 0
        )
        #expect(skipped == 0)

        let control = harness.runDMA(
            control: DMAControl.write,
            length: 1,
            address: Harness.buffer
        )

        #expect(control & DMAControl.error != 0)
        #expect(harness.fwcfg.fileContents("etc/ramfb") == sampleBytes(8, seed: 0x70))
    }

    @Test("A DMA write to a read only file reports an error and changes nothing")
    func dmaWriteToReadOnlyFile() throws {
        let harness = Harness()
        let original = sampleBytes(36, seed: 0x01)
        harness.addFile("etc/acpi/rsdp", original)
        harness.put(sampleBytes(36, seed: 0x90), at: Harness.buffer)

        let selector = try #require(harness.findFile("etc/acpi/rsdp")).selector
        let control = harness.runDMA(
            control: DMAControl.select | DMAControl.write | DMAControl.selector(selector),
            length: 36,
            address: Harness.buffer
        )

        #expect(control & DMAControl.error != 0)
        #expect(harness.fwcfg.fileContents("etc/acpi/rsdp") == original)
        #expect(harness.writes.count == 0)
    }

    @Test("A DMA write to a missing item reports an error")
    func dmaWriteToMissingItem() {
        let harness = Harness()
        harness.addFile("etc/acpi/rsdp", sampleBytes(4))
        harness.put([0xAA, 0xBB, 0xCC, 0xDD], at: Harness.buffer)

        let control = harness.runDMA(
            control: DMAControl.select | DMAControl.write | DMAControl.selector(0x00FF),
            length: 4,
            address: Harness.buffer
        )

        #expect(control & DMAControl.error != 0)
    }

    // Missing items are not an error on the read and skip paths: edk2 asks for
    // items such as FW_CFG_SETUP_SIZE (0x17) that this machine does not have,
    // and treats FWCfgDmaAccess.Error as fatal (CpuDeadLoop). QEMU answers such
    // a read with zeros and reports success, so the model does the same.

    @Test("A DMA read of a selector with no item fills zeros and reports success")
    func dmaReadFromUnknownSelector() {
        let harness = Harness()
        harness.addFile("etc/acpi/rsdp", sampleBytes(4))
        harness.put([UInt8](repeating: 0xAA, count: 8), at: Harness.buffer)

        let control = harness.runDMA(
            control: DMAControl.select | DMAControl.read | DMAControl.selector(0x0017),
            length: 8,
            address: Harness.buffer
        )

        #expect(control == 0)
        #expect(harness.bytes(at: Harness.buffer, count: 8) == [0, 0, 0, 0, 0, 0, 0, 0])
    }

    @Test("A DMA read of a data register selector that has no item also fills zeros")
    func dmaReadFromUnknownDataSelector() {
        let harness = Harness()
        harness.put([UInt8](repeating: 0xAA, count: 4), at: Harness.buffer)

        let control = harness.runDMA(
            control: DMAControl.select | DMAControl.read | DMAControl.selector(0x0002),
            length: 4,
            address: Harness.buffer
        )

        #expect(control == 0)
        #expect(harness.bytes(at: Harness.buffer, count: 4) == [0, 0, 0, 0])
    }

    @Test("A DMA skip of a selector with no item reports success")
    func dmaSkipFromUnknownSelector() {
        let harness = Harness()

        let control = harness.runDMA(
            control: DMAControl.select | DMAControl.skip | DMAControl.selector(0x0017),
            length: 0x1000,
            address: 0
        )

        #expect(control == 0)
    }

    @Test("A DMA read of a missing item still fails when the target is outside guest RAM")
    func dmaReadMissingItemOutsideGuestRAM() {
        let harness = Harness()

        let control = harness.runDMA(
            control: DMAControl.select | DMAControl.read | DMAControl.selector(0x0017),
            length: 4,
            address: Harness.ramBase + UInt64(Harness.ramSize)
        )

        #expect(control & DMAControl.error != 0)
    }

    @Test("A DMA write into a target outside guest RAM reports an error")
    func dmaWriteOutsideGuestRAM() {
        let harness = Harness()
        harness.addWritableFile("etc/ramfb", [UInt8](repeating: 0, count: 8))

        let selector = Item.firstFile
        let control = harness.runDMA(
            control: DMAControl.select | DMAControl.write | DMAControl.selector(selector),
            length: 8,
            address: Harness.ramBase + UInt64(Harness.ramSize)
        )

        #expect(control & DMAControl.error != 0)
        #expect(harness.fwcfg.fileContents("etc/ramfb") == [UInt8](repeating: 0, count: 8))
        #expect(harness.writes.count == 0)
    }

    @Test("A DMA read with a target outside guest RAM reports an error")
    func dmaReadOutsideGuestRAM() throws {
        let harness = Harness()
        let contents = sampleBytes(4)
        harness.addFile("etc/acpi/rsdp", contents)
        let selector = try #require(harness.findFile("etc/acpi/rsdp")).selector

        let control = harness.runDMA(
            control: DMAControl.select | DMAControl.read | DMAControl.selector(selector),
            length: 4,
            address: Harness.ramBase + UInt64(Harness.ramSize) - 2
        )

        #expect(control & DMAControl.error != 0)
    }

    @Test("A DMA write continues at the offset a previous transfer left")
    func dmaWriteContinuesAtOffset() throws {
        let harness = Harness()
        harness.addWritableFile("etc/ramfb", [UInt8](repeating: 0, count: 8))
        harness.put([0x11, 0x22], at: Harness.buffer)

        let selector = try #require(harness.findFile("etc/ramfb")).selector
        _ = harness.runDMA(
            control: DMAControl.select | DMAControl.write | DMAControl.selector(selector),
            length: 2,
            address: Harness.buffer
        )
        let control = harness.runDMA(control: DMAControl.write, length: 2, address: Harness.buffer)

        #expect(control == 0)
        #expect(harness.fwcfg.fileContents("etc/ramfb") == [0x11, 0x22, 0x11, 0x22, 0, 0, 0, 0])
        #expect(harness.writes.count == 2)
    }

    // MARK: - Select + read of the built in items

    @Test("A DMA read of the signature through SELECT returns QEMU")
    func dmaReadSignature() {
        let harness = Harness()

        let control = harness.runDMA(
            control: DMAControl.select | DMAControl.read | DMAControl.selector(Item.signature),
            length: 4,
            address: Harness.buffer
        )

        #expect(control == 0)
        #expect(harness.bytes(at: Harness.buffer, count: 4) == Array("QEMU".utf8))
    }

    // MARK: - Warm reset (V4e)

    @Test("Reset selects the signature and rewinds the data register")
    func resetSelectsSignature() throws {
        let harness = Harness()
        let contents = sampleBytes(16, seed: 0x20)
        harness.addFile("etc/table-loader", contents)
        let selector = try #require(harness.findFile("etc/table-loader")).selector

        // Leave the data register part way through the file.
        harness.select(selector)
        _ = harness.readData(size: 4)
        _ = harness.readData(size: 4)

        harness.fwcfg.reset()

        // The signature is selected from the beginning again.
        #expect(harness.readData(size: 4) == 0x554D_4551)
        #expect(harness.fwcfg.read(offset: Reg.data, size: 1) == 0)
    }

    @Test("Reset discards a stale upper half of the DMA address")
    func resetClearsDMAAddressUpper() {
        let harness = Harness()
        harness.put([UInt8](repeating: 0xA5, count: 4), at: Harness.buffer)

        let gpa = harness.stageDMA(
            control: DMAControl.select | DMAControl.read | DMAControl.selector(Item.signature),
            length: 4,
            address: Harness.buffer
        )
        // Only the upper half arrives, so nothing runs and it is kept.
        harness.fwcfg.write(
            offset: Reg.dmaAddressUpper,
            size: 4,
            value: UInt64(UInt32(0x0000_0001).byteSwapped)
        )

        harness.fwcfg.reset()

        // Now the lower half alone must run the transfer, which only works when
        // the stale upper half is gone: a 32 bit address outside RAM would fail.
        harness.fwcfg.write(
            offset: Reg.dmaAddressLower,
            size: 4,
            value: UInt64(UInt32(truncatingIfNeeded: gpa).byteSwapped)
        )

        #expect(harness.memory.read32(gpa)?.byteSwapped == 0)
        #expect(harness.bytes(at: Harness.buffer, count: 4) == Array("QEMU".utf8))
    }

    @Test("Reset keeps the registered files and their contents")
    func resetKeepsFiles() throws {
        let harness = Harness()
        let rsdp = sampleBytes(36, seed: 0x01)
        let ramfb = sampleBytes(28, seed: 0x60)
        harness.addFile("etc/acpi/rsdp", rsdp)
        harness.addWritableFile("etc/ramfb", ramfb)

        harness.fwcfg.reset()

        #expect(harness.fwcfg.fileContents("etc/acpi/rsdp") == rsdp)
        #expect(harness.fwcfg.fileContents("etc/ramfb") == ramfb)
        #expect(
            harness.readDirectory().map(\.name) == ["etc/acpi/rsdp", "etc/ramfb"]
        )
        let selector = try #require(harness.findFile("etc/acpi/rsdp")).selector
        #expect(harness.readItem(selector: selector, length: rsdp.count) == rsdp)
    }

    @Test("Reset is idempotent")
    func resetIsIdempotent() {
        let harness = Harness()
        harness.addFile("etc/acpi/rsdp", sampleBytes(4))

        harness.fwcfg.reset()
        harness.fwcfg.reset()

        #expect(harness.readData(size: 4) == 0x554D_4551)
    }

    // MARK: - Clearing a writable file

    @Test("Clearing a writable file zeroes its contents without changing its length")
    func clearWritableFile() {
        let harness = Harness()
        harness.addWritableFile("etc/ramfb", sampleBytes(28, seed: 0x60))

        #expect(harness.fwcfg.clearFile("etc/ramfb"))

        #expect(harness.fwcfg.fileContents("etc/ramfb") == [UInt8](repeating: 0, count: 28))
        #expect(harness.findFile("etc/ramfb")?.size == 28)
        // Clearing is not a DMA write, so the file's `onWrite` is not called.
        #expect(harness.writes.count == 0)
    }

    @Test("Clearing a read only or unknown file reports no change")
    func clearFileRejectsReadOnlyAndUnknown() {
        let harness = Harness()
        let original = sampleBytes(36, seed: 0x01)
        harness.addFile("etc/acpi/rsdp", original)

        #expect(!harness.fwcfg.clearFile("etc/acpi/rsdp"))
        #expect(!harness.fwcfg.clearFile("etc/does-not-exist"))
        #expect(harness.fwcfg.fileContents("etc/acpi/rsdp") == original)
    }

    @Test("A cleared file can be written again from the start")
    func clearedFileCanBeRewritten() throws {
        let harness = Harness()
        harness.addWritableFile("etc/ramfb", sampleBytes(28, seed: 0x60))
        #expect(harness.fwcfg.clearFile("etc/ramfb"))

        let payload = sampleBytes(28, seed: 0x90)
        harness.put(payload, at: Harness.buffer)
        let selector = try #require(harness.findFile("etc/ramfb")).selector
        let control = harness.runDMA(
            control: DMAControl.select | DMAControl.write | DMAControl.selector(selector),
            length: 28,
            address: Harness.buffer
        )

        #expect(control == 0)
        #expect(harness.fwcfg.fileContents("etc/ramfb") == payload)
    }

    // MARK: - Numbered items (setItem)

    @Test("A numbered item is read back through the data register byte by byte")
    func setItemReadByByte() {
        let harness = Harness()
        harness.setItem(0x000E, [0x01, 0x00])

        #expect(harness.readItem(selector: 0x000E, length: 2, width: 1) == [0x01, 0x00])
    }

    @Test("A numbered item is read back little endian through a word access")
    func setItemReadByWord() {
        let harness = Harness()
        harness.setItem(0x000E, [0x01, 0x00])

        harness.select(0x000E)
        #expect(harness.readData(size: 2) == 0x0001)
    }

    @Test("A numbered item is read by DMA SELECT and READ")
    func setItemDMARead() {
        let harness = Harness()
        harness.setItem(0x000E, [0x01, 0x00])

        let control = harness.runDMA(
            control: DMAControl.select | DMAControl.read | DMAControl.selector(0x000E),
            length: 2,
            address: Harness.buffer
        )

        #expect(control == 0)
        #expect(harness.bytes(at: Harness.buffer, count: 2) == [0x01, 0x00])
    }

    @Test("A selector that was never set still returns nothing")
    func unsetSelectorReturnsNothing() {
        let harness = Harness()
        harness.setItem(0x0010, [0xAA])

        // Selecting 0x000E without setting it reads zeros, as before.
        harness.select(0x000E)
        #expect(harness.readData(size: 2) == 0)
    }

    @Test("setItem accepts selectors in 0x0002...0x0018 and rejects the rest")
    func setItemBounds() {
        let harness = Harness()

        #expect(harness.setItem(0x0002, [0xAA]))
        #expect(harness.setItem(0x000E, [0x01, 0x00]))
        #expect(harness.setItem(0x0018, [0xBB]))

        // The devices own signature, feature and directory selectors cannot be
        // overwritten, nor can any selector outside 0x0002...0x0018.
        #expect(!harness.setItem(0x0000, [0xAA]))
        #expect(!harness.setItem(0x0001, [0xAA]))
        #expect(!harness.setItem(0x0019, [0xAA]))
        #expect(!harness.setItem(0x0020, [0xAA]))
    }

    @Test("Reset keeps numbered items readable")
    func resetKeepsNumberedItems() {
        let harness = Harness()
        harness.setItem(BootMenuWait.menuSelector, BootMenuWait.menuEnabledContents)

        harness.fwcfg.reset()

        #expect(harness.readItem(selector: BootMenuWait.menuSelector, length: 2)
            == BootMenuWait.menuEnabledContents)
    }

    @Test("A numbered item is read only: a DMA write reports an error")
    func numberedItemIsReadOnly() {
        let harness = Harness()
        harness.setItem(BootMenuWait.menuSelector, BootMenuWait.menuEnabledContents)
        harness.put([0xAA, 0xBB], at: Harness.buffer)

        let control = harness.runDMA(
            control: DMAControl.select | DMAControl.write | DMAControl.selector(BootMenuWait.menuSelector),
            length: 2,
            address: Harness.buffer
        )

        #expect(control & DMAControl.error != 0)
        #expect(harness.readItem(selector: BootMenuWait.menuSelector, length: 2)
            == BootMenuWait.menuEnabledContents)
        #expect(harness.writes.count == 0)
    }

    @Test("The boot menu wait file serves the timeout and sits in the directory")
    func bootMenuWaitFileServesTimeout() throws {
        let harness = Harness()
        harness.setItem(0x000E, [0x01, 0x00])
        // 5000 ms, little endian.
        harness.addFile(bootMenuWaitFile, [0x88, 0x13])
        harness.addFile("etc/acpi/rsdp", sampleBytes(4))

        let entry = try #require(harness.findFile(bootMenuWaitFile))
        #expect(entry.size == 2)
        #expect(harness.readItem(selector: entry.selector, length: 2) == [0x88, 0x13])

        // The menu enable flag on 0x000e and the timeout agree through DMA.
        let enableControl = harness.runDMA(
            control: DMAControl.select | DMAControl.read | DMAControl.selector(0x000E),
            length: 2,
            address: Harness.buffer
        )
        #expect(enableControl == 0)
        #expect(harness.bytes(at: Harness.buffer, count: 2) == [0x01, 0x00])

        let waitControl = harness.runDMA(
            control: DMAControl.select | DMAControl.read | DMAControl.selector(entry.selector),
            length: 2,
            address: Harness.buffer
        )
        #expect(waitControl == 0)
        #expect(harness.bytes(at: Harness.buffer, count: 2) == [0x88, 0x13])
    }
}
