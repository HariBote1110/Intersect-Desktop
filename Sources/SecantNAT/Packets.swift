import Foundation

public struct IPv4Address: Hashable, Sendable, CustomStringConvertible {
    public let value: UInt32

    public init(value: UInt32) {
        self.value = value
    }

    public init(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) {
        self.value = (UInt32(a) << 24) | (UInt32(b) << 16) | (UInt32(c) << 8) | UInt32(d)
    }

    public init?(bytes: ArraySlice<UInt8>) {
        guard bytes.count >= 4 else { return nil }
        let start = bytes.startIndex
        self.value = (UInt32(bytes[start]) << 24)
            | (UInt32(bytes[start + 1]) << 16)
            | (UInt32(bytes[start + 2]) << 8)
            | UInt32(bytes[start + 3])
    }

    public var bytes: [UInt8] {
        [
            UInt8((value >> 24) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff),
        ]
    }

    public var description: String {
        let b = bytes
        return "\(b[0]).\(b[1]).\(b[2]).\(b[3])"
    }
}

public struct MACAddress: Hashable, Sendable, CustomStringConvertible {
    public let bytes: [UInt8]

    public init?(_ bytes: [UInt8]) {
        guard bytes.count == 6 else { return nil }
        self.bytes = bytes
    }

    public init?(_ bytes: ArraySlice<UInt8>) {
        guard bytes.count >= 6 else { return nil }
        let start = bytes.startIndex
        self.bytes = [
            bytes[start],
            bytes[start + 1],
            bytes[start + 2],
            bytes[start + 3],
            bytes[start + 4],
            bytes[start + 5],
        ]
    }

    public static let broadcast = MACAddress([0xff, 0xff, 0xff, 0xff, 0xff, 0xff])!

    public var description: String {
        bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }
}

public struct EthernetHeader: Sendable {
    public let destination: MACAddress
    public let source: MACAddress
    public let etherType: UInt16

    public static let size = 14

    public init?(frame: [UInt8]) {
        self.init(frame: frame[...])
    }

    public init?(frame: ArraySlice<UInt8>) {
        guard frame.count >= EthernetHeader.size else { return nil }
        let start = frame.startIndex
        guard let destination = MACAddress(frame[start..<start + 6]) else { return nil }
        guard let source = MACAddress(frame[start + 6..<start + 12]) else { return nil }
        let etherType = (UInt16(frame[start + 12]) << 8) | UInt16(frame[start + 13])
        self.destination = destination
        self.source = source
        self.etherType = etherType
    }
}

public struct IPv4Header: Sendable {
    public let ihl: UInt8
    public let tos: UInt8
    public let totalLength: UInt16
    public let identification: UInt16
    public let flagsAndFragmentOffset: UInt16
    public let ttl: UInt8
    public let protocolNumber: UInt8
    public let headerChecksum: UInt16
    public let source: IPv4Address
    public let destination: IPv4Address
    public let headerLength: Int

    public var flags: UInt8 {
        UInt8((flagsAndFragmentOffset >> 13) & 0x07)
    }

    public var fragmentOffset: UInt16 {
        flagsAndFragmentOffset & 0x1fff
    }

    public var isFragment: Bool {
        let moreFragments = (flagsAndFragmentOffset & 0x2000) != 0
        let offset = flagsAndFragmentOffset & 0x1fff
        return moreFragments || offset != 0
    }

    public init?(packet: [UInt8]) {
        self.init(packet: packet[...])
    }

    public init?(packet: ArraySlice<UInt8>) {
        guard packet.count >= 20 else { return nil }
        let start = packet.startIndex
        let versionIHL = packet[start]
        let version = versionIHL >> 4
        let ihl = versionIHL & 0x0f
        guard version == 4 else { return nil }
        guard ihl >= 5 else { return nil }

        let headerLength = Int(ihl) * 4
        guard packet.count >= headerLength else { return nil }

        let tos = packet[start + 1]
        let totalLength = (UInt16(packet[start + 2]) << 8) | UInt16(packet[start + 3])
        let identification = (UInt16(packet[start + 4]) << 8) | UInt16(packet[start + 5])
        let flagsAndFragmentOffset = (UInt16(packet[start + 6]) << 8) | UInt16(packet[start + 7])
        let ttl = packet[start + 8]
        let protocolNumber = packet[start + 9]
        let headerChecksum = (UInt16(packet[start + 10]) << 8) | UInt16(packet[start + 11])

        guard let source = IPv4Address(bytes: packet[start + 12..<start + 16]) else { return nil }
        guard let destination = IPv4Address(bytes: packet[start + 16..<start + 20]) else { return nil }

        guard Int(totalLength) >= headerLength else { return nil }
        guard Int(totalLength) <= packet.count else { return nil }

        let checksum = internetChecksum(packet[start..<start + headerLength])
        guard checksum == 0 else { return nil }

        self.ihl = ihl
        self.tos = tos
        self.totalLength = totalLength
        self.identification = identification
        self.flagsAndFragmentOffset = flagsAndFragmentOffset
        self.ttl = ttl
        self.protocolNumber = protocolNumber
        self.headerChecksum = headerChecksum
        self.source = source
        self.destination = destination
        self.headerLength = headerLength
    }
}

public struct UDPHeader: Sendable {
    public let sourcePort: UInt16
    public let destinationPort: UInt16
    public let length: UInt16
    public let checksum: UInt16

    public static let size = 8

    public init?(datagram: [UInt8]) {
        self.init(datagram: datagram[...])
    }

    public init?(datagram: ArraySlice<UInt8>) {
        guard datagram.count >= UDPHeader.size else { return nil }
        let start = datagram.startIndex
        self.sourcePort = (UInt16(datagram[start]) << 8) | UInt16(datagram[start + 1])
        self.destinationPort = (UInt16(datagram[start + 2]) << 8) | UInt16(datagram[start + 3])
        self.length = (UInt16(datagram[start + 4]) << 8) | UInt16(datagram[start + 5])
        self.checksum = (UInt16(datagram[start + 6]) << 8) | UInt16(datagram[start + 7])
        guard Int(length) >= UDPHeader.size else { return nil }
        guard Int(length) <= datagram.count else { return nil }
    }
}

public struct ARPPacket: Sendable {
    public let hardwareType: UInt16
    public let protocolType: UInt16
    public let hardwareLength: UInt8
    public let protocolLength: UInt8
    public let operation: UInt16
    public let senderMAC: MACAddress
    public let senderIP: IPv4Address
    public let targetMAC: MACAddress
    public let targetIP: IPv4Address

    public static let size = 28

    public init?(packet: [UInt8]) {
        self.init(packet: packet[...])
    }

    public init?(packet: ArraySlice<UInt8>) {
        guard packet.count >= ARPPacket.size else { return nil }
        let start = packet.startIndex
        let hardwareType = (UInt16(packet[start]) << 8) | UInt16(packet[start + 1])
        let protocolType = (UInt16(packet[start + 2]) << 8) | UInt16(packet[start + 3])
        let hardwareLength = packet[start + 4]
        let protocolLength = packet[start + 5]
        let operation = (UInt16(packet[start + 6]) << 8) | UInt16(packet[start + 7])

        guard hardwareType == 1 else { return nil }
        guard protocolType == 0x0800 else { return nil }
        guard hardwareLength == 6 else { return nil }
        guard protocolLength == 4 else { return nil }

        guard let senderMAC = MACAddress(packet[start + 8..<start + 14]) else { return nil }
        guard let senderIP = IPv4Address(bytes: packet[start + 14..<start + 18]) else { return nil }
        guard let targetMAC = MACAddress(packet[start + 18..<start + 24]) else { return nil }
        guard let targetIP = IPv4Address(bytes: packet[start + 24..<start + 28]) else { return nil }

        self.hardwareType = hardwareType
        self.protocolType = protocolType
        self.hardwareLength = hardwareLength
        self.protocolLength = protocolLength
        self.operation = operation
        self.senderMAC = senderMAC
        self.senderIP = senderIP
        self.targetMAC = targetMAC
        self.targetIP = targetIP
    }
}

public func buildEthernet(destination: MACAddress, source: MACAddress, etherType: UInt16, payload: [UInt8]) -> [UInt8] {
    var frame: [UInt8] = []
    frame.reserveCapacity(EthernetHeader.size + payload.count)
    frame.append(contentsOf: destination.bytes)
    frame.append(contentsOf: source.bytes)
    frame.append(UInt8((etherType >> 8) & 0xff))
    frame.append(UInt8(etherType & 0xff))
    frame.append(contentsOf: payload)
    return frame
}

public func buildIPv4(
    source: IPv4Address,
    destination: IPv4Address,
    protocolNumber: UInt8,
    identification: UInt16,
    payload: [UInt8]
) -> [UInt8] {
    let totalLength = UInt16(20 + payload.count)
    var header: [UInt8] = [UInt8](repeating: 0, count: 20)
    header[0] = 0x45
    header[1] = 0
    header[2] = UInt8((totalLength >> 8) & 0xff)
    header[3] = UInt8(totalLength & 0xff)
    header[4] = UInt8((identification >> 8) & 0xff)
    header[5] = UInt8(identification & 0xff)
    header[6] = 0
    header[7] = 0
    header[8] = 64
    header[9] = protocolNumber
    header[10] = 0
    header[11] = 0

    let srcBytes = source.bytes
    let dstBytes = destination.bytes
    header[12] = srcBytes[0]
    header[13] = srcBytes[1]
    header[14] = srcBytes[2]
    header[15] = srcBytes[3]
    header[16] = dstBytes[0]
    header[17] = dstBytes[1]
    header[18] = dstBytes[2]
    header[19] = dstBytes[3]

    let checksum = internetChecksum(header[...])
    header[10] = UInt8((checksum >> 8) & 0xff)
    header[11] = UInt8(checksum & 0xff)

    var packet = header
    packet.append(contentsOf: payload)
    return packet
}

public func buildUDP(
    source: IPv4Address,
    sourcePort: UInt16,
    destination: IPv4Address,
    destinationPort: UInt16,
    payload: [UInt8]
) -> [UInt8] {
    let length = UInt16(UDPHeader.size + payload.count)
    var datagram: [UInt8] = [UInt8](repeating: 0, count: UDPHeader.size)
    datagram[0] = UInt8((sourcePort >> 8) & 0xff)
    datagram[1] = UInt8(sourcePort & 0xff)
    datagram[2] = UInt8((destinationPort >> 8) & 0xff)
    datagram[3] = UInt8(destinationPort & 0xff)
    datagram[4] = UInt8((length >> 8) & 0xff)
    datagram[5] = UInt8(length & 0xff)
    datagram[6] = 0
    datagram[7] = 0
    datagram.append(contentsOf: payload)

    let sum = pseudoHeaderSum(source: source, destination: destination, protocolNumber: 17, length: Int(length))
    var checksum = internetChecksum(datagram[...], initial: sum)
    if checksum == 0 {
        checksum = 0xffff
    }
    datagram[6] = UInt8((checksum >> 8) & 0xff)
    datagram[7] = UInt8(checksum & 0xff)
    return datagram
}
