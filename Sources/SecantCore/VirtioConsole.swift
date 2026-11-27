import Foundation

/// Backend for a virtio console with multiport (virtio 1.2 specification, 5.3),
/// offering one named port that carries the shared clipboard.
///
/// Queues: 0 and 1 are port 0 (receive and transmit), 2 and 3 are the control
/// receive and transmit queues, and 4 and 5 are port 1. Port 0 is never
/// opened; it is only drained so that the driver never stalls on it.
///
/// The control protocol (5.3.6.1) is answered as QEMU answers it for a single
/// virtserialport: a `DEVICE_READY` from the guest gets `PORT_ADD` for port 1,
/// a `PORT_READY` for port 1 gets `PORT_NAME` (the name follows the header,
/// without a NUL) and then `PORT_OPEN`. The guest's own `PORT_OPEN` for port 1
/// records whether the guest side is connected.
///
/// Guest to host bytes on port 1 go to `onReceive`. Host to guest bytes are
/// buffered by `send` and written into the guest's receive buffers by the
/// transport when `requestService` is answered (or when the guest notifies the
/// queue). Control messages that find no receive buffer wait in the device.
///
/// The backend runs with the transport lock held, so it never calls back into
/// the transport or the host from `processQueue`; `onReceive` runs on a serial
/// queue of its own, in arrival order.
public final class VirtioConsole: VirtioDeviceBackend, @unchecked Sendable {
    /// Port 1 is the clipboard port.
    public static let clipboardPort: UInt32 = 1
    /// The name the guest agent opens as `\\.\Global\<name>`.
    public static let clipboardPortName = "org.secant.clipboard"
    /// Host to guest bytes that have not yet reached a guest buffer. Data beyond
    /// this is dropped, so a guest that never reads cannot exhaust host memory.
    public static let maximumBufferedBytes = 16 << 20

    private enum Queue {
        static let port0Receive = 0
        static let port0Transmit = 1
        static let controlReceive = 2
        static let controlTransmit = 3
        static let port1Receive = 4
        static let port1Transmit = 5
    }

    /// Event numbers of `struct virtio_console_control` (virtio 1.2, 5.3.6.1).
    private enum Event {
        static let deviceReady: UInt16 = 0
        static let portAdd: UInt16 = 1
        static let portReady: UInt16 = 3
        static let portOpen: UInt16 = 6
        static let portName: UInt16 = 7
    }

    /// `id` (u32), `event` (u16) and `value` (u16), little endian.
    private static let controlHeaderSize = 8

    /// Config space: cols, rows, max_nr_ports, emerg_wr (virtio 1.2, 5.3.4).
    private static let configuration: [UInt8] = [
        0, 0,            // cols
        0, 0,            // rows
        2, 0, 0, 0,      // max_nr_ports
        0, 0, 0, 0,      // emerg_wr (writes are ignored)
    ]

    private let memory: GuestMemory
    private let lock = NSLock()
    private let deliveryQueue = DispatchQueue(label: "org.secant.vmm.virtio-console.receive")

    /// Receives the bytes the guest writes to port 1. Set before the device runs.
    public var onReceive: (@Sendable (Data) -> Void)?
    /// Asks the transport to write buffered host data into the port 1 receive
    /// queue now. Set by whoever owns the transport, before the device runs.
    public var requestService: ((Int) -> Void)?

    /// Whether the guest has opened port 1 (its `PORT_OPEN` with a non-zero value).
    private var guestPortOpen = false
    /// Host to guest bytes of port 1 that no guest buffer has taken yet.
    private var hostBuffer: [UInt8] = []
    /// Control messages for the guest, each one header plus any name.
    private var pendingControl: [[UInt8]] = []
    /// The control receive queue as the transport last handed it over, so that
    /// a control reply made while the transmit queue is processed can be placed.
    private var controlReceiveQueue: VirtQueue?
    /// Queues whose used rings were filled while another queue was processed.
    private var extraUsedQueues: [Int] = []

    private var bytesToGuest = 0
    private var bytesFromGuest = 0
    private var controlMessagesToGuest = 0
    private var controlMessagesFromGuest = 0

    public init(memory: GuestMemory) {
        self.memory = memory
    }

    // MARK: - VirtioDeviceBackend

    public var deviceType: UInt16 { 3 } // VIRTIO_ID_CONSOLE

    /// VIRTIO_CONSOLE_F_MULTIPORT (bit 1).
    public var deviceFeatures: UInt64 { 1 << 1 }

    public var queueCount: Int { 6 }

    public var maxQueueSize: UInt16 { 256 }

    /// Communication controller, other (virtio console).
    public var pciClassCode: UInt32 { 0x07_80_00 }

    public var pciSubsystemID: UInt16 { 0x1100 }

    public func readConfig(offset: Int, size: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<size {
            let position = offset + index
            guard Self.configuration.indices.contains(position) else { break }
            value |= UInt64(Self.configuration[position]) << (8 * UInt64(index))
        }
        return value
    }

    public func writeConfig(offset: Int, size: Int, value: UInt64) {
        // emerg_wr and the rest of the configuration are read only in this model.
    }

    public func processQueue(index: Int, queue: VirtQueue) -> Bool {
        switch index {
        case Queue.controlReceive:
            lock.lock()
            controlReceiveQueue = queue
            let served = deliverControlLocked(to: queue)
            lock.unlock()
            return served

        case Queue.controlTransmit:
            lock.lock()
            let served = receiveControlLocked(queue)
            lock.unlock()
            return served

        case Queue.port1Receive:
            lock.lock()
            let served = deliverHostBytesLocked(to: queue)
            lock.unlock()
            return served

        case Queue.port1Transmit:
            lock.lock()
            let received = drainLocked(queue)
            lock.unlock()
            if !received.isEmpty {
                let handler = onReceive
                deliveryQueue.async { handler?(received) }
            }
            return true

        case Queue.port0Transmit:
            lock.lock()
            _ = drainLocked(queue)
            lock.unlock()
            return true

        default:
            // Port 0 receive is never filled: nothing is opened on it.
            return false
        }
    }

    public func takeExtraUsedQueues() -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        let queues = extraUsedQueues
        extraUsedQueues.removeAll()
        return queues
    }

    /// Forgets the guest's ports and the data waiting for it. The traffic totals
    /// are kept: Windows resets its virtio devices as it shuts down, and the exit
    /// summary should still say what the run carried.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        guestPortOpen = false
        hostBuffer.removeAll()
        pendingControl.removeAll()
        controlReceiveQueue = nil
        extraUsedQueues.removeAll()
    }

    // MARK: - Host side

    /// Whether the guest has opened port 1.
    public var isGuestPortOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return guestPortOpen
    }

    /// Queues bytes for the guest on `port`. Only the clipboard port carries
    /// data; other ports are ignored. The bytes reach the guest when a receive
    /// buffer is available, which may be right away through `requestService`.
    public func send(_ data: Data, port: UInt32) {
        guard port == Self.clipboardPort, !data.isEmpty else { return }
        lock.lock()
        let room = max(Self.maximumBufferedBytes - hostBuffer.count, 0)
        hostBuffer.append(contentsOf: data.prefix(room))
        lock.unlock()
        requestService?(Queue.port1Receive)
    }

    /// Blocks until every `onReceive` call made so far has returned. For tests and
    /// orderly shutdown. Must not be called from `onReceive` itself.
    public func waitForReceiveDelivery() {
        deliveryQueue.sync {}
    }

    /// A one line account of the traffic, for the exit summary.
    public func summary() -> String {
        lock.lock()
        defer { lock.unlock() }
        return "virtio-console: port \(Self.clipboardPort) guest open=\(guestPortOpen)"
            + " to guest \(bytesToGuest) bytes, \(controlMessagesToGuest) control messages"
            + "; from guest \(bytesFromGuest) bytes, \(controlMessagesFromGuest) control messages"
    }

    // MARK: - Control protocol (lock held)

    /// Reads every control message the guest has sent and answers it.
    private func receiveControlLocked(_ queue: VirtQueue) -> Bool {
        var served = false
        while true {
            let chain: DescriptorChain
            do {
                guard let next = try queue.popAvailable() else { break }
                chain = next
            } catch {
                break
            }
            let bytes = gather(chain)
            do {
                try queue.pushUsed(head: chain.head, writtenLength: 0)
            } catch {
                break
            }
            served = true
            guard bytes.count >= Self.controlHeaderSize else { continue }
            controlMessagesFromGuest += 1
            handleGuestControlLocked(bytes)
        }

        // Replies made now go out on the receive queue if the driver has given it
        // buffers, which the transport must then signal as well.
        if let receive = controlReceiveQueue, deliverControlLocked(to: receive) {
            extraUsedQueues.append(Queue.controlReceive)
        }
        return served
    }

    private func handleGuestControlLocked(_ bytes: [UInt8]) {
        let id = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
        let event = UInt16(bytes[4]) | UInt16(bytes[5]) << 8
        let value = UInt16(bytes[6]) | UInt16(bytes[7]) << 8

        switch event {
        case Event.deviceReady:
            // The guest is ready for ports: add the clipboard port, and no other.
            if value != 0 {
                enqueueControlLocked(id: Self.clipboardPort, event: Event.portAdd, value: 0)
            }

        case Event.portReady:
            // The guest has set the port up: name it, then tell it the host side is open.
            if id == Self.clipboardPort, value != 0 {
                let name = Array(Self.clipboardPortName.utf8)
                enqueueControlLocked(id: id, event: Event.portName, value: 1, trailing: name)
                enqueueControlLocked(id: id, event: Event.portOpen, value: 1)
            }

        case Event.portOpen:
            if id == Self.clipboardPort {
                guestPortOpen = value != 0
            }

        default:
            break
        }
    }

    private func enqueueControlLocked(id: UInt32, event: UInt16, value: UInt16, trailing: [UInt8] = []) {
        var bytes: [UInt8] = []
        for shift in stride(from: 0, to: 32, by: 8) {
            bytes.append(UInt8(truncatingIfNeeded: id >> UInt32(shift)))
        }
        bytes.append(UInt8(truncatingIfNeeded: event))
        bytes.append(UInt8(truncatingIfNeeded: event >> 8))
        bytes.append(UInt8(truncatingIfNeeded: value))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        pendingControl.append(bytes + trailing)
    }

    /// Writes pending control messages into the receive queue's buffers, one
    /// message per buffer chain. Returns whether anything was written.
    private func deliverControlLocked(to queue: VirtQueue) -> Bool {
        var served = false
        while !pendingControl.isEmpty {
            let chain: DescriptorChain
            do {
                guard let next = try queue.popAvailable() else { break }
                chain = next
            } catch {
                break
            }
            let message = pendingControl[0]
            let written = scatter(message, into: chain)
            do {
                try queue.pushUsed(head: chain.head, writtenLength: UInt32(written))
            } catch {
                break
            }
            pendingControl.removeFirst()
            controlMessagesToGuest += 1
            served = true
        }
        return served
    }

    // MARK: - Port data (lock held)

    /// Writes buffered host bytes into the receive buffers the guest has posted.
    private func deliverHostBytesLocked(to queue: VirtQueue) -> Bool {
        var served = false
        while !hostBuffer.isEmpty {
            let chain: DescriptorChain
            do {
                guard let next = try queue.popAvailable() else { break }
                chain = next
            } catch {
                break
            }
            let written = scatter(hostBuffer, into: chain)
            do {
                try queue.pushUsed(head: chain.head, writtenLength: UInt32(written))
            } catch {
                break
            }
            hostBuffer.removeFirst(written)
            bytesToGuest += written
            served = true
        }
        return served
    }

    /// Consumes every chain the guest has transmitted on a port and returns the bytes.
    private func drainLocked(_ queue: VirtQueue) -> Data {
        var received = Data()
        while true {
            let chain: DescriptorChain
            do {
                guard let next = try queue.popAvailable() else { break }
                chain = next
            } catch {
                break
            }
            let bytes = gather(chain)
            do {
                try queue.pushUsed(head: chain.head, writtenLength: 0)
            } catch {
                break
            }
            received.append(contentsOf: bytes)
        }
        bytesFromGuest += received.count
        return received
    }

    // MARK: - Guest buffers

    /// The bytes of the device readable buffers of a chain, in order.
    private func gather(_ chain: DescriptorChain) -> [UInt8] {
        var bytes: [UInt8] = []
        for buffer in chain.buffers where !buffer.deviceWritable {
            let length = Int(buffer.length)
            guard length > 0, let source = memory.pointer(at: buffer.address, length: length) else { continue }
            bytes.append(contentsOf: UnsafeRawBufferPointer(start: source, count: length))
        }
        return bytes
    }

    /// Copies as much of `data` as the device writable buffers of a chain hold.
    /// Returns the number of bytes written.
    private func scatter(_ data: [UInt8], into chain: DescriptorChain) -> Int {
        var written = 0
        for buffer in chain.buffers where buffer.deviceWritable && written < data.count {
            let count = min(Int(buffer.length), data.count - written)
            guard count > 0, let destination = memory.pointer(at: buffer.address, length: count) else { continue }
            data.withUnsafeBytes { source in
                destination.copyMemory(from: source.baseAddress!.advanced(by: written), byteCount: count)
            }
            written += count
        }
        return written
    }
}
