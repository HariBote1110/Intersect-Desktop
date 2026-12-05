#if !DEBUG
import Foundation
import Testing

@testable import SecantCore

/// Release-mode benchmarks for SecantCore game-performance hot paths (Phase 0 baseline).
/// Run with: `swift test -c release --filter GamePerfCoreBenchmark`
@Suite("GamePerfCoreBenchmark", .serialized)
struct GamePerfCoreBenchmark {

    // MARK: - Helpers

    private static func report(_ label: String, nanos: [UInt64], extra: String = "") {
        guard !nanos.isEmpty else { return }
        let sorted = nanos.sorted()
        let p50 = Double(sorted[sorted.count / 2]) / 1_000.0
        let p95 = Double(sorted[(sorted.count * 95) / 100]) / 1_000.0
        let p99 = Double(sorted[(sorted.count * 99) / 100]) / 1_000.0
        let maxUs = Double(sorted.last ?? 0) / 1_000.0
        let sumMs = Double(sorted.reduce(0, +)) / 1_000_000.0
        let suffix = extra.isEmpty ? "" : " (\(extra))"
        print(String(format: "[perf] %-42@ p50=%7.2f us  p95=%7.2f us  p99=%7.2f us  max=%8.2f us  total=%7.2f ms%@",
                     label as NSString, p50, p95, p99, maxUs, sumMs, suffix as NSString))
    }

    private final class LargeRAM {
        static let base: UInt64 = 0x4000_0000
        let size: Int
        let pointer: UnsafeMutableRawPointer
        let memory: GuestMemory

        init(size: Int) {
            self.size = size
            pointer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
            pointer.initializeMemory(as: UInt8.self, repeating: 0, count: size)
            memory = GuestMemory(base: Self.base, pointer: pointer, size: size)
        }

        deinit { pointer.deallocate() }

        func address(_ offset: Int) -> UInt64 { Self.base + UInt64(offset) }

        func write(_ bytes: [UInt8], at offset: Int) {
            guard !bytes.isEmpty else { return }
            bytes.withUnsafeBytes { source in
                pointer.advanced(by: offset).copyMemory(from: source.baseAddress!, byteCount: bytes.count)
            }
        }

        func read(at offset: Int, count: Int) -> [UInt8] {
            Array(UnsafeRawBufferPointer(start: UnsafeRawPointer(pointer.advanced(by: offset)), count: count))
        }
    }

    private final class SimpleQueue {
        static let size: UInt16 = 64
        let ram: LargeRAM
        let descriptorOffset: Int
        let availableOffset: Int
        let usedOffset: Int
        let queue: VirtQueue
        private var nextDescriptor: UInt16 = 0
        private var availableIndex: UInt16 = 0

        init(ram: LargeRAM, descriptorOffset: Int, availableOffset: Int, usedOffset: Int) {
            self.ram = ram
            self.descriptorOffset = descriptorOffset
            self.availableOffset = availableOffset
            self.usedOffset = usedOffset
            self.queue = VirtQueue(
                memory: ram.memory,
                size: Self.size,
                descriptorTable: ram.address(descriptorOffset),
                availableRing: ram.address(availableOffset),
                usedRing: ram.address(usedOffset)
            )
        }

        func submit(_ buffers: [VirtQueueBuffer]) {
            let head = nextDescriptor
            for (index, buffer) in buffers.enumerated() {
                let descriptorIndex = (head &+ UInt16(index)) % Self.size
                let nextIndex = (descriptorIndex &+ 1) % Self.size
                let hasNext = index + 1 < buffers.count
                var flags: UInt16 = 0
                if hasNext { flags |= 1 }
                if buffer.deviceWritable { flags |= 2 }
                let offset = descriptorOffset + Int(descriptorIndex) * 16
                let base = ram.pointer.advanced(by: offset)
                base.storeBytes(of: buffer.address.littleEndian, toByteOffset: 0, as: UInt64.self)
                base.storeBytes(of: buffer.length.littleEndian, toByteOffset: 8, as: UInt32.self)
                base.storeBytes(of: flags.littleEndian, toByteOffset: 12, as: UInt16.self)
                base.storeBytes(of: (hasNext ? nextIndex : 0).littleEndian, toByteOffset: 14, as: UInt16.self)
            }
            nextDescriptor = (head &+ UInt16(buffers.count)) % Self.size
            let ringSlot = Int(availableIndex % Self.size)
            ram.pointer.advanced(by: availableOffset + 4 + ringSlot * 2)
                .storeBytes(of: head.littleEndian, as: UInt16.self)
            availableIndex &+= 1
            ram.pointer.advanced(by: availableOffset + 2)
                .storeBytes(of: availableIndex.littleEndian, as: UInt16.self)
        }
    }

    private final class BenchBackend: GPU3DBackend, @unchecked Sendable {
        private let lock = NSLock()
        var scanoutTextureCalls = 0
        var releaseTextureCalls = 0
        var submitCalls = 0
        private var textures: [UInt32: NSObject] = [:]

        var capsets: [GPUCapset] { [] }
        func capsetData(id: UInt32, version: UInt32) -> [UInt8]? { nil }
        func createContext(id: UInt32, capsetID: UInt32, name: String) -> Int32 { 0 }
        func destroyContext(id: UInt32) {}
        func attachResource(context: UInt32, resource: UInt32) {}
        func detachResource(context: UInt32, resource: UInt32) {}
        func createResource3D(_ arguments: GPUResourceCreate3D) -> Int32 { 0 }
        func createResource2D(resourceID: UInt32, format: UInt32, width: UInt32, height: UInt32) -> Int32 { 0 }
        func unrefResource(_ resourceID: UInt32) {}
        func attachBacking(resourceID: UInt32, iovecs: [GPUHostIOVec]) -> Int32 { 0 }
        func detachBacking(resourceID: UInt32) {}
        func transferToHost3D(_ arguments: GPUTransfer3D) -> Int32 { 0 }
        func transferFromHost3D(_ arguments: GPUTransfer3D) -> Int32 { 0 }

        func submit3D(context: UInt32, commands: UnsafeRawBufferPointer) -> Int32 {
            submitCalls &+= 1
            return 0
        }

        func createBlob(_ arguments: GPUBlobCreate, iovecs: [GPUHostIOVec]) -> Int32 { 0 }
        func mapBlob(resourceID: UInt32) -> GPUBlobMapping? { nil }
        func unmapBlob(resourceID: UInt32) -> Int32 { 0 }
        func createFence(context: UInt32?, ringIndex: UInt8, fenceID: UInt64) -> Int32 { 0 }
        func fenceDescriptor(context: UInt32?) -> Int32 { -1 }
        func poll() {}
        var fenceRetired: ((_ context: UInt32?, _ ringIndex: UInt8, _ fenceID: UInt64) -> Void)?
        func readPixels(resourceID: UInt32, width: UInt32, height: UInt32,
                        stride: Int, destination: UnsafeMutableRawPointer) -> Bool { false }

        func scanoutTexture(resourceID: UInt32, layout: GPUScanoutLayout?) -> AnyObject? {
            lock.lock()
            scanoutTextureCalls += 1
            let obj = NSObject()
            textures[resourceID] = obj
            lock.unlock()
            return obj
        }

        func releaseScanoutTexture(resourceID: UInt32) {
            lock.lock()
            releaseTextureCalls += 1
            textures.removeValue(forKey: resourceID)
            lock.unlock()
        }
    }

    private static func w32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
    private static func w64(_ v: UInt64) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
    private static func hdr(_ type: UInt32, ctx: UInt32 = 0) -> [UInt8] {
        w32(type) + w32(0) + w64(0) + w32(ctx) + [0, 0, 0, 0]
    }
    private static func blobCreate(id: UInt32, size: UInt64) -> [UInt8] {
        hdr(0x010c, ctx: 1) + w32(id) + w32(2) + w32(0) + w32(0) + w64(0) + w64(size)
    }
    private static func setScanoutBlob(id: UInt32, width: UInt32 = 1920, height: UInt32 = 1080) -> [UInt8] {
        let stride = width * 4
        return hdr(0x010d) + w32(0) + w32(0) + w32(width) + w32(height)
            + w32(0) + w32(id) + w32(width) + w32(height)
            + w32(1) + w32(0) + w32(stride) + [UInt8](repeating: 0, count: 12)
            + w32(0) + [UInt8](repeating: 0, count: 12)
    }
    private static func submit3D(ctx: UInt32, payloadBytes: Int) -> [UInt8] {
        hdr(0x0207, ctx: ctx) + w32(UInt32(payloadBytes)) + w32(0)
            + [UInt8](repeating: 0xAA, count: payloadBytes)
    }

    // MARK: - Benchmarks

    @Test("SET_SCANOUT_BLOB: same resource and 3-buffer swapchain")
    func setScanoutBlobSwapchain() throws {
        let ram = GPURAM()
        let queue = GPUQueue(ram: ram, descriptorOffset: 0x1000, availableOffset: 0x2000, usedOffset: 0x3000)
        let backend = BenchBackend()
        let gpu = try VirtioGPU(
            width: 1920, height: 1080, memory: ram.memory,
            threeD: GPU3DConfiguration(capsets: GPU3DConfiguration.neptuneOnly.capsets, backend: backend)
        )
        defer { gpu.stop() }

        let reqOffset = 0x1_0000
        let respOffset = 0x2_0000

        func runCmd(_ bytes: [UInt8]) {
            ram.write(bytes, at: reqOffset)
            queue.submit([
                VirtQueueBuffer(address: ram.address(reqOffset), length: UInt32(bytes.count), deviceWritable: false),
                VirtQueueBuffer(address: ram.address(respOffset), length: 24, deviceWritable: true),
            ])
            _ = gpu.processQueue(index: 0, queue: queue.queue)
            gpu.drainGPUThread()
        }

        for id: UInt32 in [10, 11, 12] {
            runCmd(Self.blobCreate(id: id, size: 1920 * 1080 * 4))
        }

        // Case 1: Same resource repeated 500 times
        backend.scanoutTextureCalls = 0
        backend.releaseTextureCalls = 0
        let sameCmd = Self.setScanoutBlob(id: 10)
        var sameSamples: [UInt64] = []
        sameSamples.reserveCapacity(500)
        for _ in 0..<500 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            runCmd(sameCmd)
            sameSamples.append(DispatchTime.now().uptimeNanoseconds &- t0)
        }
        Self.report("SET_SCANOUT_BLOB same-res x500", nanos: sameSamples,
                    extra: "scanoutTexture=\(backend.scanoutTextureCalls) release=\(backend.releaseTextureCalls)")

        // Case 2: 3-buffer swapchain (10 -> 11 -> 12 -> 10 ...) 600 times
        backend.scanoutTextureCalls = 0
        backend.releaseTextureCalls = 0
        let swapCmds = [Self.setScanoutBlob(id: 10), Self.setScanoutBlob(id: 11), Self.setScanoutBlob(id: 12)]
        var swapSamples: [UInt64] = []
        swapSamples.reserveCapacity(600)
        for i in 0..<600 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            runCmd(swapCmds[i % 3])
            swapSamples.append(DispatchTime.now().uptimeNanoseconds &- t0)
        }
        Self.report("SET_SCANOUT_BLOB 3-buf swapchain x600", nanos: swapSamples,
                    extra: "scanoutTexture=\(backend.scanoutTextureCalls) release=\(backend.releaseTextureCalls)")
        #expect(sameSamples.count == 500)
        #expect(swapSamples.count == 600)
    }

    @Test("SUBMIT_3D 4 KiB command buffer throughput (batched in controlq)")
    func submit3DBatchThroughput() throws {
        let ram = GPURAM()
        let queue = GPUQueue(ram: ram, descriptorOffset: 0x1000, availableOffset: 0x2000, usedOffset: 0x3000)
        let backend = BenchBackend()
        let gpu = try VirtioGPU(
            width: 1920, height: 1080, memory: ram.memory,
            threeD: GPU3DConfiguration(capsets: GPU3DConfiguration.neptuneOnly.capsets, backend: backend)
        )
        defer { gpu.stop() }

        let payload = Self.submit3D(ctx: 1, payloadBytes: 4096)
        let reqOffset = 0x1_0000
        let respOffset = 0x2_0000
        ram.write(payload, at: reqOffset)

        // Warm-up
        for _ in 0..<64 {
            queue.submit([
                VirtQueueBuffer(address: ram.address(reqOffset), length: UInt32(payload.count), deviceWritable: false),
                VirtQueueBuffer(address: ram.address(respOffset), length: 24, deviceWritable: true),
            ])
            _ = gpu.processQueue(index: 0, queue: queue.queue)
            gpu.drainGPUThread()
        }

        // Batch of 32 chains per drain (64 descriptors = full queue), 100 batches = 3200 submits.
        var batchSamples: [UInt64] = []
        batchSamples.reserveCapacity(100)
        let batchSize = 32
        for _ in 0..<100 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<batchSize {
                queue.submit([
                    VirtQueueBuffer(address: ram.address(reqOffset), length: UInt32(payload.count), deviceWritable: false),
                    VirtQueueBuffer(address: ram.address(respOffset), length: 24, deviceWritable: true),
                ])
            }
            _ = gpu.processQueue(index: 0, queue: queue.queue)
            gpu.drainGPUThread()
            batchSamples.append(DispatchTime.now().uptimeNanoseconds &- t0)
        }
        Self.report("SUBMIT_3D 4KiB x32 batch (x100)", nanos: batchSamples,
                    extra: "submits=\(backend.submitCalls)")
        #expect(backend.submitCalls >= 3200)
    }

    @Test("PCIHostBridge concurrent BAR MMIO lookup (4 threads x 100k)")
    func pciBarLookupContention() {
        final class DummyDevice: PCIDevice, @unchecked Sendable {
            let vendorID: UInt16 = 0x1AF4
            let deviceID: UInt16 = 0x1040
            let revisionID: UInt8 = 1
            let classCode: UInt32 = 0x03_80_00
            let subsystemVendorID: UInt16 = 0x1AF4
            let subsystemID: UInt16 = 0x1100
            let interruptPin: UInt8 = 1
            let bars: [PCIBar?] = [PCIBar(size: 0x8000), nil, nil, nil, nil, nil]
            let capabilities: [PCICapability] = []
            func connectInterrupt(_ setLevel: @escaping (Bool) -> Void) {}
            func barRead(bar: Int, offset: UInt64, size: Int) -> UInt64 { 0 }
            func barWrite(bar: Int, offset: UInt64, size: Int, value: UInt64) {}
        }

        let ecamBase: UInt64 = 0x3F00_0000
        let mmioBase: UInt64 = 0x1000_0000
        let bridge = PCIHostBridge(
            ecamBase: ecamBase, busCount: 1,
            mmioWindow: mmioBase..<(mmioBase + 0x2000_0000),
            spiForSlotPin: { _, _ in 3 }, raiseSPI: { _, _ in }
        )

        var barAddresses: [UInt64] = []
        for slot in [1, 2, 3, 4, 5, 6] {
            bridge.attach(DummyDevice(), slot: slot)
            let barAddr = mmioBase + UInt64(slot) * 0x1_0000
            let cfgBase = ecamBase + (UInt64(slot) << 15)
            _ = bridge.mmioWrite(address: cfgBase + 0x10, size: 4, value: barAddr)
            _ = bridge.mmioWrite(address: cfgBase + 0x04, size: 2, value: 0x02) // Memory Space Enable
            barAddresses.append(barAddr)
        }

        let threads = 4
        let iterationsPerThread = 100_000
        let targetAddr = barAddresses[3] + 0x3000 // Slot 4 (VirtIO-GPU position)
        let group = DispatchGroup()
        let t0 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<threads {
            group.enter()
            DispatchQueue.global(qos: .userInteractive).async {
                for _ in 0..<iterationsPerThread {
                    _ = bridge.mmioWrite(address: targetAddr, size: 2, value: 0)
                }
                group.leave()
            }
        }
        group.wait()
        let elapsed = DispatchTime.now().uptimeNanoseconds &- t0
        let totalOps = threads * iterationsPerThread
        let nsPerOp = Double(elapsed) / Double(totalOps)
        let mops = Double(totalOps) / (Double(elapsed) / 1_000_000_000.0) / 1_000_000.0
        print(String(format: "[perf] %-42@ %.1f ns/op  (%.2f Mops/s, total %.2f ms, 4 threads)",
                     "PCIHostBridge mmioWrite slot4" as NSString, nsPerOp, mops, Double(elapsed) / 1_000_000.0))
        #expect(elapsed > 0)
    }

    @Test("VirtioFS 1 MiB sequential read throughput")
    func virtioFSRead1MiB() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("secant-perf-fs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileURL = tmpDir.appendingPathComponent("asset.bin")
        let fileData = Data(repeating: 0x5A, count: 4 * 1024 * 1024)
        try fileData.write(to: fileURL)

        let ram = LargeRAM(size: 4 * 1024 * 1024)
        let queue = SimpleQueue(ram: ram, descriptorOffset: 0x1000, availableOffset: 0x2000, usedOffset: 0x3000)
        let fs = try VirtioFS(shareRoot: tmpDir.path, readOnly: true, memory: ram.memory)

        let reqOffset = 0x1_0000
        let respOffset = 0x10_0000

        func fuseCall(opcode: UInt32, nodeID: UInt64, body: [UInt8], respCap: Int) -> [UInt8] {
            let totalLen = UInt32(40 + body.count)
            var req: [UInt8] = []
            req.reserveCapacity(Int(totalLen))
            req += Self.w32(totalLen) + Self.w32(opcode) + Self.w64(1) + Self.w64(nodeID)
            req += Self.w32(0) + Self.w32(0) + Self.w32(0) + Self.w32(0) + body
            ram.write(req, at: reqOffset)
            queue.submit([
                VirtQueueBuffer(address: ram.address(reqOffset), length: totalLen, deviceWritable: false),
                VirtQueueBuffer(address: ram.address(respOffset), length: UInt32(respCap), deviceWritable: true),
            ])
            _ = fs.processQueue(index: 1, queue: queue.queue)
            return ram.read(at: respOffset, count: min(respCap, 64))
        }

        // INIT, LOOKUP, OPEN
        _ = fuseCall(opcode: 26, nodeID: 0, body: Self.w32(7) + Self.w32(31) + Self.w32(131072) + Self.w32(1 << 22), respCap: 128)
        let lookupResp = fuseCall(opcode: 1, nodeID: 1, body: Array("asset.bin".utf8) + [0], respCap: 256)
        let nodeID = (0..<8).reduce(UInt64(0)) { $0 | UInt64(lookupResp[16 + $1]) << (8 * UInt64($1)) }
        let openResp = fuseCall(opcode: 14, nodeID: nodeID, body: Self.w32(0) + Self.w32(0), respCap: 64)
        let fh = (0..<8).reduce(UInt64(0)) { $0 | UInt64(openResp[16 + $1]) << (8 * UInt64($1)) }

        let readSize: UInt32 = 1 << 20 // 1 MiB
        let readBody = Self.w64(fh) + Self.w64(0) + Self.w32(readSize) + Self.w32(0) + Self.w64(0) + Self.w32(0) + Self.w32(0)
        // Warm-up
        for _ in 0..<5 {
            _ = fuseCall(opcode: 15, nodeID: nodeID, body: readBody, respCap: 16 + Int(readSize))
        }

        var samples: [UInt64] = []
        samples.reserveCapacity(100)
        for i in 0..<100 {
            let offset = UInt64((i % 4) * Int(readSize))
            let body = Self.w64(fh) + Self.w64(offset) + Self.w32(readSize) + Self.w32(0) + Self.w64(0) + Self.w32(0) + Self.w32(0)
            let t0 = DispatchTime.now().uptimeNanoseconds
            _ = fuseCall(opcode: 15, nodeID: nodeID, body: body, respCap: 16 + Int(readSize))
            samples.append(DispatchTime.now().uptimeNanoseconds &- t0)
        }
        Self.report("VirtioFS FUSE_READ 1 MiB x100", nanos: samples)
        #expect(samples.count == 100)
    }

    @Test("NVMe 4 KiB read throughput (inline and 4-worker pool)")
    func nvme4KiBReadThroughput() throws {
        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("secant-perf-nvme-\(UUID().uuidString).img")
        let diskBytes = 4 * 1024 * 1024
        let diskData = Data(repeating: 0xA5, count: diskBytes)
        try diskData.write(to: tmpFile)
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let fd = open(tmpFile.path, O_RDONLY)
        #expect(fd >= 0)
        defer { if fd >= 0 { close(fd) } }

        let totalBlocks = diskBytes / 512
        let adminSQOffset = 0x1000
        let adminCQOffset = 0x2000
        let ioSQOffset = 0x3000
        let ioCQOffset = 0x4000
        let dataBaseOffset = 0x1_0000
        let adminEntries = 16
        let ioEntries = 64

        func writeSQEntry(_ words: [UInt32], ram: LargeRAM, sqOffset: Int, slot: Int) {
            let base = sqOffset + slot * 64
            for i in 0..<16 {
                let word = i < words.count ? words[i] : 0
                ram.pointer.storeBytes(of: word.littleEndian, toByteOffset: base + i * 4, as: UInt32.self)
            }
        }

        func readCQStatus(_ ram: LargeRAM, cqOffset: Int, slot: Int) -> (phase: Bool, status: UInt16) {
            let statusWord = UInt32(littleEndian: ram.pointer.load(fromByteOffset: cqOffset + slot * 16 + 12, as: UInt32.self))
            let phase = (statusWord & (1 << 16)) != 0
            let status = UInt16(truncatingIfNeeded: (statusWord >> 17) & 0x7FF)
            return (phase, status)
        }

        func setupQueues(controller: NVMeController, ram: LargeRAM, enableMSIX: Bool) {
            if enableMSIX {
                // Unmask MSI-X vector 1 and enable MSI-X.
                let vec1Base: UInt64 = 0x2000 + 16
                controller.barWrite(bar: 0, offset: vec1Base, size: 4, value: 0xFEE0_0000)
                controller.barWrite(bar: 0, offset: vec1Base + 4, size: 4, value: 0)
                controller.barWrite(bar: 0, offset: vec1Base + 8, size: 4, value: 0x41)
                controller.barWrite(bar: 0, offset: vec1Base + 12, size: 4, value: 0)
                controller.capabilityWrite(capabilityIndex: 0, offset: 0, size: 2, value: 0x8000)
            }

            let aqa = UInt64(UInt32(adminEntries - 1) | (UInt32(adminEntries - 1) << 16))
            controller.barWrite(bar: 0, offset: 0x24, size: 4, value: aqa)
            controller.barWrite(bar: 0, offset: 0x28, size: 8, value: ram.address(adminSQOffset))
            controller.barWrite(bar: 0, offset: 0x30, size: 8, value: ram.address(adminCQOffset))
            // CC: EN=1, IOSQES=6 (64B), IOCQES=4 (16B)
            let cc: UInt64 = 1 | (6 << 16) | (4 << 20)
            controller.barWrite(bar: 0, offset: 0x14, size: 4, value: cc)

            // Create I/O CQ 1 (64 entries, interrupts enabled, vector 1).
            let cqFlags: UInt32 = 1 | 2 | (1 << 16)
            writeSQEntry([
                0x05 | (1 << 16), 0, 0, 0, 0, 0,
                UInt32(truncatingIfNeeded: ram.address(ioCQOffset)),
                UInt32(ram.address(ioCQOffset) >> 32),
                0, 0,
                1 | (UInt32(ioEntries - 1) << 16),
                cqFlags,
            ], ram: ram, sqOffset: adminSQOffset, slot: 0)
            controller.barWrite(bar: 0, offset: 0x1000, size: 4, value: 1)
            let cqCreate = readCQStatus(ram, cqOffset: adminCQOffset, slot: 0)
            #expect(cqCreate.phase && cqCreate.status == 0)
            controller.barWrite(bar: 0, offset: 0x1004, size: 4, value: 1)

            // Create I/O SQ 1 (64 entries, paired with CQ 1).
            writeSQEntry([
                0x01 | (2 << 16), 0, 0, 0, 0, 0,
                UInt32(truncatingIfNeeded: ram.address(ioSQOffset)),
                UInt32(ram.address(ioSQOffset) >> 32),
                0, 0,
                1 | (UInt32(ioEntries - 1) << 16),
                1 | (1 << 16),
            ], ram: ram, sqOffset: adminSQOffset, slot: 1)
            controller.barWrite(bar: 0, offset: 0x1000, size: 4, value: 2)
            let sqCreate = readCQStatus(ram, cqOffset: adminCQOffset, slot: 1)
            #expect(sqCreate.phase && sqCreate.status == 0)
            controller.barWrite(bar: 0, offset: 0x1004, size: 4, value: 2)
        }

        // Case 1: Inline executor
        do {
            let ram = LargeRAM(size: 4 * 1024 * 1024)
            let controller = try NVMeController(
                fileDescriptor: fd,
                readOnly: true,
                memory: ram.memory,
                serial: "perf-inline",
                ioExecutor: { $0() }
            )
            setupQueues(controller: controller, ram: ram, enableMSIX: false)

            var sqTail = 0
            var cqHead = 0
            var expectedPhase = true
            let pageAddr = ram.address(dataBaseOffset)

            func runInlineRead(lba: UInt32, cmdID: UInt16) {
                writeSQEntry([
                    0x02 | (UInt32(cmdID) << 16),
                    1,
                    0, 0, 0, 0,
                    UInt32(truncatingIfNeeded: pageAddr),
                    UInt32(pageAddr >> 32),
                    0, 0,
                    lba,
                    0,
                    7, // 8 * 512 B = 4 KiB
                ], ram: ram, sqOffset: ioSQOffset, slot: sqTail)
                sqTail = (sqTail + 1) % ioEntries
                controller.barWrite(bar: 0, offset: 0x1008, size: 4, value: UInt64(sqTail))

                let cqe = readCQStatus(ram, cqOffset: ioCQOffset, slot: cqHead)
                #expect(cqe.phase == expectedPhase && cqe.status == 0)
                cqHead += 1
                if cqHead == ioEntries {
                    cqHead = 0
                    expectedPhase.toggle()
                }
                controller.barWrite(bar: 0, offset: 0x100C, size: 4, value: UInt64(cqHead))
            }

            // Warm-up: 100 reads
            for i in 0..<100 {
                runInlineRead(lba: UInt32((i * 8) % totalBlocks), cmdID: UInt16(i & 0xFFFF))
            }

            // Measured: 2,000 sequential 4 KiB reads
            var samples: [UInt64] = []
            samples.reserveCapacity(2000)
            for i in 0..<2000 {
                let lba = UInt32(((i + 100) * 8) % totalBlocks)
                let t0 = DispatchTime.now().uptimeNanoseconds
                runInlineRead(lba: lba, cmdID: UInt16((i + 100) & 0xFFFF))
                samples.append(DispatchTime.now().uptimeNanoseconds &- t0)
            }

            #expect(ram.pointer.load(fromByteOffset: dataBaseOffset, as: UInt8.self) == 0xA5)
            #expect(ram.pointer.load(fromByteOffset: dataBaseOffset + 4095, as: UInt8.self) == 0xA5)
            Self.report("NVMe 4KiB inline read x2000", nanos: samples)
        }

        // Case 2: 4-worker pool
        do {
            final class CompletionCounter: @unchecked Sendable {
                private let condition = NSCondition()
                private(set) var count = 0

                func increment() {
                    condition.lock()
                    count += 1
                    condition.signal()
                    condition.unlock()
                }

                func wait(until target: Int) {
                    condition.lock()
                    while count < target {
                        condition.wait()
                    }
                    condition.unlock()
                }
            }

            let ram = LargeRAM(size: 4 * 1024 * 1024)
            let pool = NVMeWorkerPool(threadCount: 4)
            let counter = CompletionCounter()
            let controller = try NVMeController(
                fileDescriptor: fd,
                readOnly: true,
                memory: ram.memory,
                serial: "perf-pool",
                ioExecutor: { pool.submit($0) }
            )
            controller.connectMSI { _, data in
                if data == 0x41 {
                    counter.increment()
                }
            }
            setupQueues(controller: controller, ram: ram, enableMSIX: true)

            let batchSize = 32
            var sqTail = 0
            var cqHead = 0
            var expectedPhase = true
            var expectedCompletions = 0

            func runBatch(batchIndex: Int) {
                for j in 0..<batchSize {
                    let pageAddr = ram.address(dataBaseOffset + j * 4096)
                    let lba = UInt32(((batchIndex * batchSize + j) * 8) % totalBlocks)
                    let cmdID = UInt16(((batchIndex * batchSize + j) & 0xFFFF))
                    writeSQEntry([
                        0x02 | (UInt32(cmdID) << 16),
                        1,
                        0, 0, 0, 0,
                        UInt32(truncatingIfNeeded: pageAddr),
                        UInt32(pageAddr >> 32),
                        0, 0,
                        lba,
                        0,
                        7, // 8 * 512 B = 4 KiB
                    ], ram: ram, sqOffset: ioSQOffset, slot: sqTail)
                    sqTail = (sqTail + 1) % ioEntries
                }
                controller.barWrite(bar: 0, offset: 0x1008, size: 4, value: UInt64(sqTail))

                expectedCompletions += batchSize
                counter.wait(until: expectedCompletions)

                for _ in 0..<batchSize {
                    let cqe = readCQStatus(ram, cqOffset: ioCQOffset, slot: cqHead)
                    #expect(cqe.phase == expectedPhase && cqe.status == 0)
                    cqHead += 1
                    if cqHead == ioEntries {
                        cqHead = 0
                        expectedPhase.toggle()
                    }
                }
                controller.barWrite(bar: 0, offset: 0x100C, size: 4, value: UInt64(cqHead))
            }

            // Warm-up: 5 batches of 32 reads
            for b in 0..<5 {
                runBatch(batchIndex: b)
            }

            // Measured: 100 batches of 32 concurrent 4 KiB reads
            var batchSamples: [UInt64] = []
            batchSamples.reserveCapacity(100)
            for b in 0..<100 {
                let t0 = DispatchTime.now().uptimeNanoseconds
                runBatch(batchIndex: b + 5)
                batchSamples.append(DispatchTime.now().uptimeNanoseconds &- t0)
            }

            #expect(counter.count == 3200 + 5 * batchSize)
            for j in 0..<batchSize {
                #expect(ram.pointer.load(fromByteOffset: dataBaseOffset + j * 4096, as: UInt8.self) == 0xA5)
            }
            Self.report("NVMe 4KiB x32 batch (4w, x100)", nanos: batchSamples,
                        extra: "completions=\(counter.count)")
            _ = pool
        }
    }

    @Test("VirtioFS 1 MiB read vCPU doorbell hold time (sync vs async worker)")
    func virtioFSAsyncDoorbellHoldTime() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("secant-perf-fs-async-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileURL = tmpDir.appendingPathComponent("asset.bin")
        try Data(repeating: 0x5A, count: 4 * 1024 * 1024).write(to: fileURL)

        let ram = LargeRAM(size: 4 * 1024 * 1024)
        let queue = SimpleQueue(ram: ram, descriptorOffset: 0x1000, availableOffset: 0x2000, usedOffset: 0x3000)
        let fs = try VirtioFS(shareRoot: tmpDir.path, readOnly: true, memory: ram.memory, asynchronous: true)

        let done = DispatchSemaphore(value: 0)
        fs.connectUsedRingSignal { _ in
            done.signal()
        }

        let reqOffset = 0x1_0000
        let respOffset = 0x10_0000

        func fuseCallAsync(opcode: UInt32, nodeID: UInt64, body: [UInt8], respCap: Int) -> (doorbellNS: UInt64, resp: [UInt8]) {
            let totalLen = UInt32(40 + body.count)
            var req: [UInt8] = []
            req.reserveCapacity(Int(totalLen))
            req += Self.w32(totalLen) + Self.w32(opcode) + Self.w64(1) + Self.w64(nodeID)
            req += Self.w32(0) + Self.w32(0) + Self.w32(0) + Self.w32(0) + body
            ram.write(req, at: reqOffset)
            queue.submit([
                VirtQueueBuffer(address: ram.address(reqOffset), length: totalLen, deviceWritable: false),
                VirtQueueBuffer(address: ram.address(respOffset), length: UInt32(respCap), deviceWritable: true),
            ])
            let t0 = DispatchTime.now().uptimeNanoseconds
            _ = fs.processQueue(index: 1, queue: queue.queue)
            let doorbellNS = DispatchTime.now().uptimeNanoseconds &- t0
            #expect(done.wait(timeout: .now() + 5) == .success)
            return (doorbellNS, ram.read(at: respOffset, count: min(respCap, 64)))
        }

        _ = fuseCallAsync(opcode: 26, nodeID: 0, body: Self.w32(7) + Self.w32(31) + Self.w32(131072) + Self.w32(1 << 22), respCap: 128)
        let lookup = fuseCallAsync(opcode: 1, nodeID: 1, body: Array("asset.bin".utf8) + [0], respCap: 256).resp
        let nodeID = (0..<8).reduce(UInt64(0)) { $0 | UInt64(lookup[16 + $1]) << (8 * UInt64($1)) }
        let openResp = fuseCallAsync(opcode: 14, nodeID: nodeID, body: Self.w32(0) + Self.w32(0), respCap: 64).resp
        let fh = (0..<8).reduce(UInt64(0)) { $0 | UInt64(openResp[16 + $1]) << (8 * UInt64($1)) }

        let readSize: UInt32 = 1 << 20
        for _ in 0..<5 {
            let body = Self.w64(fh) + Self.w64(0) + Self.w32(readSize) + Self.w32(0) + Self.w64(0) + Self.w32(0) + Self.w32(0)
            _ = fuseCallAsync(opcode: 15, nodeID: nodeID, body: body, respCap: 16 + Int(readSize))
        }

        var doorbellSamples: [UInt64] = []
        doorbellSamples.reserveCapacity(100)
        for i in 0..<100 {
            let offset = UInt64((i % 4) * Int(readSize))
            let body = Self.w64(fh) + Self.w64(offset) + Self.w32(readSize) + Self.w32(0) + Self.w64(0) + Self.w32(0) + Self.w32(0)
            let result = fuseCallAsync(opcode: 15, nodeID: nodeID, body: body, respCap: 16 + Int(readSize))
            doorbellSamples.append(result.doorbellNS)
        }
        Self.report("VirtioFS async vCPU doorbell 1 MiB x100", nanos: doorbellSamples)
        fs.reset()
        #expect(doorbellSamples.count == 100)
    }

    @Test("VirtioBlock 128 KiB read vCPU doorbell hold time (sync vs async worker)")
    func virtioBlockAsyncDoorbellHoldTime() throws {
        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("secant-perf-blk-\(UUID().uuidString).img")
        try Data(repeating: 0x3C, count: 4 * 1024 * 1024).write(to: tmpFile)
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let fd = open(tmpFile.path, O_RDONLY)
        #expect(fd >= 0)
        defer { if fd >= 0 { close(fd) } }

        let ram = LargeRAM(size: 1 * 1024 * 1024)
        let reqOffset = 0x1_0000
        let dataOffset = 0x2_0000
        let statusOffset = 0x5_0000
        let readBytes = 128 * 1024

        // Sync baseline
        do {
            let queue = SimpleQueue(ram: ram, descriptorOffset: 0x1000, availableOffset: 0x2000, usedOffset: 0x3000)
            let blk = try VirtioBlockBackend(fileDescriptor: fd, readOnly: true, memory: ram.memory, asynchronous: false)
            var samples: [UInt64] = []
            samples.reserveCapacity(100)
            for i in 0..<105 {
                let sector = UInt64((i % 16) * (readBytes / 512))
                ram.write(Self.w32(0) + Self.w32(0) + Self.w64(sector), at: reqOffset)
                queue.submit([
                    VirtQueueBuffer(address: ram.address(reqOffset), length: 16, deviceWritable: false),
                    VirtQueueBuffer(address: ram.address(dataOffset), length: UInt32(readBytes), deviceWritable: true),
                    VirtQueueBuffer(address: ram.address(statusOffset), length: 1, deviceWritable: true),
                ])
                let t0 = DispatchTime.now().uptimeNanoseconds
                _ = blk.processQueue(index: 0, queue: queue.queue)
                let dt = DispatchTime.now().uptimeNanoseconds &- t0
                if i >= 5 { samples.append(dt) }
            }
            Self.report("VirtioBlock sync vCPU 128 KiB x100", nanos: samples)
        }

        // Async worker
        do {
            let queue = SimpleQueue(ram: ram, descriptorOffset: 0x1000, availableOffset: 0x2000, usedOffset: 0x3000)
            let blk = try VirtioBlockBackend(fileDescriptor: fd, readOnly: true, memory: ram.memory, asynchronous: true)
            let done = DispatchSemaphore(value: 0)
            blk.connectUsedRingSignal { _ in done.signal() }

            var samples: [UInt64] = []
            samples.reserveCapacity(100)
            for i in 0..<105 {
                let sector = UInt64((i % 16) * (readBytes / 512))
                ram.write(Self.w32(0) + Self.w32(0) + Self.w64(sector), at: reqOffset)
                queue.submit([
                    VirtQueueBuffer(address: ram.address(reqOffset), length: 16, deviceWritable: false),
                    VirtQueueBuffer(address: ram.address(dataOffset), length: UInt32(readBytes), deviceWritable: true),
                    VirtQueueBuffer(address: ram.address(statusOffset), length: 1, deviceWritable: true),
                ])
                let t0 = DispatchTime.now().uptimeNanoseconds
                _ = blk.processQueue(index: 0, queue: queue.queue)
                let dt = DispatchTime.now().uptimeNanoseconds &- t0
                #expect(done.wait(timeout: .now() + 5) == .success)
                if i >= 5 { samples.append(dt) }
            }
            Self.report("VirtioBlock async vCPU 128 KiB x100", nanos: samples)
            blk.reset()
        }
    }

    @Test("VirtQueue EVENT_IDX interrupt suppression on 32-entry batch")
    func virtQueueEventIdxInterruptReduction() throws {
        let ram = LargeRAM(size: 0x1_0000)
        let queueSize: UInt16 = 256
        let desc = ram.address(0x0000)
        let avail = ram.address(0x2000)
        let used = ram.address(0x4000)
        let usedEventAddr = avail + 4 + UInt64(queueSize) * 2

        let legacyQueue = VirtQueue(memory: ram.memory, size: queueSize, descriptorTable: desc,
                                    availableRing: avail, usedRing: used, eventIndex: false)
        var legacyInterrupts = 0
        for i in 0..<32 {
            try legacyQueue.pushUsed(head: UInt16(i), writtenLength: 64)
            if legacyQueue.shouldInterrupt() { legacyInterrupts += 1 }
        }

        // Reset used.idx to 0 and test EVENT_IDX with batching (driver wants interrupt at entry 31).
        ram.memory.write16(used + 2, 0)
        ram.memory.write16(usedEventAddr, 31)
        let eventIdxQueue = VirtQueue(memory: ram.memory, size: queueSize, descriptorTable: desc,
                                      availableRing: avail, usedRing: used, eventIndex: true)
        var eventIdxInterrupts = 0
        for i in 0..<32 {
            try eventIdxQueue.pushUsed(head: UInt16(i), writtenLength: 64)
            if eventIdxQueue.shouldInterrupt() { eventIdxInterrupts += 1 }
        }
        print("[perf] VirtQueue 32-cmd batch interrupts: legacy=\(legacyInterrupts) -> EVENT_IDX=\(eventIdxInterrupts)")
        #expect(legacyInterrupts == 32)
        #expect(eventIdxInterrupts == 1)
    }
}
#endif
