import CoreFoundation
import Foundation
import IOKit
import IOKit.usb
import IOKit.usb.IOUSBLib
import SecantCore

public enum HostUSBError: Error, LocalizedError, Sendable {
    case deviceNotFound(locationID: UInt32)
    case pluginCreationFailed(kern_return_t)
    case interfaceQueryFailed(Int32)
    case openFailed(kern_return_t)
    case descriptorReadFailed

    public var errorDescription: String? {
        switch self {
        case .deviceNotFound(let id):
            return String(format: "USB device at location 0x%08X was not found.", id)
        case .pluginCreationFailed(let kr):
            return String(format: "IOKit plugin creation failed (0x%08X).", kr)
        case .interfaceQueryFailed(let hr):
            return String(format: "IOKit USB interface query failed (0x%08X).", hr)
        case .openFailed(let kr):
            return String(format: "Could not open USB device exclusively (0x%08X). Another app or macOS driver may be using it.", kr)
        case .descriptorReadFailed:
            return "Failed to read USB device or configuration descriptor."
        }
    }
}

/// Discovers physical USB devices connected to the macOS host via IOKit.
public enum HostUSBDeviceDiscovery {
    /// Returns external non-hub USB devices currently attached to the host.
    public static func listDevices() -> [USBPassthroughDeviceInfo] {
        guard let matching = IOServiceMatching("IOUSBHostDevice") else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }

        var devices: [USBPassthroughDeviceInfo] = []
        var seenLocations = Set<UInt32>()

        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let info = deviceInfo(from: service) else { continue }
            if seenLocations.insert(info.locationID).inserted {
                devices.append(info)
            }
        }

        return devices.sorted { lhs, rhs in
            lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    /// Reads metadata from an IOKit USB service, returning nil for hubs or built-in Apple controllers.
    static func deviceInfo(from service: io_service_t) -> USBPassthroughDeviceInfo? {
        // Skip USB hubs (bDeviceClass == 9)
        if let deviceClass = intProperty(service, key: "bDeviceClass"), deviceClass == 9 {
            return nil
        }
        // Skip built-in devices (Apple internal Bluetooth/TouchBar/root hubs)
        if let builtIn = boolProperty(service, key: "Built-In"), builtIn {
            return nil
        }
        guard let locationID = uint32Property(service, key: "locationID"),
              let vendorID = uint16Property(service, key: "idVendor"),
              let productID = uint16Property(service, key: "idProduct") else {
            return nil
        }

        let productName = stringProperty(service, key: "USB Product Name")
            ?? stringProperty(service, key: "kUSBProductString")
            ?? ""
        let manufacturerName = stringProperty(service, key: "USB Vendor Name")
            ?? stringProperty(service, key: "kUSBVendorString")
            ?? ""
        let rawSpeed = intProperty(service, key: "USBSpeed") ?? intProperty(service, key: "Device Speed") ?? 2
        let speed: USBSpeed
        switch rawSpeed {
        case 0: speed = .lowSpeed
        case 1: speed = .fullSpeed
        default: speed = .highSpeed
        }

        return USBPassthroughDeviceInfo(
            locationID: locationID,
            vendorID: vendorID,
            productID: productID,
            productName: productName.trimmingCharacters(in: .whitespacesAndNewlines),
            manufacturerName: manufacturerName.trimmingCharacters(in: .whitespacesAndNewlines),
            speed: speed
        )
    }

    fileprivate static func findService(locationID: UInt32) -> io_service_t? {
        guard let matching = IOServiceMatching("IOUSBHostDevice") else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        while case let service = IOIteratorNext(iterator), service != 0 {
            if uint32Property(service, key: "locationID") == locationID {
                return service
            }
            IOObjectRelease(service)
        }
        return nil
    }

    private static func property(_ service: io_service_t, key: String) -> AnyObject? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func intProperty(_ service: io_service_t, key: String) -> Int? {
        (property(service, key: key) as? NSNumber)?.intValue
    }

    private static func uint16Property(_ service: io_service_t, key: String) -> UInt16? {
        guard let value = (property(service, key: key) as? NSNumber)?.uint32Value else { return nil }
        return UInt16(truncatingIfNeeded: value)
    }

    private static func uint32Property(_ service: io_service_t, key: String) -> UInt32? {
        (property(service, key: key) as? NSNumber)?.uint32Value
    }

    private static func boolProperty(_ service: io_service_t, key: String) -> Bool? {
        (property(service, key: key) as? NSNumber)?.boolValue
    }

    private static func stringProperty(_ service: io_service_t, key: String) -> String? {
        property(service, key: key) as? String
    }
}

/// IOKit UUIDs from IOUSBLib.h (not automatically bridged as Swift constants).
private enum IOKitUSBUUIDs {
    /// kIOUSBTransactionTimeout (iokit_usb_err(0x51))
    static let transactionTimeout: kern_return_t = kern_return_t(bitPattern: 0xE000_4051)

    static var deviceUserClientType: CFUUID {
        CFUUIDGetConstantUUIDWithBytes(
            nil, 0x9D, 0xC7, 0xB7, 0x80, 0x9E, 0xC0, 0x11, 0xD4,
            0xA5, 0x4F, 0x00, 0x0A, 0x27, 0x05, 0x28, 0x61
        )!
    }
    static var iocfPluginInterface: CFUUID {
        CFUUIDGetConstantUUIDWithBytes(
            nil, 0xC2, 0x44, 0xE8, 0x58, 0x10, 0x9C, 0x11, 0xD4,
            0x91, 0xD4, 0x00, 0x50, 0xE4, 0xC6, 0x42, 0x6F
        )!
    }
    static var deviceInterface320: CFUUID {
        CFUUIDGetConstantUUIDWithBytes(
            nil, 0x01, 0xA2, 0xD0, 0xE9, 0x42, 0xF6, 0x4A, 0x87,
            0x8B, 0x8B, 0x77, 0x05, 0x7C, 0x8C, 0xE0, 0xCE
        )!
    }
    static var interfaceUserClientType: CFUUID {
        CFUUIDGetConstantUUIDWithBytes(
            nil, 0x2D, 0x97, 0x86, 0xC6, 0x9E, 0xF3, 0x11, 0xD4,
            0xAD, 0x51, 0x00, 0x0A, 0x27, 0x05, 0x28, 0x61
        )!
    }
    static var interfaceInterface300: CFUUID {
        CFUUIDGetConstantUUIDWithBytes(
            nil, 0xBC, 0xEA, 0xAD, 0xDC, 0x88, 0x4D, 0x4F, 0x27,
            0x83, 0x40, 0x36, 0xD6, 0x9F, 0xAB, 0x90, 0xF6
        )!
    }
}

/// Live macOS IOKit USB transport backing a `USBPassthroughDevice`.
public final class IOKitUSBTransport: USBPassthroughTransport, @unchecked Sendable {
    private typealias DeviceInterfacePtr = UnsafeMutablePointer<UnsafeMutablePointer<IOUSBDeviceInterface320>?>
    private typealias InterfaceInterfacePtr = UnsafeMutablePointer<UnsafeMutablePointer<IOUSBInterfaceInterface300>?>

    private struct PipeBinding {
        let interface: InterfaceInterfacePtr
        let pipeRef: UInt8
        let maxPacketSize: Int
    }

    public let info: USBPassthroughDeviceInfo
    public let deviceDescriptor: [UInt8]
    private let configDescriptors: [UInt8: [UInt8]]
    private let lock = NSLock()
    private var deviceInterface: DeviceInterfacePtr?
    private var openInterfaces: [InterfaceInterfacePtr] = []
    private var pipesByAddress: [UInt8: PipeBinding] = [:]

    public init(locationID: UInt32) throws {
        guard let service = HostUSBDeviceDiscovery.findService(locationID: locationID) else {
            throw HostUSBError.deviceNotFound(locationID: locationID)
        }
        defer { IOObjectRelease(service) }

        let info = HostUSBDeviceDiscovery.deviceInfo(from: service)
            ?? USBPassthroughDeviceInfo(locationID: locationID, vendorID: 0, productID: 0, productName: "")
        self.info = info

        var plugIn: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var score: Int32 = 0
        let kr = IOCreatePlugInInterfaceForService(
            service,
            IOKitUSBUUIDs.deviceUserClientType,
            IOKitUSBUUIDs.iocfPluginInterface,
            &plugIn,
            &score
        )
        guard kr == KERN_SUCCESS, let plugInInterface = plugIn else {
            throw HostUSBError.pluginCreationFailed(kr)
        }
        defer { _ = plugInInterface.pointee?.pointee.Release(plugInInterface) }

        var rawDev: LPVOID?
        let qRes = plugInInterface.pointee!.pointee.QueryInterface(
            plugInInterface,
            CFUUIDGetUUIDBytes(IOKitUSBUUIDs.deviceInterface320),
            &rawDev
        )
        guard qRes == 0, let rawDev else {
            throw HostUSBError.interfaceQueryFailed(qRes)
        }
        let devPtr = rawDev.assumingMemoryBound(to: UnsafeMutablePointer<IOUSBDeviceInterface320>?.self)

        var openKr = devPtr.pointee!.pointee.USBDeviceOpenSeize(devPtr)
        if openKr != KERN_SUCCESS {
            openKr = devPtr.pointee!.pointee.USBDeviceOpen(devPtr)
        }
        guard openKr == KERN_SUCCESS else {
            _ = devPtr.pointee!.pointee.Release(devPtr)
            throw HostUSBError.openFailed(openKr)
        }
        self.deviceInterface = devPtr

        // Fetch device descriptor (18 bytes) via standard GET_DESCRIPTOR.
        guard let devDesc = Self.fetchDescriptor(devPtr, type: 1, index: 0, language: 0, maxLength: 18),
              devDesc.count >= 18 else {
            _ = devPtr.pointee!.pointee.USBDeviceClose(devPtr)
            _ = devPtr.pointee!.pointee.Release(devPtr)
            self.deviceInterface = nil
            throw HostUSBError.descriptorReadFailed
        }
        self.deviceDescriptor = devDesc

        // Fetch configuration descriptor(s).
        let numConfigs = max(1, Int(devDesc[17]))
        var configs: [UInt8: [UInt8]] = [:]
        for idx in 0..<numConfigs {
            if let header = Self.fetchDescriptor(devPtr, type: 2, index: UInt8(idx), language: 0, maxLength: 9),
               header.count >= 4 {
                let totalLen = Int(header[2]) | (Int(header[3]) << 8)
                if let full = Self.fetchDescriptor(devPtr, type: 2, index: UInt8(idx), language: 0, maxLength: max(9, totalLen)) {
                    configs[UInt8(idx)] = full
                }
            }
        }
        self.configDescriptors = configs

        // Open interfaces for configuration 0 if available.
        if let firstConfig = configs[0], firstConfig.count >= 6 {
            _ = devPtr.pointee!.pointee.SetConfiguration(devPtr, firstConfig[5])
            claimInterfacesLocked()
        }
    }

    deinit {
        close()
    }

    public func configurationDescriptor(_ index: UInt8) -> [UInt8]? {
        configDescriptors[index]
    }

    public func stringDescriptor(_ index: UInt8, language: UInt16) -> [UInt8]? {
        lock.withLock {
            guard let devPtr = deviceInterface else { return nil }
            return Self.fetchDescriptor(devPtr, type: 3, index: index, language: language, maxLength: 255)
        }
    }

    public func controlTransfer(setup: USBSetup, dataOut: [UInt8], dataInCapacity: Int) -> USBControlResponse {
        lock.withLock {
            guard let devPtr = deviceInterface else { return .stall }

            // Intercept SET_CONFIGURATION so host-side interfaces stay in sync.
            if setup.type == 0 && setup.recipient == 0 && setup.request == 0x09 {
                releaseInterfacesLocked()
                let kr = devPtr.pointee!.pointee.SetConfiguration(devPtr, UInt8(truncatingIfNeeded: setup.value))
                if kr == KERN_SUCCESS {
                    claimInterfacesLocked()
                    return .none
                }
                return .stall
            }

            if setup.isDeviceToHost {
                let cap = max(0, min(dataInCapacity, Int(setup.length)))
                var buffer = [UInt8](repeating: 0, count: cap)
                var req = IOUSBDevRequest(
                    bmRequestType: setup.requestType,
                    bRequest: setup.request,
                    wValue: setup.value,
                    wIndex: setup.index,
                    wLength: UInt16(cap),
                    pData: nil,
                    wLenDone: 0
                )
                let kr: kern_return_t = buffer.withUnsafeMutableBytes { raw in
                    req.pData = raw.baseAddress
                    return devPtr.pointee!.pointee.DeviceRequest(devPtr, &req)
                }
                guard kr == KERN_SUCCESS else { return .stall }
                let count = min(cap, Int(req.wLenDone))
                return .dataIn(Array(buffer.prefix(count)))
            } else {
                var outCopy = dataOut
                var req = IOUSBDevRequest(
                    bmRequestType: setup.requestType,
                    bRequest: setup.request,
                    wValue: setup.value,
                    wIndex: setup.index,
                    wLength: UInt16(outCopy.count),
                    pData: nil,
                    wLenDone: 0
                )
                let kr: kern_return_t = outCopy.withUnsafeMutableBytes { raw in
                    req.pData = raw.baseAddress
                    return devPtr.pointee!.pointee.DeviceRequest(devPtr, &req)
                }
                guard kr == KERN_SUCCESS else { return .stall }
                return outCopy.isEmpty ? .none : .dataAccepted(count: Int(req.wLenDone))
            }
        }
    }

    public func writeEndpoint(address: UInt8, data: [UInt8]) -> USBOutResult {
        lock.withLock {
            guard let binding = pipesByAddress[address] else { return .stalled }
            var copy = data
            let kr: kern_return_t = copy.withUnsafeMutableBytes { raw in
                binding.interface.pointee!.pointee.WritePipe(
                    binding.interface,
                    binding.pipeRef,
                    raw.baseAddress,
                    UInt32(data.count)
                )
            }
            return kr == KERN_SUCCESS ? .accepted : .stalled
        }
    }

    public func readEndpoint(address: UInt8) -> USBInResult {
        lock.withLock {
            guard let binding = pipesByAddress[address] else { return .stalled }
            let cap = max(64, binding.maxPacketSize)
            var buffer = [UInt8](repeating: 0, count: cap)
            var size = UInt32(cap)
            let kr: kern_return_t = buffer.withUnsafeMutableBytes { raw in
                binding.interface.pointee!.pointee.ReadPipeTO(
                    binding.interface,
                    binding.pipeRef,
                    raw.baseAddress,
                    &size,
                    15, // noDataTimeout (ms)
                    25  // completionTimeout (ms)
                )
            }
            if kr == KERN_SUCCESS {
                return .data(Array(buffer.prefix(Int(size))))
            }
            if kr == IOKitUSBUUIDs.transactionTimeout {
                return .noData
            }
            return .stalled
        }
    }

    public func resetDevice() {
        lock.withLock {
            guard let devPtr = deviceInterface else { return }
            _ = devPtr.pointee!.pointee.ResetDevice(devPtr)
        }
    }

    public func close() {
        lock.withLock {
            releaseInterfacesLocked()
            if let devPtr = deviceInterface {
                _ = devPtr.pointee!.pointee.USBDeviceClose(devPtr)
                _ = devPtr.pointee!.pointee.Release(devPtr)
                deviceInterface = nil
            }
        }
    }

    private func claimInterfacesLocked() {
        guard let devPtr = deviceInterface else { return }
        var findReq = IOUSBFindInterfaceRequest(
            bInterfaceClass: UInt16(kIOUSBFindInterfaceDontCare),
            bInterfaceSubClass: UInt16(kIOUSBFindInterfaceDontCare),
            bInterfaceProtocol: UInt16(kIOUSBFindInterfaceDontCare),
            bAlternateSetting: UInt16(kIOUSBFindInterfaceDontCare)
        )
        var iterator: io_iterator_t = 0
        guard devPtr.pointee!.pointee.CreateInterfaceIterator(devPtr, &findReq, &iterator) == KERN_SUCCESS else {
            return
        }
        defer { IOObjectRelease(iterator) }

        while case let ifaceService = IOIteratorNext(iterator), ifaceService != 0 {
            defer { IOObjectRelease(ifaceService) }
            var plugIn: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
            var score: Int32 = 0
            guard IOCreatePlugInInterfaceForService(
                ifaceService,
                IOKitUSBUUIDs.interfaceUserClientType,
                IOKitUSBUUIDs.iocfPluginInterface,
                &plugIn,
                &score
            ) == KERN_SUCCESS, let plugInInterface = plugIn else { continue }
            defer { _ = plugInInterface.pointee?.pointee.Release(plugInInterface) }

            var rawIface: LPVOID?
            guard plugInInterface.pointee!.pointee.QueryInterface(
                plugInInterface,
                CFUUIDGetUUIDBytes(IOKitUSBUUIDs.interfaceInterface300),
                &rawIface
            ) == 0, let rawIface else { continue }

            let ifacePtr = rawIface.assumingMemoryBound(to: UnsafeMutablePointer<IOUSBInterfaceInterface300>?.self)
            guard ifacePtr.pointee!.pointee.USBInterfaceOpen(ifacePtr) == KERN_SUCCESS else {
                _ = ifacePtr.pointee!.pointee.Release(ifacePtr)
                continue
            }
            openInterfaces.append(ifacePtr)

            var numEndpoints: UInt8 = 0
            _ = ifacePtr.pointee!.pointee.GetNumEndpoints(ifacePtr, &numEndpoints)
            for pipeRef in UInt8(1)...max(UInt8(1), numEndpoints) where pipeRef <= numEndpoints {
                var direction: UInt8 = 0
                var number: UInt8 = 0
                var transferType: UInt8 = 0
                var maxPacketSize: UInt16 = 0
                var interval: UInt8 = 0
                if ifacePtr.pointee!.pointee.GetPipeProperties(
                    ifacePtr, pipeRef, &direction, &number, &transferType, &maxPacketSize, &interval
                ) == KERN_SUCCESS {
                    let epAddr = (direction == 1 ? UInt8(0x80) : UInt8(0x00)) | (number & 0x0F)
                    pipesByAddress[epAddr] = PipeBinding(
                        interface: ifacePtr,
                        pipeRef: pipeRef,
                        maxPacketSize: Int(maxPacketSize)
                    )
                }
            }
        }
    }

    private func releaseInterfacesLocked() {
        pipesByAddress.removeAll()
        for iface in openInterfaces {
            _ = iface.pointee!.pointee.USBInterfaceClose(iface)
            _ = iface.pointee!.pointee.Release(iface)
        }
        openInterfaces.removeAll()
    }

    private static func fetchDescriptor(
        _ devPtr: DeviceInterfacePtr,
        type: UInt8,
        index: UInt8,
        language: UInt16,
        maxLength: Int
    ) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: maxLength)
        var req = IOUSBDevRequest(
            bmRequestType: 0x80,
            bRequest: 0x06, // GET_DESCRIPTOR
            wValue: (UInt16(type) << 8) | UInt16(index),
            wIndex: language,
            wLength: UInt16(maxLength),
            pData: nil,
            wLenDone: 0
        )
        let kr: kern_return_t = buffer.withUnsafeMutableBytes { raw in
            req.pData = raw.baseAddress
            return devPtr.pointee!.pointee.DeviceRequest(devPtr, &req)
        }
        guard kr == KERN_SUCCESS, req.wLenDone > 0 else { return nil }
        return Array(buffer.prefix(Int(req.wLenDone)))
    }
}
