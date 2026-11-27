#if !DEBUG
import Foundation
import Testing
import SecantCore

/// Micro-benchmark of the host-side display capture at 1920x1080.
///
/// The benchmark prints its numbers and asserts only that each capture succeeds,
/// because timings are not stable enough for a hard assertion. Run it in release
/// mode: `swift test -c release --filter FrameCaptureBenchmark`.
///
/// Each case runs 5 warm-up iterations and then 50 timed ones. The guest writes
/// happen outside the timed region; the timed region is only the host capture.
@Suite("FrameCaptureBenchmark")
struct FrameCaptureBenchmark {
    static let width = 1920
    static let height = 1080
    static let stride = width * 4
    static let ramBase: UInt64 = 0x4000_0000
    static let frameBase = ramBase + 0x1000
    static let ramSize = 0x90_0000
    static let warmUps = 5
    static let iterations = 50

    /// Frame memory the test owns, standing in for guest RAM.
    private final class RAM {
        let pointer: UnsafeMutableRawPointer
        let memory: GuestMemory

        init(size: Int) {
            pointer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
            pointer.initializeMemory(as: UInt8.self, repeating: 0, count: size)
            memory = GuestMemory(base: FrameCaptureBenchmark.ramBase, pointer: pointer, size: size)
        }

        deinit { pointer.deallocate() }

        /// Writes a guest-like BGRX gradient over the whole frame.
        func fill() {
            for row in 0..<height {
                let rowPointer = pointer.advanced(by: Int(frameBase - ramBase) + row * stride)
                for column in 0..<width {
                    let pixel = rowPointer.advanced(by: column * 4)
                    pixel.storeBytes(of: UInt8(column & 0xFF), toByteOffset: 0, as: UInt8.self)
                    pixel.storeBytes(of: UInt8(row & 0xFF), toByteOffset: 1, as: UInt8.self)
                    pixel.storeBytes(of: UInt8((column ^ row) & 0xFF), toByteOffset: 2, as: UInt8.self)
                    pixel.storeBytes(of: 0, toByteOffset: 3, as: UInt8.self)
                }
            }
        }

        /// Toggles the blue byte of every pixel in `row`, so the row differs from the previous frame.
        func toggleRow(_ row: Int) {
            let rowPointer = pointer.advanced(by: Int(FrameCaptureBenchmark.frameBase - FrameCaptureBenchmark.ramBase) + row * stride)
            for column in 0..<width {
                let blue = rowPointer.load(fromByteOffset: column * 4, as: UInt8.self)
                rowPointer.storeBytes(of: blue ^ 0x01, toByteOffset: column * 4, as: UInt8.self)
            }
        }

        /// Toggles the blue byte of every pixel, so the whole frame differs from the previous one.
        func toggleAll() {
            for row in 0..<height { toggleRow(row) }
        }
    }

    /// The 28 byte, big endian `etc/ramfb` record for a 1920x1080 XRGB8888 frame.
    private static func config() -> [UInt8] {
        var bytes: [UInt8] = []
        for value in [frameBase] {
            bytes.append(contentsOf: withUnsafeBytes(of: value.bigEndian) { Array($0) })
        }
        for value in [UInt32(0x3432_5258), 0, UInt32(width), UInt32(height), UInt32(stride)] {
            bytes.append(contentsOf: withUnsafeBytes(of: value.bigEndian) { Array($0) })
        }
        return bytes
    }

    private enum Change {
        case none
        case oneRow
        case full
    }

    /// Runs one case against the old path (`RamFB.snapshotRGBA` plus full-array
    /// equality with the previous frame) and prints the median, min and max.
    private static func measureOldPath(_ change: Change, label: String) -> Double {
        let ram = RAM(size: ramSize)
        ram.fill()
        let ramfb = RamFB(memory: ram.memory)
        ramfb.configure(config())
        var previous = ramfb.snapshotRGBA()?.pixels ?? []

        var samples: [Double] = []
        for index in 0..<(warmUps + iterations) {
            switch change {
            case .none: break
            case .oneRow: ram.toggleRow(540)
            case .full: ram.toggleAll()
            }
            let start = DispatchTime.now().uptimeNanoseconds
            let next = ramfb.snapshotRGBA()
            let changed = next.map { $0.pixels != previous } ?? false
            if changed, let next { previous = next.pixels }
            let end = DispatchTime.now().uptimeNanoseconds
            if index >= warmUps {
                samples.append(Double(end - start) / 1_000_000)
            }
        }
        return report(label: label, samples: samples)
    }

    /// Runs one case against the new path (`RamFB.captureFrame` into a reused `BGRXFrame`)
    /// and prints the median, min and max.
    private static func measureNewPath(_ change: Change, label: String, withImage: Bool = false) -> Double {
        let ram = RAM(size: ramSize)
        ram.fill()
        let ramfb = RamFB(memory: ram.memory)
        ramfb.configure(config())
        let frame = BGRXFrame()
        _ = ramfb.captureFrame(into: frame)

        var samples: [Double] = []
        for index in 0..<(warmUps + iterations) {
            switch change {
            case .none: break
            case .oneRow: ram.toggleRow(540)
            case .full: ram.toggleAll()
            }
            let start = DispatchTime.now().uptimeNanoseconds
            let changed = ramfb.captureFrame(into: frame) != nil
            if withImage && changed {
                _ = frame.makeImage()
            }
            let end = DispatchTime.now().uptimeNanoseconds
            if index >= warmUps {
                samples.append(Double(end - start) / 1_000_000)
            }
        }
        return report(label: label, samples: samples)
    }

    private static func report(label: String, samples: [Double]) -> Double {
        let sorted = samples.sorted()
        let median = sorted[sorted.count / 2]
        print(String(format: "[bench] %@ median %.3f ms (min %.3f, max %.3f, n=%d)",
                     label, median, sorted.first ?? 0, sorted.last ?? 0, sorted.count))
        return median
    }

    @Test("old path: unchanged, one changed row, full change")
    func oldPath() {
        let unchanged = Self.measureOldPath(.none, label: "old unchanged")
        let oneRow = Self.measureOldPath(.oneRow, label: "old one-row")
        let full = Self.measureOldPath(.full, label: "old full")
        #expect(unchanged > 0)
        #expect(oneRow > 0)
        #expect(full > 0)
    }

    @Test("new path: unchanged, one changed row, full change")
    func newPath() {
        let unchanged = Self.measureNewPath(.none, label: "new unchanged")
        let oneRow = Self.measureNewPath(.oneRow, label: "new one-row")
        let full = Self.measureNewPath(.full, label: "new full")
        #expect(unchanged > 0)
        #expect(oneRow > 0)
        #expect(full > 0)
    }

    @Test("new path with the CGImage the window builds on a changed frame")
    func newPathWithImage() {
        let oneRow = Self.measureNewPath(.oneRow, label: "new+image one-row", withImage: true)
        let full = Self.measureNewPath(.full, label: "new+image full", withImage: true)
        #expect(oneRow > 0)
        #expect(full > 0)
    }
}
#endif
