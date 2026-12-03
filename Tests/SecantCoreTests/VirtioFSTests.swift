import Darwin
import Foundation
import Testing

@testable import SecantCore

/// Guest RAM for the virtio-fs tests: a page aligned host allocation.
private final class FuseRAM {
    static let base: UInt64 = 0x6000_0000
    static let size = 0x20_0000

    let pointer: UnsafeMutableRawPointer
    let memory: GuestMemory
    private var scratch = 0x1_0000

    init() {
        let allocated = UnsafeMutableRawPointer.allocate(byteCount: Self.size, alignment: 4096)
        allocated.initializeMemory(as: UInt8.self, repeating: 0, count: Self.size)
        pointer = allocated
        memory = GuestMemory(base: Self.base, pointer: allocated, size: Self.size)
    }

    deinit {
        pointer.deallocate()
    }

    func address(_ offset: Int) -> UInt64 {
        Self.base + UInt64(offset)
    }

    func write(_ bytes: [UInt8], at offset: Int) {
        guard !bytes.isEmpty else { return }
        bytes.withUnsafeBytes { source in
            pointer.advanced(by: offset).copyMemory(from: source.baseAddress!, byteCount: bytes.count)
        }
    }

    func read(at offset: Int, count: Int) -> [UInt8] {
        Array(UnsafeRawBufferPointer(start: UnsafeRawPointer(pointer.advanced(by: offset)), count: count))
    }

    /// A zeroed guest buffer for one request or reply; the area wraps when it is full.
    func allocate(_ count: Int) -> Int {
        let size = (max(count, 1) + 63) & ~63
        if scratch + size > Self.size { scratch = 0x1_0000 }
        let offset = scratch
        scratch += size
        pointer.advanced(by: offset).initializeMemory(as: UInt8.self, repeating: 0, count: size)
        return offset
    }
}

/// A split virtqueue of 64 descriptors in `FuseRAM`, driven from the test.
private final class FuseQueue {
    static let size = 64

    let queue: VirtQueue
    private let ram: FuseRAM
    private let availableOffset: Int
    private var nextSlot = 0

    init(ram: FuseRAM, descriptorOffset: Int, availableOffset: Int, usedOffset: Int) {
        self.ram = ram
        self.availableOffset = availableOffset
        queue = VirtQueue(
            memory: ram.memory,
            size: UInt16(Self.size),
            descriptorTable: ram.address(descriptorOffset),
            availableRing: ram.address(availableOffset),
            usedRing: ram.address(usedOffset)
        )
        self.descriptorOffset = descriptorOffset
    }

    private let descriptorOffset: Int

    /// Places the buffers in one chain and publishes it on the available ring.
    func submit(_ buffers: [VirtQueueBuffer]) {
        let head = nextSlot
        for (index, buffer) in buffers.enumerated() {
            let slot = (nextSlot + index) % Self.size
            let isLast = index == buffers.count - 1
            let next = (nextSlot + index + 1) % Self.size
            writeDescriptor(slot: slot, buffer: buffer, next: isLast ? nil : next)
        }
        nextSlot = (nextSlot + buffers.count) % Self.size
        publish(UInt16(head))
    }

    private func writeDescriptor(slot: Int, buffer: VirtQueueBuffer, next: Int?) {
        let offset = descriptorOffset + slot * 16
        var flags: UInt16 = 0
        if next != nil { flags |= 1 }             // VIRTQ_DESC_F_NEXT
        if buffer.deviceWritable { flags |= 2 }   // VIRTQ_DESC_F_WRITE
        ram.pointer.storeBytes(of: buffer.address, toByteOffset: offset, as: UInt64.self)
        ram.pointer.storeBytes(of: buffer.length, toByteOffset: offset + 8, as: UInt32.self)
        ram.pointer.storeBytes(of: flags, toByteOffset: offset + 12, as: UInt16.self)
        ram.pointer.storeBytes(of: UInt16(next ?? 0), toByteOffset: offset + 14, as: UInt16.self)
    }

    private func publish(_ head: UInt16) {
        let index = ram.pointer.load(fromByteOffset: availableOffset + 2, as: UInt16.self)
        let ringOffset = availableOffset + 4 + Int(index % UInt16(Self.size)) * 2
        ram.pointer.storeBytes(of: head, toByteOffset: ringOffset, as: UInt16.self)
        ram.pointer.storeBytes(of: index &+ 1, toByteOffset: availableOffset + 2, as: UInt16.self)
    }
}

/// FUSE opcodes (Linux include/uapi/linux/fuse.h).
private enum Op {
    static let lookup: UInt32 = 1
    static let forget: UInt32 = 2
    static let getattr: UInt32 = 3
    static let setattr: UInt32 = 4
    static let readlink: UInt32 = 5
    static let symlink: UInt32 = 6
    static let mkdir: UInt32 = 9
    static let unlink: UInt32 = 10
    static let rmdir: UInt32 = 11
    static let rename: UInt32 = 12
    static let open: UInt32 = 14
    static let read: UInt32 = 15
    static let write: UInt32 = 16
    static let statfs: UInt32 = 17
    static let release: UInt32 = 18
    static let fsync: UInt32 = 20
    static let flush: UInt32 = 25
    static let initialise: UInt32 = 26
    static let opendir: UInt32 = 27
    static let readdir: UInt32 = 28
    static let releasedir: UInt32 = 29
    static let access: UInt32 = 34
    static let create: UInt32 = 35
    static let destroy: UInt32 = 38
    static let batchForget: UInt32 = 42
    static let readdirplus: UInt32 = 44
    static let rename2: UInt32 = 45
}

/// Linux errno values as the guest sees them.
private enum GuestErrno {
    static let perm: Int32 = 1
    static let noEnt: Int32 = 2
    static let io: Int32 = 5
    static let badF: Int32 = 9
    static let acces: Int32 = 13
    static let notDir: Int32 = 20
    static let isDir: Int32 = 21
    static let inval: Int32 = 22
    static let roFS: Int32 = 30
    static let nameTooLong: Int32 = 36
    static let noSys: Int32 = 38
    static let notEmpty: Int32 = 39
    static let loop: Int32 = 40
}

private func le32(_ value: UInt32) -> [UInt8] {
    (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32($0))) }
}

private func le64(_ value: UInt64) -> [UInt8] {
    (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }
}

private func cstr(_ text: String) -> [UInt8] {
    Array(text.utf8) + [0]
}

private func u32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
    (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[at + $1]) << (8 * UInt32($1)) }
}

private func u64(_ bytes: [UInt8], _ at: Int) -> UInt64 {
    (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[at + $1]) << (8 * UInt64($1)) }
}

private func inHeader(length: Int, opcode: UInt32, unique: UInt64, node: UInt64) -> [UInt8] {
    le32(UInt32(length)) + le32(opcode) + le64(unique) + le64(node) + le32(0) + le32(0) + le32(0) + le32(0)
}

/// `fuse_read_in` and `fuse_readdir` bodies: fh, offset, size, then zero fields.
private func readIn(fh: UInt64, offset: UInt64, size: UInt32) -> [UInt8] {
    le64(fh) + le64(offset) + le32(size) + le32(0) + le64(0) + le32(0) + le32(0)
}

/// `fuse_release_in`: fh, flags, release flags, lock owner.
private func releaseIn(fh: UInt64) -> [UInt8] {
    le64(fh) + le32(0) + le32(0) + le64(0)
}

/// `fuse_setattr_in` with only the given valid bits and size set.
private func setattrIn(valid: UInt32, size: UInt64 = 0) -> [UInt8] {
    var body = le32(valid) + le32(0) + le64(0) + le64(size)
    body += [UInt8](repeating: 0, count: 88 - body.count)
    return body
}

/// Reply decoded from the writable buffer of one request.
private struct Reply {
    let length: Int
    let error: Int32
    let body: [UInt8]

    init(raw: [UInt8]) {
        let declared = raw.count >= 16 ? Int(u32(raw, 0)) : 0
        length = declared
        // The wire carries the negative errno; the tests compare positive Linux values.
        error = raw.count >= 8 ? -Int32(bitPattern: u32(raw, 4)) : 0
        body = declared >= 16 ? Array(raw[16..<min(declared, raw.count)]) : []
    }
}

/// Drives a VirtioFS backend through guest RAM and two virtqueues, as the transport does.
private final class FuseHarness {
    let ram = FuseRAM()
    let fs: VirtioFS
    private let requests: FuseQueue
    private let forgets: FuseQueue
    private var unique: UInt64 = 1

    init(share: URL, readOnly: Bool = false) throws {
        fs = try VirtioFS(shareRoot: share.path, readOnly: readOnly, memory: ram.memory)
        requests = FuseQueue(ram: ram, descriptorOffset: 0x1000, availableOffset: 0x2000, usedOffset: 0x3000)
        forgets = FuseQueue(ram: ram, descriptorOffset: 0x4000, availableOffset: 0x5000, usedOffset: 0x6000)
    }

    /// One request on the request queue (index 1).
    func call(_ opcode: UInt32, node: UInt64 = 1, _ body: [UInt8] = [], replyCapacity: Int = 8192) -> Reply {
        let id = unique
        unique += 1
        let request = inHeader(length: 40 + body.count, opcode: opcode, unique: id, node: node) + body
        let requestAt = ram.allocate(request.count)
        ram.write(request, at: requestAt)
        let replyAt = ram.allocate(replyCapacity)
        requests.submit([
            VirtQueueBuffer(address: ram.address(requestAt), length: UInt32(request.count), deviceWritable: false),
            VirtQueueBuffer(address: ram.address(replyAt), length: UInt32(replyCapacity), deviceWritable: true),
        ])
        _ = fs.processQueue(index: 1, queue: requests.queue)
        return Reply(raw: ram.read(at: replyAt, count: replyCapacity))
    }

    /// One request split across arbitrary readable and writable descriptor chunks.
    func callScatter(
        _ opcode: UInt32, node: UInt64 = 1,
        readableChunks: [[UInt8]],
        writableSizes: [Int]
    ) -> Reply {
        let id = unique
        unique += 1
        let bodyBytes = readableChunks.reduce(0) { $0 + $1.count }
        let hdr = inHeader(length: 40 + bodyBytes, opcode: opcode, unique: id, node: node)
        var allReadable: [[UInt8]] = [hdr]
        allReadable.append(contentsOf: readableChunks)

        var buffers: [VirtQueueBuffer] = []
        for chunk in allReadable {
            let at = ram.allocate(max(chunk.count, 1))
            ram.write(chunk, at: at)
            buffers.append(VirtQueueBuffer(address: ram.address(at), length: UInt32(chunk.count), deviceWritable: false))
        }
        var replyOffsets: [(offset: Int, size: Int)] = []
        for size in writableSizes {
            let at = ram.allocate(max(size, 1))
            replyOffsets.append((at, size))
            buffers.append(VirtQueueBuffer(address: ram.address(at), length: UInt32(size), deviceWritable: true))
        }
        requests.submit(buffers)
        _ = fs.processQueue(index: 1, queue: requests.queue)
        var raw: [UInt8] = []
        for entry in replyOffsets {
            raw.append(contentsOf: ram.read(at: entry.offset, count: entry.size))
        }
        return Reply(raw: raw)
    }

    /// A request without a reply (FORGET, BATCH_FORGET) on the high priority queue (index 0).
    /// Returns the length the device reported on the used ring.
    func sendWithoutReply(_ opcode: UInt32, node: UInt64, _ body: [UInt8]) -> UInt32 {
        let request = inHeader(length: 40 + body.count, opcode: opcode, unique: unique, node: node) + body
        unique += 1
        let requestAt = ram.allocate(request.count)
        ram.write(request, at: requestAt)
        let replyAt = ram.allocate(16)
        forgets.submit([
            VirtQueueBuffer(address: ram.address(requestAt), length: UInt32(request.count), deviceWritable: false),
            VirtQueueBuffer(address: ram.address(replyAt), length: 16, deviceWritable: true),
        ])
        _ = fs.processQueue(index: 0, queue: forgets.queue)
        // The used element written for this chain: id at +4, len at +8 of the entry.
        let used = ram.read(at: 0x6002, count: 2)
        let index = Int(UInt16(used[0]) | UInt16(used[1]) << 8)
        let slot = (index + 63) % 64
        return u32(ram.read(at: 0x6000 + 4 + slot * 8 + 4, count: 4), 0)
    }

    /// The node of a LOOKUP, CREATE or MKDIR reply; zero when the reply is an error.
    func entry(_ reply: Reply) -> UInt64 {
        reply.body.count >= 8 ? u64(reply.body, 0) : 0
    }
}

/// A host directory tree for one test: `share` is the shared folder, `outside` is a
/// sibling the guest must never reach.
private final class ShareSandbox {
    let root: URL

    var share: URL { root.appendingPathComponent("share") }
    var outside: URL { root.appendingPathComponent("outside") }

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("virtio-fs-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "TOP SECRET".write(to: outside.appendingPathComponent("secret.txt"), atomically: false, encoding: .utf8)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func put(_ text: String, at url: URL) throws {
        try text.write(to: url, atomically: false, encoding: .utf8)
    }

    func text(_ url: URL) -> String? {
        try? String(contentsOf: url, encoding: .utf8)
    }

    func names(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }
}

/// Names in a READDIR reply.
private func directoryNames(_ body: [UInt8]) -> [String] {
    var names: [String] = []
    var position = 0
    while position + 24 <= body.count {
        let length = Int(u32(body, position + 16))
        names.append(String(decoding: body[(position + 24)..<(position + 24 + length)], as: UTF8.self))
        position += (24 + length + 7) & ~7
    }
    return names
}

/// Names and node ids in a READDIRPLUS reply.
private func plusEntries(_ body: [UInt8]) -> [(name: String, node: UInt64)] {
    var entries: [(name: String, node: UInt64)] = []
    var position = 0
    while position + 128 + 24 <= body.count {
        let direntAt = position + 128
        let length = Int(u32(body, direntAt + 16))
        let name = String(decoding: body[(direntAt + 24)..<(direntAt + 24 + length)], as: UTF8.self)
        entries.append((name: name, node: u64(body, position)))
        position += (128 + 24 + length + 7) & ~7
    }
    return entries
}

/// Mode bits of the `fuse_attr` inside an entry or attribute reply.
private func attrMode(_ body: [UInt8], attrAt: Int) -> UInt32 {
    u32(body, attrAt + 60)
}

private func attrSize(_ body: [UInt8], attrAt: Int) -> UInt64 {
    u64(body, attrAt + 8)
}

@Suite("virtio-fs")
struct VirtioFSTests {
    // MARK: - Device identity and configuration

    @Test("The device is virtio-fs with the tag share and two request queues")
    func identityAndConfiguration() throws {
        let ram = FuseRAM()
        let fs = try VirtioFS(shareRoot: FileManager.default.temporaryDirectory.path,
                              readOnly: false, memory: ram.memory)
        #expect(fs.deviceType == 26)
        #expect(fs.queueCount == 2)
        #expect(fs.pciClassCode == 0x01_80_00)
        #expect(fs.pciSubsystemID == 0x1100)

        let tag = (0..<8).map { UInt8(truncatingIfNeeded: fs.readConfig(offset: $0, size: 1)) }
        #expect(Array(tag[0..<5]) == Array("share".utf8))
        #expect(tag[5] == 0)
        #expect(fs.readConfig(offset: 36, size: 4) == 1)

        let device = VirtioPCIDevice(backend: fs, memory: ram.memory)
        #expect(device.deviceID == 0x105A)
        #expect(device.classCode == 0x01_80_00)
        #expect(device.barRead(bar: 0, offset: 0x2000, size: 1) == UInt64(UInt8(ascii: "s")))
        #expect(device.barRead(bar: 0, offset: 0x2000 + 36, size: 4) == 1)
    }

    @Test("INIT answers protocol 7.31 and offers only the features it implements")
    func initReply() throws {
        let sandbox = try ShareSandbox()
        let harness = try FuseHarness(share: sandbox.share)
        // Guest offers FUSE_ASYNC_READ (bit 0) and FUSE_MAX_PAGES (bit 22).
        let reply = harness.call(Op.initialise, le32(7) + le32(31) + le32(131072) + le32(1 | 1 << 22))
        #expect(reply.error == 0)
        #expect(reply.length == 80)
        #expect(u32(reply.body, 0) == 7)
        #expect(u32(reply.body, 4) == 31)
        #expect(u32(reply.body, 8) == 131072)
        #expect(u32(reply.body, 12) == 1 << 22)
        #expect(u32(reply.body, 20) == 131072)
        #expect(u32(reply.body, 24) == 1)
        #expect(u32(reply.body, 28) & 0xFFFF == 32)
    }

    // MARK: - Reading

    @Test("LOOKUP and GETATTR report a regular file with its size")
    func lookupAndGetattr() throws {
        let sandbox = try ShareSandbox()
        try sandbox.put("hello fuse", at: sandbox.share.appendingPathComponent("hello.txt"))
        let harness = try FuseHarness(share: sandbox.share)

        let lookup = harness.call(Op.lookup, cstr("hello.txt"))
        #expect(lookup.error == 0)
        #expect(lookup.length == 16 + 128)
        let node = harness.entry(lookup)
        #expect(node != 1)
        #expect(attrSize(lookup.body, attrAt: 40) == 10)
        #expect(attrMode(lookup.body, attrAt: 40) & 0o170000 == 0o100000)

        let attributes = harness.call(Op.getattr, node: node)
        #expect(attributes.error == 0)
        #expect(attrSize(attributes.body, attrAt: 16) == 10)
    }

    @Test("READ returns the host bytes at the requested offset")
    func readBytes() throws {
        let sandbox = try ShareSandbox()
        try sandbox.put("hello fuse", at: sandbox.share.appendingPathComponent("hello.txt"))
        let harness = try FuseHarness(share: sandbox.share)
        let node = harness.entry(harness.call(Op.lookup, cstr("hello.txt")))

        let open = harness.call(Op.open, node: node, le32(0) + le32(0))
        #expect(open.error == 0)
        let fh = u64(open.body, 0)
        let read = harness.call(Op.read, node: node, readIn(fh: fh, offset: 6, size: 4))
        #expect(read.error == 0)
        #expect(read.body == Array("fuse".utf8))
    }

    // MARK: - Writing

    @Test("CREATE, WRITE and RELEASE leave the bytes in the host file")
    func createWriteRelease() throws {
        let sandbox = try ShareSandbox()
        let harness = try FuseHarness(share: sandbox.share)

        let create = harness.call(Op.create, le32(0o1 | 0o100) + le32(0o644) + le32(0) + le32(0) + cstr("new.txt"))
        #expect(create.error == 0)
        #expect(create.length == 16 + 128 + 16)
        let node = harness.entry(create)
        let fh = u64(create.body, 128)

        let data = Array("guest data".utf8)
        let write = harness.call(Op.write, node: node, readIn(fh: fh, offset: 0, size: UInt32(data.count)) + data)
        #expect(write.error == 0)
        #expect(u32(write.body, 0) == UInt32(data.count))

        #expect(harness.call(Op.release, node: node, releaseIn(fh: fh)).error == 0)
        #expect(sandbox.text(sandbox.share.appendingPathComponent("new.txt")) == "guest data")
    }

    @Test("OPEN with O_TRUNC empties the file; the flags are translated from Linux values")
    func openTruncates() throws {
        let sandbox = try ShareSandbox()
        let file = sandbox.share.appendingPathComponent("trunc.txt")
        try sandbox.put("abcdef", at: file)
        let harness = try FuseHarness(share: sandbox.share)
        let node = harness.entry(harness.call(Op.lookup, cstr("trunc.txt")))

        // Linux O_WRONLY (1) | O_TRUNC (0o1000 = 0x200).
        let open = harness.call(Op.open, node: node, le32(0x201) + le32(0))
        #expect(open.error == 0)
        #expect(sandbox.text(file) == "")

        #expect(VirtioFS.hostOpenFlags(linux: 0x201) == (O_WRONLY | O_TRUNC))
        #expect(VirtioFS.hostOpenFlags(linux: 0o2002) == (O_RDWR | O_APPEND))
        #expect(VirtioFS.hostOpenFlags(linux: 0o302) == (O_RDWR | O_CREAT | O_EXCL))
        // The arm64 and x86 values of O_DIRECTORY, O_NOFOLLOW and O_LARGEFILE differ and
        // overlap, so those bits are ignored: the host always adds O_NOFOLLOW_ANY.
        for bits: UInt32 in [0o40000, 0o100000, 0o200000, 0o400000] {
            #expect(VirtioFS.hostOpenFlags(linux: bits) == O_RDONLY)
            #expect(VirtioFS.hostOpenFlags(linux: bits | 0o1) == O_WRONLY)
        }
    }

    @Test("OPEN of a regular file succeeds whatever arm64 or x86 O_DIRECTORY, O_NOFOLLOW or O_LARGEFILE bits are set")
    func openIgnoresArchitectureSpecificBits() throws {
        let sandbox = try ShareSandbox()
        try sandbox.put("hello fuse", at: sandbox.share.appendingPathComponent("hello.txt"))
        let harness = try FuseHarness(share: sandbox.share)
        let node = harness.entry(harness.call(Op.lookup, cstr("hello.txt")))
        for bits: UInt32 in [0o40000, 0o100000, 0o200000, 0o400000] {
            let open = harness.call(Op.open, node: node, le32(bits) + le32(0))
            #expect(open.error == 0, "flags \(String(bits, radix: 8))")
            let read = harness.call(Op.read, node: node, readIn(fh: harness.entry(open), offset: 0, size: 5))
            #expect(read.body == Array("hello".utf8))
        }
    }

    // MARK: - Directories

    @Test("MKDIR, READDIR and READDIRPLUS list the entries, with dot and dot-dot")
    func directories() throws {
        let sandbox = try ShareSandbox()
        try sandbox.put("a", at: sandbox.share.appendingPathComponent("a.txt"))
        let harness = try FuseHarness(share: sandbox.share)

        let mkdir = harness.call(Op.mkdir, le32(0o755) + le32(0o022) + cstr("sub"))
        #expect(mkdir.error == 0)
        #expect(sandbox.names(in: sandbox.share).contains("sub"))

        let open = harness.call(Op.opendir)
        #expect(open.error == 0)
        let fh = u64(open.body, 0)

        let plain = harness.call(Op.readdir, readIn(fh: fh, offset: 0, size: 4096))
        #expect(plain.error == 0)
        let names = directoryNames(plain.body)
        #expect(names.contains("."))
        #expect(names.contains(".."))
        #expect(names.contains("a.txt"))
        #expect(names.contains("sub"))

        let plus = harness.call(Op.readdirplus, readIn(fh: fh, offset: 0, size: 4096))
        #expect(plus.error == 0)
        let entries = plusEntries(plus.body)
        #expect(entries.map(\.name).sorted() == names.sorted())
        #expect(entries.first(where: { $0.name == "." })?.node == 0)
        #expect(entries.first(where: { $0.name == "sub" })?.node ?? 0 > 1)

        #expect(harness.call(Op.releasedir, readIn(fh: fh, offset: 0, size: 0)).error == 0)
    }

    @Test("RENAME moves a file, and a node inside a renamed directory follows it")
    func rename() throws {
        let sandbox = try ShareSandbox()
        let harness = try FuseHarness(share: sandbox.share)

        let create = harness.call(Op.create, le32(0o1 | 0o100) + le32(0o644) + le32(0) + le32(0) + cstr("new.txt"))
        #expect(create.error == 0)
        _ = harness.call(Op.release, node: harness.entry(create), releaseIn(fh: u64(create.body, 128)))

        let renamed = harness.call(Op.rename, le64(1) + cstr("new.txt") + cstr("renamed.txt"))
        #expect(renamed.error == 0)
        #expect(sandbox.names(in: sandbox.share) == ["renamed.txt"])
        #expect(harness.call(Op.lookup, cstr("renamed.txt")).error == 0)

        _ = harness.call(Op.mkdir, le32(0o755) + le32(0) + cstr("sub"))
        let sub = harness.entry(harness.call(Op.lookup, cstr("sub")))
        let inner = harness.call(Op.create, node: sub,
                                 le32(0o1 | 0o100) + le32(0o644) + le32(0) + le32(0) + cstr("inner.txt"))
        #expect(inner.error == 0)
        let innerNode = harness.entry(inner)
        _ = harness.call(Op.release, node: innerNode, releaseIn(fh: u64(inner.body, 128)))

        #expect(harness.call(Op.rename, le64(1) + cstr("sub") + cstr("moved")).error == 0)
        #expect(harness.call(Op.getattr, node: innerNode).error == 0)
        #expect(sandbox.names(in: sandbox.share.appendingPathComponent("moved")) == ["inner.txt"])
        // A node name that was replaced no longer resolves to the old path.
        #expect(harness.call(Op.lookup, cstr("sub")).error == GuestErrno.noEnt)
    }

    @Test("UNLINK removes a file; RMDIR refuses a non-empty directory with ENOTEMPTY")
    func unlinkAndRmdir() throws {
        let sandbox = try ShareSandbox()
        let harness = try FuseHarness(share: sandbox.share)
        try sandbox.put("x", at: sandbox.share.appendingPathComponent("gone.txt"))
        #expect(harness.call(Op.unlink, cstr("gone.txt")).error == 0)
        #expect(sandbox.names(in: sandbox.share).isEmpty)

        _ = harness.call(Op.mkdir, le32(0o755) + le32(0) + cstr("dir"))
        let dir = harness.entry(harness.call(Op.lookup, cstr("dir")))
        let inner = harness.call(Op.create, node: dir,
                                 le32(0o1 | 0o100) + le32(0o644) + le32(0) + le32(0) + cstr("f"))
        _ = harness.call(Op.release, node: harness.entry(inner), releaseIn(fh: u64(inner.body, 128)))

        let refused = harness.call(Op.rmdir, cstr("dir"))
        #expect(refused.error == GuestErrno.notEmpty)
        #expect(refused.error == 39)
        #expect(harness.call(Op.unlink, node: dir, cstr("f")).error == 0)
        #expect(harness.call(Op.rmdir, cstr("dir")).error == 0)
        #expect(sandbox.names(in: sandbox.share).isEmpty)
    }

    // MARK: - Read only share

    @Test("A read only share answers every write with EROFS and changes nothing")
    func readOnly() throws {
        let sandbox = try ShareSandbox()
        try sandbox.put("hello fuse", at: sandbox.share.appendingPathComponent("hello.txt"))
        let harness = try FuseHarness(share: sandbox.share, readOnly: true)
        let node = harness.entry(harness.call(Op.lookup, cstr("hello.txt")))

        #expect(harness.call(Op.create, le32(0o1 | 0o100) + le32(0o644) + le32(0) + le32(0) + cstr("n.txt")).error == GuestErrno.roFS)
        #expect(harness.call(Op.mkdir, le32(0o755) + le32(0) + cstr("d")).error == GuestErrno.roFS)
        #expect(harness.call(Op.unlink, cstr("hello.txt")).error == GuestErrno.roFS)
        #expect(harness.call(Op.open, node: node, le32(0o2) + le32(0)).error == GuestErrno.roFS)
        #expect(harness.call(Op.setattr, node: node, setattrIn(valid: 8, size: 0)).error == GuestErrno.roFS)
        #expect(sandbox.names(in: sandbox.share) == ["hello.txt"])
        #expect(sandbox.text(sandbox.share.appendingPathComponent("hello.txt")) == "hello fuse")

        let open = harness.call(Op.open, node: node, le32(0) + le32(0))
        #expect(open.error == 0)
        #expect(harness.call(Op.read, node: node, readIn(fh: u64(open.body, 0), offset: 0, size: 5)).body == Array("hello".utf8))
    }

    // MARK: - Confinement

    @Test("Names that could leave the share are rejected before the host is touched")
    func badNames() throws {
        let sandbox = try ShareSandbox()
        let harness = try FuseHarness(share: sandbox.share)

        // LOOKUP of "." and ".." names the directory and its parent, both inside the share.
        let dot = harness.call(Op.lookup, cstr("."))
        #expect(dot.error == 0)
        #expect(harness.entry(dot) == 1)
        let dotDot = harness.call(Op.lookup, cstr(".."))
        #expect(dotDot.error == 0)
        #expect(harness.entry(dotDot) == 1, "the parent of the share root is the share root")
        _ = harness.call(Op.mkdir, le32(0o755) + le32(0) + cstr("deep"))
        let deep = harness.entry(harness.call(Op.lookup, cstr("deep")))
        #expect(harness.entry(harness.call(Op.lookup, node: deep, cstr(".."))) == 1)
        #expect(harness.entry(harness.call(Op.lookup, node: deep, cstr("."))) == deep)
        // Mutating operations still refuse those names.
        #expect(harness.call(Op.mkdir, le32(0o755) + le32(0) + cstr("..")).error == GuestErrno.inval)
        #expect(harness.call(Op.unlink, cstr("..")).error == GuestErrno.inval)
        #expect(harness.call(Op.lookup, cstr("a/b")).error == GuestErrno.inval)
        #expect(harness.call(Op.lookup, [0]).error == GuestErrno.inval)
        #expect(harness.call(Op.lookup, cstr(String(repeating: "x", count: 256))).error == GuestErrno.nameTooLong)
        #expect(harness.call(Op.create, le32(0o1 | 0o100) + le32(0o644) + le32(0) + le32(0) + cstr("../escape.txt")).error == GuestErrno.inval)
        #expect(harness.call(Op.rename, le64(1) + cstr("..") + cstr("x")).error == GuestErrno.inval)
        #expect(harness.call(Op.rename, le64(1) + cstr("x") + cstr(".")).error == GuestErrno.inval)
        #expect(harness.call(Op.rename, le64(1) + cstr("x") + cstr("../x")).error == GuestErrno.inval)
        #expect(sandbox.names(in: sandbox.outside) == ["secret.txt"])
        #expect(sandbox.names(in: sandbox.root) == ["outside", "share"])
    }

    @Test("A symlink to a directory outside the share cannot be walked through")
    func symlinkDirectoryEscape() throws {
        let sandbox = try ShareSandbox()
        try sandbox.put("hello", at: sandbox.share.appendingPathComponent("hello.txt"))
        try FileManager.default.createSymbolicLink(
            atPath: sandbox.share.appendingPathComponent("link").path,
            withDestinationPath: sandbox.outside.path)
        let harness = try FuseHarness(share: sandbox.share)

        // The link itself is visible as a symlink (lstat semantics).
        let link = harness.call(Op.lookup, cstr("link"))
        #expect(link.error == 0)
        #expect(attrMode(link.body, attrAt: 40) & 0o170000 == 0o120000)
        let linkNode = harness.entry(link)

        // Looking up through it fails, and nothing outside is reached.
        let through = harness.call(Op.lookup, node: linkNode, cstr("secret.txt"))
        #expect(through.error == GuestErrno.notDir || through.error == GuestErrno.loop)
        #expect(harness.call(Op.opendir, node: linkNode).error != 0)

        // Creating, making directories, renaming in and unlinking through it all fail.
        #expect(harness.call(Op.create, node: linkNode, le32(0o1 | 0o100) + le32(0o644) + le32(0) + le32(0) + cstr("planted.txt")).error != 0)
        #expect(harness.call(Op.mkdir, node: linkNode, le32(0o755) + le32(0) + cstr("x")).error != 0)
        #expect(harness.call(Op.rename, le64(linkNode) + cstr("hello.txt") + cstr("hello.txt")).error != 0)
        #expect(harness.call(Op.rename, le64(linkNode) + cstr("hello.txt") + cstr("x")).error != 0)
        #expect(harness.call(Op.unlink, node: linkNode, cstr("secret.txt")).error != 0)
        #expect(harness.call(Op.rename, le64(1) + cstr("hello.txt") + cstr("link/hello.txt")).error != 0)

        #expect(sandbox.names(in: sandbox.outside) == ["secret.txt"])
        #expect(sandbox.text(sandbox.outside.appendingPathComponent("secret.txt")) == "TOP SECRET")
        #expect(sandbox.text(sandbox.share.appendingPathComponent("hello.txt")) == "hello")
    }

    @Test("A symlink leaf is reported as a link, never followed, and unlinked on its own")
    func symlinkLeaf() throws {
        let sandbox = try ShareSandbox()
        let target = sandbox.outside.appendingPathComponent("secret.txt").path
        try FileManager.default.createSymbolicLink(
            atPath: sandbox.share.appendingPathComponent("filelink").path,
            withDestinationPath: target)
        let harness = try FuseHarness(share: sandbox.share)

        let node = harness.entry(harness.call(Op.lookup, cstr("filelink")))
        let readlink = harness.call(Op.readlink, node: node)
        #expect(readlink.error == 0)
        #expect(readlink.body == Array(target.utf8))

        #expect(harness.call(Op.open, node: node, le32(0) + le32(0)).error == GuestErrno.loop)
        #expect(harness.call(Op.setattr, node: node, setattrIn(valid: 8, size: 0)).error != 0)
        #expect(sandbox.text(sandbox.outside.appendingPathComponent("secret.txt")) == "TOP SECRET")

        #expect(harness.call(Op.unlink, cstr("filelink")).error == 0)
        #expect(sandbox.text(sandbox.outside.appendingPathComponent("secret.txt")) == "TOP SECRET")
        #expect(!FileManager.default.fileExists(atPath: sandbox.share.appendingPathComponent("filelink").path))
    }

    // MARK: - Protocol edges

    @Test("Unknown opcodes get ENOSYS, SYMLINK gets EPERM, unknown node and handle ids fail")
    func unsupportedAndUnknown() throws {
        let sandbox = try ShareSandbox()
        let harness = try FuseHarness(share: sandbox.share)
        #expect(harness.call(99).error == GuestErrno.noSys)
        #expect(harness.call(Op.symlink, cstr("name") + cstr("target")).error == GuestErrno.perm)
        #expect(harness.call(Op.getattr, node: 9999).error == GuestErrno.noEnt)
        #expect(harness.call(Op.read, node: 1, readIn(fh: 4242, offset: 0, size: 1)).error == GuestErrno.badF)
    }

    @Test("FORGET and BATCH_FORGET get no reply, and a forgotten node stops resolving")
    func forgetHasNoReply() throws {
        let sandbox = try ShareSandbox()
        try sandbox.put("x", at: sandbox.share.appendingPathComponent("f.txt"))
        let harness = try FuseHarness(share: sandbox.share)
        let node = harness.entry(harness.call(Op.lookup, cstr("f.txt")))

        #expect(harness.sendWithoutReply(Op.forget, node: node, le64(1)) == 0)
        #expect(harness.call(Op.getattr, node: node).error == GuestErrno.noEnt)

        let node2 = harness.entry(harness.call(Op.lookup, cstr("f.txt")))
        // BATCH_FORGET: count, padding, then (node, nlookup) pairs.
        #expect(harness.sendWithoutReply(Op.batchForget, node: 1, le32(1) + le32(0) + le64(node2) + le64(1)) == 0)
        #expect(harness.call(Op.getattr, node: node2).error == GuestErrno.noEnt)
    }

    @Test("The reset drops every node and handle")
    func resetDropsState() throws {
        let sandbox = try ShareSandbox()
        try sandbox.put("x", at: sandbox.share.appendingPathComponent("f.txt"))
        let harness = try FuseHarness(share: sandbox.share)
        let node = harness.entry(harness.call(Op.lookup, cstr("f.txt")))
        harness.fs.reset()
        #expect(harness.call(Op.getattr, node: node).error == GuestErrno.noEnt)
    }

    @Test("Host errno values are translated to Linux numbers, with EIO for the unknown")
    func errnoTranslation() {
        #expect(VirtioFS.linuxErrno(fromHost: ENOTEMPTY) == 39)
        #expect(VirtioFS.linuxErrno(fromHost: ENAMETOOLONG) == 36)
        #expect(VirtioFS.linuxErrno(fromHost: ENOSYS) == 38)
        #expect(VirtioFS.linuxErrno(fromHost: ELOOP) == 40)
        #expect(VirtioFS.linuxErrno(fromHost: ENOTSUP) == 95)
        #expect(VirtioFS.linuxErrno(fromHost: EDQUOT) == 122)
        #expect(VirtioFS.linuxErrno(fromHost: EAGAIN) == 11)
        #expect(VirtioFS.linuxErrno(fromHost: 9999) == 5)
    }

    @Test("FUSE_READ and FUSE_WRITE handle multi-descriptor scatter-gather chains and short EOF reads")
    func scatterGatherReadWrite() throws {
        let sandbox = try ShareSandbox()
        let harness = try FuseHarness(share: sandbox.share)

        let created = harness.call(Op.create, le32(0o2 | 0o100) + le32(0o644) + le32(0) + le32(0) + cstr("sg.bin"))
        #expect(created.error == 0)
        let node = harness.entry(created)
        let fh = u64(created.body, 128)

        let part1 = [UInt8](repeating: 0xAB, count: 5000)
        let part2 = [UInt8](repeating: 0xCD, count: 7000)
        let expected = part1 + part2
        // fuse_write_in is 40 bytes: fh (8), offset (8), size (4), write_flags (4), lock_owner (8), flags (4), padding (4)
        let writeHeader = le64(fh) + le64(0) + le32(UInt32(expected.count)) + le32(0) + le64(0) + le32(0) + le32(0)
        let writeReply = harness.callScatter(
            Op.write, node: node,
            readableChunks: [writeHeader, part1, part2],
            writableSizes: [16, 8]
        )
        #expect(writeReply.error == 0)
        #expect(u32(writeReply.body, 0) == UInt32(expected.count))

        // Read back across split header + 3 data descriptors.
        let readReply = harness.callScatter(
            Op.read, node: node,
            readableChunks: [readIn(fh: fh, offset: 0, size: UInt32(expected.count))],
            writableSizes: [16, 4096, 4096, 4096]
        )
        #expect(readReply.error == 0)
        #expect(readReply.length == 16 + expected.count)
        #expect(readReply.body == expected)

        // Read with the 16-byte FUSE out-header split across two 8-byte descriptors + partial EOF.
        let eofReply = harness.callScatter(
            Op.read, node: node,
            readableChunks: [readIn(fh: fh, offset: UInt64(expected.count - 100), size: 500)],
            writableSizes: [8, 8, 256, 256]
        )
        #expect(eofReply.error == 0)
        #expect(eofReply.length == 16 + 100)
        #expect(eofReply.body == Array(expected.suffix(100)))

        _ = harness.call(Op.release, node: node, releaseIn(fh: fh))
    }
}
