import Foundation
import Testing

@testable import SecantCore

// The CRB register layout is the one in MdePkg/Include/IndustryStandard/TpmPtp.h.

@Suite("TPMCRBDevice")
struct TPMCRBDeviceTests {
    private static let base: UInt64 = 0x0C00_0000
    private static let dataBase: UInt64 = 0x80
    private static let bufferSize = 0xF80

    /// Records every command the device hands to the executor and returns a canned response.
    private final class FakeExecutor {
        var commands: [[UInt8]] = []
        var response: [UInt8]

        init(response: [UInt8] = []) {
            self.response = response
        }

        func run(_ command: [UInt8]) -> [UInt8] {
            commands.append(command)
            return response
        }
    }

    private func makeDevice(response: [UInt8] = []) -> (TPMCRBDevice, FakeExecutor) {
        let fake = FakeExecutor(response: response)
        let device = TPMCRBDevice(base: Self.base, executor: { fake.run($0) })
        return (device, fake)
    }

    /// A TPM2_Startup(CLEAR) command: tag, size 12, code 0x144, startup type 0.
    private static let startupClear: [UInt8] = [
        0x80, 0x01, 0x00, 0x00, 0x00, 0x0C, 0x00, 0x00, 0x01, 0x44, 0x00, 0x00,
    ]

    /// A response header with the given size and code.
    private static func response(size: Int, code: UInt32 = 0) -> [UInt8] {
        [0x80, 0x01]
            + (0..<4).map { UInt8(truncatingIfNeeded: UInt32(size) >> (24 - 8 * $0)) }
            + (0..<4).map { UInt8(truncatingIfNeeded: code >> (24 - 8 * $0)) }
    }

    @Test("INTF_ID describes a CRB-only, 64-byte, locality-0 interface with VID 0x1014 and DID 0x0001")
    func interfaceIdentifier() {
        let (device, _) = makeDevice()
        let expected: UInt64 = 1                        // InterfaceType CRB
            | (1 << 4)                                  // InterfaceVersion CRB
            | (3 << 11)                                 // CapDataXferSizeSupport 64 bytes
            | (1 << 14)                                 // CapCRB
            | (1 << 17)                                 // InterfaceSelector CRB
            | (1 << 19)                                 // IntfSelLock
            | (1 << 24)                                 // RID
            | (UInt64(0x1014) << 32)                    // VID at 0x34
            | (UInt64(0x0001) << 48)                    // DID at 0x36
        #expect(device.read(offset: 0x30, width: 8) == expected)
        #expect(device.read(offset: 0x30, width: 4) == expected & 0xFFFF_FFFF)
        #expect(device.read(offset: 0x34, width: 2) == 0x1014)
        #expect(device.read(offset: 0x36, width: 2) == 0x0001)
    }

    @Test("LOC_STATE is valid and established, with no locality assigned until one is requested")
    func localityStateBeforeRequest() {
        let (device, _) = makeDevice()
        #expect(device.read(offset: 0x00, width: 4) == 0x81)
        #expect(device.read(offset: 0x0C, width: 4) == 0)
    }

    @Test("Requesting access grants locality 0 at once; relinquishing takes it back")
    func localityRequestRelinquish() {
        let (device, _) = makeDevice()
        device.write(offset: 0x08, width: 4, value: 0x1)                    // requestAccess
        #expect(device.read(offset: 0x0C, width: 4) == 0x1)                  // LOC_STS.Granted
        #expect(device.read(offset: 0x00, width: 4) == 0x83)                 // valid | assigned | established

        device.write(offset: 0x08, width: 4, value: 0x2)                    // relinquish
        #expect(device.read(offset: 0x0C, width: 4) == 0)
        #expect(device.read(offset: 0x00, width: 4) == 0x81)
    }

    @Test("cmdReady leaves the idle state and goIdle returns to it; the request bits read back as zero")
    func idleFlow() {
        let (device, _) = makeDevice()
        #expect(device.read(offset: 0x44, width: 4) & 0x2 == 0x2)           // idle at reset
        device.write(offset: 0x40, width: 4, value: 0x1)                    // cmdReady
        #expect(device.read(offset: 0x44, width: 4) & 0x2 == 0)
        #expect(device.read(offset: 0x40, width: 4) == 0)
        device.write(offset: 0x40, width: 4, value: 0x2)                    // goIdle
        #expect(device.read(offset: 0x44, width: 4) & 0x2 == 0x2)
        #expect(device.read(offset: 0x44, width: 4) & 0x1 == 0)             // tpmStatus not fatal
    }

    @Test("A START after writing a command runs the executor on exactly those bytes and fills the response")
    func commandRoundTrip() {
        let response = Self.response(size: 10)
        let (device, fake) = makeDevice(response: response)
        device.write(offset: 0x40, width: 4, value: 0x1)                    // cmdReady
        for (index, byte) in Self.startupClear.enumerated() {
            device.write(offset: Self.dataBase + UInt64(index), width: 1, value: UInt64(byte))
        }
        device.write(offset: 0x58, width: 4, value: UInt64(Self.bufferSize)) // CMD_SIZE
        device.write(offset: 0x4C, width: 4, value: 0x1)                    // START

        #expect(fake.commands == [Self.startupClear])
        for (index, byte) in response.enumerated() {
            #expect(device.read(offset: Self.dataBase + UInt64(index), width: 1) == UInt64(byte))
        }
        #expect(device.read(offset: 0x4C, width: 4) == 0)                   // START reads zero again
    }

    @Test("The executor receives the command at the length its header declares, not the whole CMD_SIZE")
    func commandLengthFromHeader() {
        let (device, fake) = makeDevice(response: Self.response(size: 10))
        device.write(offset: 0x40, width: 4, value: 0x1)
        for (index, byte) in Self.startupClear.enumerated() {
            device.write(offset: Self.dataBase + UInt64(index), width: 1, value: UInt64(byte))
        }
        // edk2 writes the whole buffer size here, as the CMD_SIZE value.
        device.write(offset: 0x58, width: 4, value: UInt64(Self.bufferSize))
        device.write(offset: 0x4C, width: 4, value: 0x1)
        #expect(fake.commands == [Self.startupClear])
    }

    @Test("CMD_SIZE and RSP_SIZE read as the data buffer size until written")
    func sizeRegisters() {
        let (device, _) = makeDevice()
        #expect(device.read(offset: 0x58, width: 4) == 0xF80)
        #expect(device.read(offset: 0x64, width: 4) == 0xF80)
    }

    @Test("A response longer than the data buffer is truncated to it")
    func oversizedResponseIsTruncated() {
        var long = [UInt8](repeating: 0x5A, count: 4096)
        long[Self.bufferSize - 1] = 0xA5
        let (device, _) = makeDevice(response: long)
        device.write(offset: 0x40, width: 4, value: 0x1)
        device.write(offset: 0x4C, width: 4, value: 0x1)
        #expect(device.read(offset: Self.dataBase + UInt64(Self.bufferSize - 1), width: 1) == 0xA5)
        #expect(device.read(offset: 0x4C, width: 4) == 0)
    }

    @Test("The address registers hold the guest address of the data buffer and ignore writes")
    func addressRegisters() {
        let (device, _) = makeDevice()
        let buffer = Self.base + Self.dataBase
        #expect(device.read(offset: 0x5C, width: 4) == buffer & 0xFFFF_FFFF)
        #expect(device.read(offset: 0x60, width: 4) == buffer >> 32)
        #expect(device.read(offset: 0x68, width: 8) == buffer)
        device.write(offset: 0x5C, width: 4, value: 0x1234)
        device.write(offset: 0x68, width: 8, value: 0x1234)
        #expect(device.read(offset: 0x5C, width: 4) == buffer & 0xFFFF_FFFF)
        #expect(device.read(offset: 0x68, width: 8) == buffer)
    }

    @Test("Localities 1 to 4 read as all ones and ignore writes")
    func otherLocalitiesAreAbsent() {
        let (device, _) = makeDevice()
        for locality in UInt64(1)...4 {
            let base = locality * 0x1000
            #expect(device.read(offset: base, width: 4) == 0xFFFF_FFFF)
            #expect(device.read(offset: base + 0x30, width: 8) == UInt64.max)
            #expect(device.read(offset: base + 0x80, width: 1) == 0xFF)
            device.write(offset: base + 0x08, width: 4, value: 0x1)
        }
        #expect(device.read(offset: 0x0C, width: 4) == 0)                   // locality 0 untouched
    }

    @Test("Unknown offsets in locality 0 read as zero")
    func unknownOffsetsReadZero() {
        let (device, _) = makeDevice()
        #expect(device.read(offset: 0x20, width: 4) == 0)
        #expect(device.read(offset: 0x70, width: 4) == 0)
    }

    @Test("The data buffer takes 1, 2, 4 and 8 byte accesses, little endian")
    func dataBufferAccessWidths() {
        let (device, _) = makeDevice()
        device.write(offset: Self.dataBase, width: 8, value: 0x0807_0605_0403_0201)
        #expect(device.read(offset: Self.dataBase, width: 1) == 0x01)
        #expect(device.read(offset: Self.dataBase + 1, width: 2) == 0x0302)
        #expect(device.read(offset: Self.dataBase + 4, width: 4) == 0x0807_0605)
        #expect(device.read(offset: Self.dataBase, width: 8) == 0x0807_0605_0403_0201)
        device.write(offset: Self.dataBase + 2, width: 2, value: 0xBEEF)
        #expect(device.read(offset: Self.dataBase, width: 4) == 0xBEEF_0201)
    }

    @Test("CTRL_CANCEL is accepted and ignored")
    func cancelIsIgnored() {
        let (device, fake) = makeDevice()
        device.write(offset: 0x48, width: 4, value: 0x1)
        #expect(fake.commands.isEmpty)
        #expect(device.read(offset: 0x44, width: 4) & 0x2 == 0x2)
    }
}
