import Foundation
import Testing

@testable import SecantCore
@testable import SecantMachine

/// Records the hv_vm_map and hv_vm_unmap calls a `GuestBlobMapper` makes. Thread safe.
private final class HVCallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var mapped: [(pointer: UnsafeMutableRawPointer, ipa: UInt64, size: UInt64)] = []
    private var unmapped: [(ipa: UInt64, size: UInt64)] = []
    private var logged: [String] = []
    /// What `map` returns (0 on success).
    var mapResult: Int32 = 0

    func map(_ pointer: UnsafeMutableRawPointer, _ ipa: UInt64, _ size: UInt64) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        mapped.append((pointer, ipa, size))
        return mapResult
    }

    func unmap(_ ipa: UInt64, _ size: UInt64) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        unmapped.append((ipa, size))
        return 0
    }

    func log(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        logged.append(line)
    }

    var mapCount: Int { lock.lock(); defer { lock.unlock() }; return mapped.count }
    var unmapCount: Int { lock.lock(); defer { lock.unlock() }; return unmapped.count }
    var mappedCalls: [(pointer: UnsafeMutableRawPointer, ipa: UInt64, size: UInt64)] {
        lock.lock(); defer { lock.unlock() }; return mapped
    }
    var unmappedCalls: [(ipa: UInt64, size: UInt64)] {
        lock.lock(); defer { lock.unlock() }; return unmapped
    }
    var logLines: [String] { lock.lock(); defer { lock.unlock() }; return logged }
}

/// The host visible base, which a test moves.
private final class BaseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64?

    init(_ value: UInt64?) { self.value = value }

    func set(_ new: UInt64?) {
        lock.lock()
        value = new
        lock.unlock()
    }

    func get() -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

@Suite("GuestBlobMapper")
struct GuestBlobMapperTests {
    private static let granule = BlobMapGranule.sixteenKiB
    private static let base: UInt64 = 0x80_0000_0000

    /// A buffer aligned to the granule, freed by the caller.
    private func alignedBuffer(_ size: Int) -> UnsafeMutableRawPointer {
        UnsafeMutableRawPointer.allocate(byteCount: size, alignment: Int(Self.granule))
    }

    private func makeMapper(base: BaseBox, recorder: HVCallRecorder,
                            granule: UInt64 = BlobMapGranule.sixteenKiB) -> GuestBlobMapper {
        GuestBlobMapper(
            hostVisibleBase: { base.get() },
            map: { pointer, ipa, size in recorder.map(pointer, ipa, size) },
            unmap: { ipa, size in recorder.unmap(ipa, size) },
            log: { recorder.log($0) },
            granule: granule)
    }

    @Test("With a 4 KiB granule the blob at 0x1_0020_1000 is mapped with its 4 KiB-rounded size")
    func fourKiBGranuleMapsUnalignedOffset() {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 0x20_2000, alignment: 4096)
        defer { buffer.deallocate() }
        let recorder = HVCallRecorder()
        let mapper = makeMapper(base: BaseBox(Self.base), recorder: recorder, granule: BlobMapGranule.fourKiB)

        mapper.blobMapped(offset: 0x1_0020_1000,
                          mapping: GPUBlobMapping(pointer: buffer, size: 0x201000, mapInfo: 1))

        #expect(recorder.mappedCalls.count == 1)
        #expect(recorder.mappedCalls.first?.ipa == Self.base + 0x1_0020_1000)
        #expect(recorder.mappedCalls.first?.size == 0x201000)
        #expect(mapper.installedCount == 1)
    }

    @Test("With a 4 KiB granule a size that is not a multiple of 4 KiB is rounded down, not up")
    func fourKiBGranuleRoundsSizeDown() {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 0x2000, alignment: 4096)
        defer { buffer.deallocate() }
        let recorder = HVCallRecorder()
        let mapper = makeMapper(base: BaseBox(Self.base), recorder: recorder, granule: BlobMapGranule.fourKiB)

        mapper.blobMapped(offset: 0x1000, mapping: GPUBlobMapping(pointer: buffer, size: 0x1800, mapInfo: 1))

        #expect(recorder.mappedCalls.first?.size == 0x1000)
    }

    @Test("With a 16 KiB granule the blob at 0x1_0020_1000 is refused with no hv call")
    func sixteenKiBGranuleRefusesUnalignedOffset() {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 0x20_2000, alignment: 16384)
        defer { buffer.deallocate() }
        let recorder = HVCallRecorder()
        let mapper = makeMapper(base: BaseBox(Self.base), recorder: recorder, granule: BlobMapGranule.sixteenKiB)

        mapper.blobMapped(offset: 0x1_0020_1000,
                          mapping: GPUBlobMapping(pointer: buffer, size: 0x201000, mapInfo: 1))

        #expect(recorder.mapCount == 0)
        #expect(mapper.installedCount == 0)
    }

    @Test("A mapping is mapped at the base plus the offset, with the renderer's size")
    func mapsAtBaseAndOffset() {
        let buffer = alignedBuffer(0x1_0000)
        defer { buffer.deallocate() }
        let recorder = HVCallRecorder()
        let mapper = makeMapper(base: BaseBox(Self.base), recorder: recorder)

        mapper.blobMapped(offset: 0x10000, mapping: GPUBlobMapping(pointer: buffer, size: 0x1_0000, mapInfo: 1))

        #expect(recorder.mappedCalls.count == 1)
        #expect(recorder.mappedCalls.first?.ipa == Self.base + 0x10000)
        #expect(recorder.mappedCalls.first?.size == 0x1_0000)
        #expect(recorder.mappedCalls.first?.pointer == buffer)
        #expect(mapper.installedCount == 1)
    }

    @Test("A size that is not a multiple of the granule maps the whole granules only")
    func sizeRoundedDown() {
        let buffer = alignedBuffer(0x2_0000)
        defer { buffer.deallocate() }
        let recorder = HVCallRecorder()
        let mapper = makeMapper(base: BaseBox(Self.base), recorder: recorder)

        mapper.blobMapped(offset: 0x10000, mapping: GPUBlobMapping(pointer: buffer, size: 0x1_3000, mapInfo: 1))

        #expect(recorder.mappedCalls.first?.size == 0x1_0000)
    }

    @Test("A pointer that is not granule aligned is refused and logged, with no hv call")
    func unalignedPointerRefused() {
        let buffer = alignedBuffer(0x2_0000)
        defer { buffer.deallocate() }
        let recorder = HVCallRecorder()
        let mapper = makeMapper(base: BaseBox(Self.base), recorder: recorder)

        mapper.blobMapped(offset: 0x10000,
                          mapping: GPUBlobMapping(pointer: buffer + 0x1000, size: 0x1_0000, mapInfo: 1))

        #expect(recorder.mapCount == 0)
        #expect(mapper.installedCount == 0)
        #expect(recorder.logLines.count == 1)
    }

    @Test("An offset that is not granule aligned is refused with no hv call")
    func unalignedOffsetRefused() {
        let buffer = alignedBuffer(0x1_0000)
        defer { buffer.deallocate() }
        let recorder = HVCallRecorder()
        let mapper = makeMapper(base: BaseBox(Self.base), recorder: recorder)

        mapper.blobMapped(offset: 0x1000, mapping: GPUBlobMapping(pointer: buffer, size: 0x1_0000, mapInfo: 1))

        #expect(recorder.mapCount == 0)
        #expect(mapper.installedCount == 0)
    }

    @Test("Without a base nothing is mapped, and the mapping is installed when the base arrives")
    func waitsForBase() {
        let buffer = alignedBuffer(0x1_0000)
        defer { buffer.deallocate() }
        let recorder = HVCallRecorder()
        let base = BaseBox(nil)
        let mapper = makeMapper(base: base, recorder: recorder)
        let mapping = GPUBlobMapping(pointer: buffer, size: 0x1_0000, mapInfo: 1)

        mapper.blobMapped(offset: 0x10000, mapping: mapping)
        #expect(recorder.mapCount == 0)

        base.set(Self.base)
        mapper.blobMapped(offset: 0x10000, mapping: mapping)
        #expect(recorder.mappedCalls.first?.ipa == Self.base + 0x10000)
        #expect(mapper.installedCount == 1)
    }

    @Test("An unmap uses the address the mapping was installed at, even after the base moved")
    func unmapUsesInstalledAddress() {
        let buffer = alignedBuffer(0x1_0000)
        defer { buffer.deallocate() }
        let recorder = HVCallRecorder()
        let base = BaseBox(Self.base)
        let mapper = makeMapper(base: base, recorder: recorder)

        mapper.blobMapped(offset: 0x10000, mapping: GPUBlobMapping(pointer: buffer, size: 0x1_0000, mapInfo: 1))
        base.set(0x90_0000_0000)
        mapper.blobMapped(offset: 0x10000, mapping: nil)

        #expect(recorder.unmappedCalls.count == 1)
        #expect(recorder.unmappedCalls.first?.ipa == Self.base + 0x10000)
        #expect(recorder.unmappedCalls.first?.size == 0x1_0000)
        #expect(mapper.installedCount == 0)
    }

    @Test("A failed hv_vm_map is logged and leaves nothing installed")
    func failedMapNotRecorded() {
        let buffer = alignedBuffer(0x1_0000)
        defer { buffer.deallocate() }
        let recorder = HVCallRecorder()
        recorder.mapResult = -1
        let mapper = makeMapper(base: BaseBox(Self.base), recorder: recorder)

        mapper.blobMapped(offset: 0x10000, mapping: GPUBlobMapping(pointer: buffer, size: 0x1_0000, mapInfo: 1))

        #expect(recorder.mapCount == 1)
        #expect(recorder.logLines.count == 1)
        #expect(mapper.installedCount == 0)
    }

    @Test("Concurrent map and unmap leave every mapping balanced and the table empty")
    func concurrentMapsStayConsistent() {
        let buffer = alignedBuffer(0x1_0000)
        defer { buffer.deallocate() }
        let recorder = HVCallRecorder()
        let mapper = makeMapper(base: BaseBox(Self.base), recorder: recorder)
        let mapping = GPUBlobMapping(pointer: buffer, size: 0x1_0000, mapInfo: 1)

        // Each worker owns its offsets, so every map is followed by its own unmap.
        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for round in 0..<200 {
                let offset = UInt64(worker) << 24 | UInt64(round % 4) << 16
                mapper.blobMapped(offset: offset, mapping: mapping)
                mapper.blobMapped(offset: offset, mapping: nil)
            }
        }

        #expect(recorder.mapCount == 1600)
        #expect(recorder.unmapCount == 1600)
        #expect(mapper.installedCount == 0)
    }
}
