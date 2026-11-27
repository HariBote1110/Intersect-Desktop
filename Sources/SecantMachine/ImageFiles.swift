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
