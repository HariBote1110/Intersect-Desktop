import Foundation

/// A UDP flow as the guest sees it.
public struct UDPFlowKey: Hashable, Sendable {
    public let guestPort: UInt16
    public let visibleAddress: IPv4Address   // the destination the guest used
    public let visiblePort: UInt16

    public init(guestPort: UInt16, visibleAddress: IPv4Address, visiblePort: UInt16) {
        self.guestPort = guestPort
        self.visibleAddress = visibleAddress
        self.visiblePort = visiblePort
    }
}

public enum NATOutbound: Equatable, Sendable {
    /// Send `payload` from a host UDP socket bound to this flow, to `address:port` on the host side.
    case udp(UDPFlowKey, address: IPv4Address, port: UInt16, payload: [UInt8])
    /// Send an ICMP echo request to `address` (host side) with this id, sequence and data.
    case icmpEcho(visibleAddress: IPv4Address, address: IPv4Address, identifier: UInt16, sequence: UInt16, data: [UInt8])
    case tcp(TCPHostAction)
}
