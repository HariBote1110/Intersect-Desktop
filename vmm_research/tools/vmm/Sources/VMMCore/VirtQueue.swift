import Foundation

/// One buffer of a split virtqueue descriptor chain, as reported to the device.
public struct VirtQueueBuffer: Equatable, Sendable {
    /// Guest physical address of the buffer.
    public var address: UInt64
    /// Length of the buffer in bytes.
    public var length: UInt32
    /// Whether the driver marked the buffer as device writable (`VIRTQ_DESC_F_WRITE`).
    public var deviceWritable: Bool
}

/// A whole descriptor chain read from the available ring.
public struct DescriptorChain: Equatable, Sendable {
    /// Index of the head descriptor in the descriptor table.
    public var head: UInt16
    /// The buffers in chain order.
    public var buffers: [VirtQueueBuffer]
}

/// Failures raised while walking a split virtqueue.
public enum VirtQueueError: Error, Equatable, Sendable {
    /// The rings or a descriptor lie outside guest RAM.
    case outOfBounds
    /// The chain loops, its length exceeds the queue size, a `next` index is out
    /// of range, or the driver used `VIRTQ_DESC_F_INDIRECT`.
    case malformedChain
}

/// Device side model of a split virtqueue (virtio 1.2 specification 2.7).
///
/// The queue does not own its rings: the addresses come from the common
/// configuration (`queue_desc`, `queue_driver`, `queue_device`) and every access is
/// bounds checked against `GuestMemory`. The class is `@unchecked Sendable` because
/// V2 processes a queue on the vCPU thread that received the notification.
public final class VirtQueue: @unchecked Sendable {
    /// Descriptor flags (virtio 1.2 specification 2.7.5).
    private enum DescriptorFlag {
        static let next: UInt16 = 1 << 0
        static let write: UInt16 = 1 << 1
        static let indirect: UInt16 = 1 << 2
    }

    /// Available ring flags (virtio 1.2 specification 2.7.7).
    private enum AvailableFlag {
        static let noInterrupt: UInt16 = 1 << 0
    }

    /// Size of one descriptor on the wire: address (8), length (4), flags (2), next (2).
    private static let descriptorSize = 16

    /// Offset of `available.flags` from the start of the available ring.
    private static let availableFlagsOffset = 0
    /// Offset of `available.idx`.
    private static let availableIndexOffset = 2
    /// Offset of the first `available.ring` entry.
    private static let availableRingOffset = 4

    /// Offset of `used.idx` from the start of the used ring.
    private static let usedIndexOffset = 2
    /// Offset of the first `used.ring` entry; each entry is `id` (4) + `len` (4).
    private static let usedRingOffset = 4
    /// Size of one used ring entry.
    private static let usedElementSize = 8

    private let memory: GuestMemory

    /// Number of descriptors in the table.
    private let size: UInt16

    private let descriptorTable: UInt64
    private let availableRing: UInt64
    private let usedRing: UInt64

    /// `available.idx` value the device will consume next.
    private var lastAvailableIndex: UInt16 = 0

    /// Creates a queue view onto guest RAM.
    /// - Parameters:
    ///   - memory: guest RAM holding the rings and the descriptor table.
    ///   - size: queue size (number of descriptors).
    ///   - descriptorTable: guest address of the descriptor table.
    ///   - availableRing: guest address of the available ring (`queue_driver`).
    ///   - usedRing: guest address of the used ring (`queue_device`).
    public init(memory: GuestMemory, size: UInt16, descriptorTable: UInt64, availableRing: UInt64, usedRing: UInt64) {
        self.memory = memory
        self.size = size
        self.descriptorTable = descriptorTable
        self.availableRing = availableRing
        self.usedRing = usedRing
    }

    // MARK: - Driver side input

    /// Takes one chain from the available ring, or returns `nil` when the device has
    /// consumed every entry the driver published.
    ///
    /// The available index is only advanced once the whole chain has been walked, so a
    /// malformed chain stays pending and the caller can stop the queue.
    public func popAvailable() throws -> DescriptorChain? {
        let published = try require16(availableRing + UInt64(Self.availableIndexOffset))
        guard published != lastAvailableIndex else { return nil }

        let slot = UInt64(lastAvailableIndex) % UInt64(size)
        let ringEntry = availableRing + UInt64(Self.availableRingOffset) + slot * 2
        let head = try require16(ringEntry)

        let chain = try walkChain(head: head)
        lastAvailableIndex &+= 1
        return chain
    }

    // MARK: - Driver side output

    /// Appends `(head, writtenLength)` to the used ring and advances `used.idx`.
    public func pushUsed(head: UInt16, writtenLength: UInt32) throws {
        let current = try require16(usedRing + UInt64(Self.usedIndexOffset))
        let slot = UInt64(current) % UInt64(size)
        let element = usedRing + UInt64(Self.usedRingOffset) + slot * UInt64(Self.usedElementSize)

        guard memory.contains(element, length: Self.usedElementSize) else {
            throw VirtQueueError.outOfBounds
        }
        guard memory.write32(element, UInt32(head)),
              memory.write32(element + 4, writtenLength) else {
            throw VirtQueueError.outOfBounds
        }

        guard memory.write16(usedRing + UInt64(Self.usedIndexOffset), current &+ 1) else {
            throw VirtQueueError.outOfBounds
        }
    }

    /// Whether the driver still wants an interrupt after the device used a buffer.
    ///
    /// Returns `false` when `available.flags` carries `VIRTQ_AVAIL_F_NO_INTERRUPT`.
    /// `VIRTIO_F_EVENT_IDX` is not offered in V2, so `used_event` is ignored.
    public func shouldInterrupt() -> Bool {
        guard let flags = memory.read16(availableRing + UInt64(Self.availableFlagsOffset)) else {
            return true
        }
        return flags & AvailableFlag.noInterrupt == 0
    }

    // MARK: - Chain walking

    /// Follows `next` from `head` and collects the buffers until the chain ends.
    private func walkChain(head: UInt16) throws -> DescriptorChain {
        var buffers: [VirtQueueBuffer] = []
        var index = head
        var visited = 0

        while true {
            // A chain may not be longer than the queue: that would mean a loop.
            guard visited < Int(size) else { throw VirtQueueError.malformedChain }
            visited += 1

            guard index < size else { throw VirtQueueError.malformedChain }

            let base = descriptorTable + UInt64(index) * UInt64(Self.descriptorSize)
            guard memory.contains(base, length: Self.descriptorSize) else {
                throw VirtQueueError.outOfBounds
            }

            let address = try require64(base)
            let length = try require32(base + 8)
            let flags = try require16(base + 12)
            let next = try require16(base + 14)

            // Indirect descriptors are not offered in V2; seeing one means the driver
            // negotiated a feature the device never advertised.
            guard flags & DescriptorFlag.indirect == 0 else { throw VirtQueueError.malformedChain }

            // The buffer itself has to live in guest RAM, otherwise the device could
            // not transfer anything into or out of it.
            guard memory.contains(address, length: Int(length)) else {
                throw VirtQueueError.outOfBounds
            }

            buffers.append(
                VirtQueueBuffer(
                    address: address,
                    length: length,
                    deviceWritable: flags & DescriptorFlag.write != 0
                )
            )

            guard flags & DescriptorFlag.next != 0 else { break }
            guard next < size else { throw VirtQueueError.malformedChain }
            index = next
        }

        return DescriptorChain(head: head, buffers: buffers)
    }

    // MARK: - Bounds checked access helpers

    private func require16(_ gpa: UInt64) throws -> UInt16 {
        guard let value = memory.read16(gpa) else { throw VirtQueueError.outOfBounds }
        return value
    }

    private func require32(_ gpa: UInt64) throws -> UInt32 {
        guard let value = memory.read32(gpa) else { throw VirtQueueError.outOfBounds }
        return value
    }

    private func require64(_ gpa: UInt64) throws -> UInt64 {
        guard let value = memory.read64(gpa) else { throw VirtQueueError.outOfBounds }
        return value
    }
}
