import Foundation

/// A stateless DHCP server handing out a single fixed address to the guest.
///
/// The server understands the subset of DHCP needed by the Secant user-mode
/// network: DISCOVER, REQUEST, INFORM, RELEASE and DECLINE. It is not
/// thread-safe; the caller serialises access.
public struct DHCPServer {
    private static let serverAddress = IPv4Address(10, 0, 2, 2)
    private static let offeredAddress = IPv4Address(10, 0, 2, 15)
    private static let subnetMask = IPv4Address(255, 255, 255, 0)
    private static let dnsAddress = IPv4Address(10, 0, 2, 3)
    private static let broadcastAddress = IPv4Address(255, 255, 255, 255)
    private static let zeroAddress = IPv4Address(0, 0, 0, 0)

    private static let magicCookie: [UInt8] = [0x63, 0x82, 0x53, 0x63]
    private static let minimumMessageSize = 300
    private static let leaseTimeSeconds: UInt32 = 86_400

    private static let optionPad: UInt8 = 0
    private static let optionEnd: UInt8 = 255
    private static let optionSubnetMask: UInt8 = 1
    private static let optionRouter: UInt8 = 3
    private static let optionDNS: UInt8 = 6
    private static let optionRequestedIPAddress: UInt8 = 50
    private static let optionLeaseTime: UInt8 = 51
    private static let optionMessageType: UInt8 = 53
    private static let optionServerIdentifier: UInt8 = 54

    private static let bootRequest: UInt8 = 1
    private static let bootReply: UInt8 = 2
    private static let hardwareTypeEthernet: UInt8 = 1
    private static let hardwareAddressLengthEthernet: UInt8 = 6

    private enum MessageType: UInt8 {
        case discover = 1
        case offer = 2
        case request = 3
        case decline = 4
        case ack = 5
        case nak = 6
        case release = 7
        case inform = 8
    }

    private struct ParsedOptions {
        let messageType: MessageType
        let requestedIPAddress: IPv4Address?
    }

    public init() {}

    /// Handles a DHCP client message carried in a UDP payload (port 68 -> 67).
    ///
    /// Returns the UDP payload of the reply, or `nil` if the message is not a
    /// recognised BOOTREQUEST or requires no reply.
    public mutating func handle(_ payload: ArraySlice<UInt8>) -> [UInt8]? {
        guard payload.count >= 240 else {
            return nil
        }

        let base = payload.startIndex
        let op = payload[base]
        let htype = payload[base + 1]
        let hlen = payload[base + 2]
        guard op == Self.bootRequest,
              htype == Self.hardwareTypeEthernet,
              hlen == Self.hardwareAddressLengthEthernet else {
            return nil
        }

        guard hasMagicCookie(payload) else {
            return nil
        }

        guard let options = parseOptions(payload) else {
            return nil
        }

        let xid = readUInt32(payload, offset: 4)
        let flags = readUInt16(payload, offset: 10)
        let ciaddr = readIPv4Address(payload, offset: 12)
        let chaddr = Array(payload[(base + 28)..<(base + 44)])

        switch options.messageType {
        case .discover:
            return buildReply(
                xid: xid,
                flags: flags,
                chaddr: chaddr,
                yiaddr: Self.offeredAddress,
                messageType: .offer,
                includeLease: true
            )
        case .request:
            let requested = options.requestedIPAddress ?? ciaddr
            if requested != Self.zeroAddress && requested != Self.offeredAddress {
                return buildReply(
                    xid: xid,
                    flags: flags,
                    chaddr: chaddr,
                    yiaddr: Self.zeroAddress,
                    messageType: .nak,
                    includeLease: false
                )
            }
            return buildReply(
                xid: xid,
                flags: flags,
                chaddr: chaddr,
                yiaddr: Self.offeredAddress,
                messageType: .ack,
                includeLease: true
            )
        case .inform:
            return buildReply(
                xid: xid,
                flags: flags,
                chaddr: chaddr,
                yiaddr: Self.zeroAddress,
                messageType: .ack,
                includeLease: false
            )
        case .release, .decline:
            return nil
        case .offer, .ack, .nak:
            return nil
        }
    }

    private func hasMagicCookie(_ payload: ArraySlice<UInt8>) -> Bool {
        let base = payload.startIndex + 236
        guard payload.startIndex + 240 <= payload.endIndex else {
            return false
        }
        for i in 0..<4 {
            if payload[base + i] != Self.magicCookie[i] {
                return false
            }
        }
        return true
    }

    private func parseOptions(_ payload: ArraySlice<UInt8>) -> ParsedOptions? {
        var index = payload.startIndex + 240
        var messageType: MessageType? = nil
        var requestedIPAddress: IPv4Address? = nil

        while index < payload.endIndex {
            let code = payload[index]
            index += 1

            if code == Self.optionPad {
                continue
            }
            if code == Self.optionEnd {
                break
            }

            guard index < payload.endIndex else {
                return nil
            }
            let length = Int(payload[index])
            index += 1

            guard index + length <= payload.endIndex else {
                return nil
            }

            let valueStart = index
            let valueEnd = index + length
            if code == Self.optionMessageType, length == 1 {
                messageType = MessageType(rawValue: payload[valueStart])
            } else if code == Self.optionRequestedIPAddress, length == 4 {
                requestedIPAddress = readIPv4Address(payload, offset: valueStart - payload.startIndex)
            }

            index = valueEnd
        }

        guard let messageType else {
            return nil
        }
        return ParsedOptions(messageType: messageType, requestedIPAddress: requestedIPAddress)
    }

    private func buildReply(
        xid: UInt32,
        flags: UInt16,
        chaddr: [UInt8],
        yiaddr: IPv4Address,
        messageType: MessageType,
        includeLease: Bool
    ) -> [UInt8] {
        var message = [UInt8](repeating: 0, count: 240)

        message[0] = Self.bootReply
        message[1] = Self.hardwareTypeEthernet
        message[2] = Self.hardwareAddressLengthEthernet
        message[3] = 0 // hops

        writeUInt32(xid, to: &message, offset: 4)
        writeUInt16(0, to: &message, offset: 8) // secs
        writeUInt16(flags, to: &message, offset: 10)
        writeIPv4Address(Self.zeroAddress, to: &message, offset: 12) // ciaddr
        writeIPv4Address(yiaddr, to: &message, offset: 16) // yiaddr
        writeIPv4Address(Self.serverAddress, to: &message, offset: 20) // siaddr
        writeIPv4Address(Self.zeroAddress, to: &message, offset: 24) // giaddr

        let chaddrCount = min(chaddr.count, 16)
        for i in 0..<chaddrCount {
            message[28 + i] = chaddr[i]
        }

        // sname (64 bytes) and file (128 bytes) are already zeroed.
        for i in 0..<4 {
            message[236 + i] = Self.magicCookie[i]
        }

        var options: [UInt8] = []
        appendOption(code: Self.optionMessageType, value: [messageType.rawValue], to: &options)
        appendOption(code: Self.optionServerIdentifier, value: Self.serverAddress.bytes, to: &options)
        if includeLease {
            appendOption(code: Self.optionLeaseTime, value: uint32Bytes(Self.leaseTimeSeconds), to: &options)
        }
        appendOption(code: Self.optionSubnetMask, value: Self.subnetMask.bytes, to: &options)
        appendOption(code: Self.optionRouter, value: Self.serverAddress.bytes, to: &options)
        appendOption(code: Self.optionDNS, value: Self.dnsAddress.bytes, to: &options)
        options.append(Self.optionEnd)

        message.append(contentsOf: options)

        if message.count < Self.minimumMessageSize {
            message.append(contentsOf: [UInt8](repeating: 0, count: Self.minimumMessageSize - message.count))
        }

        return message
    }

    private func appendOption(code: UInt8, value: [UInt8], to options: inout [UInt8]) {
        options.append(code)
        options.append(UInt8(value.count))
        options.append(contentsOf: value)
    }

    private func uint32Bytes(_ value: UInt32) -> [UInt8] {
        return [
            UInt8((value >> 24) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff),
        ]
    }

    private func readUInt16(_ payload: ArraySlice<UInt8>, offset: Int) -> UInt16 {
        let index = payload.startIndex + offset
        return (UInt16(payload[index]) << 8) | UInt16(payload[index + 1])
    }

    private func readUInt32(_ payload: ArraySlice<UInt8>, offset: Int) -> UInt32 {
        let index = payload.startIndex + offset
        return (UInt32(payload[index]) << 24)
            | (UInt32(payload[index + 1]) << 16)
            | (UInt32(payload[index + 2]) << 8)
            | UInt32(payload[index + 3])
    }

    private func readIPv4Address(_ payload: ArraySlice<UInt8>, offset: Int) -> IPv4Address {
        let index = payload.startIndex + offset
        return IPv4Address(
            payload[index],
            payload[index + 1],
            payload[index + 2],
            payload[index + 3]
        )
    }

    private func writeUInt16(_ value: UInt16, to buffer: inout [UInt8], offset: Int) {
        buffer[offset] = UInt8((value >> 8) & 0xff)
        buffer[offset + 1] = UInt8(value & 0xff)
    }

    private func writeUInt32(_ value: UInt32, to buffer: inout [UInt8], offset: Int) {
        buffer[offset] = UInt8((value >> 24) & 0xff)
        buffer[offset + 1] = UInt8((value >> 16) & 0xff)
        buffer[offset + 2] = UInt8((value >> 8) & 0xff)
        buffer[offset + 3] = UInt8(value & 0xff)
    }

    private func writeIPv4Address(_ address: IPv4Address, to buffer: inout [UInt8], offset: Int) {
        let bytes = address.bytes
        for i in 0..<4 {
            buffer[offset + i] = bytes[i]
        }
    }
}
