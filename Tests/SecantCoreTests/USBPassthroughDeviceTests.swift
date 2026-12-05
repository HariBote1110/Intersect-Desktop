import Foundation
import Testing

@testable import SecantCore

private final class FakeUSBTransport: USBPassthroughTransport, @unchecked Sendable {
    let info: USBPassthroughDeviceInfo
    let deviceDescriptor: [UInt8]
    let configDescriptor: [UInt8]
    private let lock = NSLock()
    var lastSetup: USBSetup?
    var lastOutData: [UInt8] = []
    var writtenPackets: [(address: UInt8, data: [UInt8])] = []
    var nextInResult: USBInResult = .noData
    var resetCount = 0
    var closeCount = 0

    init(
        info: USBPassthroughDeviceInfo = USBPassthroughDeviceInfo(
            locationID: 0x0110_0000,
            vendorID: 0x1234,
            productID: 0x5678,
            productName: "Fake USB Drive",
            manufacturerName: "TestCorp",
            speed: .highSpeed
        ),
        configDescriptor: [UInt8]
    ) {
        self.info = info
        self.deviceDescriptor = [
            18, 1, 0x00, 0x02, 0, 0, 0, 64,
            UInt8(info.vendorID & 0xFF), UInt8(info.vendorID >> 8),
            UInt8(info.productID & 0xFF), UInt8(info.productID >> 8),
            0x00, 0x01, 1, 2, 0, 1
        ]
        self.configDescriptor = configDescriptor
    }

    func configurationDescriptor(_ index: UInt8) -> [UInt8]? {
        index == 0 ? configDescriptor : nil
    }

    func stringDescriptor(_ index: UInt8, language: UInt16) -> [UInt8]? {
        index == 0 ? [4, 3, 0x09, 0x04] : nil
    }

    func controlTransfer(setup: USBSetup, dataOut: [UInt8], dataInCapacity: Int) -> USBControlResponse {
        lock.withLock {
            lastSetup = setup
            lastOutData = dataOut
        }
        return setup.isDeviceToHost ? .dataIn([0xAA, 0xBB]) : .none
    }

    func writeEndpoint(address: UInt8, data: [UInt8]) -> USBOutResult {
        lock.withLock {
            writtenPackets.append((address, data))
        }
        return .accepted
    }

    func readEndpoint(address: UInt8) -> USBInResult {
        lock.withLock { nextInResult }
    }

    func resetDevice() {
        lock.withLock { resetCount += 1 }
    }

    func close() {
        lock.withLock { closeCount += 1 }
    }
}

@Suite("USB passthrough device and descriptor parser")
struct USBPassthroughDeviceTests {
    /// Minimal configuration descriptor with 1 interface, 1 bulk IN, 1 bulk OUT, 1 interrupt IN, and 1 isoc endpoint.
    private static let sampleConfigDescriptor: [UInt8] = [
        // Configuration descriptor (9 bytes)
        9, 2, 46, 0, 1, 1, 0, 0x80, 50,
        // Interface descriptor (9 bytes)
        9, 4, 0, 0, 4, 0x08, 0x06, 0x50, 0,
        // Endpoint 1: Bulk IN 0x81, maxPacket 512
        7, 5, 0x81, 0x02, 0x00, 0x02, 0,
        // Endpoint 2: Bulk OUT 0x02, maxPacket 512
        7, 5, 0x02, 0x02, 0x00, 0x02, 0,
        // Endpoint 3: Interrupt IN 0x83, maxPacket 64, interval 4
        7, 5, 0x83, 0x03, 0x40, 0x00, 4,
        // Endpoint 4: Isochronous IN 0x84 (should be skipped by parser)
        7, 5, 0x84, 0x01, 0x00, 0x04, 1,
    ]

    @Test("USBDescriptorParser extracts bulk and interrupt endpoints and skips isochronous ones")
    func parsesBulkAndInterruptEndpoints() {
        let endpoints = USBDescriptorParser.parseEndpoints(from: Self.sampleConfigDescriptor)
        #expect(endpoints == [
            USBEndpoint(address: 0x81, transferType: 2, maxPacketSize: 512, interval: 0),
            USBEndpoint(address: 0x02, transferType: 2, maxPacketSize: 512, interval: 0),
            USBEndpoint(address: 0x83, transferType: 3, maxPacketSize: 64, interval: 4),
        ])
    }

    @Test("USBPassthroughDevice forwards control, bulk, reset and stalls cleanly after close")
    func forwardsAndClosesCleanly() {
        let transport = FakeUSBTransport(configDescriptor: Self.sampleConfigDescriptor)
        transport.nextInResult = .data([1, 2, 3])
        let device = USBPassthroughDevice(transport: transport)

        #expect(device.speed == .highSpeed)
        #expect(device.dataEndpoints.count == 3)

        let setup = USBSetup(requestType: 0x80, request: 0x00, value: 0, index: 0, length: 2)
        #expect(device.controlTransfer(setup: setup, dataOut: [], dataInCapacity: 2) == .dataIn([0xAA, 0xBB]))
        #expect(device.endpointOut(address: 0x02, data: [9, 8]) == .accepted)
        #expect(device.endpointIn(address: 0x81) == .data([1, 2, 3]))

        device.reset()
        #expect(transport.resetCount == 1)

        device.close()
        device.close() // idempotent
        #expect(transport.closeCount == 1)
        #expect(device.controlTransfer(setup: setup, dataOut: [], dataInCapacity: 2) == .stall)
        #expect(device.endpointOut(address: 0x02, data: [1]) == .stalled)
        #expect(device.endpointIn(address: 0x81) == .stalled)
    }

    @Test("USBPassthroughDevice attaches and detaches cleanly on XHCIController port 6")
    func hotplugOnXHCI() {
        let size = 0x10000
        let ptr = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        ptr.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        defer { ptr.deallocate() }

        let memory = GuestMemory(base: 0x4000_0000, pointer: ptr, size: size)
        let xhci = XHCIController(memory: memory)
        let transport = FakeUSBTransport(configDescriptor: Self.sampleConfigDescriptor)
        let device = USBPassthroughDevice(transport: transport)

        xhci.attach(device, port: 6)
        // PORTSC for port 6 is at offset 0x440 + (6 - 1) * 0x10 = 0x490
        let portscAttached = xhci.barRead(bar: 0, offset: 0x490, size: 4)
        #expect((portscAttached & 1) == 1) // CCS = 1

        xhci.detach(port: 6)
        let portscDetached = xhci.barRead(bar: 0, offset: 0x490, size: 4)
        #expect((portscDetached & 1) == 0) // CCS = 0
    }
}
