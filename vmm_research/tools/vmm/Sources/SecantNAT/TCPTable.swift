// Sources/SecantNAT/TCPTable.swift
// Pure TCP state machine for guest-initiated connections.

import Foundation

public struct TCPConnectionKey: Hashable, Sendable {
    public let guestPort: UInt16
    public let visibleAddress: IPv4Address
    public let visiblePort: UInt16

    public init(guestPort: UInt16, visibleAddress: IPv4Address, visiblePort: UInt16) {
        self.guestPort = guestPort
        self.visibleAddress = visibleAddress
        self.visiblePort = visiblePort
    }
}

public enum TCPHostAction: Equatable, Sendable {
    case connect(TCPConnectionKey, address: IPv4Address, port: UInt16)
    case send(TCPConnectionKey, [UInt8])
    case shutdownWrite(TCPConnectionKey)
    case close(TCPConnectionKey)
}

public final class TCPTable {
    public init(initialSequence: @escaping () -> UInt32 = { UInt32.random(in: .min ... .max) }) {
        self.initialSequence = initialSequence
    }

    public static let maxConnections = 1024
    public static let receiveWindowBytes = 1 << 20
    public static let maxSendBuffer = 1 << 20
    /// Most data sent to the guest that it has not yet acknowledged. The guest's
    /// NIC queue is finite, so a fast host source must not put the whole send
    /// buffer in flight at once.
    public static let maxGuestInFlight = 256 * 1024

    public var onHostAction: ((TCPHostAction) -> Void)?

    public var connectionCount: Int {
        connections.count
    }

    public var nextDeadline: Double? {
        var earliest: Double? = nil
        for connection in connections.values {
            if let deadline = connection.nextDeadline {
                if earliest == nil || deadline < earliest! {
                    earliest = deadline
                }
            }
        }
        return earliest
    }

    public func handleGuestSegment(
        _ segment: TCPSegment,
        key: TCPConnectionKey,
        hostAddress: IPv4Address,
        hostPort: UInt16,
        now: Double
    ) -> [TCPSegment] {
        if let connection = connections[key] {
            return connection.handleGuestSegment(segment, hostAddress: hostAddress, hostPort: hostPort, now: now)
        }

        if segment.flags.contains(.rst) {
            return []
        }

        if segment.flags.contains(.syn) && !segment.flags.contains(.ack) {
            if connections.count >= TCPTable.maxConnections {
                return [rstReply(for: segment, key: key)]
            }
            let connection = TCPConnection(
                key: key,
                guestISN: segment.sequence,
                guestMSS: segment.mss ?? 536,
                guestWindowScale: segment.windowScale,
                initialSequence: initialSequence,
                table: self
            )
            connections[key] = connection
            onHostAction?(.connect(key, address: hostAddress, port: hostPort))
            return []
        }

        return [rstForUnknown(segment: segment, key: key)]
    }

    public func hostConnected(_ key: TCPConnectionKey, now: Double) -> [TCPSegment] {
        guard let connection = connections[key] else { return [] }
        return connection.hostConnected(now: now)
    }

    public func hostConnectFailed(_ key: TCPConnectionKey) -> [TCPSegment] {
        guard let connection = connections[key] else { return [] }
        let segments = connection.hostConnectFailed()
        connections.removeValue(forKey: key)
        return segments
    }

    public func hostReceived(_ key: TCPConnectionKey, _ bytes: [UInt8], now: Double) -> (accepted: Int, segments: [TCPSegment]) {
        guard let connection = connections[key] else { return (0, []) }
        return connection.hostReceived(bytes, now: now)
    }

    public func freeSendSpace(_ key: TCPConnectionKey) -> Int {
        guard let connection = connections[key] else { return 0 }
        return connection.freeSendSpace
    }

    public func hostEndOfStream(_ key: TCPConnectionKey, now: Double) -> [TCPSegment] {
        guard let connection = connections[key] else { return [] }
        return connection.hostEndOfStream(now: now)
    }

    public func hostFailed(_ key: TCPConnectionKey) -> [TCPSegment] {
        guard let connection = connections[key] else { return [] }
        let segments = connection.hostFailed()
        connections.removeValue(forKey: key)
        return segments
    }

    public func setHostBacklog(_ key: TCPConnectionKey, bytes: Int) -> [TCPSegment] {
        guard let connection = connections[key] else { return [] }
        return connection.setHostBacklog(bytes: bytes)
    }

    /// The guest bytes held out of order for `key`. Internal so the tests can
    /// assert an exact count: the advertised window is scaled down by up to 127
    /// bytes per step, which hides small drifts in the backlog.
    func outOfOrderByteCount(_ key: TCPConnectionKey) -> Int {
        connections[key]?.outOfOrderData.byteCount ?? 0
    }

    /// The whole guest backlog for `key`: bytes held out of order plus in-order
    /// bytes the host socket has not written yet.
    func hostBacklog(_ key: TCPConnectionKey) -> Int {
        connections[key]?.hostBacklog ?? 0
    }

    /// Payload bytes the out-of-order store has copied so far for `key`, so a
    /// test can hold the store to a copying budget instead of a wall clock.
    func outOfOrderCopyCount(_ key: TCPConnectionKey) -> Int {
        connections[key]?.outOfOrderData.copiedBytes ?? 0
    }

    func hostDidWrite(_ key: TCPConnectionKey, bytes: Int) -> [TCPSegment] {
        guard let connection = connections[key] else { return [] }
        return connection.setHostBacklog(bytes: connection.hostBacklog - bytes)
    }

    public func tick(now: Double) -> [TCPSegment] {
        tickByConnection(now: now).flatMap { $0.segments }
    }

    /// The segments due at `now`, grouped by the connection that sends them. A
    /// retransmission must leave from its own connection's address and port.
    public func tickByConnection(now: Double) -> [(key: TCPConnectionKey, segments: [TCPSegment])] {
        var groups: [(key: TCPConnectionKey, segments: [TCPSegment])] = []
        var closedKeys: [TCPConnectionKey] = []
        let keys = Array(connections.keys)
        for key in keys {
            guard let connection = connections[key] else { continue }
            let (out, shouldClose) = connection.tick(now: now)
            if !out.isEmpty {
                groups.append((key: key, segments: out))
            }
            if shouldClose {
                connections.removeValue(forKey: key)
                closedKeys.append(key)
            }
        }
        for key in closedKeys {
            onHostAction?(.close(key))
        }
        return groups
    }

    // MARK: - Internal

    fileprivate func removeConnection(_ key: TCPConnectionKey) {
        connections.removeValue(forKey: key)
    }

    fileprivate func emit(_ action: TCPHostAction) {
        onHostAction?(action)
    }

    // MARK: - Private

    private let initialSequence: () -> UInt32
    private var connections: [TCPConnectionKey: TCPConnection] = [:]

    private func rstReply(for segment: TCPSegment, key: TCPConnectionKey) -> TCPSegment {
        let ack = seqAdd(segment.sequence, tcpLength(segment))
        return TCPSegment(
            sourcePort: key.visiblePort,
            destinationPort: key.guestPort,
            sequence: 0,
            acknowledgement: ack,
            flags: [.rst, .ack],
            window: 0
        )
    }

    private func rstForUnknown(segment: TCPSegment, key: TCPConnectionKey) -> TCPSegment {
        if segment.flags.contains(.ack) {
            return TCPSegment(
                sourcePort: key.visiblePort,
                destinationPort: key.guestPort,
                sequence: segment.acknowledgement,
                acknowledgement: 0,
                flags: [.rst],
                window: 0
            )
        } else {
            let ack = seqAdd(segment.sequence, tcpLength(segment))
            return TCPSegment(
                sourcePort: key.visiblePort,
                destinationPort: key.guestPort,
                sequence: 0,
                acknowledgement: ack,
                flags: [.rst, .ack],
                window: 0
            )
        }
    }
}

// MARK: - Sequence arithmetic

@inline(__always) private func seqAdd(_ a: UInt32, _ b: UInt32) -> UInt32 {
    a &+ b
}

@inline(__always) private func seqLessThan(_ a: UInt32, _ b: UInt32) -> Bool {
    // Signed comparison modulo 2^32.
    let diff = Int32(bitPattern: a &- b)
    return diff < 0
}

@inline(__always) private func seqLessThanOrEqual(_ a: UInt32, _ b: UInt32) -> Bool {
    a == b || seqLessThan(a, b)
}

@inline(__always) private func seqGreaterThan(_ a: UInt32, _ b: UInt32) -> Bool {
    seqLessThan(b, a)
}

@inline(__always) private func seqGreaterThanOrEqual(_ a: UInt32, _ b: UInt32) -> Bool {
    a == b || seqGreaterThan(a, b)
}

private func tcpLength(_ segment: TCPSegment) -> UInt32 {
    var length = UInt32(segment.payload.count)
    if segment.flags.contains(.syn) { length &+= 1 }
    if segment.flags.contains(.fin) { length &+= 1 }
    return length
}

// MARK: - Connection

/// A byte FIFO whose front can be dropped without moving the rest. Dropping the
/// front only advances `head`; the dead prefix is released once it is at least
/// half of the storage, which keeps removal amortised O(1) per byte.
private struct ByteQueue {
    private var storage: [UInt8] = []
    private var head = 0

    var count: Int { storage.count - head }
    var isEmpty: Bool { count == 0 }

    mutating func append<S: Sequence>(contentsOf bytes: S) where S.Element == UInt8 {
        storage.append(contentsOf: bytes)
    }

    mutating func removeFirst(_ n: Int) {
        head += n
        if head == storage.count {
            storage.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 64 * 1024 && head * 2 >= storage.count {
            storage.removeFirst(head)
            head = 0
        }
    }

    subscript(index: Int) -> UInt8 {
        storage[head + index]
    }

    subscript(range: Range<Int>) -> ArraySlice<UInt8> {
        storage[(head + range.lowerBound)..<(head + range.upperBound)]
    }
}

/// One stored run of guest bytes that arrived ahead of `rcvNext`.
private struct OutOfOrderChunk {
    var start: UInt32
    var bytes: [UInt8]

    var end: UInt32 { start &+ UInt32(bytes.count) }
}

/// Guest bytes that arrived ahead of `rcvNext`, kept as disjoint chunks in
/// ascending sequence order together with a running byte count. A chunk is
/// written once and never rewritten, so adding bytes at either end of the
/// stored data copies only the bytes that were just inserted. All comparisons
/// are relative to the caller's `rcvNext`, so the sequence number wrap-around is
/// handled by the same helpers as the rest of the table.
private struct OutOfOrderStore {
    private(set) var byteCount = 0
    /// Payload bytes the store has copied so far, so a test can hold it to a
    /// copying budget instead of a wall clock.
    private(set) var copiedBytes = 0
    private var chunks: [OutOfOrderChunk] = []
    /// Chunks below this index have been consumed. Removing from the front only
    /// moves the head; the storage is compacted once the dead prefix is large.
    private var head = 0

    var isEmpty: Bool { head == chunks.count }

    private var count: Int { chunks.count - head }

    private subscript(index: Int) -> OutOfOrderChunk {
        get { chunks[head + index] }
        set { chunks[head + index] = newValue }
    }

    /// The first chunk that ends after `sequence`, or `count` when every chunk
    /// lies wholly before it. Chunks are sorted and disjoint, so their ends are
    /// sorted too and a binary search applies.
    private func firstChunkEndingAfter(_ sequence: UInt32) -> Int {
        var low = 0
        var high = count
        while low < high {
            let mid = (low + high) / 2
            if seqLessThanOrEqual(self[mid].end, sequence) {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    private mutating func appendChunk(_ chunk: OutOfOrderChunk) {
        chunks.append(chunk)
    }

    private mutating func prependChunk(_ chunk: OutOfOrderChunk) {
        if head > 0 {
            head -= 1
            chunks[head] = chunk
            return
        }
        // Grow a fresh prefix so that prepending stays amortised O(1).
        let padding = max(8, chunks.count)
        var rebuilt = [OutOfOrderChunk](repeating: chunk, count: padding)
        rebuilt.append(contentsOf: chunks)
        chunks = rebuilt
        head = padding - 1
    }

    private mutating func insertChunk(_ chunk: OutOfOrderChunk, at index: Int) {
        if index == 0 {
            prependChunk(chunk)
        } else if index == count {
            appendChunk(chunk)
        } else {
            chunks.insert(chunk, at: head + index)
        }
    }

    private mutating func removeFirstChunk() {
        head += 1
        if head == chunks.count {
            chunks.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 1024 && head * 2 >= chunks.count {
            chunks.removeFirst(head)
            head = 0
        }
    }

    /// Stores the parts of `bytes`, which begin at `start`, that no chunk holds
    /// yet, and returns how many bytes were added. Existing bytes win: the guest
    /// resends identical data, so a stored chunk is never rewritten. When the
    /// new bytes would take the store past `limit` nothing is stored at all and
    /// zero is returned.
    mutating func insert(start: UInt32, bytes: [UInt8], limit: Int) -> Int {
        guard !bytes.isEmpty else { return 0 }
        let segmentEnd = start &+ UInt32(bytes.count)

        var index = firstChunkEndingAfter(start)
        var cursor = start
        var pieces: [(index: Int, start: UInt32, bytes: [UInt8])] = []
        var added = 0
        while seqLessThan(cursor, segmentEnd) {
            if index < count {
                let chunk = self[index]
                if seqLessThan(cursor, chunk.start) {
                    let pieceEnd = seqLessThan(chunk.start, segmentEnd) ? chunk.start : segmentEnd
                    let offset = Int(cursor &- start)
                    let piece = Array(bytes[offset..<(offset + Int(pieceEnd &- cursor))])
                    pieces.append((index, cursor, piece))
                    added += piece.count
                    cursor = pieceEnd
                }
                if seqLessThan(cursor, chunk.end) { cursor = chunk.end }
                index += 1
            } else {
                let offset = Int(cursor &- start)
                let piece = Array(bytes[offset...])
                pieces.append((index, cursor, piece))
                added += piece.count
                cursor = segmentEnd
            }
        }

        guard byteCount + added <= limit else { return 0 }
        // Insert from the back so the recorded indices stay valid.
        for piece in pieces.reversed() {
            insertChunk(OutOfOrderChunk(start: piece.start, bytes: piece.bytes), at: piece.index)
        }
        copiedBytes += added
        byteCount += added
        return added
    }

    /// Drops every byte below `limit` and returns how many were thrown away.
    /// Those bytes were retransmitted by the guest in order, so they will never
    /// be delivered from here and must leave the backlog.
    mutating func discard(upTo limit: UInt32) -> Int {
        var removed = 0
        while !isEmpty, seqLessThanOrEqual(self[0].end, limit) {
            removed += self[0].bytes.count
            removeFirstChunk()
        }
        if !isEmpty, seqLessThan(self[0].start, limit) {
            let drop = Int(limit &- self[0].start)
            removed += drop
            self[0] = OutOfOrderChunk(start: limit, bytes: Array(self[0].bytes.dropFirst(drop)))
        }
        byteCount -= removed
        return removed
    }

    /// Appends every chunk that starts exactly at `next` and advances `next` over
    /// it, dropping the chunks as they are consumed. The appended bytes were
    /// already counted in the backlog when they were buffered, so the caller must
    /// not count them again.
    mutating func take(from next: inout UInt32, into out: inout [UInt8]) {
        while !isEmpty, self[0].start == next {
            let chunk = self[0]
            out.append(contentsOf: chunk.bytes)
            copiedBytes += chunk.bytes.count
            next = next &+ UInt32(chunk.bytes.count)
            byteCount -= chunk.bytes.count
            removeFirstChunk()
        }
    }
}

private final class TCPConnection {
    enum State {
        case connecting
        case synReceived
        case established
        case finWaitGuest // guest sent FIN, waiting for host to finish
        case closeWait    // host EOF received, waiting for guest FIN
        case lastAck      // sent FIN after guest FIN, waiting for ACK
        case closing      // both sides FINed, waiting for ACKs
    }

    let key: TCPConnectionKey
    let guestISN: UInt32
    let guestMSS: Int
    let guestWindowScale: UInt8?
    let ourWindowScale: UInt8
    let mss: Int

    var state: State = .connecting

    // Receive side (from guest)
    var rcvNext: UInt32
    var guestFinReceived = false
    var guestFinAckedByUs = false // we have acked guest FIN

    // Send side (to guest)
    var sndUna: UInt32 = 0
    var sndNxt: UInt32 = 0
    var ourISN: UInt32 = 0
    var sendBuffer = ByteQueue() // unsent + unacknowledged data
    var sendBufferBase: UInt32 = 0 // sequence of sendBuffer[0] (== sndUna when buffer not empty)
    var finSeq: UInt32? = nil
    var finSent = false
    var finAcked = false
    var hostEof = false

    // Guest window
    var guestWindow: UInt32 = 65535

    // Retransmission
    var rto: Double = 0.2
    var retransmitDeadline: Double? = nil
    var retransmitCount: Int = 0
    var duplicateAckCount: Int = 0
    /// Set while loss recovery runs: the send position when it started. Until an ACK
    /// reaches it, every partial ACK reveals a further lost segment, which is resent
    /// at once.
    var recoveryPoint: UInt32? = nil
    var lastAcked: UInt32 = 0

    // Persist (zero window probe)
    var persistDeadline: Double? = nil

    // Host backlog / advertised window
    var hostBacklog: Int = 0
    var lastAdvertisedWindow = 0
    var advertisedEnd: UInt32
    var outOfOrderData = OutOfOrderStore()

    weak var table: TCPTable?
    let initialSequence: () -> UInt32

    init(
        key: TCPConnectionKey,
        guestISN: UInt32,
        guestMSS: UInt16,
        guestWindowScale: UInt8?,
        initialSequence: @escaping () -> UInt32,
        table: TCPTable
    ) {
        self.key = key
        self.guestISN = guestISN
        self.guestMSS = max(1, Int(guestMSS))
        self.guestWindowScale = guestWindowScale
        self.ourWindowScale = guestWindowScale != nil ? 7 : 0
        self.mss = min(self.guestMSS, 1460)
        self.rcvNext = seqAdd(guestISN, 1)
        self.advertisedEnd = self.rcvNext
        self.initialSequence = initialSequence
        self.table = table
    }

    var nextDeadline: Double? {
        var d = retransmitDeadline
        if let p = persistDeadline {
            if d == nil || p < d! { d = p }
        }
        return d
    }

    var freeSendSpace: Int {
        max(0, TCPTable.maxSendBuffer - sendBuffer.count)
    }

    func advertisedWindow() -> Int {
        // Out-of-order data is already counted in `hostBacklog`, so subtracting
        // it here again would halve the credit granted to the guest.
        max(0, TCPTable.receiveWindowBytes - hostBacklog)
    }

    func windowField(syn: Bool = false) -> UInt16 {
        let shift = syn ? 0 : Int(ourWindowScale)
        let field = UInt16(clamping: advertisedWindow() >> shift)
        lastAdvertisedWindow = Int(field) << shift
        // Rounding a scaled field down must not revoke credit already in flight.
        let end = rcvNext &+ UInt32(lastAdvertisedWindow)
        if seqGreaterThan(end, advertisedEnd) { advertisedEnd = end }
        return field
    }

    func makeSegment(flags: TCPFlags, seq: UInt32, ack: UInt32? = nil, payload: [UInt8] = [], mss: UInt16? = nil, windowScale: UInt8? = nil) -> TCPSegment {
        TCPSegment(
            sourcePort: key.visiblePort,
            destinationPort: key.guestPort,
            sequence: seq,
            acknowledgement: ack ?? rcvNext,
            flags: flags,
            window: windowField(),
            mss: mss,
            windowScale: windowScale,
            payload: payload
        )
    }

    func makeAck() -> TCPSegment {
        makeSegment(flags: [.ack], seq: sndNxt)
    }

    func handleGuestSegment(_ segment: TCPSegment, hostAddress: IPv4Address, hostPort: UInt16, now: Double) -> [TCPSegment] {
        if segment.flags.contains(.rst) {
            table?.removeConnection(key)
            table?.emit(.close(key))
            return []
        }

        switch state {
        case .connecting:
            if segment.flags.contains(.syn) && !segment.flags.contains(.ack) {
                // Repeated SYN while connecting → nothing.
                return []
            }
            return []

        case .synReceived:
            if segment.flags.contains(.ack) {
                if seqGreaterThanOrEqual(segment.acknowledgement, seqAdd(ourISN, 1)) {
                    sndUna = seqAdd(ourISN, 1)
                    sndNxt = sndUna
                    sendBufferBase = sndUna
                    state = .established
                    retransmitDeadline = nil
                    retransmitCount = 0
                    rto = 0.2
                    lastAcked = sndUna
                    duplicateAckCount = 0
                    updateGuestWindow(segment)
                    var out: [TCPSegment] = []
                    out.append(contentsOf: processEstablishedSegment(segment, now: now))
                    return out
                }
            }
            if segment.flags.contains(.syn) && !segment.flags.contains(.ack) {
                // retransmitted SYN from guest? ignore
                return []
            }
            return []

        case .established, .finWaitGuest, .closeWait, .lastAck, .closing:
            return processEstablishedSegment(segment, now: now)
        }
    }

    func processEstablishedSegment(_ segment: TCPSegment, now: Double) -> [TCPSegment] {
        var out: [TCPSegment] = []

        // Update guest window from any ACK-bearing segment.
        if segment.flags.contains(.ack) {
            updateGuestWindow(segment)
            handleAck(segment, now: now, out: &out)
        }

        // Data handling
        let payload = segment.payload
        if !payload.isEmpty {
            out.append(contentsOf: handleData(payload, seq: segment.sequence))
        }

        // FIN handling
        if segment.flags.contains(.fin) {
            let finSeqNum = seqAdd(segment.sequence, UInt32(payload.count))
            if seqLessThanOrEqual(finSeqNum, rcvNext) && seqGreaterThanOrEqual(seqAdd(finSeqNum, 1), rcvNext) {
                if !guestFinReceived {
                    guestFinReceived = true
                    rcvNext = seqAdd(finSeqNum, 1)
                    guestFinAckedByUs = true
                    table?.emit(.shutdownWrite(key))
                    out.append(makeAck())
                    if state == .established {
                        state = .finWaitGuest
                    } else if state == .closeWait {
                        state = .closing
                    }
                } else {
                    // duplicate FIN
                    out.append(makeAck())
                }
            } else if payload.isEmpty {
                // FIN not in order but maybe duplicate ack needed
                out.append(makeAck())
            }
        }

        // If our FIN was acked and guest FIN acked, close
        if finAcked && guestFinReceived {
            table?.removeConnection(key)
            table?.emit(.close(key))
            return out
        }

        // After ACK processing, try to send more data
        if state == .established || state == .finWaitGuest || state == .closeWait || state == .closing || state == .lastAck {
            out.append(contentsOf: sendMore(now: now))
        }

        // If FIN sent and acked in lastAck
        if state == .lastAck && finAcked {
            if guestFinReceived {
                table?.removeConnection(key)
                table?.emit(.close(key))
            }
        }

        return out
    }

    func updateGuestWindow(_ segment: TCPSegment) {
        let scale = Int(guestWindowScale ?? 0)
        guestWindow = UInt32(segment.window) << scale
    }

    /// Counts a duplicate ACK. The third one starts loss recovery with a fast
    /// retransmit. Later duplicates do not resend: the partial ACKs that follow
    /// drive the rest of the recovery.
    private func noteDuplicateAck(now: Double, out: inout [TCPSegment]) {
        duplicateAckCount += 1
        if duplicateAckCount == 3 && recoveryPoint == nil {
            recoveryPoint = sndNxt
            out.append(contentsOf: retransmitFromUna(now: now))
        }
    }

    func handleAck(_ segment: TCPSegment, now: Double, out: inout [TCPSegment]) {
        let ackNum = segment.acknowledgement
        if seqLessThanOrEqual(ackNum, sndUna) {
            // Duplicate or old ACK
            if ackNum == sndUna && !segment.payload.isEmpty == false && !segment.flags.contains(.syn) && !segment.flags.contains(.fin) {
                // pure ACK duplicate
                if sndUna != sndNxt {
                    noteDuplicateAck(now: now, out: &out)
                }
            } else if ackNum == sndUna {
                // Could be duplicate ACK
                let hasData = !segment.payload.isEmpty
                let hasFin = segment.flags.contains(.fin)
                let hasSyn = segment.flags.contains(.syn)
                if !hasData && !hasFin && !hasSyn {
                    if sndUna != sndNxt || (finSent && !finAcked) {
                        noteDuplicateAck(now: now, out: &out)
                    }
                }
            }
            return
        }

        if seqGreaterThan(ackNum, sndNxt) {
            // ACK beyond what we sent - ignore
            return
        }

        // New ACK
        let ackedBytes = ackNum &- sndUna
        sndUna = ackNum
        duplicateAckCount = 0
        lastAcked = ackNum
        retransmitCount = 0
        rto = 0.2

        // Remove acknowledged data from send buffer
        let ackedInt = Int(ackedBytes)
        if ackedInt > 0 && !sendBuffer.isEmpty {
            let remove = min(ackedInt, sendBuffer.count)
            sendBuffer.removeFirst(remove)
            sendBufferBase = sndUna
        } else if sendBuffer.isEmpty {
            sendBufferBase = sndUna
        }

        // A partial ACK during recovery means the next segment is lost too: resend it
        // now, instead of waiting for three more duplicate ACKs or a timeout.
        if let point = recoveryPoint {
            if seqLessThan(ackNum, point) {
                out.append(contentsOf: retransmitFromUna(now: now))
            } else {
                recoveryPoint = nil
            }
        }

        // Check FIN ack
        if let fs = finSeq, !finAcked, seqGreaterThanOrEqual(sndUna, seqAdd(fs, 1)) {
            finAcked = true
            if state == .lastAck {
                if guestFinReceived {
                    table?.removeConnection(key)
                    table?.emit(.close(key))
                }
            } else if state == .closing {
                if guestFinReceived {
                    table?.removeConnection(key)
                    table?.emit(.close(key))
                }
            }
        }

        // Update retransmit timer
        let hasUnacked = !sendBuffer.isEmpty || (finSent && !finAcked)
        if hasUnacked {
            retransmitDeadline = now + rto
        } else {
            retransmitDeadline = nil
        }

        // Persist: if window opened, clear persist
        if guestWindow > 0 {
            persistDeadline = nil
        }
    }

    func handleData(_ payload: [UInt8], seq: UInt32) -> [TCPSegment] {
        var data = payload
        var sequence = seq
        let segmentEnd = seqAdd(sequence, UInt32(data.count))
        if seqLessThan(sequence, rcvNext) {
            if seqLessThanOrEqual(segmentEnd, rcvNext) { return [makeAck()] }
            let duplicateBytes = Int(rcvNext &- sequence)
            data = Array(data.dropFirst(duplicateBytes))
            sequence = rcvNext
        }

        if sequence != rcvNext {
            // Keep only the portion that starts inside the credit the guest was
            // actually granted. Data beyond `advertisedEnd` must not be ACKed.
            let available = Int(Int32(bitPattern: advertisedEnd &- sequence))
            guard available > 0 else { return [makeAck()] }
            let inWindowCount = min(data.count, available)
            guard inWindowCount > 0 else { return [makeAck()] }

            // Only the bytes no buffered range holds yet are new; the guest resends
            // identical bytes, so keeping the ones already stored is safe. The store
            // charges the cap for those new bytes only, so a mostly duplicate segment
            // is still accepted while its new bytes fit.
            let inWindow = Array(data.prefix(inWindowCount))
            let added = outOfOrderData.insert(start: sequence, bytes: inWindow,
                                              limit: TCPTable.receiveWindowBytes)
            hostBacklog += added
            return [makeAck()]
        }

        let window = max(0, Int(Int32(bitPattern: advertisedEnd &- rcvNext)))
        let acceptCount = min(data.count, window)
        guard acceptCount > 0 else { return [makeAck()] }
        // A segment may straddle the advertised edge. Deliver the in-window
        // prefix and leave the rest for the guest to retransmit once the
        // window opens; dropping the whole segment would stall the upload.
        var accepted = Array(data.prefix(acceptCount))
        hostBacklog += acceptCount
        rcvNext = seqAdd(rcvNext, UInt32(accepted.count))
        // Buffered ranges the guest has now retransmitted over can never be
        // delivered: the bytes are released without ever reaching the host.
        let discarded = outOfOrderData.discard(upTo: rcvNext)
        hostBacklog -= discarded
        accepted.append(contentsOf: takeContiguousBufferedBytes())
        table?.emit(.send(key, accepted))
        return [makeAck()]
    }

    private func takeContiguousBufferedBytes() -> [UInt8] {
        var accepted: [UInt8] = []
        outOfOrderData.take(from: &rcvNext, into: &accepted)
        return accepted
    }

    func hostConnected(now: Double) -> [TCPSegment] {
        guard state == .connecting else { return [] }
        ourISN = initialSequence()
        sndUna = ourISN
        sndNxt = seqAdd(ourISN, 1)
        sendBufferBase = sndNxt
        lastAcked = ourISN
        state = .synReceived

        let flags: TCPFlags = [.syn, .ack]
        let mssOpt: UInt16? = 1460
        let wscaleOpt: UInt8? = guestWindowScale != nil ? ourWindowScale : nil
        let seg = TCPSegment(
            sourcePort: key.visiblePort,
            destinationPort: key.guestPort,
            sequence: ourISN,
            acknowledgement: rcvNext,
            flags: flags,
            window: windowField(syn: true),
            mss: mssOpt,
            windowScale: wscaleOpt,
            payload: []
        )
        retransmitDeadline = now + rto
        retransmitCount = 0
        return [seg]
    }

    func hostConnectFailed() -> [TCPSegment] {
        let seg = TCPSegment(
            sourcePort: key.visiblePort,
            destinationPort: key.guestPort,
            sequence: 0,
            acknowledgement: rcvNext,
            flags: [.rst, .ack],
            window: 0
        )
        return [seg]
    }

    func hostReceived(_ bytes: [UInt8], now: Double) -> (accepted: Int, segments: [TCPSegment]) {
        // Data may arrive before the guest has completed the handshake (a host that
        // speaks first). It is kept in the send buffer; nothing is sent until the
        // connection is established.
        guard state == .synReceived || state == .established || state == .finWaitGuest else { return (0, []) }
        let space = freeSendSpace
        let acceptCount = min(bytes.count, space)
        guard acceptCount > 0 else { return (0, []) }
        sendBuffer.append(contentsOf: bytes.prefix(acceptCount))
        let segments = sendMore(now: now)
        return (acceptCount, segments)
    }

    func hostEndOfStream(now: Double) -> [TCPSegment] {
        guard !hostEof else { return [] }
        hostEof = true
        if state == .established {
            state = .closeWait
        } else if state == .finWaitGuest {
            state = .closing
        }
        return sendMore(now: now)
    }

    func hostFailed() -> [TCPSegment] {
        let seg = TCPSegment(
            sourcePort: key.visiblePort,
            destinationPort: key.guestPort,
            sequence: sndNxt,
            acknowledgement: rcvNext,
            flags: [.rst, .ack],
            window: 0
        )
        return [seg]
    }

    func setHostBacklog(bytes: Int) -> [TCPSegment] {
        hostBacklog = max(0, bytes)
        let shift = Int(ourWindowScale)
        let newWindow = Int(UInt16(clamping: advertisedWindow() >> shift)) << shift
        let old = lastAdvertisedWindow
        let grew = newWindow - old
        if (grew >= 65536) || (old == 0 && newWindow > 0) {
            // Send window update ACK if in a state where we can
            if state == .established || state == .finWaitGuest || state == .closeWait || state == .closing || state == .lastAck {
                return [makeAck()]
            }
        }
        return []
    }

    func sendMore(now: Double) -> [TCPSegment] {
        var out: [TCPSegment] = []
        guard state == .established || state == .finWaitGuest || state == .closeWait || state == .closing || state == .lastAck else {
            return out
        }

        // How much data is already in flight (sent but not acked)?
        let inFlight = Int(sndNxt &- sndUna)
        let bufferInFlight = min(inFlight, sendBuffer.count)
        let unsentOffset = bufferInFlight
        let unsentData = sendBuffer.count - unsentOffset

        let effectiveWindow = Int(guestWindow)
        let availableWindow = max(0, min(effectiveWindow, TCPTable.maxGuestInFlight) - inFlight)

        if unsentData > 0 {
            if effectiveWindow == 0 {
                // Zero window: start persist timer if not running
                if persistDeadline == nil {
                    persistDeadline = now + rto
                }
                return out
            }

            var offset = unsentOffset
            var remainingWindow = availableWindow
            var segmentsToSend: [(data: [UInt8], seq: UInt32)] = []

            while offset < sendBuffer.count && remainingWindow > 0 {
                let chunkSize = min(mss, sendBuffer.count - offset, remainingWindow)
                if chunkSize <= 0 { break }
                let chunk = Array(sendBuffer[offset..<(offset + chunkSize)])
                let seq = seqAdd(sendBufferBase, UInt32(offset))
                segmentsToSend.append((chunk, seq))
                offset += chunkSize
                remainingWindow -= chunkSize
            }

            for (i, seg) in segmentsToSend.enumerated() {
                let isLast = (i == segmentsToSend.count - 1) && (offset >= sendBuffer.count) && !shouldSendFinNow()
                var flags: TCPFlags = [.ack]
                if isLast || i == segmentsToSend.count - 1 {
                    flags.insert(.psh)
                }
                let segment = makeSegment(flags: flags, seq: seg.seq, payload: seg.data)
                out.append(segment)
                let segEnd = seqAdd(seg.seq, UInt32(seg.data.count))
                if seqGreaterThan(segEnd, sndNxt) {
                    sndNxt = segEnd
                }
            }

            if !out.isEmpty {
                if retransmitDeadline == nil {
                    retransmitDeadline = now + rto
                }
                persistDeadline = nil
            }
        }

        // Send FIN if appropriate
        if shouldSendFinNow() {
            let inFlight = Int(sndNxt &- sndUna)
            let effectiveWindow = Int(guestWindow)
            let availableWindow = max(0, min(effectiveWindow, TCPTable.maxGuestInFlight) - inFlight)
            let allDataSent = (Int(sndNxt &- sendBufferBase) >= sendBuffer.count)
            if allDataSent && availableWindow >= 0 && !finSent {
                let finSequence = seqAdd(sendBufferBase, UInt32(sendBuffer.count))
                finSeq = finSequence
                finSent = true
                let seg = makeSegment(flags: [.ack, .fin], seq: finSequence)
                out.append(seg)
                let finEnd = seqAdd(finSequence, 1)
                if seqGreaterThan(finEnd, sndNxt) {
                    sndNxt = finEnd
                }
                if retransmitDeadline == nil {
                    retransmitDeadline = now + rto
                }
                if state == .closeWait && guestFinReceived {
                    state = .lastAck
                } else if state == .closeWait {
                    // stay closeWait, FIN sent
                } else if state == .closing {
                    // FIN sent in closing
                }
            }
        }

        return out
    }

    func shouldSendFinNow() -> Bool {
        return hostEof && !finSent
    }

    func retransmitFromUna(now: Double) -> [TCPSegment] {
        var out: [TCPSegment] = []
        let inFlightData = sendBuffer.count
        if inFlightData > 0 {
            let offset = 0 // retransmit from sndUna = sendBufferBase
            let chunkSize = min(mss, sendBuffer.count)
            let chunk = Array(sendBuffer[offset..<(offset + chunkSize)])
            let seg = makeSegment(flags: [.ack, .psh], seq: sndUna, payload: chunk)
            out.append(seg)
            let segEnd = seqAdd(sndUna, UInt32(chunk.count))
            if seqGreaterThan(segEnd, sndNxt) {
                sndNxt = segEnd
            }
        } else if finSent && !finAcked, let fs = finSeq {
            let seg = makeSegment(flags: [.ack, .fin], seq: fs)
            out.append(seg)
        }
        retransmitDeadline = now + rto
        return out
    }

    func tick(now: Double) -> (segments: [TCPSegment], shouldClose: Bool) {
        var out: [TCPSegment] = []

        // Check retransmit timer
        if let deadline = retransmitDeadline, now >= deadline {
            let hasUnacked = !sendBuffer.isEmpty || (finSent && !finAcked)
            if hasUnacked {
                retransmitCount += 1
                if retransmitCount > 12 {
                    // Give up
                    let seg = makeSegment(flags: [.rst, .ack], seq: sndNxt)
                    return ([seg], true)
                }
                rto = min(rto * 2.0, 3.0)
                // A timeout ends fast recovery; duplicate ACKs may start it again.
                recoveryPoint = nil
                out.append(contentsOf: retransmitFromUna(now: now))
            } else {
                retransmitDeadline = nil
            }
        }

        // Check persist timer
        if let pDeadline = persistDeadline, now >= pDeadline {
            if guestWindow == 0 {
                let hasUnacked = !sendBuffer.isEmpty || (finSent && !finAcked)
                if hasUnacked {
                    // Probe with 1 byte
                    let inFlight = Int(sndNxt &- sndUna)
                    let probeOffset = inFlight
                    if probeOffset < sendBuffer.count {
                        let byte = [sendBuffer[probeOffset]]
                        let seq = seqAdd(sendBufferBase, UInt32(probeOffset))
                        let seg = makeSegment(flags: [.ack], seq: seq, payload: byte)
                        out.append(seg)
                        let segEnd = seqAdd(seq, 1)
                        if seqGreaterThan(segEnd, sndNxt) {
                            sndNxt = segEnd
                        }
                    } else if finSent && !finAcked, let fs = finSeq {
                        let seg = makeSegment(flags: [.ack, .fin], seq: fs)
                        out.append(seg)
                    }
                    retransmitCount += 1
                    if retransmitCount > 12 {
                        let seg = makeSegment(flags: [.rst, .ack], seq: sndNxt)
                        return ([seg], true)
                    }
                    rto = min(rto * 2.0, 3.0)
                    persistDeadline = now + rto
                } else {
                    persistDeadline = nil
                }
            } else {
                persistDeadline = nil
                // Window opened, send more
                out.append(contentsOf: sendMore(now: now))
            }
        }

        // SYN-ACK retransmit in synReceived
        if state == .synReceived, let deadline = retransmitDeadline, now >= deadline {
            // Already handled above if we had unacked data, but SYN-ACK is special
        }

        return (out, false)
    }
}
