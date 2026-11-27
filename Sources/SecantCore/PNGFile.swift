import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Failure while writing a frame as a PNG file.
public enum PNGFileError: Error, CustomStringConvertible {
    case unusableImage
    case cannotWrite(URL)

    public var description: String {
        switch self {
        case .unusableImage: "png: the frame cannot be turned into an image"
        case .cannotWrite(let url): "png: cannot write \(url.path)"
        }
    }
}

/// Writes RGBA8 frames as PNG files, shared by the ramfb and the virtio-gpu screenshots.
public enum PNGFile {
    /// Writes `pixels` (`width × height × 4` bytes, top row first, sRGB) to `url`.
    public static func write(width: Int, height: Int, pixels: [UInt8], to url: URL) throws {
        guard
            width > 0, height > 0, pixels.count == width * height * 4,
            let provider = CGDataProvider(data: Data(pixels) as CFData),
            let colourSpace = CGColorSpace(name: CGColorSpace.sRGB),
            let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: colourSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        else {
            throw PNGFileError.unusableImage
        }

        guard
            let destination = CGImageDestinationCreateWithURL(
                url as CFURL,
                UTType.png.identifier as CFString,
                1,
                nil
            )
        else {
            throw PNGFileError.cannotWrite(url)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw PNGFileError.cannotWrite(url)
        }
    }
}
