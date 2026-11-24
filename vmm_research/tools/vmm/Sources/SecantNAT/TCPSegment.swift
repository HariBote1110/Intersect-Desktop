// Sources/SecantNAT/TCPSegment.swift
// TCP segment parsing and serialisation (RFC 793, RFC 7323 options).

import Foundation

public struct TCPFlags: OptionSet, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let fin = TCPFlags(rawValue: 0x01)
    public static let syn = TCPFlags(rawValue: 0x02)
    public static let rst = TCPFlags(rawValue: 0x04)
    public static let psh = TCPFlags(rawValue: 0x08)
    public static let ack = TCPFlags(rawValue: 0x10)
}

public struct TCPSegment: Sendable, Equatable {
    public var sourcePort: UInt16
    public var destinationPort: UInt16
    public var sequence: UInt32
    public var acknowledgement: UInt32
    public var flags: TCPFlags
    public var window: UInt16
    public var mss: UInt16?
    public var windowScale: UInt8?
    public var payload: [UInt8]

    public init(
        sourcePort: UInt16,
        destinationPort: UInt16,
        sequence: UInt32,
        acknowledgement: UInt32,
        flags: TCPFlags,
        window: UInt16,
        mss: UInt16? = nil,
        windowScale: UInt8? = nil,
        payload: [UInt8] = []
    ) {
        self.sourcePort = sourcePort
        self.destinationPort = destinationPort
        self.sequence = sequence
        self.acknowledgement = acknowledgement
        self.flags = flags
        self.window = window
        self.mss = mss
        self.windowScale = windowScale
        self.payload = payload
    }

    /// Parses a TCP segment (header + options + payload). nil if shorter than 20 bytes, data offset < 5 or beyond the slice.
    /// The checksum is verified against the pseudo-header when `source`/`destination` are given; a wrong checksum → nil.
    public init?(bytes: ArraySlice<UInt8>, source: IPv4Address, destination: IPv4Address) {
        guard bytes.count >= 20 else { return nil }
        let start = bytes.startIndex

        let sourcePort = (UInt16(bytes[start]) << 8) | UInt16(bytes[start + 1])
        let destinationPort = (UInt16(bytes[start + 2]) << 8) | UInt16(bytes[start + 3])

        let sequence =
            (UInt32(bytes[start + 4]) << 24)
            | (UInt32(bytes[start + 5]) << 16)
            | (UInt32(bytes[start + 6]) << 8)
            | UInt32(bytes[start + 7])

        let acknowledgement =
            (UInt32(bytes[start + 8]) << 24)
            | (UInt32(bytes[start + 9]) << 16)
            | (UInt32(bytes[start + 10]) << 8)
            | UInt32(bytes[start + 11])

        let dataOffset = Int(bytes[start + 12] >> 4)
        guard dataOffset >= 5 else { return nil }
        let headerLength = dataOffset * 4
        guard bytes.count >= headerLength else { return nil }

        let flags = TCPFlags(rawValue: bytes[start + 13] & 0x3f)
        let window = (UInt16(bytes[start + 14]) << 8) | UInt16(bytes[start + 15])

        // Verify checksum against pseudo-header.
        let sum = pseudoHeaderSum(
            source: source,
            destination: destination,
            protocolNumber: 6,
            length: bytes.count
        )
        let checksum = internetChecksum(bytes, initial: sum)
        guard checksum == 0 else { return nil }

        // Parse options.
        var mss: UInt16? = nil
        var windowScale: UInt8? = nil
        var optionIndex = start + 20
        let optionsEnd = start + headerLength
        while optionIndex < optionsEnd {
            let kind = bytes[optionIndex]
            if kind == 0 {
                break
            }
            if kind == 1 {
                optionIndex += 1
                continue
            }
            guard optionIndex + 1 < optionsEnd else { break }
            let length = Int(bytes[optionIndex + 1])
            guard length >= 2 else { break }
            guard optionIndex + length <= optionsEnd else { break }

            if kind == 2, length == 4 {
                let mssValue =
                    (UInt16(bytes[optionIndex + 2]) << 8)
                    | UInt16(bytes[optionIndex + 3])
                mss = mssValue
            } else if kind == 3, length == 3 {
                windowScale = bytes[optionIndex + 2]
            }

            optionIndex += length
        }

        let payloadStart = start + headerLength
        let payload = Array(bytes[payloadStart..<bytes.endIndex])

        self.sourcePort = sourcePort
        self.destinationPort = destinationPort
        self.sequence = sequence
        self.acknowledgement = acknowledgement
        self.flags = flags
        self.window = window
        self.mss = mss
        self.windowScale = windowScale
        self.payload = payload
    }

    /// Serialises with the options (MSS then NOP + window scale, padded to 4 bytes) and the correct checksum.
    public func serialise(source: IPv4Address, destination: IPv4Address) -> [UInt8] {
        var options: [UInt8] = []
        if let mss = mss {
            options.append(2)
            options.append(4)
            options.append(UInt8((mss >> 8) & 0xff))
            options.append(UInt8(mss & 0xff))
        }
        if let windowScale = windowScale {
            options.append(1) // NOP for alignment
            options.append(3)
            options.append(3)
            options.append(windowScale)
        }
        while options.count % 4 != 0 {
            options.append(0) // end-of-option-list padding
        }

        let headerLength = 20 + options.count
        let dataOffset = UInt8(headerLength / 4)
        let totalLength = headerLength + payload.count
        var segment: [UInt8] = [UInt8](repeating: 0, count: headerLength)
        segment.reserveCapacity(totalLength)

        segment[0] = UInt8((sourcePort >> 8) & 0xff)
        segment[1] = UInt8(sourcePort & 0xff)
        segment[2] = UInt8((destinationPort >> 8) & 0xff)
        segment[3] = UInt8(destinationPort & 0xff)

        segment[4] = UInt8((sequence >> 24) & 0xff)
        segment[5] = UInt8((sequence >> 16) & 0xff)
        segment[6] = UInt8((sequence >> 8) & 0xff)
        segment[7] = UInt8(sequence & 0xff)

        segment[8] = UInt8((acknowledgement >> 24) & 0xff)
        segment[9] = UInt8((acknowledgement >> 16) & 0xff)
        segment[10] = UInt8((acknowledgement >> 8) & 0xff)
        segment[11] = UInt8(acknowledgement & 0xff)

        segment[12] = (dataOffset << 4)
        segment[13] = flags.rawValue & 0x3f
        segment[14] = UInt8((window >> 8) & 0xff)
        segment[15] = UInt8(window & 0xff)
        segment[16] = 0 // checksum placeholder
        segment[17] = 0
        segment[18] = 0 // urgent pointer
        segment[19] = 0

        if !options.isEmpty {
            segment.replaceSubrange(20..<20, with: options)
        }
        // segment is now headerLength bytes; replaceSubrange inserted, so adjust.
        // Simpler: build properly.
        var result: [UInt8] = []
        result.reserveCapacity(totalLength)
        result.append(UInt8((sourcePort >> 8) & 0xff))
        result.append(UInt8(sourcePort & 0xff))
        result.append(UInt8((destinationPort >> 8) & 0xff))
        result.append(UInt8(destinationPort & 0xff))

        result.append(UInt8((sequence >> 24) & 0xff))
        result.append(UInt8((sequence >> 16) & 0xff))
        result.append(UInt8((sequence >> 8) & 0xff))
        result.append(UInt8(sequence & 0xff))

        result.append(UInt8((acknowledgement >> 24) & 0xff))
        result.append(UInt8((acknowledgement >> 16) & 0xff))
        result.append(UInt8((acknowledgement >> 8) & 0xff))
        result.append(UInt8(acknowledgement & 0xff))

        result.append(dataOffset << 4)
        result.append(flags.rawValue & 0x3f)
        result.append(UInt8((window >> 8) & 0xff))
        result.append(UInt8(window & 0xff))
        result.append(0) // checksum
        result.append(0)
        result.append(0) // urgent pointer
        result.append(0)

        result.append(contentsOf: options)
        result.append(contentsOf: payload)

        let sum = pseudoHeaderSum(
            source: source,
            destination: destination,
            protocolNumber: 6,
            length: result.count
        )
        let checksum = internetChecksum(result[...], initial: sum)
        result[16] = UInt8((checksum >> 8) & 0xff)
        result[17] = UInt8(checksum & 0xff)

        return result
    }
}
