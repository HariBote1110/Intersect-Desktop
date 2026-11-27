import Foundation

/// A single contiguous region of guest physical memory (guest RAM).
///
/// The object only wraps a host allocation supplied by the caller; it owns neither
/// the allocation nor its lifetime. Every accessor is bounds checked against the
/// region, so a guest address that falls outside the region yields `nil` (or
/// `false` for a write) instead of touching foreign memory.
///
/// The class is marked `@unchecked Sendable` because the V2 machine calls it from
/// the vCPU thread only; callers that add further threads must serialise access.
public final class GuestMemory: @unchecked Sendable {
    /// Guest physical address of the first byte of the region.
    public let base: UInt64

    /// Size of the region in bytes.
    public let size: Int

    /// Host address of the first byte of the region.
    private let pointer: UnsafeMutableRawPointer

    /// Wraps a host allocation as guest RAM.
    /// - Parameters:
    ///   - base: guest physical address of the first byte.
    ///   - pointer: host address of the allocation. It must stay valid for the
    ///     lifetime of this object and cover `size` bytes.
    ///   - size: size of the region in bytes.
    public init(base: UInt64, pointer: UnsafeMutableRawPointer, size: Int) {
        self.base = base
        self.pointer = pointer
        self.size = size
    }

    /// Whether `length` bytes starting at `gpa` lie inside the region.
    ///
    /// A zero length access at the very end of the region is considered contained,
    /// so callers can express empty buffers without special casing them.
    public func contains(_ gpa: UInt64, length: Int) -> Bool {
        guard length >= 0, gpa >= base else { return false }
        let regionSize = UInt64(size)
        let offset = gpa - base
        guard offset <= regionSize else { return false }
        return UInt64(length) <= regionSize - offset
    }

    /// Host pointer for `length` bytes starting at `gpa`, or `nil` when the range
    /// falls outside the region. The pointer is usable for both reading and writing.
    public func pointer(at gpa: UInt64, length: Int) -> UnsafeMutableRawPointer? {
        guard contains(gpa, length: length) else { return nil }
        return pointer + Int(gpa - base)
    }

    // MARK: - Little endian reads

    /// Reads a 16 bit little endian value, or `nil` when it is out of range.
    public func read16(_ gpa: UInt64) -> UInt16? {
        guard let host = pointer(at: gpa, length: 2) else { return nil }
        return UInt16(littleEndian: host.loadUnaligned(as: UInt16.self))
    }

    /// Reads a 32 bit little endian value, or `nil` when it is out of range.
    public func read32(_ gpa: UInt64) -> UInt32? {
        guard let host = pointer(at: gpa, length: 4) else { return nil }
        return UInt32(littleEndian: host.loadUnaligned(as: UInt32.self))
    }

    /// Reads a 64 bit little endian value, or `nil` when it is out of range.
    public func read64(_ gpa: UInt64) -> UInt64? {
        guard let host = pointer(at: gpa, length: 8) else { return nil }
        return UInt64(littleEndian: host.loadUnaligned(as: UInt64.self))
    }

    // MARK: - Little endian writes

    /// Writes a 16 bit little endian value. Returns `false` when it is out of range.
    @discardableResult
    public func write16(_ gpa: UInt64, _ value: UInt16) -> Bool {
        guard let host = pointer(at: gpa, length: 2) else { return false }
        host.storeBytes(of: value.littleEndian, toByteOffset: 0, as: UInt16.self)
        return true
    }

    /// Writes a 32 bit little endian value. Returns `false` when it is out of range.
    @discardableResult
    public func write32(_ gpa: UInt64, _ value: UInt32) -> Bool {
        guard let host = pointer(at: gpa, length: 4) else { return false }
        host.storeBytes(of: value.littleEndian, toByteOffset: 0, as: UInt32.self)
        return true
    }
}
