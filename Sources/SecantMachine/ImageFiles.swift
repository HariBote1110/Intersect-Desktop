import Foundation

package func littleEndianU32(_ data: Data, _ offset: Int) -> UInt32 {
    var value: UInt32 = 0
    _ = withUnsafeMutableBytes(of: &value) { destination in
        data.copyBytes(to: destination, from: offset ..< (offset + 4))
    }
    return UInt32(littleEndian: value)
}

package func littleEndianU64(_ data: Data, _ offset: Int) -> UInt64 {
    var value: UInt64 = 0
    _ = withUnsafeMutableBytes(of: &value) { destination in
        data.copyBytes(to: destination, from: offset ..< (offset + 8))
    }
    return UInt64(littleEndian: value)
}

/// What the arm64 Linux boot protocol guarantees in the Image header.
package struct ImageHeader {
    package var textOffset: UInt64
    package var imageSize: UInt64
    package var flags: UInt64

    package init(textOffset: UInt64, imageSize: UInt64, flags: UInt64) {
        self.textOffset = textOffset
        self.imageSize = imageSize
        self.flags = flags
    }
}

/// Reads a whole file. Throws `.failed` with the CLI text when it cannot be read.
package func readFile(_ path: String) throws -> Data {
    guard let data = FileManager.default.contents(atPath: path) else {
        throw SecantMachineError.failed("cannot read \(path)")
    }
    return data
}

/// Checks the arm64 Linux Image header and returns the fields the loader needs.
package func inspectImageHeader(_ data: Data) throws -> ImageHeader {
    guard data.count >= 64 else {
        throw SecantMachineError.failed("kernel image is only \(data.count) bytes; an arm64 Image header needs 64")
    }
    let magic = littleEndianU32(data, 56)
    // "ARMd" stored little endian, i.e. bytes 'A' 'R' 'M' 0x64.
    guard magic == 0x644d_5241 else {
        throw SecantMachineError.failed("bad arm64 Image magic \(hex32(magic)) at offset 56 (expected 0x644d5241 \"ARMd\")")
    }
    let header = ImageHeader(textOffset: littleEndianU64(data, 8),
                             imageSize: littleEndianU64(data, 16),
                             flags: littleEndianU64(data, 48))
    guard header.imageSize > 0 else {
        throw SecantMachineError.failed("arm64 Image header reports image_size 0")
    }
    guard header.imageSize <= UInt64(data.count) else {
        throw SecantMachineError.failed("arm64 Image header reports image_size \(header.imageSize) but the file is \(data.count) bytes")
    }
    return header
}
