import Foundation

/// Backend for a virtio-fs device (virtio 1.2, section 5.11) that shares one host
/// directory with the guest. The guest driver speaks FUSE (protocol 7.31) over the
/// request queue; this backend serves the operations a Windows guest needs.
///
/// The guest may be hostile, so the host is reached only through file descriptors:
/// the share root is opened once, and every path is resolved relative to a
/// directory descriptor that was opened with `O_NOFOLLOW_ANY`, so no symlink
/// anywhere on the way is followed. Names are single components (no `/`, `.`,
/// `..`, empty, or longer than 255 bytes). A symlink is reported as a symlink and
/// its target is returned as text by READLINK, never resolved on the host.
///
/// Nodes are the guest's view of the host tree: node 1 is the share root, and every
/// other node maps to a path relative to it. Handles map to host descriptors.
/// Everything is served synchronously on the thread that notified the queue.
public final class VirtioFS: VirtioDeviceBackend, @unchecked Sendable {
    /// Errors raised while creating the backend.
    public enum StartError: Error, Equatable {
        /// The share directory could not be opened; the value is the host errno.
        case shareUnavailable(Int32)
    }

    /// Linux numbers of the errors the guest sees.
    private enum LinuxErrno {
        static let perm: Int32 = 1
        static let noEnt: Int32 = 2
        static let io: Int32 = 5
        static let badF: Int32 = 9
        static let notDir: Int32 = 20
        static let isDir: Int32 = 21
        static let inval: Int32 = 22
        static let roFS: Int32 = 30
        static let nameTooLong: Int32 = 36
        static let noSys: Int32 = 38
    }

    /// FUSE opcodes (Linux include/uapi/linux/fuse.h).
    private enum Opcode {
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
        static let interrupt: UInt32 = 36
        static let open: UInt32 = 14
        static let read: UInt32 = 15
        static let write: UInt32 = 16
        static let statfs: UInt32 = 17
        static let release: UInt32 = 18
        static let fsync: UInt32 = 20
        static let flush: UInt32 = 25
        static let initialise: UInt32 = 26
        static let destroy: UInt32 = 38
        static let opendir: UInt32 = 27
        static let readdir: UInt32 = 28
        static let releasedir: UInt32 = 29
        static let fsyncdir: UInt32 = 30
        static let access: UInt32 = 34
        static let create: UInt32 = 35
        static let batchForget: UInt32 = 42
        static let readdirplus: UInt32 = 44
        static let rename2: UInt32 = 45
    }

    /// Feature bits of `fuse_init_out.flags` that this backend implements and offers.
    private enum InitFlag {
        static let doReaddirplus: UInt32 = 1 << 13
        static let maxPages: UInt32 = 1 << 22
    }

    /// `FATTR_*` valid bits of `fuse_setattr_in`.
    private enum SetattrValid {
        static let mode: UInt32 = 1 << 0
        static let uid: UInt32 = 1 << 1
        static let gid: UInt32 = 1 << 2
        static let size: UInt32 = 1 << 3
        static let atime: UInt32 = 1 << 4
        static let mtime: UInt32 = 1 << 5
        static let atimeNow: UInt32 = 1 << 7
        static let mtimeNow: UInt32 = 1 << 8
    }

    /// Sizes of the fixed FUSE structures, in bytes.
    private enum Size {
        static let inHeader = 40
        static let outHeader = 16
        static let attr = 88
        static let entryOut = 128
        static let attrOut = 104
        static let openOut = 16
        static let direntHeader = 24
        static let setattrIn = 88
        static let readIn = 40
        static let writeIn = 40
        static let createIn = 16
        static let statfsOut = 80
        static let initOut = 64
    }

    /// Largest read or write served in one request, and the largest chain walked.
    private static let maxTransfer = 1 << 20
    private static let maxChainBytes = 4 << 20
    /// Maximum write size advertised in INIT.
    private static let maxWrite: UInt32 = 131_072

    /// Darwin flags that the host side needs (not visible in the Darwin headers
    /// as Swift constants, so they are spelled out here).
    private static let oNoFollowAny: Int32 = 0x2000_0000     // sys/fcntl.h, O_NOFOLLOW_ANY
    private static let atSymlinkNoFollow: Int32 = 0x0020     // AT_SYMLINK_NOFOLLOW
    private static let atRemoveDir: Int32 = 0x0080           // AT_REMOVEDIR

    /// The tag and `num_request_queues`, the whole device-specific configuration.
    private static let configBytes: [UInt8] = {
        var bytes = [UInt8](repeating: 0, count: 36)
        let tag = Array("share".utf8)
        bytes.replaceSubrange(0..<tag.count, with: tag)
        bytes += [1, 0, 0, 0]
        return bytes
    }()

    /// A failed request, carrying the Linux errno to report.
    private struct FuseFailure: Error {
        let errno: Int32
    }

    /// What a request produced: a body for the reply, an errno, or nothing at all.
    private enum Outcome {
        case reply([UInt8])
        case error(Int32)
        case noReply
    }

    private struct DirectoryEntry {
        let name: String
        let type: UInt32
        let inode: UInt64
    }

    private struct Handle {
        let fd: Int32
        /// The node the handle was opened on, and its path relative to the share.
        let node: UInt64
        let path: String
        /// The entries of a directory, read when it was opened; nil for a file.
        let directory: [DirectoryEntry]?
    }

    private let memory: GuestMemory
    private let readOnly: Bool
    private let rootFD: Int32
    private let lock = NSLock()
    /// Optional dedicated I/O worker thread so FUSE syscalls never run under `dataAbortLock`.
    private let workerPool: NVMeWorkerPool?
    private let asyncCondition = NSCondition()
    private var usedRingSignal: ((Int) -> Void)?
    private var asyncScheduled = false
    private var asyncRunning = false
    private var asyncPendingQueues: [VirtQueue?] = [nil, nil]
    private var asyncGeneration: UInt64 = 0

    /// Path of each node, relative to the share root. Node 1 is the root.
    private var paths: [UInt64: String] = [VirtioFS.rootNode: ""]
    /// The node of each path, the inverse of `paths`.
    private var nodeIDs: [String: UInt64] = ["": VirtioFS.rootNode]
    /// Lookup counts; a node is forgotten when its count falls to zero.
    private var lookupCounts: [UInt64: UInt64] = [:]
    private var nextNodeID: UInt64 = 2
    private var handles: [UInt64: Handle] = [:]
    private var nextHandle: UInt64 = 1
    /// How many OPEN requests have been logged; the first few are printed for diagnosis.
    private var openLogCount = 0

    private var requestCount: UInt64 = 0
    private var errorCount: UInt64 = 0
    private var unknownOpcodes: Set<UInt32> = []

    private static let rootNode: UInt64 = 1

    /// Opens the share directory. The directory itself may be reached through a
    /// symlink chosen by the user; only the guest's paths are confined.
    /// Pass `asynchronous: true` to offload FUSE syscalls onto a dedicated `.userInitiated`
    /// worker thread so they do not hold `dataAbortLock`.
    public init(shareRoot: String, readOnly: Bool, memory: GuestMemory, asynchronous: Bool = false) throws {
        let fd = Darwin.open(shareRoot, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else {
            throw StartError.shareUnavailable(errno)
        }
        rootFD = fd
        self.readOnly = readOnly
        self.memory = memory
        self.workerPool = asynchronous ? NVMeWorkerPool(threadCount: 1) : nil
    }

    deinit {
        for handle in handles.values {
            close(handle.fd)
        }
        close(rootFD)
    }

    // MARK: - VirtioDeviceBackend

    public var deviceType: UInt16 { 26 } // VIRTIO_ID_FS

    /// No device-specific feature bits.
    public var deviceFeatures: UInt64 { 0 }

    /// Queue 0 is the high priority queue (FORGET), queue 1 the request queue.
    public var queueCount: Int { 2 }

    public var maxQueueSize: UInt16 { 256 }

    /// PCI class code of a mass storage other controller, as the device has always reported.
    public var pciClassCode: UInt32 { 0x01_80_00 }

    public var pciSubsystemID: UInt16 { 0x1100 }

    /// The tag (36 bytes, NUL padded) followed by `num_request_queues`, read only.
    public func readConfig(offset: Int, size: Int) -> UInt64 {
        guard offset >= 0, size > 0, size <= 8 else { return 0 }
        var value: UInt64 = 0
        for index in 0..<size where offset + index < Self.configBytes.count {
            value |= UInt64(Self.configBytes[offset + index]) << (8 * UInt64(index))
        }
        return value
    }

    /// The device-specific configuration space is read only.
    public func writeConfig(offset: Int, size: Int, value: UInt64) {
        _ = offset
        _ = size
        _ = value
    }

    public func connectUsedRingSignal(_ signal: @escaping (Int) -> Void) {
        asyncCondition.lock()
        usedRingSignal = signal
        asyncCondition.unlock()
    }

    /// Serves every available chain on the queue. Returns true when at least one
    /// chain was placed on the used ring synchronously. When `asynchronous` is
    /// enabled, enqueues the drain onto the worker thread and returns false
    /// immediately so `dataAbortLock` is not held during FUSE I/O.
    public func processQueue(index: Int, queue: VirtQueue) -> Bool {
        guard index == 0 || index == 1 else { return false }
        guard let workerPool else {
            return processQueueSynchronously(queue)
        }
        asyncCondition.lock()
        asyncPendingQueues[index] = queue
        let shouldSubmit = !asyncScheduled
        let generation = asyncGeneration
        if shouldSubmit {
            asyncScheduled = true
        }
        asyncCondition.unlock()
        if shouldSubmit {
            workerPool.submit { [weak self] in
                self?.drainAsync(generation: generation)
            }
        }
        return false
    }

    private func processQueueSynchronously(_ queue: VirtQueue) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        var served = false
        while true {
            let chain: DescriptorChain
            do {
                guard let next = try queue.popAvailable() else { break }
                chain = next
            } catch {
                // A broken chain stops the queue until the driver resets it.
                break
            }
            let written = serve(chain)
            do {
                try queue.pushUsed(head: chain.head, writtenLength: written)
            } catch {
                break
            }
            served = true
        }
        return served
    }

    private func drainAsync(generation: UInt64) {
        while true {
            asyncCondition.lock()
            guard generation == asyncGeneration else {
                asyncScheduled = false
                asyncRunning = false
                asyncCondition.broadcast()
                asyncCondition.unlock()
                return
            }
            let queue0 = asyncPendingQueues[0]
            let queue1 = asyncPendingQueues[1]
            asyncPendingQueues[0] = nil
            asyncPendingQueues[1] = nil
            if queue0 == nil && queue1 == nil {
                asyncScheduled = false
                asyncRunning = false
                asyncCondition.broadcast()
                asyncCondition.unlock()
                return
            }
            asyncRunning = true
            let signal = usedRingSignal
            asyncCondition.unlock()

            if let queue0, processQueueSynchronously(queue0) {
                signal?(0)
            }
            if let queue1, processQueueSynchronously(queue1) {
                signal?(1)
            }
        }
    }

    /// Forgets every node and closes every handle, as a device reset does.
    public func reset() {
        asyncCondition.lock()
        asyncGeneration &+= 1
        asyncPendingQueues[0] = nil
        asyncPendingQueues[1] = nil
        while asyncRunning {
            asyncCondition.wait()
        }
        asyncCondition.unlock()

        lock.lock()
        defer { lock.unlock() }
        dropAllStateLocked()
    }

    /// One line for the exit summary.
    public func summary() -> String {
        lock.lock()
        defer { lock.unlock() }
        let unknown = unknownOpcodes.sorted().map(String.init).joined(separator: ",")
        return "virtio-fs: requests=\(requestCount) errors=\(errorCount)"
            + " open handles=\(handles.count) nodes=\(paths.count)"
            + " unknown opcodes=[\(unknown)]"
    }

    // MARK: - Host errno translation

    /// Linux errno for a Darwin errno; anything unmapped is EIO.
    static func linuxErrno(fromHost code: Int32) -> Int32 {
        switch code {
        case EPERM: return 1
        case ENOENT: return 2
        case EINTR: return 4
        case EIO: return 5
        case ENXIO: return 6
        case E2BIG: return 7
        case EBADF: return 9
        case EAGAIN: return 11
        case ENOMEM: return 12
        case EACCES: return 13
        case EFAULT: return 14
        case EBUSY: return 16
        case EEXIST: return 17
        case EXDEV: return 18
        case ENODEV: return 19
        case ENOTDIR: return 20
        case EISDIR: return 21
        case EINVAL: return 22
        case ENFILE: return 23
        case EMFILE: return 24
        case ENOTTY: return 25
        case ETXTBSY: return 26
        case EFBIG: return 27
        case ENOSPC: return 28
        case ESPIPE: return 29
        case EROFS: return 30
        case EMLINK: return 31
        case EPIPE: return 32
        case EDEADLK: return 35
        case ENAMETOOLONG: return 36
        case ENOSYS: return 38
        case ENOTEMPTY: return 39
        case ELOOP: return 40
        case ENODATA: return 61
        case EOVERFLOW: return 75
        case EILSEQ: return 84
        case ENOTSUP, EOPNOTSUPP: return 95
        case ETIMEDOUT: return 110
        case EDQUOT: return 122
        default: return 5
        }
    }

    /// Darwin open flags for the Linux `open` flags a guest sends. Only the access mode,
    /// O_CREAT, O_EXCL, O_TRUNC, O_APPEND and O_NONBLOCK are acted on, and those have the
    /// same values on arm64 and x86. O_DIRECTORY, O_NOFOLLOW and O_LARGEFILE differ
    /// between the two (and overlap), so they are ignored: directories go through
    /// OPENDIR, and the host always adds O_NOFOLLOW_ANY.
    static func hostOpenFlags(linux: UInt32) -> Int32 {
        var flags: Int32
        switch linux & 3 {
        case 1: flags = O_WRONLY
        case 2: flags = O_RDWR
        default: flags = O_RDONLY
        }
        if linux & 0o100 != 0 { flags |= O_CREAT }
        if linux & 0o200 != 0 { flags |= O_EXCL }
        if linux & 0o1000 != 0 { flags |= O_TRUNC }
        if linux & 0o2000 != 0 { flags |= O_APPEND }
        if linux & 0o4000 != 0 { flags |= O_NONBLOCK }
        return flags
    }

    // MARK: - Virtqueue chains

    /// Serves one chain and returns the number of bytes written into it.
    private func serve(_ chain: DescriptorChain) -> UInt32 {
        requestCount &+= 1
        let prefixLimit = Size.inHeader + Size.writeIn
        guard let (prefix, totalReadable) = gatherReadablePrefix(chain.buffers, limit: prefixLimit),
              prefix.count >= Size.inHeader else {
            return 0
        }

        let length = Int(field32(prefix, 0))
        let opcode = field32(prefix, 4)
        let unique = field64(prefix, 8)
        let nodeID = field64(prefix, 16)
        let end = min(max(length, Size.inHeader), totalReadable)

        // Zero-copy fast paths for file I/O: read/write directly between the host file
        // descriptor and guest RAM descriptors without allocating 1 MiB scratch buffers.
        if opcode == Opcode.read {
            return serveDirectRead(prefix: prefix, end: end, unique: unique, buffers: chain.buffers)
        }
        if opcode == Opcode.write {
            return serveDirectWrite(prefix: prefix, end: end, unique: unique, buffers: chain.buffers)
        }

        guard let request = gatherReadable(chain.buffers), request.count >= Size.inHeader else { return 0 }
        let body = Array(request[Size.inHeader..<end])

        // FORGET and INTERRUPT are never answered, whatever happens to them.
        if opcode == Opcode.forget || opcode == Opcode.batchForget || opcode == Opcode.interrupt {
            _ = perform(opcode: opcode, nodeID: nodeID, body: body)
            return 0
        }

        let reply: [UInt8]
        switch perform(opcode: opcode, nodeID: nodeID, body: body) {
        case .noReply:
            return 0
        case .error(let code):
            errorCount &+= 1
            reply = header(length: Size.outHeader, error: -code, unique: unique)
        case .reply(let payload):
            reply = header(length: Size.outHeader + payload.count, error: 0, unique: unique) + payload
        }
        return scatterToWritable(reply, into: chain.buffers)
    }

    /// Reads up to `limit` bytes from the device-readable buffers and returns the total
    /// readable byte count, or nil when the chain exceeds `maxChainBytes` or is unreadable.
    private func gatherReadablePrefix(_ buffers: [VirtQueueBuffer], limit: Int) -> ([UInt8], Int)? {
        var prefix: [UInt8] = []
        prefix.reserveCapacity(limit)
        var total = 0
        for buffer in buffers where !buffer.deviceWritable && buffer.length > 0 {
            let count = Int(buffer.length)
            guard total + count <= Self.maxChainBytes else { return nil }
            if prefix.count < limit {
                let take = min(count, limit - prefix.count)
                guard let pointer = memory.pointer(at: buffer.address, length: take) else { return nil }
                prefix.append(contentsOf: UnsafeRawBufferPointer(start: pointer, count: take))
            }
            total += count
        }
        return (prefix, total)
    }

    /// Concatenates the device-readable buffers, or nil when they are too large or unreadable.
    private func gatherReadable(_ buffers: [VirtQueueBuffer]) -> [UInt8]? {
        var bytes: [UInt8] = []
        for buffer in buffers where !buffer.deviceWritable && buffer.length > 0 {
            let count = Int(buffer.length)
            guard bytes.count + count <= Self.maxChainBytes,
                  let pointer = memory.pointer(at: buffer.address, length: count) else {
                return nil
            }
            bytes.append(contentsOf: UnsafeRawBufferPointer(start: pointer, count: count))
        }
        return bytes
    }

    /// Copies the reply into the device-writable buffers and returns the bytes placed.
    private func scatterToWritable(_ bytes: [UInt8], into buffers: [VirtQueueBuffer]) -> UInt32 {
        guard !bytes.isEmpty else { return 0 }
        var offset = 0
        for buffer in buffers where buffer.deviceWritable && buffer.length > 0 && offset < bytes.count {
            let count = min(Int(buffer.length), bytes.count - offset)
            guard let pointer = memory.pointer(at: buffer.address, length: count) else { break }
            bytes.withUnsafeBytes { source in
                pointer.copyMemory(from: source.baseAddress!.advanced(by: offset), byteCount: count)
            }
            offset += count
        }
        return UInt32(offset)
    }

    /// Zero-copy `FUSE_READ`: `pread`s directly into the guest's writable descriptors
    /// after the 16-byte FUSE out-header, then writes the out-header.
    private func serveDirectRead(prefix: [UInt8], end: Int, unique: UInt64, buffers: [VirtQueueBuffer]) -> UInt32 {
        do {
            let bodyLength = end - Size.inHeader
            guard bodyLength >= 20, prefix.count >= Size.inHeader + 20 else {
                throw FuseFailure(errno: LinuxErrno.inval)
            }
            let fh = field64(prefix, Size.inHeader)
            let offset = field64(prefix, Size.inHeader + 8)
            let size = min(Int(field32(prefix, Size.inHeader + 16)), Self.maxTransfer)
            let handle = try openHandle(fh)
            guard handle.directory == nil else { throw FuseFailure(errno: LinuxErrno.isDir) }
            guard offset <= UInt64(Int64.max) else { throw FuseFailure(errno: LinuxErrno.inval) }

            var headerSkipped = 0
            var totalRead = 0
            var reachedEOF = false

            for buffer in buffers where buffer.deviceWritable && buffer.length > 0 {
                let bufLen = Int(buffer.length)
                var bufOffset = 0
                if headerSkipped < Size.outHeader {
                    let skip = min(bufLen, Size.outHeader - headerSkipped)
                    headerSkipped += skip
                    bufOffset = skip
                }
                guard bufOffset < bufLen, totalRead < size, !reachedEOF else { continue }
                let want = min(bufLen - bufOffset, size - totalRead)
                guard let destination = memory.pointer(at: buffer.address + UInt64(bufOffset), length: want) else {
                    break
                }
                var filled = 0
                while filled < want {
                    let result = pread(handle.fd, destination.advanced(by: filled),
                                       want - filled, off_t(offset) + off_t(totalRead))
                    if result < 0 {
                        if errno == EINTR { continue }
                        throw hostFailure()
                    }
                    if result == 0 {
                        reachedEOF = true
                        break
                    }
                    filled += result
                    totalRead += result
                }
                if reachedEOF { break }
            }

            let outHeader = header(length: Size.outHeader + totalRead, error: 0, unique: unique)
            let headerWritten = Int(scatterToWritable(outHeader, into: buffers))
            return UInt32(headerWritten + totalRead)
        } catch let failure as FuseFailure {
            errorCount &+= 1
            return scatterToWritable(header(length: Size.outHeader, error: -failure.errno, unique: unique),
                                     into: buffers)
        } catch {
            errorCount &+= 1
            return scatterToWritable(header(length: Size.outHeader, error: -LinuxErrno.io, unique: unique),
                                     into: buffers)
        }
    }

    /// Zero-copy `FUSE_WRITE`: `pwrite`s directly from the guest's readable descriptors
    /// after the FUSE in-header and `fuse_write_in` header.
    private func serveDirectWrite(prefix: [UInt8], end: Int, unique: UInt64, buffers: [VirtQueueBuffer]) -> UInt32 {
        do {
            try refuseIfReadOnly()
            let headerBytes = Size.inHeader + Size.writeIn
            guard prefix.count >= headerBytes, end >= headerBytes else {
                throw FuseFailure(errno: LinuxErrno.inval)
            }
            let fh = field64(prefix, Size.inHeader)
            let offset = field64(prefix, Size.inHeader + 8)
            let size = Int(field32(prefix, Size.inHeader + 16))
            guard end - Size.inHeader >= Size.writeIn + size, size <= Self.maxTransfer else {
                throw FuseFailure(errno: LinuxErrno.inval)
            }
            guard offset <= UInt64(Int64.max) else { throw FuseFailure(errno: LinuxErrno.inval) }
            let handle = try openHandle(fh)
            guard handle.directory == nil else { throw FuseFailure(errno: LinuxErrno.isDir) }

            var skipped = 0
            var totalWritten = 0
            var stopped = false

            for buffer in buffers where !buffer.deviceWritable && buffer.length > 0 {
                let bufLen = Int(buffer.length)
                var bufOffset = 0
                if skipped < headerBytes {
                    let skip = min(bufLen, headerBytes - skipped)
                    skipped += skip
                    bufOffset = skip
                }
                guard bufOffset < bufLen, totalWritten < size, !stopped else { continue }
                let chunkLen = min(bufLen - bufOffset, size - totalWritten)
                guard let source = memory.pointer(at: buffer.address + UInt64(bufOffset), length: chunkLen) else {
                    throw FuseFailure(errno: LinuxErrno.io)
                }
                var written = 0
                while written < chunkLen {
                    let result = pwrite(handle.fd, source.advanced(by: written),
                                        chunkLen - written, off_t(offset) + off_t(totalWritten))
                    if result < 0 {
                        if errno == EINTR { continue }
                        throw hostFailure()
                    }
                    if result == 0 {
                        stopped = true
                        break
                    }
                    written += result
                    totalWritten += result
                }
                if stopped { break }
            }

            var reply = header(length: Size.outHeader + 8, error: 0, unique: unique)
            append32(UInt32(totalWritten), to: &reply)
            append32(0, to: &reply)
            return scatterToWritable(reply, into: buffers)
        } catch let failure as FuseFailure {
            errorCount &+= 1
            return scatterToWritable(header(length: Size.outHeader, error: -failure.errno, unique: unique),
                                     into: buffers)
        } catch {
            errorCount &+= 1
            return scatterToWritable(header(length: Size.outHeader, error: -LinuxErrno.io, unique: unique),
                                     into: buffers)
        }
    }

    private func header(length: Int, error: Int32, unique: UInt64) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Size.outHeader)
        append32(UInt32(length), to: &bytes)
        append32(UInt32(bitPattern: error), to: &bytes)
        append64(unique, to: &bytes)
        return bytes
    }

    // MARK: - Dispatch

    private func perform(opcode: UInt32, nodeID: UInt64, body: [UInt8]) -> Outcome {
        do {
            return try dispatch(opcode: opcode, nodeID: nodeID, body: body)
        } catch let failure as FuseFailure {
            return .error(failure.errno)
        } catch {
            return .error(LinuxErrno.io)
        }
    }

    private func dispatch(opcode: UInt32, nodeID: UInt64, body: [UInt8]) throws -> Outcome {
        switch opcode {
        case Opcode.initialise:
            return try initialise(body)
        case Opcode.destroy:
            dropAllStateLocked()
            return .reply([])
        case Opcode.forget:
            forget(node: nodeID, count: try u64(body, 0))
            return .noReply
        case Opcode.batchForget:
            let count = try u32(body, 0)
            for index in 0..<Int(count) {
                let at = 8 + index * 16
                let node = try u64(body, at)
                let count = try u64(body, at + 8)
                forget(node: node, count: count)
            }
            return .noReply
        case Opcode.interrupt:
            return .noReply
        case Opcode.lookup:
            return try lookup(parent: nodeID, body: body)
        case Opcode.getattr:
            return try getattr(node: nodeID)
        case Opcode.setattr:
            return try setAttributes(node: nodeID, body: body)
        case Opcode.readlink:
            return try readLink(node: nodeID)
        case Opcode.symlink:
            // Creating symlinks in the share is refused: a link is only ever read.
            throw FuseFailure(errno: LinuxErrno.perm)
        case Opcode.mkdir:
            return try makeDirectory(parent: nodeID, body: body)
        case Opcode.unlink:
            return try removeEntry(parent: nodeID, name: cString(body, from: 0), directory: false)
        case Opcode.rmdir:
            return try removeEntry(parent: nodeID, name: cString(body, from: 0), directory: true)
        case Opcode.rename:
            let target = try u64(body, 0)
            let (from, to) = try twoNames(body, from: 8)
            return try renameNode(from: nodeID, fromName: from, to: target, toName: to)
        case Opcode.rename2:
            let target = try u64(body, 0)
            guard try u32(body, 8) == 0 else { throw FuseFailure(errno: LinuxErrno.inval) }
            let (from, to) = try twoNames(body, from: 16)
            return try renameNode(from: nodeID, fromName: from, to: target, toName: to)
        case Opcode.open:
            return try openFile(node: nodeID, body: body)
        case Opcode.read:
            return try readFile(body: body)
        case Opcode.write:
            return try writeFile(body: body)
        case Opcode.statfs:
            return try statFilesystem()
        case Opcode.release, Opcode.releasedir:
            return try releaseHandle(body: body)
        case Opcode.fsync, Opcode.fsyncdir, Opcode.flush:
            return try syncHandle(body: body)
        case Opcode.opendir:
            return try openDirectoryHandle(node: nodeID)
        case Opcode.readdir:
            return try readDirectory(body: body, plus: false)
        case Opcode.readdirplus:
            return try readDirectory(body: body, plus: true)
        case Opcode.access:
            return try checkAccess(node: nodeID, body: body)
        case Opcode.create:
            return try createFile(parent: nodeID, body: body)
        default:
            if unknownOpcodes.insert(opcode).inserted {
                print("[v4f] virtio-fs: unknown FUSE opcode \(opcode) answered with ENOSYS")
            }
            throw FuseFailure(errno: LinuxErrno.noSys)
        }
    }

    // MARK: - Session

    private func initialise(_ body: [UInt8]) throws -> Outcome {
        let maxReadahead = try u32(body, 8)
        let guestFlags = try u32(body, 12)
        let flags = guestFlags & (InitFlag.maxPages | InitFlag.doReaddirplus)
        let maxPages: UInt16 = flags & InitFlag.maxPages != 0 ? 32 : 0

        var out: [UInt8] = []
        out.reserveCapacity(Size.initOut)
        append32(7, to: &out)                  // major
        append32(31, to: &out)                 // minor
        append32(maxReadahead, to: &out)
        append32(flags, to: &out)
        append16(0, to: &out)                  // max_background
        append16(0, to: &out)                  // congestion_threshold
        append32(Self.maxWrite, to: &out)
        append32(1, to: &out)                  // time_gran (nanoseconds)
        append16(maxPages, to: &out)
        append16(0, to: &out)                  // map_alignment
        out += [UInt8](repeating: 0, count: 32)
        return .reply(out)
    }

    /// Drops every node except the root and closes every handle.
    private func dropAllStateLocked() {
        for handle in handles.values {
            close(handle.fd)
        }
        handles.removeAll()
        paths = [Self.rootNode: ""]
        nodeIDs = ["": Self.rootNode]
        lookupCounts.removeAll()
        nextNodeID = 2
        nextHandle = 1
    }

    private func forget(node: UInt64, count: UInt64) {
        guard node != Self.rootNode, paths[node] != nil else { return }
        let remaining = (lookupCounts[node] ?? 0) > count ? (lookupCounts[node] ?? 0) - count : 0
        if remaining > 0 {
            lookupCounts[node] = remaining
            return
        }
        lookupCounts[node] = nil
        if let path = paths.removeValue(forKey: node) {
            nodeIDs[path] = nil
        }
    }

    // MARK: - Nodes and paths

    private func path(of node: UInt64) throws -> String {
        guard let path = paths[node] else { throw FuseFailure(errno: LinuxErrno.noEnt) }
        return path
    }

    /// The node for a path, allocated when the path is first seen.
    private func nodeID(for path: String) -> UInt64 {
        if let existing = nodeIDs[path] { return existing }
        let node = nextNodeID
        nextNodeID += 1
        paths[node] = path
        nodeIDs[path] = node
        return node
    }

    private func join(_ directory: String, _ name: String) -> String {
        directory.isEmpty ? name : directory + "/" + name
    }

    /// Opens a directory of the share by its path, refusing any symlink on the way.
    private func openDirectory(_ path: String) throws -> Int32 {
        let target = path.isEmpty ? "." : path
        let fd = openat(rootFD, target, O_RDONLY | O_DIRECTORY | Self.oNoFollowAny)
        guard fd >= 0 else { throw hostFailure() }
        return fd
    }

    /// The directory that holds a node and the node's own name in it. The caller
    /// owns the returned descriptor and must close it.
    private func locate(_ node: UInt64) throws -> (directory: Int32, leaf: String, path: String) {
        let full = try path(of: node)
        if full.isEmpty {
            return (try openDirectory(""), ".", "")
        }
        let parts = Self.split(full)
        return (try openDirectory(parts.directory), parts.leaf, full)
    }

    /// Validates a single path component supplied by the guest.
    private func checkName(_ bytes: [UInt8]) throws -> String {
        guard !bytes.isEmpty, bytes != [0x2E], bytes != [0x2E, 0x2E], !bytes.contains(0x2F) else {
            throw FuseFailure(errno: LinuxErrno.inval)
        }
        guard bytes.count <= 255 else { throw FuseFailure(errno: LinuxErrno.nameTooLong) }
        guard let name = String(validating: bytes, as: UTF8.self) else {
            throw FuseFailure(errno: LinuxErrno.inval)
        }
        return name
    }

    private func hostFailure() -> FuseFailure {
        let code = errno
        return FuseFailure(errno: Self.linuxErrno(fromHost: code))
    }

    /// `fstatat` without following the leaf: the attributes of the link, not its target.
    private func statNode(directory: Int32, leaf: String) throws -> stat {
        var status = stat()
        guard fstatat(directory, leaf, &status, Self.atSymlinkNoFollow) == 0 else {
            throw hostFailure()
        }
        return status
    }

    // MARK: - Attribute encoding

    private func attr(node: UInt64, status: stat) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Size.attr)
        append64(node, to: &bytes)                              // ino
        append64(UInt64(max(status.st_size, 0)), to: &bytes)    // size
        append64(UInt64(max(status.st_blocks, 0)), to: &bytes)  // blocks
        append64(UInt64(bitPattern: Int64(status.st_atimespec.tv_sec)), to: &bytes)
        append64(UInt64(bitPattern: Int64(status.st_mtimespec.tv_sec)), to: &bytes)
        append64(UInt64(bitPattern: Int64(status.st_ctimespec.tv_sec)), to: &bytes)
        append32(UInt32(status.st_atimespec.tv_nsec), to: &bytes)
        append32(UInt32(status.st_mtimespec.tv_nsec), to: &bytes)
        append32(UInt32(status.st_ctimespec.tv_nsec), to: &bytes)
        append32(UInt32(status.st_mode), to: &bytes)            // S_IF* bits match Linux
        append32(UInt32(status.st_nlink), to: &bytes)
        append32(UInt32(status.st_uid), to: &bytes)
        append32(UInt32(status.st_gid), to: &bytes)
        append32(UInt32(truncatingIfNeeded: status.st_rdev), to: &bytes)
        append32(UInt32(status.st_blksize), to: &bytes)
        append32(0, to: &bytes)
        return bytes
    }

    /// `fuse_entry_out` for a node, valid for one second.
    private func entryOut(node: UInt64, status: stat) -> [UInt8] {
        var bytes: [UInt8] = []
        append64(node, to: &bytes)
        append64(0, to: &bytes)     // generation
        append64(1, to: &bytes)     // entry_valid
        append64(1, to: &bytes)     // attr_valid
        append32(0, to: &bytes)
        append32(0, to: &bytes)
        return bytes + attr(node: node, status: status)
    }

    private func attrOut(node: UInt64, status: stat) -> [UInt8] {
        var bytes: [UInt8] = []
        append64(1, to: &bytes)     // attr_valid
        append32(0, to: &bytes)
        append32(0, to: &bytes)
        return bytes + attr(node: node, status: status)
    }

    private func openOut(handle: UInt64) -> [UInt8] {
        var bytes: [UInt8] = []
        append64(handle, to: &bytes)
        append32(0, to: &bytes)
        append32(0, to: &bytes)
        return bytes
    }

    // MARK: - Operations: nodes

    private func lookup(parent: UInt64, body: [UInt8]) throws -> Outcome {
        let bytes = try cString(body, from: 0)
        let directoryPath = try path(of: parent)
        // The Windows driver looks up "." (and "..") as real entries. They name the
        // directory and its parent, taken from the node's path, which never holds "..",
        // so they stay inside the share. Mutating operations still refuse these names.
        if bytes == [0x2E] || bytes == [0x2E, 0x2E] {
            let target = bytes.count == 1 ? directoryPath : Self.parentPath(of: directoryPath)
            let directory = try openDirectory(target)
            defer { close(directory) }
            let status = try statNode(directory: directory, leaf: ".")
            let node = nodeID(for: target)
            lookupCounts[node, default: 0] += 1
            return .reply(entryOut(node: node, status: status))
        }
        let name = try checkName(bytes)
        let directory = try openDirectory(directoryPath)
        defer { close(directory) }
        let status = try statNode(directory: directory, leaf: name)
        let node = nodeID(for: join(directoryPath, name))
        lookupCounts[node, default: 0] += 1
        return .reply(entryOut(node: node, status: status))
    }

    private func getattr(node: UInt64) throws -> Outcome {
        let location = try locate(node)
        defer { close(location.directory) }
        let status = try statNode(directory: location.directory, leaf: location.leaf)
        return .reply(attrOut(node: node, status: status))
    }

    private func readLink(node: UInt64) throws -> Outcome {
        let location = try locate(node)
        defer { close(location.directory) }
        var buffer = [CChar](repeating: 0, count: 4096)
        let count = readlinkat(location.directory, location.leaf, &buffer, buffer.count)
        guard count >= 0 else { throw hostFailure() }
        return .reply(buffer[0..<count].map { UInt8(bitPattern: $0) })
    }

    private func setAttributes(node: UInt64, body: [UInt8]) throws -> Outcome {
        guard body.count >= Size.setattrIn else { throw FuseFailure(errno: LinuxErrno.inval) }
        let valid = try u32(body, 0)
        let size = try u64(body, 16)
        let atimeSeconds = try u64(body, 32)
        let mtimeSeconds = try u64(body, 40)
        let atimeNanoseconds = try u32(body, 56)
        let mtimeNanoseconds = try u32(body, 60)
        let mode = try u32(body, 68)

        let changesFile = valid & (SetattrValid.mode | SetattrValid.size | SetattrValid.atime
            | SetattrValid.mtime | SetattrValid.atimeNow | SetattrValid.mtimeNow) != 0
        if readOnly, changesFile || valid & (SetattrValid.uid | SetattrValid.gid) != 0 {
            throw FuseFailure(errno: LinuxErrno.roFS)
        }

        let location = try locate(node)
        defer { close(location.directory) }

        // Only the descriptor of the node itself is changed, opened without following
        // a symlink, so a link is never chmodded or truncated at its target.
        let writing = valid & SetattrValid.size != 0
        let fd = openat(location.directory, location.leaf,
                        (writing ? O_WRONLY : O_RDONLY) | Self.oNoFollowAny)
        guard fd >= 0 else {
            let code = errno
            // A symlink refuses the open. Ownership changes are accepted and ignored.
            if code == ELOOP, !changesFile {
                let status = try statNode(directory: location.directory, leaf: location.leaf)
                return .reply(attrOut(node: node, status: status))
            }
            throw FuseFailure(errno: Self.linuxErrno(fromHost: code))
        }
        defer { close(fd) }

        if valid & SetattrValid.mode != 0 {
            guard fchmod(fd, mode_t(mode & 0o7777)) == 0 else { throw hostFailure() }
        }
        if valid & SetattrValid.size != 0 {
            guard size <= UInt64(Int64.max) else { throw FuseFailure(errno: LinuxErrno.inval) }
            guard ftruncate(fd, off_t(size)) == 0 else { throw hostFailure() }
        }
        if valid & (SetattrValid.atime | SetattrValid.atimeNow | SetattrValid.mtime | SetattrValid.mtimeNow) != 0 {
            let now = Int(UTIME_NOW)
            let omit = Int(UTIME_OMIT)
            var times = [timespec](repeating: timespec(tv_sec: 0, tv_nsec: omit), count: 2)
            if valid & SetattrValid.atimeNow != 0 {
                times[0].tv_nsec = now
            } else if valid & SetattrValid.atime != 0 {
                times[0] = timespec(tv_sec: Int(atimeSeconds), tv_nsec: Int(atimeNanoseconds))
            }
            if valid & SetattrValid.mtimeNow != 0 {
                times[1].tv_nsec = now
            } else if valid & SetattrValid.mtime != 0 {
                times[1] = timespec(tv_sec: Int(mtimeSeconds), tv_nsec: Int(mtimeNanoseconds))
            }
            guard futimens(fd, times) == 0 else { throw hostFailure() }
        }

        var status = stat()
        guard fstat(fd, &status) == 0 else { throw hostFailure() }
        return .reply(attrOut(node: node, status: status))
    }

    private func checkAccess(node: UInt64, body: [UInt8]) throws -> Outcome {
        let mask = try u32(body, 0)
        // Write access to a read only share is refused before anything is looked at.
        if readOnly, mask & 2 != 0 { throw FuseFailure(errno: LinuxErrno.roFS) }
        let location = try locate(node)
        defer { close(location.directory) }
        _ = try statNode(directory: location.directory, leaf: location.leaf)
        return .reply([])
    }

    // MARK: - Operations: creating and removing

    private func makeDirectory(parent: UInt64, body: [UInt8]) throws -> Outcome {
        try refuseIfReadOnly()
        let mode = try u32(body, 0)
        let umask = try u32(body, 4)
        let name = try checkName(cString(body, from: 8))
        let directoryPath = try path(of: parent)
        let directory = try openDirectory(directoryPath)
        defer { close(directory) }
        guard mkdirat(directory, name, mode_t((mode & ~umask) & 0o7777)) == 0 else { throw hostFailure() }
        let status = try statNode(directory: directory, leaf: name)
        let node = nodeID(for: join(directoryPath, name))
        lookupCounts[node, default: 0] += 1
        return .reply(entryOut(node: node, status: status))
    }

    private func removeEntry(parent: UInt64, name bytes: [UInt8], directory isDirectory: Bool) throws -> Outcome {
        try refuseIfReadOnly()
        let name = try checkName(bytes)
        let directory = try openDirectory(try path(of: parent))
        defer { close(directory) }
        guard unlinkat(directory, name, isDirectory ? Self.atRemoveDir : 0) == 0 else { throw hostFailure() }
        return .reply([])
    }

    private func createFile(parent: UInt64, body: [UInt8]) throws -> Outcome {
        try refuseIfReadOnly()
        let flags = try u32(body, 0)
        let mode = try u32(body, 4)
        let umask = try u32(body, 8)
        let name = try checkName(cString(body, from: Size.createIn))
        let directoryPath = try path(of: parent)
        let directory = try openDirectory(directoryPath)
        defer { close(directory) }

        let fd = openat(directory, name,
                        Self.hostOpenFlags(linux: flags) | O_CREAT | Self.oNoFollowAny,
                        mode_t((mode & ~umask) & 0o7777))
        guard fd >= 0 else { throw hostFailure() }
        let status: stat
        do {
            status = try fstatChecked(fd)
        } catch {
            close(fd)
            throw error
        }
        let node = nodeID(for: join(directoryPath, name))
        lookupCounts[node, default: 0] += 1
        let handle = addHandle(fd: fd, node: node, path: join(directoryPath, name), directory: nil)
        return .reply(entryOut(node: node, status: status) + openOut(handle: handle))
    }

    private func renameNode(from source: UInt64, fromName: [UInt8], to target: UInt64, toName: [UInt8]) throws -> Outcome {
        try refuseIfReadOnly()
        let fromDirectory = try path(of: source)
        let toDirectory = try path(of: target)
        let fromLeaf = try checkName(fromName)
        let toLeaf = try checkName(toName)
        let fromPath = join(fromDirectory, fromLeaf)
        let toPath = join(toDirectory, toLeaf)
        if fromPath == toPath { return .reply([]) }

        let fromFD = try openDirectory(fromDirectory)
        defer { close(fromFD) }
        let toFD = try openDirectory(toDirectory)
        defer { close(toFD) }
        // renameat does not follow the leaf, and the directories were opened without
        // following symlinks.
        guard renameat(fromFD, fromLeaf, toFD, toLeaf) == 0 else { throw hostFailure() }
        movePathsLocked(from: fromPath, to: toPath)
        return .reply([])
    }

    /// Updates the nodes after a successful rename: a node that sat at the new name
    /// was replaced, and the moved node and its descendants follow the new path.
    private func movePathsLocked(from source: String, to target: String) {
        for (node, path) in paths where path == target || path.hasPrefix(target + "/") {
            paths[node] = nil
            lookupCounts[node] = nil
        }
        for (node, path) in paths where path == source || path.hasPrefix(source + "/") {
            paths[node] = target + String(path.dropFirst(source.count))
        }
        nodeIDs = Dictionary(paths.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
    }

    private func refuseIfReadOnly() throws {
        if readOnly { throw FuseFailure(errno: LinuxErrno.roFS) }
    }

    // MARK: - Operations: files

    private func openFile(node: UInt64, body: [UInt8]) throws -> Outcome {
        let flags = try u32(body, 0)
        if openLogCount < 8 {
            openLogCount += 1
            print("[v4f] virtio-fs: OPEN node=\(node) raw flags=0o\(String(flags, radix: 8))")
        }
        let writes = flags & 3 != 0 || flags & (0o1000 | 0o100 | 0o2000) != 0
        if readOnly, writes { throw FuseFailure(errno: LinuxErrno.roFS) }

        let location = try locate(node)
        defer { close(location.directory) }
        let fd = openat(location.directory, location.leaf,
                        Self.hostOpenFlags(linux: flags) | Self.oNoFollowAny, 0o644)
        guard fd >= 0 else { throw hostFailure() }
        let status: stat
        do {
            status = try fstatChecked(fd)
        } catch {
            close(fd)
            throw error
        }
        if UInt32(status.st_mode) & 0o170000 == 0o040000 {
            close(fd)
            throw FuseFailure(errno: LinuxErrno.isDir)
        }
        return .reply(openOut(handle: addHandle(fd: fd, node: node, path: location.path, directory: nil)))
    }

    private func readFile(body: [UInt8]) throws -> Outcome {
        let fh = try u64(body, 0)
        let offset = try u64(body, 8)
        let size = min(Int(try u32(body, 16)), Self.maxTransfer)
        let handle = try openHandle(fh)
        guard handle.directory == nil else { throw FuseFailure(errno: LinuxErrno.isDir) }
        guard offset <= UInt64(Int64.max) else { throw FuseFailure(errno: LinuxErrno.inval) }

        var buffer = [UInt8](repeating: 0, count: size)
        let count = buffer.withUnsafeMutableBytes { destination in
            pread(handle.fd, destination.baseAddress, size, off_t(offset))
        }
        guard count >= 0 else { throw hostFailure() }
        return .reply(Array(buffer[0..<count]))
    }

    private func writeFile(body: [UInt8]) throws -> Outcome {
        try refuseIfReadOnly()
        let fh = try u64(body, 0)
        let offset = try u64(body, 8)
        let size = Int(try u32(body, 16))
        guard body.count >= Size.writeIn + size, size <= Self.maxTransfer else {
            throw FuseFailure(errno: LinuxErrno.inval)
        }
        guard offset <= UInt64(Int64.max) else { throw FuseFailure(errno: LinuxErrno.inval) }
        let handle = try openHandle(fh)
        guard handle.directory == nil else { throw FuseFailure(errno: LinuxErrno.isDir) }

        let data = Array(body[Size.writeIn..<(Size.writeIn + size)])
        var written = 0
        while written < data.count {
            let result = data.withUnsafeBytes { source in
                pwrite(handle.fd, source.baseAddress!.advanced(by: written),
                       data.count - written, off_t(offset) + off_t(written))
            }
            if result < 0 {
                if errno == EINTR { continue }
                throw hostFailure()
            }
            if result == 0 { break }
            written += result
        }
        var reply: [UInt8] = []
        append32(UInt32(written), to: &reply)
        append32(0, to: &reply)
        return .reply(reply)
    }

    private func releaseHandle(body: [UInt8]) throws -> Outcome {
        let fh = try u64(body, 0)
        guard let handle = handles.removeValue(forKey: fh) else { throw FuseFailure(errno: LinuxErrno.badF) }
        close(handle.fd)
        return .reply([])
    }

    private func syncHandle(body: [UInt8]) throws -> Outcome {
        let handle = try openHandle(try u64(body, 0))
        if handle.directory == nil, fsync(handle.fd) != 0 {
            throw hostFailure()
        }
        return .reply([])
    }

    private func statFilesystem() throws -> Outcome {
        var stats = statvfs()
        guard fstatvfs(rootFD, &stats) == 0 else { throw hostFailure() }
        var out: [UInt8] = []
        out.reserveCapacity(Size.statfsOut)
        append64(UInt64(stats.f_blocks), to: &out)
        append64(UInt64(stats.f_bfree), to: &out)
        append64(UInt64(stats.f_bavail), to: &out)
        append64(UInt64(stats.f_files), to: &out)
        append64(UInt64(stats.f_ffree), to: &out)
        append32(UInt32(stats.f_bsize), to: &out)
        append32(255, to: &out)                  // namelen
        append32(UInt32(stats.f_frsize), to: &out)
        append32(0, to: &out)
        out += [UInt8](repeating: 0, count: 24)  // spare[6]
        return .reply(out)
    }

    // MARK: - Operations: directories

    private func openDirectoryHandle(node: UInt64) throws -> Outcome {
        let location = try locate(node)
        defer { close(location.directory) }
        let fd = openat(location.directory, location.leaf, O_RDONLY | O_DIRECTORY | Self.oNoFollowAny)
        guard fd >= 0 else { throw hostFailure() }

        let scanner = dup(fd)
        guard scanner >= 0, let stream = fdopendir(scanner) else {
            let code = errno
            if scanner >= 0 { close(scanner) }
            close(fd)
            throw FuseFailure(errno: Self.linuxErrno(fromHost: code))
        }
        defer { closedir(stream) }

        var entries: [DirectoryEntry] = []
        while let entry = readdir(stream) {
            let bytes = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                Array(raw.prefix(Int(entry.pointee.d_namlen)))
            }
            // Names that are not UTF-8 cannot be named by the guest, so they are skipped.
            guard let name = String(validating: bytes, as: UTF8.self),
                  name != ".", name != ".." else { continue }
            entries.append(DirectoryEntry(name: name,
                                          type: UInt32(entry.pointee.d_type),
                                          inode: entry.pointee.d_ino))
        }
        let handle = addHandle(fd: fd, node: node, path: location.path, directory: entries)
        return .reply(openOut(handle: handle))
    }

    /// READDIR and READDIRPLUS. The offset is the index of the next entry, plus one,
    /// as the entries are listed as `.`, `..`, then the snapshot taken at OPENDIR.
    private func readDirectory(body: [UInt8], plus: Bool) throws -> Outcome {
        let fh = try u64(body, 0)
        let offset = try u64(body, 8)
        let size = Int(try u32(body, 16))
        let handle = try openHandle(fh)
        guard let entries = handle.directory else { throw FuseFailure(errno: LinuxErrno.notDir) }

        let parentNode = nodeIDs[Self.parentPath(of: handle.path)] ?? Self.rootNode
        var listing: [(name: String, type: UInt32, inode: UInt64, dot: Bool)] = [
            (name: ".", type: 4, inode: handle.node, dot: true),
            (name: "..", type: 4, inode: parentNode, dot: true),
        ]
        listing += entries.map { (name: $0.name, type: $0.type, inode: $0.inode, dot: false) }

        var reply: [UInt8] = []
        var index = Int(clamping: offset)
        while index < listing.count {
            let item = listing[index]
            var record: [UInt8] = []
            var inode = item.inode
            if plus {
                if item.dot {
                    record = [UInt8](repeating: 0, count: Size.entryOut)
                } else if let status = try? statNode(directory: handle.fd, leaf: item.name) {
                    let node = nodeID(for: join(handle.path, item.name))
                    lookupCounts[node, default: 0] += 1
                    inode = node
                    record = entryOut(node: node, status: status)
                } else {
                    index += 1
                    continue
                }
            }
            record += direntBytes(inode: inode, offset: UInt64(index + 1), name: item.name, type: item.type)
            guard reply.count + record.count <= size else { break }
            reply += record
            index += 1
        }
        return .reply(reply)
    }

    /// `fuse_dirent` padded to eight bytes.
    private func direntBytes(inode: UInt64, offset: UInt64, name: String, type: UInt32) -> [UInt8] {
        let nameBytes = Array(name.utf8)
        var bytes: [UInt8] = []
        append64(inode, to: &bytes)
        append64(offset, to: &bytes)
        append32(UInt32(nameBytes.count), to: &bytes)
        append32(type, to: &bytes)
        bytes += nameBytes
        while bytes.count % 8 != 0 { bytes.append(0) }
        return bytes
    }

    private static func parentPath(of path: String) -> String {
        split(path).directory
    }

    private static func split(_ path: String) -> (directory: String, leaf: String) {
        guard let slash = path.lastIndex(of: "/") else { return ("", path) }
        return (String(path[..<slash]), String(path[path.index(after: slash)...]))
    }

    // MARK: - Handles

    private func addHandle(fd: Int32, node: UInt64, path: String, directory: [DirectoryEntry]?) -> UInt64 {
        let handle = nextHandle
        nextHandle += 1
        handles[handle] = Handle(fd: fd, node: node, path: path, directory: directory)
        return handle
    }

    private func openHandle(_ fh: UInt64) throws -> Handle {
        guard let handle = handles[fh] else { throw FuseFailure(errno: LinuxErrno.badF) }
        return handle
    }

    private func fstatChecked(_ fd: Int32) throws -> stat {
        var status = stat()
        guard fstat(fd, &status) == 0 else { throw hostFailure() }
        return status
    }

    // MARK: - Little endian fields

    private func twoNames(_ bytes: [UInt8], from start: Int) throws -> ([UInt8], [UInt8]) {
        let first = try cString(bytes, from: start)
        let second = try cString(bytes, from: start + first.count + 1)
        return (first, second)
    }

    /// The bytes up to the next NUL (or the end of the body), from `start`.
    private func cString(_ bytes: [UInt8], from start: Int) throws -> [UInt8] {
        guard start >= 0, start <= bytes.count else { throw FuseFailure(errno: LinuxErrno.inval) }
        let tail = bytes[start...]
        if let nul = tail.firstIndex(of: 0) {
            return Array(tail[tail.startIndex..<nul])
        }
        return Array(tail)
    }

    private func u32(_ bytes: [UInt8], _ at: Int) throws -> UInt32 {
        guard at >= 0, at + 4 <= bytes.count else { throw FuseFailure(errno: LinuxErrno.inval) }
        return (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[at + $1]) << (8 * UInt32($1)) }
    }

    private func u64(_ bytes: [UInt8], _ at: Int) throws -> UInt64 {
        guard at >= 0, at + 8 <= bytes.count else { throw FuseFailure(errno: LinuxErrno.inval) }
        return (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[at + $1]) << (8 * UInt64($1)) }
    }

    /// The 40 byte input header is checked for length before these are used.
    private func field32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[at + $1]) << (8 * UInt32($1)) }
    }

    private func field64(_ bytes: [UInt8], _ at: Int) -> UInt64 {
        (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[at + $1]) << (8 * UInt64($1)) }
    }

    private func append16(_ value: UInt16, to bytes: inout [UInt8]) {
        bytes.append(UInt8(truncatingIfNeeded: value))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
    }

    private func append32(_ value: UInt32, to bytes: inout [UInt8]) {
        for index in 0..<4 {
            bytes.append(UInt8(truncatingIfNeeded: value >> (8 * UInt32(index))))
        }
    }

    private func append64(_ value: UInt64, to bytes: inout [UInt8]) {
        for index in 0..<8 {
            bytes.append(UInt8(truncatingIfNeeded: value >> (8 * UInt64(index))))
        }
    }
}
