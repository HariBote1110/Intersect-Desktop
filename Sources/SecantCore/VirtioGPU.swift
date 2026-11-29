import Foundation

/// The hardware cursor as the guest last set it.
public struct GPUCursorSnapshot: Sendable {
    /// The resource the image was copied from; 0 when the cursor is hidden.
    public var resourceID: UInt32
    /// Position in scanout pixels: the point the pointer is at, not the image's corner.
    public var x: Int
    public var y: Int
    public var hotX: Int
    public var hotY: Int
    /// False after `UPDATE_CURSOR` with resource 0, or while the resource is missing.
    public var visible: Bool
    public var width: Int
    public var height: Int
    /// Changes whenever the image changes: an `UPDATE_CURSOR`, or a transfer to the cursor resource.
    public var generation: UInt64
    /// `width × height × 4` bytes, BGRA, top row first, stride `width × 4`. Alpha is the
    /// resource's own, or 255 when the resource's format has none.
    public var pixels: [UInt8]
}

/// Backend for a virtio GPU device (virtio 1.2 specification, section 5.7): one
/// scanout and no EDID. In its 2D form it offers no 3D and no capsets. With a
/// `GPU3DConfiguration` it offers the 3D feature bits and serves the capsets of that
/// configuration; the 3D commands themselves are not implemented yet.
///
/// In 2D form the device offers no feature bits beyond those the transport adds. Two queues
/// are served: the control queue (0), which carries the 2D commands, and the cursor
/// queue (1), whose commands keep the cursor's image and position for the display,
/// which draws the cursor over the frame.
///
/// Each resource keeps a host copy of its pixels in the format the driver created
/// it with. `TRANSFER_TO_HOST_2D` copies the rectangle from the guest pages named by
/// the resource's backing entries, and `snapshotRGBA()` converts the scanout area
/// to RGBA8 for the operator-facing frame and the screenshots.
///
/// The model is thread safe: the vCPU thread serves the queues while the screenshot
/// path reads the frame from another thread. Every piece of state is guarded by a
/// lock.
public final class VirtioGPU: VirtioDeviceBackend, @unchecked Sendable {
    /// Queue indices (virtio 1.2, 5.7.2).
    private enum Queue {
        static let control = 0
        static let cursor = 1
    }

    /// Control queue command types (virtio 1.2, 5.7.6.8).
    private enum Command {
        static let getDisplayInfo: UInt32 = 0x0100
        static let getCapsetInfo: UInt32 = 0x0108
        static let getCapset: UInt32 = 0x0109
        static let resourceCreate2D: UInt32 = 0x0101
        static let resourceUnref: UInt32 = 0x0102
        static let setScanout: UInt32 = 0x0103
        static let resourceFlush: UInt32 = 0x0104
        static let transferToHost2D: UInt32 = 0x0105
        static let resourceAttachBacking: UInt32 = 0x0106
        static let resourceDetachBacking: UInt32 = 0x0107
        static let updateCursor: UInt32 = 0x0300
        static let moveCursor: UInt32 = 0x0301
    }

    /// Response types (virtio 1.2, 5.7.6.7).
    private enum Response {
        static let okNoData: UInt32 = 0x1100
        static let okDisplayInfo: UInt32 = 0x1101
        static let okCapsetInfo: UInt32 = 0x1102
        static let okCapset: UInt32 = 0x1103
        static let errorUnspecified: UInt32 = 0x1200
        static let errorOutOfMemory: UInt32 = 0x1201
        static let errorInvalidScanout: UInt32 = 0x1202
        static let errorInvalidResource: UInt32 = 0x1203
        static let errorInvalidParameter: UInt32 = 0x1205
    }

    /// Pixel formats (virtio 1.2, 5.7.6.8). Only the 32 bit formats are accepted.
    private enum Format {
        static let b8g8r8a8: UInt32 = 1
        static let b8g8r8x8: UInt32 = 2
        static let a8r8g8b8: UInt32 = 3
        static let x8r8g8b8: UInt32 = 4
        static let r8g8b8a8: UInt32 = 67
        static let x8b8g8r8: UInt32 = 68
        static let a8b8g8r8: UInt32 = 121
        static let r8g8b8x8: UInt32 = 134
    }

    /// `VIRTIO_GPU_FLAG_FENCE`: the reply has to echo the fence.
    private static let flagFence: UInt32 = 1

    /// `VIRTIO_GPU_EVENT_DISPLAY`: the display configuration has changed.
    private static let eventDisplay: UInt32 = 1

    /// Size of `virtio_gpu_ctrl_hdr`.
    private static let headerSize = 24

    /// Size of `struct virtio_gpu_display_one`, one per scanout in the reply.
    private static let displayOneSize = 24

    /// Number of scanouts the device reports in `GET_DISPLAY_INFO`.
    private static let scanoutLimit = 16

    /// Largest request the device will copy out of guest memory. Every command is
    /// far smaller; anything bigger is answered with an error.
    private static let maximumRequestBytes = 1 << 20

    /// Largest frame the device will allocate for one resource.
    private static let maximumResourceBytes: UInt64 = 256 << 20

    /// Feature bits offered in 3D mode: VIRTIO_GPU_F_VIRGL (0),
    /// VIRTIO_GPU_F_RESOURCE_BLOB (3) and VIRTIO_GPU_F_CONTEXT_INIT (4).
    private static let threeDFeatures: UInt64 = (1 << 0) | (1 << 3) | (1 << 4)

    /// Largest number of backing entries accepted by one attach request.
    private static let maximumBackingEntries: UInt32 = 16_384

    /// One guest-physical range of a resource's backing store.
    private struct BackingRange {
        var address: UInt64
        var length: Int
    }

    /// A 2D resource: its format, size, backing store and host pixel copy. It is a
    /// class so that a transfer writes `pixels` in place; a struct copy would make
    /// every transfer copy the whole resource first.
    private final class Resource {
        let format: UInt32
        let width: Int
        let height: Int
        var backing: [BackingRange] = []
        /// `width × height × 4` bytes in the resource's own format, stride `width × 4`.
        var pixels: [UInt8]

        init(format: UInt32, width: Int, height: Int, pixels: [UInt8]) {
            self.format = format
            self.width = width
            self.height = height
            self.pixels = pixels
        }
    }

    /// The area of a resource that scanout 0 shows.
    private struct Scanout {
        var resourceID: UInt32
        var x: Int
        var y: Int
        var width: Int
        var height: Int
    }

    /// A rectangle as the commands carry it: x, y, width, height (virtio 1.2, 5.7.6.8).
    private struct Rect {
        var x: UInt32
        var y: UInt32
        var width: UInt32
        var height: UInt32
    }

    private let memory: GuestMemory
    private let preferredWidth: UInt32
    private let preferredHeight: UInt32
    /// The capsets served in 3D mode; nil in 2D mode.
    private let threeD: GPU3DConfiguration?

    /// Guards every mutable property below.
    private let lock = NSLock()
    /// The shared memory region id the 3D device declares: `VIRTIO_GPU_SHM_ID_HOST_VISIBLE`.
    public static let hostVisibleRegionID: UInt8 = 1
    /// Guest-physical base of the host visible region, or nil while BAR 4 is not
    /// decoded. Guarded by `lock`.
    private var hostVisibleBase: UInt64?
    private var resources: [UInt32: Resource] = [:]
    private var scanout: Scanout?
    /// Whether the current scanout has received a transfer to its resource since it
    /// was set. Until then the scanout holds nothing the guest drew, so a frame of it
    /// would be blank.
    private var scanoutHasContent = false
    /// Number of `RESOURCE_FLUSH` commands that touched the scanout resource.
    private var flushes = 0
    /// Set by a `RESOURCE_FLUSH` of the scanout resource; taken once the lock is released.
    private var scanoutFlushPending = false
    /// See `onScanoutFlush`. Guarded by `lock`.
    private var scanoutFlushHandler: (@Sendable () -> Void)?
    /// The hardware cursor; nil until the guest first sends one.
    private var cursor: GPUCursorSnapshot?
    /// Set when the cursor changed; taken once the lock is released.
    private var cursorChangePending = false
    /// See `onCursorChange`. Guarded by `lock`.
    private var cursorChangeHandler: (@Sendable () -> Void)?
    /// Commands seen, by type, since the device was last reset.
    private var commandCounts: [UInt32: Int] = [:]
    /// `events_read`: bits raised by the device and cleared by the driver.
    private var eventsRead: UInt32 = 0

    /// Creates the device. `width` and `height` are the preferred size reported by
    /// `GET_DISPLAY_INFO` for scanout 0. A non-nil `threeD` makes it a 3D device with
    /// those capsets; nil keeps the 2D device.
    public init(width: UInt32, height: UInt32, memory: GuestMemory, threeD: GPU3DConfiguration? = nil) {
        self.preferredWidth = width
        self.preferredHeight = height
        self.memory = memory
        self.threeD = threeD
    }

    // MARK: - VirtioDeviceBackend

    public var deviceType: UInt16 { 16 } // VIRTIO_ID_GPU

    public var deviceFeatures: UInt64 { threeD == nil ? 0 : Self.threeDFeatures }

    /// A 3D device declares the host visible region; a 2D device has none.
    public var sharedMemoryRegions: [VirtioSharedMemoryRegion] {
        guard let threeD else { return [] }
        return [VirtioSharedMemoryRegion(id: Self.hostVisibleRegionID, size: threeD.hostVisibleSize)]
    }

    public func sharedMemoryBaseChanged(id: UInt8, base: UInt64?) {
        guard id == Self.hostVisibleRegionID else { return }
        lock.lock()
        hostVisibleBase = base
        lock.unlock()
    }

    /// The guest-physical base of the host visible region, or nil when it is not mapped.
    public var hostVisibleBaseAddress: UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return hostVisibleBase
    }

    /// Display controller, subclass 0x80 (other). Windows and edk2 match the device by
    /// its vendor and device IDs, so the subclass only tells the bus what the function is.
    public var pciClassCode: UInt32 { 0x03_80_00 }

    // The subsystem ID is left at the transport's 0x1100: edk2 binds the GPU only with
    // that value (a run with 0x0010 got no commands at all).

    public var queueCount: Int { 2 }

    public var maxQueueSize: UInt16 { 256 }

    /// Reads `struct virtio_gpu_config` (virtio 1.2, 5.7.4): `events_read`,
    /// `events_clear`, `num_scanouts` and `num_capsets`. `events_clear` reads as zero.
    public func readConfig(offset: Int, size: Int) -> UInt64 {
        guard offset >= 0, size > 0, size <= 8 else { return 0 }
        lock.lock()
        let words: [UInt32] = [eventsRead, 0, 1, UInt32(threeD?.capsets.count ?? 0)]
        lock.unlock()

        var value: UInt64 = 0
        for index in 0..<size {
            let byteOffset = offset + index
            guard byteOffset < 16 else { break }
            let shift = UInt32(byteOffset % 4) * 8
            let byte = UInt8(truncatingIfNeeded: words[byteOffset / 4] >> shift)
            value |= UInt64(byte) << (UInt64(index) * 8)
        }
        return value
    }

    /// Only `events_clear` is writable: each bit written as one clears that bit in
    /// `events_read`. Writes elsewhere are ignored.
    public func writeConfig(offset: Int, size: Int, value: UInt64) {
        guard offset >= 0, size > 0, size <= 8 else { return }
        lock.lock()
        defer { lock.unlock() }
        for index in 0..<size {
            let byteOffset = offset + index
            guard byteOffset >= 4, byteOffset < 8 else { continue }
            let clearByte = UInt32(truncatingIfNeeded: value >> (UInt64(index) * 8)) & 0xFF
            eventsRead &= ~(clearByte << (UInt32(byteOffset - 4) * 8))
        }
    }

    /// Serves every available chain on the queue and reports it in the used ring.
    /// Returns true when at least one chain was placed in the used ring.
    public func processQueue(index: Int, queue: VirtQueue) -> Bool {
        guard index == Queue.control || index == Queue.cursor else { return false }
        var served = false
        while true {
            let chain: DescriptorChain
            do {
                guard let next = try queue.popAvailable() else { break }
                chain = next
            } catch {
                // A broken chain stops the queue until the driver resets it.
                break
            }
            let writtenLength = index == Queue.control ? handleControl(chain) : handleCursor(chain)
            do {
                try queue.pushUsed(head: chain.head, writtenLength: writtenLength)
            } catch {
                break
            }
            served = true
        }
        return served
    }

    /// Blocks until the GPU thread has served every request made before the call and has
    /// polled the backend once after them. Does nothing in 2D mode and without a backend.
    /// Tests use it in place of sleeps.
    public func drainGPUThread() {}

    /// Drops every resource, disables the scanout and clears the counters and the
    /// events, as a device reset does.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        resources.removeAll()
        scanout = nil
        scanoutHasContent = false
        flushes = 0
        cursor = nil
        cursorChangePending = false
        commandCounts.removeAll()
        eventsRead = 0
    }

    // MARK: - Frame access

    /// Whether scanout 0 is set to a resource. `captureScanout(into:)` answers `nil`
    /// both when this is false and when no row changed, so a caller that must tell
    /// them apart asks this first.
    public var hasScanout: Bool {
        lock.lock()
        defer { lock.unlock() }
        return scanout != nil
    }

    /// Whether the scanout has been given pixels by a transfer to its resource since
    /// it was set. `snapshotRGBA()` answers with the scanout whether or not this holds.
    public var hasScanoutContent: Bool {
        lock.lock()
        defer { lock.unlock() }
        return scanoutHasContent
    }

    /// The area scanout 0 shows, as RGBA8 with the top row first. Alpha is always 255.
    ///
    /// Returns `nil` while no scanout is set.
    public func snapshotRGBA() -> (width: Int, height: Int, pixels: [UInt8])? {
        lock.lock()
        defer { lock.unlock() }
        guard let scanout, let resource = resources[scanout.resourceID],
              let order = Self.channelOrder(of: resource.format) else {
            return nil
        }

        let stride = resource.width * 4
        var pixels: [UInt8] = []
        pixels.reserveCapacity(scanout.width * scanout.height * 4)
        for row in 0..<scanout.height {
            let rowStart = (scanout.y + row) * stride + scanout.x * 4
            for column in 0..<scanout.width {
                let source = rowStart + column * 4
                pixels.append(resource.pixels[source + order.red])
                pixels.append(resource.pixels[source + order.green])
                pixels.append(resource.pixels[source + order.blue])
                pixels.append(255)
            }
        }
        return (width: scanout.width, height: scanout.height, pixels: pixels)
    }

    /// Copies the area scanout 0 shows into `frame` as BGRX and returns the rows that
    /// changed, as ``FrameCapture/copyChangedRows(from:width:height:stride:into:)``.
    ///
    /// The copy runs under the lock with `memcpy` only when the resource is stored in
    /// BGR byte order, which is what the guest drivers create. A resource in RGB byte
    /// order is swapped pixel by pixel under the lock; the swap is not on the common
    /// path. Returns `nil` while no scanout is set or when no row changed.
    public func captureScanout(into frame: BGRXFrame) -> ClosedRange<Int>? {
        lock.lock()
        defer { lock.unlock() }
        guard let scanout, let resource = resources[scanout.resourceID],
              let order = Self.channelOrder(of: resource.format),
              !resource.pixels.isEmpty else {
            return nil
        }

        let stride = resource.width * 4
        let offset = scanout.y * stride + scanout.x * 4
        if order.red == 2 {
            return resource.pixels.withUnsafeBytes { raw in
                frame.update(from: raw.baseAddress! + offset, width: scanout.width,
                             height: scanout.height, stride: stride)
            }
        }
        var bgrx = [UInt8](repeating: 255, count: scanout.width * scanout.height * 4)
        for row in 0..<scanout.height {
            for column in 0..<scanout.width {
                let source = offset + row * stride + column * 4
                let destination = (row * scanout.width + column) * 4
                bgrx[destination] = resource.pixels[source + order.blue]
                bgrx[destination + 1] = resource.pixels[source + order.green]
                bgrx[destination + 2] = resource.pixels[source + order.red]
            }
        }
        return bgrx.withUnsafeBytes { raw in
            frame.update(from: raw.baseAddress!, width: scanout.width,
                         height: scanout.height, stride: scanout.width * 4)
        }
    }

    /// Called once after each `RESOURCE_FLUSH` that touches the scanout resource. It runs on
    /// the thread that served the guest's notify (the vCPU that wrote the queue notify register),
    /// after the device lock is released. Set it before the guest runs.
    public var onScanoutFlush: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return scanoutFlushHandler
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            scanoutFlushHandler = newValue
        }
    }

    /// Called once after each control or cursor command that changed the hardware cursor:
    /// an `UPDATE_CURSOR` or `MOVE_CURSOR` that changed it, or a transfer to its resource.
    /// It runs on the thread that served the notify, after the device lock is released, so
    /// the callback may call `cursorSnapshot()`. Set it before the guest runs.
    public var onCursorChange: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return cursorChangeHandler
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            cursorChangeHandler = newValue
        }
    }

    /// The hardware cursor as the guest last set it, or nil before the first
    /// `UPDATE_CURSOR`. The image is copied out, so the snapshot stays valid after later commands.
    public func cursorSnapshot() -> GPUCursorSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return cursor
    }

    /// Number of `RESOURCE_FLUSH` commands that touched the scanout resource since the
    /// device was last reset.
    public var frameCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return flushes
    }

    /// Raises bits in `events_read`, as the device does when the display changes.
    func raiseEvent(_ bits: UInt32) {
        lock.lock()
        eventsRead |= bits
        lock.unlock()
    }

    /// One line for the console: the command counts by type, the scanout size and
    /// the number of frames flushed to it.
    public func summary() -> String {
        lock.lock()
        defer { lock.unlock() }
        let commands = commandCounts.sorted { $0.key < $1.key }
            .map { "\(Self.commandName($0.key))=\($0.value)" }
            .joined(separator: " ")
        let size = scanout.map { "\($0.width)x\($0.height)" } ?? "none"
        return "virtio-gpu: commands [\(commands.isEmpty ? "none" : commands)],"
            + " scanout \(size), \(flushes) frame(s) flushed"
    }

    // MARK: - Control queue

    /// Serves one control chain: reads the request from the device-readable buffers,
    /// executes it and writes the reply into the device-writable buffers. Returns the
    /// number of bytes written.
    private func handleControl(_ chain: DescriptorChain) -> UInt32 {
        let readable = chain.buffers.filter { !$0.deviceWritable }
        let writable = chain.buffers.filter { $0.deviceWritable }

        guard let request = readBytes(readable), request.count >= Self.headerSize,
              let header = parseHeader(request) else {
            // Without a readable header there is no fence to echo.
            return copyOut(reply(type: Response.errorUnspecified, payload: [], to: nil), to: writable)
        }

        let (type, payload) = execute(request, header: header)
        notifyScanoutFlushIfPending()
        notifyCursorChangeIfPending()
        return copyOut(reply(type: type, payload: payload, to: header), to: writable)
    }

    /// Calls `onScanoutFlush` when the command just executed was a scanout flush.
    /// Runs outside the device lock, so the callback may read the device.
    private func notifyScanoutFlushIfPending() {
        lock.lock()
        let handler = scanoutFlushPending ? scanoutFlushHandler : nil
        scanoutFlushPending = false
        lock.unlock()
        handler?()
    }

    /// Calls `onCursorChange` when the command just executed changed the cursor.
    /// Runs outside the device lock, like `notifyScanoutFlushIfPending`.
    private func notifyCursorChangeIfPending() {
        lock.lock()
        let handler = cursorChangePending ? cursorChangeHandler : nil
        cursorChangePending = false
        lock.unlock()
        handler?()
    }

    /// Serves one cursor chain. `UPDATE_CURSOR` and `MOVE_CURSOR` keep the cursor's
    /// image and position; every cursor command is answered with `OK_NODATA`.
    private func handleCursor(_ chain: DescriptorChain) -> UInt32 {
        let readable = chain.buffers.filter { !$0.deviceWritable }
        let writable = chain.buffers.filter { $0.deviceWritable }

        guard let request = readBytes(readable), request.count >= Self.headerSize,
              let header = parseHeader(request) else {
            return copyOut(reply(type: Response.errorUnspecified, payload: [], to: nil), to: writable)
        }

        if header.type == Command.updateCursor || header.type == Command.moveCursor {
            LatencyTrace.shared?.record(.gpuCursor, Int(header.type))
        }
        let type = executeCursor(request, header: header)
        notifyCursorChangeIfPending()
        return copyOut(reply(type: type, payload: [], to: header), to: writable)
    }

    /// Applies one cursor command under the lock, counting it first. Returns the response type.
    private func executeCursor(_ request: [UInt8], header: ControlHeader) -> UInt32 {
        lock.lock()
        defer { lock.unlock() }
        commandCounts[header.type, default: 0] += 1

        switch header.type {
        case Command.updateCursor:
            updateCursor(request)
            return Response.okNoData
        case Command.moveCursor:
            moveCursor(request)
            return Response.okNoData
        default:
            return Response.errorUnspecified
        }
    }

    /// `UPDATE_CURSOR`: `x` at offset 28, `y` at 32, `resource_id` at 40, `hot_x` at 44
    /// and `hot_y` at 48. Resource 0 hides the cursor and keeps the last image. Any other
    /// resource is copied now; the driver may send the update before its pixels arrive,
    /// so a later transfer to the resource copies them again.
    private func updateCursor(_ request: [UInt8]) {
        guard request.count >= 56 else { return }
        let id = littleEndian32(request, at: 40)
        var state = cursor ?? Self.emptyCursor
        state.x = Int(littleEndian32(request, at: 28))
        state.y = Int(littleEndian32(request, at: 32))
        state.hotX = Int(littleEndian32(request, at: 44))
        state.hotY = Int(littleEndian32(request, at: 48))
        state.resourceID = id
        if id == 0 {
            state.visible = false
        } else {
            let resource = resources[id]
            let image = Self.cursorImage(from: resource)
            state.visible = resource != nil
            state.width = image.width
            state.height = image.height
            state.pixels = image.pixels
            state.generation &+= 1
        }
        cursor = state
        cursorChangePending = true
    }

    /// `MOVE_CURSOR`: `x` at offset 28 and `y` at 32. Nothing else changes, and a move to
    /// the place the cursor already is changes nothing.
    private func moveCursor(_ request: [UInt8]) {
        guard request.count >= 40 else { return }
        let x = Int(littleEndian32(request, at: 28))
        let y = Int(littleEndian32(request, at: 32))
        var state = cursor ?? Self.emptyCursor
        guard state.x != x || state.y != y else { return }
        state.x = x
        state.y = y
        cursor = state
        cursorChangePending = true
    }

    /// The cursor before the guest has sent one: hidden, with no image.
    private static let emptyCursor = GPUCursorSnapshot(
        resourceID: 0, x: 0, y: 0, hotX: 0, hotY: 0, visible: false,
        width: 0, height: 0, generation: 0, pixels: []
    )

    /// Formats whose fourth byte is alpha. The other formats in `channelOrder` are opaque.
    private static let alphaFormats: Set<UInt32> = [
        Format.b8g8r8a8, Format.a8r8g8b8, Format.r8g8b8a8, Format.a8b8g8r8,
    ]

    /// The resource's pixels as a cursor image: BGRA, with alpha 255 for an X format.
    /// A missing resource gives an empty image.
    private static func cursorImage(from resource: Resource?) -> (width: Int, height: Int, pixels: [UInt8]) {
        guard let resource, let order = channelOrder(of: resource.format) else {
            return (width: 0, height: 0, pixels: [])
        }
        let hasAlpha = alphaFormats.contains(resource.format)
        var pixels = [UInt8](repeating: 255, count: resource.pixels.count)
        for start in stride(from: 0, to: resource.pixels.count, by: 4) {
            pixels[start] = resource.pixels[start + order.blue]
            pixels[start + 1] = resource.pixels[start + order.green]
            pixels[start + 2] = resource.pixels[start + order.red]
            pixels[start + 3] = hasAlpha ? resource.pixels[start + 3] : 255
        }
        return (width: resource.width, height: resource.height, pixels: pixels)
    }

    /// The control header of a request, reduced to the fields the reply echoes.
    private struct ControlHeader {
        var type: UInt32
        var flags: UInt32
        var fence: UInt64
        var context: UInt32
        var ringIndex: UInt8
    }

    private func parseHeader(_ request: [UInt8]) -> ControlHeader? {
        guard request.count >= Self.headerSize else { return nil }
        return ControlHeader(
            type: littleEndian32(request, at: 0),
            flags: littleEndian32(request, at: 4),
            fence: littleEndian64(request, at: 8),
            context: littleEndian32(request, at: 16),
            ringIndex: request[20]
        )
    }

    /// Executes one command under the lock, counting it first. Returns the response
    /// type and the payload that follows the reply header.
    private func execute(_ request: [UInt8], header: ControlHeader) -> (UInt32, [UInt8]) {
        lock.lock()
        defer { lock.unlock() }
        commandCounts[header.type, default: 0] += 1

        switch header.type {
        case Command.getDisplayInfo:
            return (Response.okDisplayInfo, displayInfoPayload())

        case Command.resourceCreate2D:
            return (createResource(request), [])

        case Command.resourceUnref:
            return (unrefResource(request), [])

        case Command.setScanout:
            return (setScanout(request), [])

        case Command.resourceFlush:
            return (flushResource(request), [])

        case Command.transferToHost2D:
            return (transferToHost(request), [])

        case Command.resourceAttachBacking:
            return (attachBacking(request), [])

        case Command.resourceDetachBacking:
            return (detachBacking(request), [])

        case Command.getCapsetInfo:
            return capsetInfo(request)

        case Command.getCapset:
            return capset(request)

        default:
            // EDID and the 3D commands are not offered.
            return (Response.errorUnspecified, [])
        }
    }

    /// The payload of `GET_DISPLAY_INFO`: `VIRTIO_GPU_MAX_SCANOUTS` entries, of which
    /// only scanout 0 is enabled, at the preferred size.
    private func displayInfoPayload() -> [UInt8] {
        var payload: [UInt8] = []
        payload.reserveCapacity(Self.scanoutLimit * Self.displayOneSize)
        for index in 0..<Self.scanoutLimit {
            let enabled = index == 0
            let width = enabled ? preferredWidth : 0
            let height = enabled ? preferredHeight : 0
            payload += littleEndianBytes(UInt32(0)) + littleEndianBytes(UInt32(0))
            payload += littleEndianBytes(width) + littleEndianBytes(height)
            payload += littleEndianBytes(enabled ? UInt32(1) : UInt32(0))
            payload += littleEndianBytes(UInt32(0))
        }
        return payload
    }

    // MARK: - Capsets

    /// `GET_CAPSET_INFO`: `capset_index` at offset 24. The reply carries the id, the
    /// max version and the max size of that capset. Only 3D mode has capsets.
    private func capsetInfo(_ request: [UInt8]) -> (UInt32, [UInt8]) {
        guard let threeD else { return (Response.errorUnspecified, []) }
        guard request.count >= 32 else { return (Response.errorUnspecified, []) }
        let index = Int(littleEndian32(request, at: 24))
        guard index < threeD.capsets.count else { return (Response.errorInvalidParameter, []) }
        let capset = threeD.capsets[index]
        let payload = littleEndianBytes(capset.id)
            + littleEndianBytes(capset.maxVersion)
            + littleEndianBytes(UInt32(capset.data.count))
            + littleEndianBytes(UInt32(0))
        return (Response.okCapsetInfo, payload)
    }

    /// `GET_CAPSET`: `capset_id` at offset 24 and `capset_version` at 28. The reply
    /// carries the capset's data. An unknown id or a version above the max is refused.
    private func capset(_ request: [UInt8]) -> (UInt32, [UInt8]) {
        guard let threeD else { return (Response.errorUnspecified, []) }
        guard request.count >= 32 else { return (Response.errorUnspecified, []) }
        let id = littleEndian32(request, at: 24)
        let version = littleEndian32(request, at: 28)
        guard let capset = threeD.capsets.first(where: { $0.id == id }),
              version <= capset.maxVersion else {
            return (Response.errorInvalidParameter, [])
        }
        return (Response.okCapset, capset.data)
    }

    // MARK: - Commands

    /// `RESOURCE_CREATE_2D`: `resource_id`, `format`, `width`, `height` at offset 24.
    private func createResource(_ request: [UInt8]) -> UInt32 {
        guard request.count >= 40 else { return Response.errorUnspecified }
        let id = littleEndian32(request, at: 24)
        let format = littleEndian32(request, at: 28)
        let width = littleEndian32(request, at: 32)
        let height = littleEndian32(request, at: 36)

        guard id != 0 else { return Response.errorInvalidResource }
        guard resources[id] == nil else { return Response.errorUnspecified }
        guard Self.channelOrder(of: format) != nil else { return Response.errorInvalidParameter }
        guard width > 0, height > 0 else { return Response.errorInvalidParameter }

        let byteCount = UInt64(width) * UInt64(height) * 4
        guard byteCount <= Self.maximumResourceBytes else { return Response.errorOutOfMemory }

        resources[id] = Resource(
            format: format,
            width: Int(width),
            height: Int(height),
            pixels: [UInt8](repeating: 0, count: Int(byteCount))
        )
        return Response.okNoData
    }

    /// `RESOURCE_UNREF`: `resource_id` at offset 24. A scanout showing the resource is
    /// disabled with it.
    private func unrefResource(_ request: [UInt8]) -> UInt32 {
        guard request.count >= 32 else { return Response.errorUnspecified }
        let id = littleEndian32(request, at: 24)
        guard resources.removeValue(forKey: id) != nil else { return Response.errorInvalidResource }
        if scanout?.resourceID == id {
            scanout = nil
        }
        return Response.okNoData
    }

    /// `SET_SCANOUT`: rectangle at offset 24, `scanout_id` at 40, `resource_id` at 44.
    /// Resource 0 disables the scanout.
    private func setScanout(_ request: [UInt8]) -> UInt32 {
        guard request.count >= 48 else { return Response.errorUnspecified }
        let area = readRect(request, at: 24)
        let scanoutID = littleEndian32(request, at: 40)
        let id = littleEndian32(request, at: 44)

        guard scanoutID == 0 else { return Response.errorInvalidScanout }
        guard id != 0 else {
            scanout = nil
            scanoutHasContent = false
            return Response.okNoData
        }
        guard let resource = resources[id] else { return Response.errorInvalidResource }
        guard fits(area, in: resource) else { return Response.errorInvalidParameter }

        scanout = Scanout(
            resourceID: id,
            x: Int(area.x),
            y: Int(area.y),
            width: Int(area.width),
            height: Int(area.height)
        )
        scanoutHasContent = false
        return Response.okNoData
    }

    /// `RESOURCE_FLUSH`: rectangle at offset 24, `resource_id` at 40. A flush of the
    /// scanout resource counts as one frame.
    private func flushResource(_ request: [UInt8]) -> UInt32 {
        guard request.count >= 48 else { return Response.errorUnspecified }
        let area = readRect(request, at: 24)
        let id = littleEndian32(request, at: 40)

        guard let resource = resources[id] else { return Response.errorInvalidResource }
        guard fits(area, in: resource) else { return Response.errorInvalidParameter }
        if scanout?.resourceID == id {
            flushes += 1
            scanoutFlushPending = true
            LatencyTrace.shared?.record(.gpuFlush, Int(area.width) * Int(area.height))
        }
        return Response.okNoData
    }

    /// `TRANSFER_TO_HOST_2D`: rectangle at offset 24, backing `offset` (u64) at 40,
    /// `resource_id` at 48. `offset` is the byte position of the rectangle's first
    /// pixel in the backing store (the driver computes `y × stride + x × 4`), and each
    /// following row is read `stride` bytes further on.
    private func transferToHost(_ request: [UInt8]) -> UInt32 {
        guard request.count >= 56 else { return Response.errorUnspecified }
        let area = readRect(request, at: 24)
        let offset = littleEndian64(request, at: 40)
        let id = littleEndian32(request, at: 48)

        guard let resource = resources[id] else { return Response.errorInvalidResource }
        guard fits(area, in: resource) else { return Response.errorInvalidParameter }

        let stride = resource.width * 4
        let rowBytes = Int(area.width) * 4
        let backing = resource.backing
        // Read every row before writing any, so a transfer that fails part way leaves
        // the host copy as it was.
        var rows: [[UInt8]] = []
        rows.reserveCapacity(Int(area.height))
        for row in 0..<Int(area.height) {
            // The offset already names the rectangle's origin, so only the rows that
            // follow it are stepped by the stride.
            let source = offset + UInt64(row * stride)
            guard let bytes = gather(backing, from: source, count: rowBytes) else {
                return Response.errorUnspecified
            }
            rows.append(bytes)
        }
        for (row, bytes) in rows.enumerated() {
            let destination = (Int(area.y) + row) * stride + Int(area.x) * 4
            resource.pixels.replaceSubrange(destination..<(destination + rowBytes), with: bytes)
        }
        if scanout?.resourceID == id {
            scanoutHasContent = true
            LatencyTrace.shared?.record(.gpuTransfer, Int(area.width) * Int(area.height))
        }
        if var state = cursor, state.resourceID == id {
            // The cursor shows the resource, so its image follows the new pixels.
            let image = Self.cursorImage(from: resource)
            state.width = image.width
            state.height = image.height
            state.pixels = image.pixels
            state.generation &+= 1
            cursor = state
            cursorChangePending = true
        }
        return Response.okNoData
    }

    /// `RESOURCE_ATTACH_BACKING`: `resource_id` at 24, `nr_entries` at 28, then the
    /// entries (`addr` u64, `length` u32, padding) from offset 32. Every entry must lie
    /// in guest RAM. A new attach replaces the backing store.
    private func attachBacking(_ request: [UInt8]) -> UInt32 {
        guard request.count >= 32 else { return Response.errorUnspecified }
        let id = littleEndian32(request, at: 24)
        let count = littleEndian32(request, at: 28)

        guard resources[id] != nil else { return Response.errorInvalidResource }
        guard count <= Self.maximumBackingEntries,
              request.count >= 32 + Int(count) * 16 else {
            return Response.errorUnspecified
        }

        var backing: [BackingRange] = []
        backing.reserveCapacity(Int(count))
        for index in 0..<Int(count) {
            let base = 32 + index * 16
            let address = littleEndian64(request, at: base)
            let length = Int(littleEndian32(request, at: base + 8))
            guard memory.contains(address, length: length) else { return Response.errorUnspecified }
            backing.append(BackingRange(address: address, length: length))
        }
        resources[id]?.backing = backing
        return Response.okNoData
    }

    /// `RESOURCE_DETACH_BACKING`: `resource_id` at offset 24.
    private func detachBacking(_ request: [UInt8]) -> UInt32 {
        guard request.count >= 32 else { return Response.errorUnspecified }
        let id = littleEndian32(request, at: 24)
        guard resources[id] != nil else { return Response.errorInvalidResource }
        resources[id]?.backing = []
        return Response.okNoData
    }

    // MARK: - Backing store access

    /// Copies `count` bytes starting `offset` bytes into the backing store, reading
    /// them through guest memory. Returns `nil` when the backing store is too short
    /// or a range does not resolve.
    private func gather(_ backing: [BackingRange], from offset: UInt64, count: Int) -> [UInt8]? {
        var result: [UInt8] = []
        result.reserveCapacity(count)
        var position = offset
        var remaining = count
        var entryStart: UInt64 = 0

        for entry in backing where remaining > 0 {
            let entryLength = UInt64(entry.length)
            let entryEnd = entryStart + entryLength
            if position < entryEnd {
                let within = position - entryStart
                let take = min(UInt64(remaining), entryLength - within)
                guard let pointer = memory.pointer(at: entry.address + within, length: Int(take)) else {
                    return nil
                }
                result.append(contentsOf: UnsafeRawBufferPointer(start: UnsafeRawPointer(pointer), count: Int(take)))
                position += take
                remaining -= Int(take)
            }
            entryStart = entryEnd
        }
        return remaining == 0 ? result : nil
    }

    // MARK: - Helpers

    /// Whether a rectangle is non-empty and lies inside the resource.
    private func fits(_ area: Rect, in resource: Resource) -> Bool {
        guard area.width > 0, area.height > 0 else { return false }
        return UInt64(area.x) + UInt64(area.width) <= UInt64(resource.width)
            && UInt64(area.y) + UInt64(area.height) <= UInt64(resource.height)
    }

    private func readRect(_ request: [UInt8], at offset: Int) -> Rect {
        Rect(
            x: littleEndian32(request, at: offset),
            y: littleEndian32(request, at: offset + 4),
            width: littleEndian32(request, at: offset + 8),
            height: littleEndian32(request, at: offset + 12)
        )
    }

    /// Builds a reply: the control header (with the fence echoed when the request
    /// carried one) followed by the payload.
    private func reply(type: UInt32, payload: [UInt8], to request: ControlHeader?) -> [UInt8] {
        var bytes = littleEndianBytes(type)
        if let request, request.flags & Self.flagFence != 0 {
            bytes += littleEndianBytes(Self.flagFence)
            bytes += littleEndianBytes(request.fence)
            bytes += littleEndianBytes(request.context)
            bytes += [request.ringIndex, 0, 0, 0]
        } else {
            bytes += littleEndianBytes(UInt32(0))
            bytes += littleEndianBytes(UInt64(0))
            bytes += littleEndianBytes(request?.context ?? 0)
            bytes += [0, 0, 0, 0]
        }
        return bytes + payload
    }

    /// Writes `bytes` into the device-writable buffers in order. Returns the number of
    /// bytes written, which is what the used ring reports.
    private func copyOut(_ bytes: [UInt8], to buffers: [VirtQueueBuffer]) -> UInt32 {
        var written = 0
        for buffer in buffers where written < bytes.count {
            let count = min(Int(buffer.length), bytes.count - written)
            guard count > 0, let destination = memory.pointer(at: buffer.address, length: count) else {
                continue
            }
            bytes.withUnsafeBytes { source in
                destination.copyMemory(from: source.baseAddress! + written, byteCount: count)
            }
            written += count
        }
        return UInt32(written)
    }

    /// Concatenates the device-readable buffers of a request. Returns `nil` when a
    /// buffer does not resolve or the request is larger than the device accepts.
    private func readBytes(_ buffers: [VirtQueueBuffer]) -> [UInt8]? {
        let total = buffers.reduce(0) { $0 + Int($1.length) }
        guard total <= Self.maximumRequestBytes else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(total)
        for buffer in buffers where buffer.length > 0 {
            guard let pointer = memory.pointer(at: buffer.address, length: Int(buffer.length)) else {
                return nil
            }
            bytes.append(contentsOf: UnsafeRawBufferPointer(start: UnsafeRawPointer(pointer), count: Int(buffer.length)))
        }
        return bytes
    }

    /// Byte index of red, green and blue within one pixel of an accepted format. The
    /// alpha or padding byte is ignored: the frame is opaque.
    private static func channelOrder(of format: UInt32) -> (red: Int, green: Int, blue: Int)? {
        switch format {
        case Format.b8g8r8a8, Format.b8g8r8x8, Format.a8r8g8b8, Format.x8r8g8b8:
            return (red: 2, green: 1, blue: 0)
        case Format.r8g8b8a8, Format.x8b8g8r8, Format.a8b8g8r8, Format.r8g8b8x8:
            return (red: 0, green: 1, blue: 2)
        default:
            return nil
        }
    }

    private static func commandName(_ type: UInt32) -> String {
        switch type {
        case Command.getDisplayInfo: return "GET_DISPLAY_INFO"
        case Command.resourceCreate2D: return "RESOURCE_CREATE_2D"
        case Command.resourceUnref: return "RESOURCE_UNREF"
        case Command.setScanout: return "SET_SCANOUT"
        case Command.resourceFlush: return "RESOURCE_FLUSH"
        case Command.transferToHost2D: return "TRANSFER_TO_HOST_2D"
        case Command.resourceAttachBacking: return "RESOURCE_ATTACH_BACKING"
        case Command.resourceDetachBacking: return "RESOURCE_DETACH_BACKING"
        case Command.updateCursor: return "UPDATE_CURSOR"
        case Command.moveCursor: return "MOVE_CURSOR"
        default: return "0x" + String(type, radix: 16)
        }
    }
}

// MARK: - Little endian helpers

private func littleEndian32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
    (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << (8 * UInt32($1)) }
}

private func littleEndian64(_ bytes: [UInt8], at offset: Int) -> UInt64 {
    (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[offset + $1]) << (8 * UInt64($1)) }
}

private func littleEndianBytes(_ value: UInt32) -> [UInt8] {
    (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32($0))) }
}

private func littleEndianBytes(_ value: UInt64) -> [UInt8] {
    (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }
}
