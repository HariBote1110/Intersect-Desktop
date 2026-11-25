// Sources/SecantNAT/Checksum.swift
// Internet checksum (RFC 1071) and TCP/UDP pseudo-header sum.

/// RFC 1071 Internet checksum.
///
/// - Parameters:
///   - bytes: The data to checksum, in network byte order.
///   - initial: A running sum to add in, useful when checksumming in parts.
/// - Returns: The ones' complement of the folded 16-bit sum.
public func internetChecksum(_ bytes: ArraySlice<UInt8>, initial: UInt32 = 0) -> UInt16 {
    var sum: UInt64 = UInt64(initial)
    var sum1: UInt64 = 0
    var sum2: UInt64 = 0
    var sum3: UInt64 = 0
    var index = bytes.startIndex
    let end = bytes.endIndex

    while end - index >= 8 {
        sum += UInt64(bytes[index]) << 8 | UInt64(bytes[index + 1])
        sum1 += UInt64(bytes[index + 2]) << 8 | UInt64(bytes[index + 3])
        sum2 += UInt64(bytes[index + 4]) << 8 | UInt64(bytes[index + 5])
        sum3 += UInt64(bytes[index + 6]) << 8 | UInt64(bytes[index + 7])
        index += 8
    }
    sum += sum1 + sum2 + sum3
    while index + 1 < end {
        sum += UInt64(bytes[index]) << 8 | UInt64(bytes[index + 1])
        index += 2
    }

    if index < end {
        // Odd final byte: padded on the right with a zero.
        sum += UInt64(bytes[index]) << 8
    }

    while sum > 0xFFFF {
        sum = (sum & 0xFFFF) + (sum >> 16)
    }

    return ~UInt16(sum)
}

/// TCP/UDP pseudo-header checksum sum (RFC 768 / RFC 793).
///
/// Returns the 16-bit folded sum of the 12-byte pseudo header, suitable for
/// adding to the checksum of the protocol header and data. Addresses must be
/// in network byte order, as provided by `IPv4Address.bytes`.
public func pseudoHeaderSum(source: IPv4Address, destination: IPv4Address, protocolNumber: UInt8, length: Int) -> UInt32 {
    var sum: UInt32 = 0

    let src = source.bytes
    let dst = destination.bytes

    // Source address (two 16-bit words, big-endian).
    sum += UInt32(src[0]) << 8 | UInt32(src[1])
    sum += UInt32(src[2]) << 8 | UInt32(src[3])

    // Destination address.
    sum += UInt32(dst[0]) << 8 | UInt32(dst[1])
    sum += UInt32(dst[2]) << 8 | UInt32(dst[3])

    // Zero, protocol, length (big-endian).
    sum += UInt32(protocolNumber)
    sum += UInt32((length >> 8) & 0xFF) << 8 | UInt32(length & 0xFF)

    while sum > 0xFFFF {
        sum = (sum & 0xFFFF) + (sum >> 16)
    }

    return sum
}
