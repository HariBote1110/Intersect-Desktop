import Foundation

/// Identifies a host USB device available for passthrough to a Secant VM.
public struct USBPassthroughDeviceInfo: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: UInt32 { locationID }
    public var locationID: UInt32
    public var vendorID: UInt16
    public var productID: UInt16
    public var productName: String
    public var manufacturerName: String
    public var speed: USBSpeed

    public init(
        locationID: UInt32,
        vendorID: UInt16,
        productID: UInt16,
        productName: String,
        manufacturerName: String = "",
        speed: USBSpeed = .highSpeed
    ) {
        self.locationID = locationID
        self.vendorID = vendorID
        self.productID = productID
        self.productName = productName
        self.manufacturerName = manufacturerName
        self.speed = speed
    }

    public var displayName: String {
        if !productName.isEmpty {
            return productName
        }
        return String(format: "USB Device (%04X:%04X)", vendorID, productID)
    }
}

/// Parses USB 2.0 descriptors to extract endpoint metadata for xHCI slot configuration.
public enum USBDescriptorParser {
    /// Extracts bulk (type 2) and interrupt (type 3) endpoints from a full
    /// USB configuration descriptor bundle.
    public static func parseEndpoints(from configurationDescriptor: [UInt8]) -> [USBEndpoint] {
        var endpoints: [USBEndpoint] = []
        var seenAddresses = Set<UInt8>()
        var offset = 0

        while offset + 2 <= configurationDescriptor.count {
            let length = Int(configurationDescriptor[offset])
            let descriptorType = configurationDescriptor[offset + 1]
            guard length >= 2, offset + length <= configurationDescriptor.count else { break }

            // Endpoint descriptor: bLength >= 7, bDescriptorType == 0x05
            if descriptorType == 0x05 && length >= 7 {
                let address = configurationDescriptor[offset + 2]
                let attributes = configurationDescriptor[offset + 3]
                let transferType = attributes & 0x03
                let maxPacketSize = UInt16(configurationDescriptor[offset + 4])
                    | (UInt16(configurationDescriptor[offset + 5]) << 8)
                let interval = configurationDescriptor[offset + 6]

                // xHCI model supports bulk (2) and interrupt (3) endpoints.
                if (transferType == 2 || transferType == 3), seenAddresses.insert(address).inserted {
                    endpoints.append(USBEndpoint(
                        address: address,
                        transferType: transferType,
                        maxPacketSize: maxPacketSize & 0x07FF,
                        interval: interval
                    ))
                }
            }
            offset += length
        }
        return endpoints
    }
}

/// Host-side I/O transport backing a `USBPassthroughDevice`.
/// Abstracted as a protocol so the passthrough device can be unit-tested without real USB hardware.
public protocol USBPassthroughTransport: AnyObject, Sendable {
    var info: USBPassthroughDeviceInfo { get }
    var deviceDescriptor: [UInt8] { get }
    func configurationDescriptor(_ index: UInt8) -> [UInt8]?
    func stringDescriptor(_ index: UInt8, language: UInt16) -> [UInt8]?
    func controlTransfer(setup: USBSetup, dataOut: [UInt8], dataInCapacity: Int) -> USBControlResponse
    func writeEndpoint(address: UInt8, data: [UInt8]) -> USBOutResult
    func readEndpoint(address: UInt8) -> USBInResult
    func resetDevice()
    func close()
}

/// A host USB device exposed to the guest on a Secant xHCI root port.
public final class USBPassthroughDevice: USBDevice, @unchecked Sendable {
    public let info: USBPassthroughDeviceInfo
    private let transport: any USBPassthroughTransport
    private let lock = NSLock()
    private var isClosed = false
    private var cachedEndpoints: [USBEndpoint]
    private var onDataReady: (@Sendable (_ device: USBDevice) -> Void)?

    public init(transport: any USBPassthroughTransport) {
        self.transport = transport
        self.info = transport.info
        if let config0 = transport.configurationDescriptor(0) {
            self.cachedEndpoints = USBDescriptorParser.parseEndpoints(from: config0)
        } else {
            self.cachedEndpoints = []
        }
    }

    public var speed: USBSpeed {
        info.speed
    }

    public var deviceDescriptor: [UInt8] {
        transport.deviceDescriptor
    }

    public func configurationDescriptor(_ index: UInt8) -> [UInt8]? {
        transport.configurationDescriptor(index)
    }

    public func stringDescriptor(_ index: UInt8, language: UInt16) -> [UInt8]? {
        transport.stringDescriptor(index, language: language)
    }

    public var dataEndpoints: [USBEndpoint] {
        lock.withLock { cachedEndpoints }
    }

    public func controlTransfer(setup: USBSetup, dataOut: [UInt8], dataInCapacity: Int) -> USBControlResponse {
        guard !lock.withLock({ isClosed }) else { return .stall }
        return transport.controlTransfer(setup: setup, dataOut: dataOut, dataInCapacity: dataInCapacity)
    }

    public func endpointOut(address: UInt8, data: [UInt8]) -> USBOutResult {
        guard !lock.withLock({ isClosed }) else { return .stalled }
        return transport.writeEndpoint(address: address, data: data)
    }

    public func endpointIn(address: UInt8) -> USBInResult {
        guard !lock.withLock({ isClosed }) else { return .stalled }
        return transport.readEndpoint(address: address)
    }

    public func reset() {
        guard !lock.withLock({ isClosed }) else { return }
        transport.resetDevice()
    }

    public func setDataReady(_ callback: (@Sendable (_ device: USBDevice) -> Void)?) {
        lock.withLock {
            onDataReady = callback
        }
    }

    /// Signals the xHCI controller that an IN endpoint has data ready.
    public func notifyDataReady() {
        let callback = lock.withLock { onDataReady }
        callback?(self)
    }

    /// Releases the underlying host USB handle. Safe to call more than once.
    public func close() {
        let shouldClose = lock.withLock { () -> Bool in
            guard !isClosed else { return false }
            isClosed = true
            onDataReady = nil
            return true
        }
        if shouldClose {
            transport.close()
        }
    }
}
