import QuartzCore

/// Makes the layer that shows the guest image. Its actions switch off every implicit
/// animation, so a new frame replaces the old one at once: Core Animation would
/// otherwise crossfade `contents` over 0.25 s and leave ghosts behind moving things.
public enum DisplayImageLayer {
    /// The keys whose implicit animations are disabled.
    private static let animatedKeys = [
        "contents", "bounds", "position", "frame", "contentsScale",
        "hidden", "onOrderIn", "onOrderOut",
    ]

    public static func make() -> CALayer {
        let layer = CALayer()
        var actions: [String: CAAction] = [:]
        for key in animatedKeys {
            actions[key] = NSNull()
        }
        layer.actions = actions
        layer.contentsGravity = .resize
        return layer
    }
}
