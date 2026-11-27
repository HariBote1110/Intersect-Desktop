import Foundation
import Testing
@testable import SecantNAT

@Suite("TCPTable")
struct TCPTableTests {
    private let guest = IPv4Address(10, 0, 2, 15)
    private let visible = IPv4Address(93, 184, 216, 34)
    private let host = IPv4Address(93, 184, 216, 34)

    private func makeKey(guestPort: UInt16 = 40000, visible: IPv4Address? = nil, visiblePort: UInt16 = 80) -> TCPConnectionKey {
        TCPConnectionKey(guestPort: guestPort, visibleAddress: visible ?? self.visible, visiblePort: visiblePort)
    }

    /// Collects the table's host actions; a class so the tests see what the callback appends.
    final class ActionLog {
        var items: [TCPHostAction] = []
        var count: Int { items.count }
        var isEmpty: Bool { items.isEmpty }
        subscript(index: Int) -> TCPHostAction { items[index] }
        func removeAll() { items.removeAll() }
        func contains(_ action: TCPHostAction) -> Bool { items.contains(action) }
        func contains(where predicate: (TCPHostAction) -> Bool) -> Bool { items.contains(where: predicate) }
    }

    private func makeTable() -> (TCPTable, ActionLog) {
        let table = TCPTable(initialSequence: { 1000 })
        let actions = ActionLog()
        table.onHostAction = { actions.items.append($0) }
        return (table, actions)
    }

    private func synSegment(seq: UInt32 = 5000, mss: UInt16? = 1460, windowScale: UInt8? = 7, window: UInt16 = 65535) -> TCPSegment {
        TCPSegment(
            sourcePort: 40000,
            destinationPort: 80,
            sequence: seq,
            acknowledgement: 0,
            flags: [.syn],
            window: window,
            mss: mss,
            windowScale: windowScale,
            payload: []
        )
    }

    private func ackSegment(seq: UInt32, ack: UInt32, flags: TCPFlags = [.ack], window: UInt16 = 65535, payload: [UInt8] = []) -> TCPSegment {
        TCPSegment(
            sourcePort: 40000,
            destinationPort: 80,
            sequence: seq,
            acknowledgement: ack,
            flags: flags,
            window: window,
            mss: nil,
            windowScale: nil,
            payload: payload
        )
    }

    private func performHandshake(table: TCPTable, key: TCPConnectionKey, now: Double = 0, guestISN: UInt32 = 5000) -> [TCPSegment] {
        let syn = synSegment(seq: guestISN)
        _ = table.handleGuestSegment(syn, key: key, hostAddress: host, hostPort: 80, now: now)
        let synAck = table.hostConnected(key, now: now + 0.01)
        // Guest ACKs the SYN-ACK
        let ack = ackSegment(seq: guestISN &+ 1, ack: 1001)
        _ = table.handleGuestSegment(ack, key: key, hostAddress: host, hostPort: 80, now: now + 0.02)
        return synAck
    }

    // MARK: - Handshake

    @Test("SYN emits connect action")
    func synEmitsConnect() {
        let (table, actions) = makeTable()
        let key = makeKey()
        let syn = synSegment()
        let reply = table.handleGuestSegment(syn, key: key, hostAddress: host, hostPort: 80, now: 0)
        #expect(reply.isEmpty)
        #expect(actions.count == 1)
        if case .connect(let k, let addr, let port) = actions[0] {
            #expect(k == key)
            #expect(addr == host)
            #expect(port == 80)
        } else {
            #expect(Bool(false), "Expected .connect action")
        }
    }

    @Test("hostConnected produces SYN-ACK with seq 1000, ack ISN+1, MSS 1460, wscale 7 when offered")
    func hostConnectedSynAck() {
        let (table, _) = makeTable()
        let key = makeKey()
        let syn = synSegment(seq: 5000, mss: 1460, windowScale: 7)
        _ = table.handleGuestSegment(syn, key: key, hostAddress: host, hostPort: 80, now: 0)
        let reply = table.hostConnected(key, now: 0.01)
        #expect(reply.count == 1)
        let seg = reply[0]
        #expect(seg.flags.contains(.syn))
        #expect(seg.flags.contains(.ack))
        #expect(seg.sequence == 1000)
        #expect(seg.acknowledgement == 5001)
        #expect(seg.mss == 1460)
        #expect(seg.windowScale == 7)
        #expect(seg.window == UInt16.max)
    }

    @Test("hostConnected without guest wscale omits wscale option")
    func hostConnectedNoWscale() {
        let (table, _) = makeTable()
        let key = makeKey()
        let syn = synSegment(seq: 5000, mss: 1460, windowScale: nil)
        _ = table.handleGuestSegment(syn, key: key, hostAddress: host, hostPort: 80, now: 0)
        let reply = table.hostConnected(key, now: 0.01)
        #expect(reply.count == 1)
        let seg = reply[0]
        #expect(seg.flags.contains(.syn))
        #expect(seg.flags.contains(.ack))
        #expect(seg.sequence == 1000)
        #expect(seg.acknowledgement == 5001)
        #expect(seg.mss == 1460)
        #expect(seg.windowScale == nil)
    }

    // MARK: - Guest data

    @Test("Guest data in order emits .send and ACK with ack advanced")
    func guestDataInOrder() {
        let (table, actions) = makeTable()
        let key = makeKey()
        _ = performHandshake(table: table, key: key)
        actions.removeAll()

        let payload = [UInt8](repeating: 0x41, count: 10)
        let data = ackSegment(seq: 5001, ack: 1001, payload: payload)
        let reply = table.handleGuestSegment(data, key: key, hostAddress: host, hostPort: 80, now: 1.0)

        #expect(actions.count == 1)
        if case .send(let k, let bytes) = actions[0] {
            #expect(k == key)
            #expect(bytes == payload)
        } else {
            #expect(Bool(false), "Expected .send action")
        }
        #expect(reply.count == 1)
        let ack = reply[0]
        #expect(ack.flags.contains(.ack))
        #expect(!ack.flags.contains(.syn))
        #expect(ack.acknowledgement == 5011)
    }

    @Test("Out-of-order data produces duplicate ACK and no .send")
    func outOfOrderData() {
        let (table, actions) = makeTable()
        let key = makeKey()
        _ = performHandshake(table: table, key: key)
        actions.removeAll()

        let payload = [UInt8](repeating: 0x42, count: 5)
        let data = ackSegment(seq: 5010, ack: 1001, payload: payload)
        let reply = table.handleGuestSegment(data, key: key, hostAddress: host, hostPort: 80, now: 1.0)

        #expect(actions.isEmpty)
        #expect(reply.count == 1)
        let ack = reply[0]
        #expect(ack.flags.contains(.ack))
        #expect(ack.acknowledgement == 5001) // duplicate ACK at rcvNext
    }

    // MARK: - Host received / segmentation

    @Test("hostReceived 5000 bytes with guest MSS 1000 and window 65535 produces five segments of 1000 bytes")
    func hostReceivedSegmentation() {
        let (table, _) = makeTable()
        let key = makeKey()
        // Handshake with MSS 1000
        let syn = synSegment(seq: 5000, mss: 1000, windowScale: nil)
        _ = table.handleGuestSegment(syn, key: key, hostAddress: host, hostPort: 80, now: 0)
        _ = table.hostConnected(key, now: 0.01)
        let ack = ackSegment(seq: 5001, ack: 1001)
        _ = table.handleGuestSegment(ack, key: key, hostAddress: host, hostPort: 80, now: 0.02)

        let bytes = [UInt8](repeating: 0xCC, count: 5000)
        let (accepted, segments) = table.hostReceived(key, bytes, now: 1.0)
        #expect(accepted == 5000)
        #expect(segments.count == 5)
        for (i, seg) in segments.enumerated() {
            #expect(seg.payload.count == 1000)
            #expect(seg.sequence == UInt32(1001 + i * 1000))
            #expect(seg.flags.contains(.ack))
        }
        // Last segment of a burst should have PSH
        #expect(segments.last!.flags.contains(.psh))
    }

    @Test("Guest window 2000 allows only two segments until an ACK opens it")
    func guestWindowLimitsSending() {
        let (table, _) = makeTable()
        let key = makeKey()
        let syn = synSegment(seq: 5000, mss: 1000, windowScale: nil, window: 2000)
        _ = table.handleGuestSegment(syn, key: key, hostAddress: host, hostPort: 80, now: 0)
        _ = table.hostConnected(key, now: 0.01)
        let ack = ackSegment(seq: 5001, ack: 1001, window: 2000)
        _ = table.handleGuestSegment(ack, key: key, hostAddress: host, hostPort: 80, now: 0.02)

        let bytes = [UInt8](repeating: 0xDD, count: 5000)
        let (accepted, segments) = table.hostReceived(key, bytes, now: 1.0)
        #expect(accepted == 5000)
        #expect(segments.count == 2)
        #expect(segments[0].payload.count == 1000)
        #expect(segments[1].payload.count == 1000)

        // ACK first two segments, opening window by 2000 more
        let ack2 = ackSegment(seq: 5001, ack: 3001, window: 2000)
        let more = table.handleGuestSegment(ack2, key: key, hostAddress: host, hostPort: 80, now: 1.1)
        #expect(more.count == 2)
        #expect(more[0].sequence == 3001)
        #expect(more[1].sequence == 4001)
    }

    // MARK: - Retransmission

    @Test("RTO: no ACK, tick at now+0.25 retransmits first unacknowledged segment, next at +0.4 later")
    func rtoRetransmission() {
        let (table, _) = makeTable()
        let key = makeKey()
        let syn = synSegment(seq: 5000, mss: 1000, windowScale: nil)
        _ = table.handleGuestSegment(syn, key: key, hostAddress: host, hostPort: 80, now: 0)
        _ = table.hostConnected(key, now: 0.01)
        let ack = ackSegment(seq: 5001, ack: 1001)
        _ = table.handleGuestSegment(ack, key: key, hostAddress: host, hostPort: 80, now: 0.02)

        let bytes = [UInt8](repeating: 0xEE, count: 2000)
        _ = table.hostReceived(key, bytes, now: 1.0)

        // No retransmission before RTO
        let early = table.tick(now: 1.1)
        #expect(early.isEmpty)

        // RTO fires at 1.0 + 0.2 = 1.2, so tick at 1.25 should retransmit
        let retrans = table.tick(now: 1.25)
        #expect(retrans.count >= 1)
        #expect(retrans[0].sequence == 1001)
        #expect(retrans[0].payload.count == 1000)

        // Next deadline should be ~0.4s later (doubled RTO)
        let deadline = table.nextDeadline
        #expect(deadline != nil)
        if let d = deadline {
            #expect(d >= 1.6)
            #expect(d <= 1.7)
        }

        // No retransmission before doubled RTO
        let early2 = table.tick(now: 1.5)
        #expect(early2.isEmpty)

        // Retransmission at doubled RTO
        let retrans2 = table.tick(now: 1.7)
        #expect(retrans2.count >= 1)
        #expect(retrans2[0].sequence == 1001)
    }

    @Test("3 duplicate ACKs trigger fast retransmit")
    func fastRetransmit() {
        let (table, _) = makeTable()
        let key = makeKey()
        let syn = synSegment(seq: 5000, mss: 1000, windowScale: nil)
        _ = table.handleGuestSegment(syn, key: key, hostAddress: host, hostPort: 80, now: 0)
        _ = table.hostConnected(key, now: 0.01)
        let ack = ackSegment(seq: 5001, ack: 1001)
        _ = table.handleGuestSegment(ack, key: key, hostAddress: host, hostPort: 80, now: 0.02)

        let bytes = [UInt8](repeating: 0xFF, count: 3000)
        _ = table.hostReceived(key, bytes, now: 1.0)

        // Three duplicate ACKs for 1001 (acknowledging nothing new)
        var retransmitted: [TCPSegment] = []
        for i in 0..<3 {
            let dup = ackSegment(seq: 5001, ack: 1001)
            let reply = table.handleGuestSegment(dup, key: key, hostAddress: host, hostPort: 80, now: 1.01 + Double(i) * 0.01)
            retransmitted.append(contentsOf: reply.filter { !$0.payload.isEmpty })
        }
        #expect(retransmitted.count >= 1)
        #expect(retransmitted[0].sequence == 1001)
        #expect(retransmitted[0].payload.count == 1000)
    }

    @Test("A partial ACK during fast recovery resends the next lost segment at once, and later duplicates resend nothing")
    func partialAckResendsNextHole() {
        let (table, _) = makeTable()
        let key = makeKey()
        let syn = synSegment(seq: 5000, mss: 1000, windowScale: nil)
        _ = table.handleGuestSegment(syn, key: key, hostAddress: host, hostPort: 80, now: 0)
        _ = table.hostConnected(key, now: 0.01)
        _ = table.handleGuestSegment(ackSegment(seq: 5001, ack: 1001), key: key, hostAddress: host, hostPort: 80, now: 0.02)

        // Three segments: 1001..2000, 2001..3000, 3001..4000. The first two are lost.
        _ = table.hostReceived(key, [UInt8](repeating: 0xFF, count: 3000), now: 1.0)

        // The guest keeps the third segment and acknowledges the first gap each time.
        var resent: [TCPSegment] = []
        for i in 0..<3 {
            let dup = ackSegment(seq: 5001, ack: 1001)
            let reply = table.handleGuestSegment(dup, key: key, hostAddress: host, hostPort: 80, now: 1.01 + Double(i) * 0.01)
            resent.append(contentsOf: reply.filter { !$0.payload.isEmpty })
        }
        #expect(resent.count == 1)
        #expect(resent.first?.sequence == 1001)

        // The resent 1001..2000 arrives. The guest still lacks 2001, so the NAT must resend
        // it straight away rather than wait for three more duplicate ACKs or a timeout.
        let partial = table.handleGuestSegment(ackSegment(seq: 5001, ack: 2001), key: key, hostAddress: host, hostPort: 80, now: 1.05)
        #expect(partial.contains { $0.sequence == 2001 && !$0.payload.isEmpty })

        // A further duplicate ACK inside the same recovery sends no data.
        let later = table.handleGuestSegment(ackSegment(seq: 5001, ack: 2001), key: key, hostAddress: host, hostPort: 80, now: 1.06)
        #expect(later.allSatisfy { $0.payload.isEmpty })
    }

    // MARK: - Close

    @Test("Guest FIN emits .shutdownWrite")
    func guestFin() {
        let (table, actions) = makeTable()
        let key = makeKey()
        _ = performHandshake(table: table, key: key)
        actions.removeAll()

        let fin = ackSegment(seq: 5001, ack: 1001, flags: [.fin, .ack])
        let reply = table.handleGuestSegment(fin, key: key, hostAddress: host, hostPort: 80, now: 1.0)

        #expect(actions.contains { if case .shutdownWrite(let k) = $0 { return k == key } else { return false } })
        #expect(reply.count >= 1)
        let ack = reply[0]
        #expect(ack.flags.contains(.ack))
        #expect(ack.acknowledgement == 5002) // FIN consumes 1 seq
    }

    @Test("hostEndOfStream sends FIN after data")
    func hostEndOfStreamSendsFin() {
        let (table, _) = makeTable()
        let key = makeKey()
        _ = performHandshake(table: table, key: key)

        let bytes = [UInt8](repeating: 0xAB, count: 100)
        _ = table.hostReceived(key, bytes, now: 1.0)

        let finSegs = table.hostEndOfStream(key, now: 1.1)
        // FIN should be sent (possibly after data; data was already sent by hostReceived)
        let hasFin = finSegs.contains { $0.flags.contains(.fin) }
        #expect(hasFin)
    }

    @Test("Both FINs acked results in .close and connectionCount 0")
    func bothFinsAcked() {
        let (table, actions) = makeTable()
        let key = makeKey()
        _ = performHandshake(table: table, key: key)
        #expect(table.connectionCount == 1)
        actions.removeAll()

        // Guest sends FIN
        let guestFin = ackSegment(seq: 5001, ack: 1001, flags: [.fin, .ack])
        _ = table.handleGuestSegment(guestFin, key: key, hostAddress: host, hostPort: 80, now: 1.0)

        // Host sends FIN
        let hostFinSegs = table.hostEndOfStream(key, now: 1.1)
        let hostFin = hostFinSegs.first { $0.flags.contains(.fin) }
        #expect(hostFin != nil)

        // Guest ACKs host FIN
        let hostFinSeq = hostFin!.sequence
        let guestAckFin = ackSegment(seq: 5002, ack: hostFinSeq &+ 1, flags: [.ack])
        _ = table.handleGuestSegment(guestAckFin, key: key, hostAddress: host, hostPort: 80, now: 1.2)

        #expect(actions.contains { if case .close(let k) = $0 { return k == key } else { return false } })
        #expect(table.connectionCount == 0)
    }

    @Test("Guest RST emits .close")
    func guestRst() {
        let (table, actions) = makeTable()
        let key = makeKey()
        _ = performHandshake(table: table, key: key)
        actions.removeAll()

        let rst = ackSegment(seq: 5001, ack: 1001, flags: [.rst])
        let reply = table.handleGuestSegment(rst, key: key, hostAddress: host, hostPort: 80, now: 1.0)
        #expect(reply.isEmpty)
        #expect(actions.contains { if case .close(let k) = $0 { return k == key } else { return false } })
        #expect(table.connectionCount == 0)
    }

    // MARK: - Unknown key / errors

    @Test("Unknown key ACK segment produces RST with seq = its ack")
    func unknownKeyRst() {
        let (table, _) = makeTable()
        let key = makeKey()
        let seg = ackSegment(seq: 9999, ack: 7777, flags: [.ack])
        let reply = table.handleGuestSegment(seg, key: key, hostAddress: host, hostPort: 80, now: 1.0)
        #expect(reply.count == 1)
        let rst = reply[0]
        #expect(rst.flags.contains(.rst))
        #expect(rst.sequence == 7777)
    }

    @Test("hostConnectFailed produces RST+ACK and forgets connection")
    func hostConnectFailed() {
        let (table, _) = makeTable()
        let key = makeKey()
        let syn = synSegment(seq: 5000)
        _ = table.handleGuestSegment(syn, key: key, hostAddress: host, hostPort: 80, now: 0)
        #expect(table.connectionCount == 1)

        let reply = table.hostConnectFailed(key)
        #expect(reply.count == 1)
        let rst = reply[0]
        #expect(rst.flags.contains(.rst))
        #expect(rst.flags.contains(.ack))
        #expect(table.connectionCount == 0)
    }

    // MARK: - Window / backlog

    @Test("In-flight upload data keeps its advertised credit while the host socket is blocked")
    func uploadUsesAdvertisedWindow() throws {
        let (table, actions) = makeTable()
        let key = makeKey()
        _ = performHandshake(table: table, key: key)
        let first = ackSegment(seq: 5001, ack: 1001, payload: [UInt8](repeating: 0x41, count: 128))
        let initialAck = try #require(table.handleGuestSegment(first, key: key, hostAddress: host,
                                                              hostPort: 80, now: 0.1).first)
        let advertisedBytes = Int(initialAck.window) << 7
        #expect(advertisedBytes == TCPTable.receiveWindowBytes - 128)
        var sequence = initialAck.acknowledgement

        // The entire original window may already be in flight when a smaller
        // window field arrives. Exercise both a pending batch and a blocked send.
        var accepted = 0
        while accepted < advertisedBytes {
            let count = min(1460, advertisedBytes - accepted)
            let payload = [UInt8](repeating: 0x42, count: count)
            let segment = ackSegment(seq: sequence, ack: 1001, payload: payload)
            actions.removeAll()
            let reply = try #require(table.handleGuestSegment(segment, key: key, hostAddress: host,
                                                             hostPort: 80, now: 0.2).first)
            sequence &+= UInt32(count)
            accepted += count
            #expect(actions.items == [.send(key, payload)])
            #expect(reply.acknowledgement == sequence)
            if accepted == 1460 * 16 {
                #expect(table.setHostBacklog(key, bytes: 128 + accepted).isEmpty)
            }
            if accepted == advertisedBytes { #expect(reply.window == 0) }
        }

        actions.removeAll()
        let probe = ackSegment(seq: sequence, ack: 1001, payload: [0x43])
        let closed = try #require(table.handleGuestSegment(probe, key: key, hostAddress: host,
                                                          hostPort: 80, now: 0.3).first)
        #expect(actions.isEmpty)
        #expect(closed.acknowledgement == sequence)
        #expect(closed.window == 0)

        // Draining less than one scaling unit cannot reopen the wire window.
        #expect(table.setHostBacklog(key, bytes: accepted + 1).isEmpty)
        let reopened = try #require(table.setHostBacklog(key, bytes: accepted).first)
        #expect(reopened.acknowledgement == sequence)
        #expect(reopened.window == 1)
    }

    @Test("Out-of-order guest TCP data is buffered and delivered once the gap arrives")
    func guestOutOfOrderDataReassembles() throws {
        let (table, actions) = makeTable()
        let key = makeKey()
        _ = performHandshake(table: table, key: key)
        actions.removeAll()
        let first = [UInt8](repeating: 0x41, count: 100)
        let second = [UInt8](repeating: 0x42, count: 100)
        let outOfOrder = ackSegment(seq: 5101, ack: 1001, payload: second)
        let duplicateAck = try #require(table.handleGuestSegment(outOfOrder, key: key, hostAddress: host,
                                                                  hostPort: 80, now: 0.1).first)
        #expect(duplicateAck.acknowledgement == 5001)
        #expect(actions.items.isEmpty)

        let inOrder = ackSegment(seq: 5001, ack: 1001, payload: first)
        let ack = try #require(table.handleGuestSegment(inOrder, key: key, hostAddress: host,
                                                         hostPort: 80, now: 0.2).first)
        #expect(ack.acknowledgement == 5201)
        #expect(actions.items == [.send(key, first + second)])
    }

    @Test("Partially overlapping retransmission delivers only the new in-window suffix")
    func guestPartialOverlapData() throws {
        let (table, actions) = makeTable()
        let key = makeKey()
        _ = performHandshake(table: table, key: key)
        actions.removeAll()
        let first = [UInt8](repeating: 0x41, count: 100)
        _ = table.handleGuestSegment(ackSegment(seq: 5001, ack: 1001, payload: first),
                                     key: key, hostAddress: host, hostPort: 80, now: 0.1)
        actions.removeAll()

        let overlap = [UInt8](repeating: 0x42, count: 100)
        let ack = try #require(table.handleGuestSegment(ackSegment(seq: 5051, ack: 1001, payload: overlap),
                                                        key: key, hostAddress: host, hostPort: 80, now: 0.2).first)
        #expect(ack.acknowledgement == 5151)
        #expect(actions.items == [.send(key, Array(overlap.dropFirst(50)))])
    }

    @Test("Reassembly accounts for overlapping buffered bytes once and honours the advertised edge")
    func overlappingBufferedUpload() throws {
        let (table, actions) = makeTable()
        let key = makeKey()
        _ = performHandshake(table: table, key: key)
        func send(_ offset: UInt32, _ bytes: [UInt8]) throws -> TCPSegment {
            try #require(table.handleGuestSegment(ackSegment(seq: 5001 + offset, ack: 1001, payload: bytes),
                                                  key: key, hostAddress: host, hostPort: 80, now: 0.1).first)
        }
        actions.removeAll()
        // Only the first byte of this segment starts inside the unscaled SYN
        // window; the rest is beyond the advertised edge and must not be ACKed.
        _ = try send(65534, [1, 2])
        let buffered = [UInt8](repeating: 3, count: 256)
        let reply = try send(128, buffered)
        #expect(reply.acknowledgement == 5001)
        // One byte from the first segment is buffered out of order, so the
        // receive credit accounts for it exactly once, together with the 256
        // newly buffered bytes.
        let pendingBytes = buffered.count + 1
        let expectedWindow = ((TCPTable.receiveWindowBytes - pendingBytes) >> 7) << 7
        #expect(Int(reply.window) << 7 == expectedWindow)
        let head = [UInt8](repeating: 4, count: 128)
        let filled = try send(0, head + buffered.prefix(64))
        #expect(filled.acknowledgement == 5001 + 384)
        #expect(actions.items == [.send(key, head + buffered)])
    }

    @Test("An in-order segment beyond advertised credit delivers its in-window prefix")
    func inOrderSegmentBeyondAdvertisedCreditDeliversPrefix() throws {
        let (table, actions) = makeTable()
        let key = makeKey()
        let synAck = performHandshake(table: table, key: key)
        let credit = Int(synAck[0].window)
        actions.removeAll()
        let payload = [UInt8](repeating: 0x41, count: credit + 1)
        let reply = try #require(table.handleGuestSegment(ackSegment(seq: 5001, ack: 1001, payload: payload),
                                                          key: key, hostAddress: host, hostPort: 80, now: 0.1).first)
        // The byte beyond the advertised edge must not be ACKed, but the
        // in-window prefix must reach the host so the guest can make progress.
        #expect(reply.acknowledgement == 5001 + UInt32(credit))
        #expect(actions.items == [.send(key, Array(payload.prefix(credit)))])
    }

    // MARK: - Sequence wrap

    @Test("Sequence wrap: guest ISN 0xFFFF_FFF0 with 64 bytes of data works")
    func sequenceWrap() {
        let (table, actions) = makeTable()
        let key = makeKey()
        let guestISN: UInt32 = 0xFFFF_FFF0

        // SYN
        let syn = synSegment(seq: guestISN)
        _ = table.handleGuestSegment(syn, key: key, hostAddress: host, hostPort: 80, now: 0)
        let synAck = table.hostConnected(key, now: 0.01)
        #expect(synAck.count == 1)
        #expect(synAck[0].acknowledgement == guestISN &+ 1) // wraps to 0xFFFF_FFF1

        // ACK the SYN-ACK
        let ackSyn = ackSegment(seq: guestISN &+ 1, ack: 1001)
        _ = table.handleGuestSegment(ackSyn, key: key, hostAddress: host, hostPort: 80, now: 0.02)
        actions.removeAll()

        // Send 64 bytes of data at seq = guestISN+1
        let payload = [UInt8](repeating: 0xAA, count: 64)
        let data = ackSegment(seq: guestISN &+ 1, ack: 1001, payload: payload)
        let reply = table.handleGuestSegment(data, key: key, hostAddress: host, hostPort: 80, now: 1.0)

        #expect(actions.count == 1)
        if case .send(let k, let bytes) = actions[0] {
            #expect(k == key)
            #expect(bytes == payload)
        } else {
            #expect(Bool(false), "Expected .send action")
        }

        #expect(reply.count == 1)
        let ack = reply[0]
        #expect(ack.flags.contains(.ack))
        #expect(ack.acknowledgement == guestISN &+ 1 &+ 64) // wraps around 2^32
    }

    @Test("Host data offered before the guest completes the handshake is kept and sent after it")
    func hostDataBeforeHandshakeIsKept() {
        let (table, _) = makeTable()
        let key = makeKey()
        _ = table.handleGuestSegment(synSegment(seq: 5000), key: key, hostAddress: host, hostPort: 80, now: 0)
        _ = table.hostConnected(key, now: 0.01)
        let payload = [UInt8](repeating: 0x42, count: 3000)
        let offer = table.hostReceived(key, payload, now: 0.02)
        #expect(offer.accepted == payload.count)
        let reply = table.handleGuestSegment(ackSegment(seq: 5001, ack: 1001), key: key, hostAddress: host, hostPort: 80, now: 0.03)
        #expect(reply.reduce(0) { $0 + $1.payload.count } == payload.count)
    }

    // MARK: - Host to guest stream

    /// Result of pushing a host stream through a table with a prompt-ACKing guest.
    struct HostStreamResult {
        var received: Int
        var intact: Bool
        var maxInFlight: Int
        var elapsed: Double
    }

    /// Streams `blocks` copies of `block` from the host to a guest that ACKs every
    /// segment as soon as it arrives, as a stack without delayed ACKs does. Tracks
    /// the bytes sent but not yet acknowledged, which the guest has to absorb. The
    /// bytes are compared with memcmp: a per-byte loop in a debug test build costs
    /// more than the table itself and would be measured as if it were the NAT.
    private func streamHostToGuest(table: TCPTable, key: TCPConnectionKey, block: [UInt8], blocks: Int) -> HostStreamResult {
        let guestSeq: UInt32 = 5001
        var data: [UInt8] = []
        data.reserveCapacity(block.count * blocks)
        for _ in 0..<blocks { data.append(contentsOf: block) }
        let total = data.count

        var result = HostStreamResult(received: 0, intact: true, maxInFlight: 0, elapsed: 0)
        var sentEnd: UInt32 = 1001 // NAT's first data sequence number
        var ackedEnd: UInt32 = 1001
        var outstanding: [TCPSegment] = [] // produced by the table, not yet ACKed by the guest

        func absorb(_ segments: [TCPSegment]) {
            for segment in segments where !segment.payload.isEmpty {
                let same = segment.payload.withUnsafeBufferPointer { sent in
                    data.withUnsafeBufferPointer { expected in
                        memcmp(sent.baseAddress!, expected.baseAddress!.advanced(by: result.received), sent.count) == 0
                    }
                }
                if !same { result.intact = false }
                result.received += segment.payload.count
                sentEnd = segment.sequence &+ UInt32(segment.payload.count)
                result.maxInFlight = max(result.maxInFlight, Int(sentEnd &- ackedEnd))
                outstanding.append(segment)
            }
        }

        let start = ProcessInfo.processInfo.systemUptime
        var offered = 0
        var stalls = 0
        while offered < total || !outstanding.isEmpty {
            var progressed = false
            // Fill the table's send buffer before the guest takes anything.
            while offered < total && table.freeSendSpace(key) > 0 {
                let end = min(offered + block.count, total)
                let offer = table.hostReceived(key, Array(data[offered..<end]), now: 0)
                offered += offer.accepted
                absorb(offer.segments)
                if offer.accepted == 0 { break }
                progressed = true
            }
            if !outstanding.isEmpty {
                let segment = outstanding.removeFirst()
                ackedEnd = segment.sequence &+ UInt32(segment.payload.count)
                let reply = table.handleGuestSegment(
                    ackSegment(seq: guestSeq, ack: ackedEnd, window: 65_535),
                    key: key,
                    hostAddress: host,
                    hostPort: 80,
                    now: 0
                )
                absorb(reply)
                progressed = true
            }
            if progressed { stalls = 0 } else {
                stalls += 1
                if stalls > 1000 { break }
            }
        }
        result.elapsed = ProcessInfo.processInfo.systemUptime - start
        return result
    }

    @Test("64 MiB host stream reaches a prompt-ACKing guest intact in under 2 s")
    func largeHostStreamThroughput() {
        let (table, _) = makeTable()
        let key = makeKey()
        _ = performHandshake(table: table, key: key)
        let block = (0..<65_536).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) }
        let blocks = 1024
        let result = streamHostToGuest(table: table, key: key, block: block, blocks: blocks)
        let mbPerSecond = Double(result.received) / result.elapsed / 1_000_000
        print("Host to guest TCPTable: \(result.received) bytes in \(String(format: "%.2f", result.elapsed))s, \(String(format: "%.1f", mbPerSecond)) MB/s, max in flight \(result.maxInFlight)")
        #expect(result.received == block.count * blocks)
        #expect(result.intact)
        // The O(buffer) removal took about 1 s here; 2 s keeps the guard against a
        // quadratic regression without failing on a busy machine.
        #expect(result.elapsed < 2)
    }

    @Test("Bytes in flight to the guest never exceed 256 KiB")
    func guestInFlightIsCapped() {
        let (table, _) = makeTable()
        let key = makeKey()
        _ = performHandshake(table: table, key: key)
        let block = (0..<65_536).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) }
        let result = streamHostToGuest(table: table, key: key, block: block, blocks: 256)
        #expect(result.received == block.count * 256)
        #expect(result.intact)
        #expect(result.maxInFlight <= 256 * 1024)
    }
}
