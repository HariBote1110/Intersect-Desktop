import Foundation
import Testing
@testable import SecantNAT

/// Tests for the guest-to-host reassembly path. Every payload byte depends on its
/// absolute position in the stream, so a range filed under the wrong sequence
/// number shows up as altered output instead of passing silently behind a run of
/// one repeated byte.
@Suite("TCPTable reassembly")
struct TCPReassemblyTests {
    private static let host = IPv4Address(93, 184, 216, 34)
    private static let key = TCPConnectionKey(
        guestPort: 40000,
        visibleAddress: IPv4Address(93, 184, 216, 34),
        visiblePort: 80
    )
    private static let hostAck: UInt32 = 1001

    /// A position-dependent payload byte. The hash makes any shift by a whole
    /// number of bytes visible, which a counter modulo 256 would hide.
    private static func byte(at offset: Int) -> UInt8 {
        var value = UInt32(truncatingIfNeeded: offset) &+ 0x9e37_79b9
        value = (value ^ (value >> 16)) &* 0x85eb_ca6b
        value = (value ^ (value >> 13)) &* 0xc2b2_ae35
        return UInt8(truncatingIfNeeded: value ^ (value >> 16))
    }

    private static func stream(_ range: Range<Int>) -> [UInt8] {
        range.map { byte(at: $0) }
    }

    /// The window field the guest should see when `buffered` bytes are held for
    /// out-of-order delivery and nothing else is outstanding.
    private static func windowField(buffered: Int) -> UInt16 {
        UInt16((TCPTable.receiveWindowBytes - buffered) >> 7)
    }

    private static let fullWindowField = UInt16(TCPTable.receiveWindowBytes >> 7)

    /// A guest upload whose host side writes out everything it is handed, so the
    /// advertised window reflects only bytes the host socket has not taken yet.
    private final class Upload {
        let table: TCPTable
        let base: UInt32
        var delivered: [UInt8] = []
        var lastAck: UInt32 = 0
        var lastWindow: UInt16 = 0
        private var pendingWrite = 0

        init(isn: UInt32) throws {
            let key = TCPReassemblyTests.key
            let host = TCPReassemblyTests.host
            let table = TCPTable(initialSequence: { 1000 })
            self.table = table
            self.base = isn &+ 1
            table.onHostAction = { [weak self] action in
                guard let self, case .send(let connection, let bytes) = action, connection == key else { return }
                self.delivered.append(contentsOf: bytes)
                self.pendingWrite += bytes.count
            }
            let syn = TCPSegment(
                sourcePort: 40000,
                destinationPort: 80,
                sequence: isn,
                acknowledgement: 0,
                flags: [.syn],
                window: 65535,
                mss: 1460,
                windowScale: 7,
                payload: []
            )
            _ = table.handleGuestSegment(syn, key: key, hostAddress: host, hostPort: 80, now: 0)
            let synAck = table.hostConnected(key, now: 0.01)
            _ = try #require(synAck.count == 1, "no SYN-ACK")
            let ack = TCPSegment(
                sourcePort: 40000,
                destinationPort: 80,
                sequence: base,
                acknowledgement: synAck[0].sequence &+ 1,
                flags: [.ack],
                window: 65535,
                payload: []
            )
            _ = table.handleGuestSegment(ack, key: key, hostAddress: host, hostPort: 80, now: 0.02)
        }

        /// Delivers `bytes` starting at stream offset `offset` and returns the ACK.
        @discardableResult
        func send(_ offset: Int, _ bytes: [UInt8]) throws -> TCPSegment {
            let segment = TCPSegment(
                sourcePort: 40000,
                destinationPort: 80,
                sequence: base &+ UInt32(offset),
                acknowledgement: TCPReassemblyTests.hostAck,
                flags: [.ack],
                window: 65535,
                payload: bytes
            )
            let reply = table.handleGuestSegment(segment, key: TCPReassemblyTests.key,
                                                 hostAddress: TCPReassemblyTests.host, hostPort: 80, now: 1.0)
            let ack = try #require(reply.first { $0.flags.contains(.ack) && !$0.flags.contains(.syn) },
                                   "no ACK for offset \(offset)")
            lastAck = ack.acknowledgement
            lastWindow = ack.window
            drain()
            return ack
        }

        /// Emulates the host socket writing out everything it has been handed.
        func drain() {
            guard pendingWrite > 0 else { return }
            _ = table.hostDidWrite(TCPReassemblyTests.key, bytes: pendingWrite)
            pendingWrite = 0
        }

        /// Reads the window the guest would be granted now, using a retransmission
        /// of already delivered data that only produces an ACK.
        func probeWindow() throws -> UInt16 {
            try send(0, [0xFF]).window
        }

        /// The exact number of bytes held out of order. The window field is
        /// scaled down by 128, so it cannot see a drift of up to 127 bytes.
        var outOfOrderBytes: Int {
            table.outOfOrderByteCount(TCPReassemblyTests.key)
        }

        /// The whole backlog: out-of-order bytes plus in-order bytes the host
        /// socket has not taken yet.
        var backlog: Int {
            table.hostBacklog(TCPReassemblyTests.key)
        }

        /// Payload bytes the out-of-order store has copied so far.
        var copiedBytes: Int {
            table.outOfOrderCopyCount(TCPReassemblyTests.key)
        }

        /// Hands one segment to the table without requiring an ACK back.
        func rawSend(_ offset: Int, _ bytes: [UInt8]) {
            let segment = TCPSegment(
                sourcePort: 40000,
                destinationPort: 80,
                sequence: base &+ UInt32(offset),
                acknowledgement: TCPReassemblyTests.hostAck,
                flags: [.ack],
                window: 65535,
                payload: bytes
            )
            _ = table.handleGuestSegment(segment, key: TCPReassemblyTests.key,
                                         hostAddress: TCPReassemblyTests.host, hostPort: 80, now: 1.0)
        }
    }

    // MARK: - Overlapping re-cuts

    @Test("A segment starting inside a buffered range and running past it keeps every byte at its own sequence number")
    func segmentStartingInsideBufferedRange() throws {
        let upload = try Upload(isn: 5000)
        _ = try upload.send(0, TCPReassemblyTests.stream(0..<100))
        #expect(upload.outOfOrderBytes == 0)
        #expect(upload.backlog == 0)

        _ = try upload.send(200, TCPReassemblyTests.stream(200..<300))
        #expect(upload.outOfOrderBytes == 100)
        #expect(upload.backlog == 100)

        _ = try upload.send(250, TCPReassemblyTests.stream(250..<400))
        // 250..<300 was buffered; only 300..<400 is new.
        #expect(upload.outOfOrderBytes == 200)
        #expect(upload.backlog == 200)

        // Fill the hole only part of the way: the buffered range now straddles
        // rcvNext, so its tail has to be emitted from the right offset.
        _ = try upload.send(100, TCPReassemblyTests.stream(100..<220))
        #expect(upload.delivered == TCPReassemblyTests.stream(0..<400))
        #expect(upload.lastAck == upload.base &+ 400)
        #expect(upload.outOfOrderBytes == 0)
        #expect(upload.backlog == 0)

        // The rest of the hole is a duplicate now.
        _ = try upload.send(220, TCPReassemblyTests.stream(220..<250))
        #expect(upload.delivered == TCPReassemblyTests.stream(0..<400))
        #expect(upload.outOfOrderBytes == 0)
        #expect(upload.backlog == 0)
    }

    @Test("A segment ending inside a buffered range stores only the bytes that were not buffered")
    func segmentEndingInsideBufferedRange() throws {
        let upload = try Upload(isn: 5000)
        _ = try upload.send(0, TCPReassemblyTests.stream(0..<100))
        _ = try upload.send(2000, TCPReassemblyTests.stream(2000..<4000))
        #expect(upload.outOfOrderBytes == 2000)
        #expect(upload.backlog == 2000)

        let overlap = try upload.send(1500, TCPReassemblyTests.stream(1500..<2500))
        // 1500..<2500 is new, 2000..<2500 was already buffered: 2,500 bytes are held.
        #expect(overlap.window == TCPReassemblyTests.windowField(buffered: 2500))
        #expect(upload.outOfOrderBytes == 2500)
        #expect(upload.backlog == 2500)

        _ = try upload.send(100, TCPReassemblyTests.stream(100..<1500))
        #expect(upload.delivered == TCPReassemblyTests.stream(0..<4000))
        #expect(upload.outOfOrderBytes == 0)
        #expect(upload.backlog == 0)
        #expect(try upload.probeWindow() == TCPReassemblyTests.fullWindowField)
    }

    @Test("A segment covering a buffered range completely leaves no stale bytes behind")
    func segmentCoveringBufferedRange() throws {
        let upload = try Upload(isn: 5000)
        _ = try upload.send(0, TCPReassemblyTests.stream(0..<100))
        _ = try upload.send(2000, TCPReassemblyTests.stream(2000..<3000))
        #expect(upload.outOfOrderBytes == 1000)

        let covering = try upload.send(1500, TCPReassemblyTests.stream(1500..<3500))
        #expect(covering.window == TCPReassemblyTests.windowField(buffered: 2000))
        #expect(upload.outOfOrderBytes == 2000)
        #expect(upload.backlog == 2000)

        _ = try upload.send(100, TCPReassemblyTests.stream(100..<1500))
        #expect(upload.delivered == TCPReassemblyTests.stream(0..<3500))
        #expect(upload.lastAck == upload.base &+ 3500)
        #expect(upload.outOfOrderBytes == 0)
        #expect(upload.backlog == 0)
        // Nothing may stay counted in the backlog once the host has taken it all.
        #expect(try upload.probeWindow() == TCPReassemblyTests.fullWindowField)
    }

    @Test("One segment bridges two buffered ranges into a single delivery")
    func segmentBridgingBufferedRanges() throws {
        let upload = try Upload(isn: 5000)
        _ = try upload.send(0, TCPReassemblyTests.stream(0..<100))
        _ = try upload.send(2000, TCPReassemblyTests.stream(2000..<2500))
        #expect(upload.outOfOrderBytes == 500)
        _ = try upload.send(3000, TCPReassemblyTests.stream(3000..<3500))
        #expect(upload.outOfOrderBytes == 1000)

        let bridge = try upload.send(2500, TCPReassemblyTests.stream(2500..<3000))
        #expect(bridge.window == TCPReassemblyTests.windowField(buffered: 1500))
        // Adjacent chunks may stay separate; every buffered byte still counts.
        #expect(upload.outOfOrderBytes == 1500)
        #expect(upload.backlog == 1500)

        _ = try upload.send(100, TCPReassemblyTests.stream(100..<2000))
        #expect(upload.delivered == TCPReassemblyTests.stream(0..<3500))
        #expect(upload.outOfOrderBytes == 0)
        #expect(upload.backlog == 0)
        #expect(try upload.probeWindow() == TCPReassemblyTests.fullWindowField)
    }

    // MARK: - Backlog

    @Test("A coalesced retransmission covering buffered ranges releases their backlog")
    func inOrderSegmentCoveringBufferedRangesReleasesBacklog() throws {
        let upload = try Upload(isn: 5000)
        _ = try upload.send(0, TCPReassemblyTests.stream(0..<100))
        _ = try upload.send(2000, TCPReassemblyTests.stream(2000..<3000))
        _ = try upload.send(3500, TCPReassemblyTests.stream(3500..<4500))
        #expect(try upload.probeWindow() == TCPReassemblyTests.windowField(buffered: 2000))

        // The guest gives up on the hole and retransmits one large coalesced
        // segment that covers both buffered ranges.
        _ = try upload.send(100, TCPReassemblyTests.stream(100..<5000))
        #expect(upload.delivered == TCPReassemblyTests.stream(0..<5000))
        #expect(upload.lastAck == upload.base &+ 5000)
        #expect(try upload.probeWindow() == TCPReassemblyTests.fullWindowField)

        // Same window as a connection that never saw out-of-order data.
        let control = try Upload(isn: 5000)
        _ = try control.send(0, TCPReassemblyTests.stream(0..<5000))
        #expect(try control.probeWindow() == TCPReassemblyTests.fullWindowField)
        #expect(try upload.probeWindow() == (try control.probeWindow()))
    }

    // MARK: - Exact backlog accounting

    @Test("Exact out-of-order byte count after each step of an overlapping re-cut")
    func exactCountsAcrossOverlappingRecuts() throws {
        let upload = try Upload(isn: 5000)
        _ = try upload.send(0, TCPReassemblyTests.stream(0..<100))
        #expect(upload.outOfOrderBytes == 0)
        #expect(upload.backlog == 0)

        _ = try upload.send(200, TCPReassemblyTests.stream(200..<300))
        #expect(upload.outOfOrderBytes == 100)
        #expect(upload.backlog == 100)

        _ = try upload.send(250, TCPReassemblyTests.stream(250..<400))
        // 250..<300 was buffered; only 300..<400 is new.
        #expect(upload.outOfOrderBytes == 200)
        #expect(upload.backlog == 200)

        _ = try upload.send(100, TCPReassemblyTests.stream(100..<220))
        // 100..<220 is in order, and the stored 200..<400 follows it from 220,
        // so the whole 100..<400 run is delivered at once.
        #expect(upload.outOfOrderBytes == 0)
        #expect(upload.backlog == 0)

        // The rest of the hole is a duplicate now.
        _ = try upload.send(220, TCPReassemblyTests.stream(220..<250))
        #expect(upload.delivered == TCPReassemblyTests.stream(0..<400))
        #expect(upload.outOfOrderBytes == 0)
        #expect(upload.backlog == 0)
    }

    @Test("Exact out-of-order byte count after each step of a bridging segment")
    func exactCountsAcrossBridgingSegment() throws {
        let upload = try Upload(isn: 5000)
        _ = try upload.send(0, TCPReassemblyTests.stream(0..<100))
        _ = try upload.send(2000, TCPReassemblyTests.stream(2000..<2500))
        #expect(upload.outOfOrderBytes == 500)
        _ = try upload.send(3000, TCPReassemblyTests.stream(3000..<3500))
        #expect(upload.outOfOrderBytes == 1000)

        _ = try upload.send(2500, TCPReassemblyTests.stream(2500..<3000))
        // The bridge fills the hole. Its bytes were not buffered, so all three
        // chunks count until the hole below them closes.
        #expect(upload.outOfOrderBytes == 1500)
        #expect(upload.backlog == 1500)

        _ = try upload.send(100, TCPReassemblyTests.stream(100..<2000))
        #expect(upload.delivered == TCPReassemblyTests.stream(0..<3500))
        #expect(upload.outOfOrderBytes == 0)
        #expect(upload.backlog == 0)
    }

    @Test("A zero-length segment changes nothing")
    func zeroLengthSegment() throws {
        let upload = try Upload(isn: 5000)
        _ = try upload.send(0, TCPReassemblyTests.stream(0..<100))
        _ = try upload.send(2000, TCPReassemblyTests.stream(2000..<3000))
        let before = upload.outOfOrderBytes
        let ackBefore = upload.lastAck

        upload.rawSend(1500, [])
        #expect(upload.outOfOrderBytes == before)
        #expect(upload.backlog == before)
        #expect(upload.lastAck == ackBefore)
        #expect(upload.delivered == TCPReassemblyTests.stream(0..<100))

        // An empty retransmission of delivered data is ignored too.
        upload.rawSend(0, [])
        #expect(upload.outOfOrderBytes == before)
        #expect(upload.backlog == before)
        #expect(upload.lastAck == ackBefore)
    }

    @Test("A segment exactly equal to a buffered range adds nothing")
    func exactlyEqualRange() throws {
        let upload = try Upload(isn: 5000)
        _ = try upload.send(0, TCPReassemblyTests.stream(0..<100))
        _ = try upload.send(2000, TCPReassemblyTests.stream(2000..<3000))
        #expect(upload.outOfOrderBytes == 1000)

        _ = try upload.send(2000, TCPReassemblyTests.stream(2000..<3000))
        #expect(upload.outOfOrderBytes == 1000)
        #expect(upload.backlog == 1000)

        // An exactly equal range abutting the buffered one, at each end.
        _ = try upload.send(1500, TCPReassemblyTests.stream(1500..<2000))
        #expect(upload.outOfOrderBytes == 1500)
        #expect(upload.backlog == 1500)
        _ = try upload.send(3000, TCPReassemblyTests.stream(3000..<3500))
        #expect(upload.outOfOrderBytes == 2000)
        #expect(upload.backlog == 2000)
    }

    // MARK: - Cap

    @Test("A mostly duplicate segment that would add bytes that fit is accepted")
    func mostlyDuplicateSegmentWithinCap() throws {
        let upload = try Upload(isn: 5000)
        let cap = TCPTable.receiveWindowBytes

        // Advance rcvNext with in-order data, then send a duplicate so the ACK
        // extends the advertised edge to a whole window past rcvNext.
        _ = try upload.send(0, TCPReassemblyTests.stream(0..<1000))
        _ = try upload.probeWindow()
        #expect(upload.outOfOrderBytes == 0)

        // Fill the store to within 100 bytes of the cap, as full as it can be
        // and still accept a few new bytes. A one-byte gap below the stored
        // range keeps rcvNext at 1000 so the range really is out of order.
        let storedStart = 1001
        let storedEnd = storedStart + cap - 100
        _ = try upload.send(storedStart, TCPReassemblyTests.stream(storedStart..<storedEnd))
        #expect(upload.outOfOrderBytes == cap - 100)
        #expect(upload.backlog == cap - 100)

        // A 5,000-byte segment that overlaps the stored range by all but its
        // last 50 bytes: 99 % duplicate, 50 new bytes that fit under the cap.
        let start = storedEnd - 4950
        upload.rawSend(start, TCPReassemblyTests.stream(start..<(start + 5000)))
        #expect(upload.outOfOrderBytes == cap - 50)
        #expect(upload.backlog == cap - 50)

        // Drain everything: the backlog returns to exactly 0.
        _ = try upload.send(1000, TCPReassemblyTests.stream(1000..<2000))
        #expect(upload.delivered == TCPReassemblyTests.stream(0..<(storedEnd + 50)))
        #expect(upload.outOfOrderBytes == 0)
        #expect(upload.backlog == 0)
    }

    // MARK: - Cost

    @Test("Appending 1-byte segments to one growing range copies O(bytes inserted)")
    func copyCostForOneByteSegments() throws {
        // One byte less than a window: the store starts just past rcvNext, and
        // the advertised edge is exactly one window beyond rcvNext.
        let total = (1 << 20) - 1
        let start = 101
        for reverse in [false, true] {
            let upload = try Upload(isn: 5000)
            _ = try upload.send(0, TCPReassemblyTests.stream(0..<100))
            // A duplicate opens the advertised edge to a whole window past rcvNext.
            _ = try upload.probeWindow()
            if reverse {
                var end = start + total
                while end > start {
                    let lower = end - 1
                    upload.rawSend(lower, TCPReassemblyTests.stream(lower..<end))
                    end = lower
                }
            } else {
                for offset in start..<(start + total) {
                    upload.rawSend(offset, TCPReassemblyTests.stream(offset..<(offset + 1)))
                }
            }
            #expect(upload.outOfOrderBytes == total)
            #expect(upload.backlog == total)
            // One copy to store each byte, with room to spare: a store that
            // rewrites a chunk per insert blows this budget.
            #expect(upload.copiedBytes <= 3 * total,
                    "copied \(upload.copiedBytes) bytes for \(total) inserted (reverse \(reverse))")
        }
    }

    @Test("Appending 1,460-byte segments to one growing range copies O(bytes inserted)")
    func copyCostForMSSSegments() throws {
        let total = (1 << 20) - 1
        let start = 101
        let mss = 1460
        for reverse in [false, true] {
            let upload = try Upload(isn: 5000)
            _ = try upload.send(0, TCPReassemblyTests.stream(0..<100))
            _ = try upload.probeWindow()
            if reverse {
                var end = start + total
                while end > start {
                    let lower = max(start, end - mss)
                    upload.rawSend(lower, TCPReassemblyTests.stream(lower..<end))
                    end = lower
                }
            } else {
                var offset = start
                while offset < start + total {
                    let end = min(offset + mss, start + total)
                    upload.rawSend(offset, TCPReassemblyTests.stream(offset..<end))
                    offset = end
                }
            }
            #expect(upload.outOfOrderBytes == total)
            #expect(upload.backlog == total)
            #expect(upload.copiedBytes <= 3 * total,
                    "copied \(upload.copiedBytes) bytes for \(total) inserted (reverse \(reverse))")
        }
    }

    // MARK: - Randomised
    @Test("Random reordering, duplication and overlapping re-cuts deliver the stream exactly once")
    func randomisedReassembly() throws {
        var random = SplitMix64(seed: 0x5EC4_2E7A_11B0_0001)
        let length = 64 * 1024
        let expected = TCPReassemblyTests.stream(0..<length)
        let iterations = 2000

        for iteration in 0..<iterations {
            let wrapped = iteration % 8 == 0
            let isn: UInt32 = wrapped
                ? 0xFFFF_0000 &- UInt32(random.next() % 4096)
                : 0x0010_0000 &+ UInt32(iteration &* 4)
            let upload = try Upload(isn: isn)

            // Open the window well past the stream with one in-order segment.
            let prime = 64
            _ = try upload.send(0, Array(expected[0..<prime]))

            var segments: [(offset: Int, bytes: [UInt8])] = []
            var cursor = prime
            while cursor < length {
                let start = max(prime, cursor - Int(random.next() % 64))
                let end = min(cursor + 1 + Int(random.next() % 900), length)
                segments.append((start, Array(expected[start..<end])))
                cursor = end
            }

            var order = Array(0..<segments.count)
            for index in stride(from: order.count - 1, to: 0, by: -1) {
                order.swapAt(index, Int(random.next() % UInt64(index + 1)))
            }
            for index in order {
                let segment = segments[index]
                _ = try upload.send(segment.offset, segment.bytes)
                #expect(upload.backlog == upload.outOfOrderBytes,
                        "iteration \(iteration): backlog \(upload.backlog) != buffered \(upload.outOfOrderBytes) after offset \(segment.offset)")
                if random.next() % 8 == 0 {
                    _ = try upload.send(segment.offset, segment.bytes)
                    #expect(upload.backlog == upload.outOfOrderBytes,
                            "iteration \(iteration): duplicate at offset \(segment.offset) left backlog \(upload.backlog) != buffered \(upload.outOfOrderBytes)")
                }
            }

            if upload.delivered != expected {
                let mismatch = zip(upload.delivered, expected).enumerated().first { $0.element.0 != $0.element.1 }?.offset
                Issue.record("iteration \(iteration) (ISN \(isn)) delivered \(upload.delivered.count) bytes, first mismatch at \(mismatch.map(String.init) ?? "none")")
                return
            }
            #expect(upload.lastAck == upload.base &+ UInt32(length))
            #expect(upload.outOfOrderBytes == 0, "iteration \(iteration) (ISN \(isn)) left \(upload.outOfOrderBytes) bytes buffered")
            #expect(upload.backlog == 0, "iteration \(iteration) (ISN \(isn)) left a backlog of \(upload.backlog)")
            let window = try upload.probeWindow()
            if window != TCPReassemblyTests.fullWindowField {
                Issue.record("iteration \(iteration) (ISN \(isn)) left the window at \(window) instead of \(TCPReassemblyTests.fullWindowField)")
                return
            }
        }
    }
}

/// A small fixed-seed generator, so a failure is reproducible.
private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
