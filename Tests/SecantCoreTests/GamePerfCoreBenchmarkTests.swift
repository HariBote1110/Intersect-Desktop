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
}
#endif
