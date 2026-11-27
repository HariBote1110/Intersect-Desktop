import Foundation

/// Maps a point in the display window to a pixel of the guest frame.
///
/// The frame is scaled to fit the view with its aspect ratio kept and centred,
/// so bars of background show on the sides or at the top and bottom. Points are
/// in view coordinates with the origin at the top left, as the window's flipped
/// view reports them.
public struct ViewportMapping: Equatable, Sendable {
    /// Where the frame is drawn inside the view, in view coordinates.
    public struct ImageRect: Equatable, Sendable {
        public var x: Double
        public var y: Double
        public var width: Double
        public var height: Double

        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }
    }

    public let viewWidth: Double
    public let viewHeight: Double
    public let frameWidth: Int
    public let frameHeight: Int

    public init(viewWidth: Double, viewHeight: Double, frameWidth: Int, frameHeight: Int) {
        self.viewWidth = viewWidth
        self.viewHeight = viewHeight
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
    }

    /// The frame's rectangle in the view, or nil when either size is empty.
    public var imageRect: ImageRect? {
        guard viewWidth > 0, viewHeight > 0, frameWidth > 0, frameHeight > 0 else {
            return nil
        }
        let scale = min(viewWidth / Double(frameWidth), viewHeight / Double(frameHeight))
        let width = Double(frameWidth) * scale
        let height = Double(frameHeight) * scale
        return ImageRect(x: (viewWidth - width) / 2, y: (viewHeight - height) / 2,
                         width: width, height: height)
    }

    /// The guest frame pixel under a view point, or nil when the point lies in
    /// a bar outside the image. The right and bottom edges are excluded, so a
    /// point maps into 0..<frameWidth and 0..<frameHeight.
    public func framePixel(x: Double, y: Double) -> PointerPosition? {
        guard let rect = imageRect else { return nil }
        let localX = x - rect.x
        let localY = y - rect.y
        guard localX >= 0, localX < rect.width, localY >= 0, localY < rect.height else {
            return nil
        }
        let pixelX = min(Int(localX * Double(frameWidth) / rect.width), frameWidth - 1)
        let pixelY = min(Int(localY * Double(frameHeight) / rect.height), frameHeight - 1)
        return PointerPosition(x: pixelX, y: pixelY)
    }
}
