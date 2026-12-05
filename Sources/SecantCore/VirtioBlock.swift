import Foundation

/// Backend for a virtio block device (virtio 1.2 specification, section 5.2).
///
/// The backend serves requests synchronously on the calling thread: the transport
/// calls `processQueue` when the guest notifies the queue, and the backend
/// performs the file I/O with `pread`/`pwrite` before reporting the chain in the
/// used ring.
///
/// A single request queue is offered, as the specification allows, and the
/// feature set is limited to `VIRTIO_BLK_F_FLUSH` plus `VIRTIO_BLK_F_RO` for a
/// read-only disk. The device-specific configuration space exposes `capacity` and
/// reports zero for every other field.
public final class VirtioBlockBackend: VirtioDeviceBackend, @unchecked Sendable {
    /// Errors raised while creating the backend.
    public enum StartError: Error, Equatable {
        /// The file status could not be read, so the capacity is unknown.
        case fileStatusFailed
    }

    /// Size of a sector in bytes (virtio 1.2, section 5.2.2).
    private static let sectorSize: UInt64 = 512

    /// Request header: type (u32), reserved (u32), sector (u64).
    private static let headerSize: UInt32 = 16

    /// Bytes of the serial number returned by a `GET_ID` request.
    private static let identityLength = 20

    /// Serial number of the device, NUL padded to 20 bytes.
    private static let identity: [UInt8] = {
        var bytes = [UInt8](repeating: 0, count: identityLength)
        let name = Array("intersect-vmm-disk".utf8)
        bytes.replaceSubrange(0..<min(name.count, identityLength), with: name.prefix(identityLength))
        return bytes
    }()

    private enum Request {
        static let read: UInt32 = 0        // VIRTIO_BLK_T_IN
        static let write: UInt32 = 1       // VIRTIO_BLK_T_OUT
        static let flush: UInt32 = 4       // VIRTIO_BLK_T_FLUSH
        static let getID: UInt32 = 8       // VIRTIO_BLK_T_GET_ID
    }

    private enum Status {
        static let success: UInt8 = 0      // VIRTIO_BLK_S_OK
        static let ioError: UInt8 = 1      // VIRTIO_BLK_S_IOERR
        static let unsupported: UInt8 = 2  // VIRTIO_BLK_S_UNSUPP
    }

    private enum Feature {
        static let readOnly: UInt64 = 1 << 5   // VIRTIO_BLK_F_RO
        static let flush: UInt64 = 1 << 9      // VIRTIO_BLK_F_FLUSH
    }

    private let fileDescriptor: Int32
    private let readOnly: Bool
    private let memory: GuestMemory

    /// Capacity in sectors, taken from the size of the open file.
    private let capacity: UInt64

    /// Optional dedicated I/O worker thread so block syscalls never run under `dataAbortLock`.
    private let workerPool: NVMeWorkerPool?
    private let asyncCondition = NSCondition()
    private var usedRingSignal: ((Int) -> Void)?
    private var asyncScheduled = false
    private var asyncRunning = false
    private var asyncPendingQueue: VirtQueue?
    private var asyncGeneration: UInt64 = 0

    /// Creates a backend for an already open file. Read-only disks are opened by
    /// the caller with `O_RDONLY`. Pass `asynchronous: true` to offload `pread`/
    /// `pwrite`/`fsync` onto a dedicated `.userInitiated` worker thread.
    public init(fileDescriptor: Int32, readOnly: Bool, memory: GuestMemory, asynchronous: Bool = false) throws {
        var status = stat()
        guard fstat(fileDescriptor, &status) == 0, status.st_size >= 0 else {
            throw StartError.fileStatusFailed
        }
        self.fileDescriptor = fileDescriptor
        self.readOnly = readOnly
        self.memory = memory
        self.capacity = UInt64(status.st_size) / Self.sectorSize
        self.workerPool = asynchronous ? NVMeWorkerPool(threadCount: 1) : nil
    }

    // MARK: - VirtioDeviceBackend

    public var deviceType: UInt16 { 2 } // VIRTIO_ID_BLOCK

    public var deviceFeatures: UInt64 {
        Feature.flush | (readOnly ? Feature.readOnly : 0)
    }

    public var queueCount: Int { 1 }

    public var maxQueueSize: UInt16 { 256 }

    /// Reads the device-specific configuration space. Only `capacity` (a u64 at
    /// offset 0) is meaningful; every other byte reads as zero.
    public func readConfig(offset: Int, size: Int) -> UInt64 {
        guard offset >= 0, size > 0, size <= 8 else { return 0 }
        var value: UInt64 = 0
        for index in 0..<size {
            let byteOffset = offset + index
            guard byteOffset < 8 else { break }
            let byte = UInt8(truncatingIfNeeded: capacity >> (UInt64(byteOffset) * 8))
            value |= UInt64(byte) << (UInt64(index) * 8)
        }
        return value
    }

    /// The device-specific configuration space is read only, so writes are ignored.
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

    /// Serves every available chain on the queue and reports it in the used ring.
    /// Returns true when at least one chain was placed in the used ring synchronously.
    /// When `asynchronous` is enabled, enqueues the drain onto the worker thread and
    /// returns false immediately so `dataAbortLock` is not held during disk I/O.
    public func processQueue(index: Int, queue: VirtQueue) -> Bool {
        guard index == 0 else { return false }
        guard let workerPool else {
            return processQueueSynchronously(queue)
        }
        asyncCondition.lock()
        asyncPendingQueue = queue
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
        var served = false
        while true {
            let chain: DescriptorChain
            do {
                guard let next = try queue.popAvailable() else { break }
                chain = next
            } catch {
                // A broken chain (out of range, loop, indirect descriptor) stops
                // the queue until the driver resets it.
                break
            }
            let writtenLength = handle(chain)
            do {
                try queue.pushUsed(head: chain.head, writtenLength: writtenLength)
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
            guard generation == asyncGeneration, let queue = asyncPendingQueue else {
                asyncScheduled = false
                asyncRunning = false
                asyncCondition.broadcast()
                asyncCondition.unlock()
                return
            }
            asyncPendingQueue = nil
            asyncRunning = true
            let signal = usedRingSignal
            asyncCondition.unlock()

            if processQueueSynchronously(queue) {
                signal?(0)
            }
        }
    }

    public func reset() {
        asyncCondition.lock()
        asyncGeneration &+= 1
        asyncPendingQueue = nil
        while asyncRunning {
            asyncCondition.wait()
        }
        asyncCondition.unlock()
    }

    // MARK: - Request handling

    /// Serves one descriptor chain and returns the number of bytes written into
    /// the used ring entry.
    private func handle(_ chain: DescriptorChain) -> UInt32 {
        let buffers = chain.buffers
        guard let first = buffers.first else { return 0 }

        let statusIndex = buffers.count - 1
        guard buffers.count >= 2,
              buffers[statusIndex].deviceWritable,
              buffers[statusIndex].length >= 1,
              let statusPointer = memory.pointer(at: buffers[statusIndex].address, length: 1)
        else {
            // Without a writable status byte the request cannot be answered, so it
            // is reported with a length of zero.
            return 0
        }

        let data = buffers[1..<statusIndex]

        guard !first.deviceWritable,
              first.length >= Self.headerSize,
              let header = memory.pointer(at: first.address, length: Int(Self.headerSize))
        else {
            // A short or missing header is a broken request: report an I/O error.
            return complete(statusPointer, status: Status.ioError)
        }

        let type = littleEndianUInt32(header, at: 0)
        let sector = littleEndianUInt64(header, at: 8)

        switch type {
        case Request.read:
            guard data.allSatisfy({ $0.deviceWritable }) else {
                return complete(statusPointer, status: Status.ioError)
            }
            guard let offset = sectorOffset(for: sector, buffers: data),
                  readData(from: data, at: offset) else {
                return complete(statusPointer, status: Status.ioError)
            }
            return complete(statusPointer, status: Status.success, dataLength: byteCount(of: data))

        case Request.write:
            guard !readOnly else {
                return complete(statusPointer, status: Status.ioError)
            }
            guard data.allSatisfy({ !$0.deviceWritable }) else {
                return complete(statusPointer, status: Status.ioError)
            }
            guard let offset = sectorOffset(for: sector, buffers: data),
                  writeData(from: data, at: offset) else {
                return complete(statusPointer, status: Status.ioError)
            }
            return complete(statusPointer, status: Status.success)

        case Request.flush:
            guard fsync(fileDescriptor) == 0 else {
                return complete(statusPointer, status: Status.ioError)
            }
            return complete(statusPointer, status: Status.success)

        case Request.getID:
            guard data.allSatisfy({ $0.deviceWritable }) else {
                return complete(statusPointer, status: Status.ioError)
            }
            return complete(statusPointer, status: Status.success, dataLength: writeIdentity(to: data))

        default:
            return complete(statusPointer, status: Status.unsupported)
        }
    }

    /// Writes the status byte and returns the length reported in the used ring.
    private func complete(_ pointer: UnsafeMutableRawPointer, status: UInt8, dataLength: UInt32 = 0) -> UInt32 {
        pointer.storeBytes(of: status, as: UInt8.self)
        return 1 + (status == Status.success ? dataLength : 0)
    }

    /// Byte offset of a request, or nil when it lies outside the disk or is not a
    /// whole number of sectors.
    private func sectorOffset(for sector: UInt64, buffers: ArraySlice<VirtQueueBuffer>) -> Int64? {
        let length = buffers.reduce(UInt64(0)) { $0 + UInt64($1.length) }
        guard length % Self.sectorSize == 0 else { return nil }
        let sectors = length / Self.sectorSize
        guard sector <= capacity, sectors <= capacity - sector else { return nil }
        // Bounded by the file size because the range has been checked above.
        return Int64(sector * Self.sectorSize)
    }

    private func byteCount(of buffers: ArraySlice<VirtQueueBuffer>) -> UInt32 {
        UInt32(truncatingIfNeeded: buffers.reduce(UInt64(0)) { $0 + UInt64($1.length) })
    }

    private func readData(from buffers: ArraySlice<VirtQueueBuffer>, at offset: Int64) -> Bool {
        var position = offset
        for buffer in buffers where buffer.length > 0 {
            guard let start = memory.pointer(at: buffer.address, length: Int(buffer.length)) else {
                return false
            }
            var remaining = Int(buffer.length)
            var destination = start
            while remaining > 0 {
                let result = pread(fileDescriptor, destination, remaining, off_t(position))
                if result < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if result == 0 { return false }
                remaining -= result
                destination = destination.advanced(by: result)
                position += Int64(result)
            }
        }
        return true
    }

    private func writeData(from buffers: ArraySlice<VirtQueueBuffer>, at offset: Int64) -> Bool {
        var position = offset
        for buffer in buffers where buffer.length > 0 {
            guard let start = memory.pointer(at: buffer.address, length: Int(buffer.length)) else {
                return false
            }
            var remaining = Int(buffer.length)
            var source = UnsafeRawPointer(start)
            while remaining > 0 {
                let result = pwrite(fileDescriptor, source, remaining, off_t(position))
                if result < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if result == 0 { return false }
                remaining -= result
                source = source.advanced(by: result)
                position += Int64(result)
            }
        }
        return true
    }

    /// Copies as much of the device serial number as fits and returns the number of
    /// bytes written.
    private func writeIdentity(to buffers: ArraySlice<VirtQueueBuffer>) -> UInt32 {
        var remaining = Self.identity[...]
        var written: UInt32 = 0
        for buffer in buffers where !remaining.isEmpty {
            guard let start = memory.pointer(at: buffer.address, length: Int(buffer.length)) else {
                break
            }
            let count = min(Int(buffer.length), remaining.count)
            if count > 0 {
                remaining.withUnsafeBufferPointer { source in
                    start.copyMemory(from: source.baseAddress!, byteCount: count)
                }
                remaining = remaining.dropFirst(count)
                written += UInt32(count)
            }
        }
        return written
    }
}

/// Loads a 32-bit little endian value from a request header.
private func littleEndianUInt32(_ pointer: UnsafeMutableRawPointer, at offset: Int) -> UInt32 {
    var value: UInt32 = 0
    withUnsafeMutableBytes(of: &value) { destination in
        destination.copyMemory(from: UnsafeRawBufferPointer(start: pointer + offset, count: 4))
    }
    return UInt32(littleEndian: value)
}

/// Loads a 64-bit little endian value from a request header.
private func littleEndianUInt64(_ pointer: UnsafeMutableRawPointer, at offset: Int) -> UInt64 {
    var value: UInt64 = 0
    withUnsafeMutableBytes(of: &value) { destination in
        destination.copyMemory(from: UnsafeRawBufferPointer(start: pointer + offset, count: 8))
    }
    return UInt64(littleEndian: value)
}
