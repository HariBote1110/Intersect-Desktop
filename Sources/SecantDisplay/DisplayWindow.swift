import AppKit
import Foundation
import IOSurface
import SecantCore

/// A frame ready for the window: the image, which holds its own copy of the bytes,
/// and its size. Built on the capture queue, shown on the main thread.
///
/// A texture frame carries no pixels: the guest's scanout texture is already in the
/// Metal layer, so only its size travels to the main thread.
enum FrameImage: @unchecked Sendable {
    /// The frame's front surface. The layer takes it directly, with no copy of the pixels.
    case surface(surface: IOSurfaceRef, width: Int, height: Int)
    /// The guest's scanout texture is shown in the Metal layer; only the size is here.
    case texture(width: Int, height: Int)
}

/// Carries "the guest flushed the scanout" from the virtio-gpu device to a window's capture
/// pump. The device calls `fire()` on its vCPU thread; the pump binds itself while it runs.
public final class CaptureRequestRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?

    public init() {}

    /// Sets the handler `fire()` calls, or clears it with nil.
    func bind(_ handler: (@Sendable () -> Void)?) {
        lock.lock()
        defer { lock.unlock() }
        self.handler = handler
    }

    /// Calls the bound handler, if any. The handler must not block.
    public func fire() {
        lock.lock()
        let handler = self.handler
        lock.unlock()
        handler?()
    }
}

/// Copies the guest frame 60 times a second on a background queue and delivers an
/// image only when the guest pixels changed, so the main thread never copies or
/// converts a frame.
///
/// While the source is the virtio-gpu scanout, the timer skips its ticks (`skipsTimerTick`)
/// and captures run only when the guest flushes (`requestCapture()`), plus a safety
/// capture every 250 ms in case the scanout changed without a flush.
final class FramePump: @unchecked Sendable {
    /// The interval of the safety capture while timer ticks are skipped.
    static let safetyInterval: UInt64 = 250_000_000

    private let queue = DispatchQueue(label: "secant.display.capture", qos: .userInteractive)
    private let captureSource: @Sendable (BGRXFrame) -> ClosedRange<Int>?
    private let deliver: @Sendable (FrameImage) -> Void
    private let skipsTimerTick: @Sendable () -> Bool
    private let clock: @Sendable () -> UInt64
    private let flushRelay: CaptureRequestRelay?
    /// The guest's scanout texture, when the source has one. Nil: no texture to show.
    private let textureSource: (@Sendable () -> GPUScanoutTextureSlot.Snapshot?)?
    /// Shows a texture in the Metal layer. Nil: the texture cannot be shown.
    private let presentTexture: (@Sendable (AnyObject, Int, Int) -> MetalScanoutPresentOutcome)?
    /// Touched only on `queue`.
    private let frame = BGRXFrame()
    /// Touched only on `queue`: the clock reading of the last safety capture.
    private var lastSafetyTick: UInt64 = 0
    /// The texture shown last, and its serial and size. Touched only on `queue`.
    private var presentedTexture: PresentedTexture?
    /// True when the last packet delivered was a texture: the Metal layer shows the
    /// guest's texture, and a fallback must replace it.
    private var deliveredTexture = false
    /// Size of the last texture packet delivered to the main thread. Touched only on `queue`.
    private var deliveredTextureSize: (width: Int, height: Int)?
    /// Guards `requestPending`.
    private let requestLock = NSLock()
    /// True while a requested tick is queued and has not started yet.
    private var requestPending = false
    /// Created and cancelled on the main thread.
    private var timer: DispatchSourceTimer?

    /// `skipsTimerTick` is true while the source is the scanout. `clock` is read in nanoseconds.
    /// `flushRelay` is bound to `requestCapture()` while the pump runs.
    /// `textureSource` hands out the guest's scanout texture, and `presentTexture` shows it:
    /// while both are given, the texture is shown and the frame is not copied.
    init(captureSource: @escaping @Sendable (BGRXFrame) -> ClosedRange<Int>?,
         deliver: @escaping @Sendable (FrameImage) -> Void,
         skipsTimerTick: @escaping @Sendable () -> Bool = { false },
         clock: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
         flushRelay: CaptureRequestRelay? = nil,
         textureSource: (@Sendable () -> GPUScanoutTextureSlot.Snapshot?)? = nil,
         presentTexture: (@Sendable (AnyObject, Int, Int) -> MetalScanoutPresentOutcome)? = nil) {
        self.captureSource = captureSource
        self.deliver = deliver
        self.skipsTimerTick = skipsTimerTick
        self.clock = clock
        self.flushRelay = flushRelay
        self.textureSource = textureSource
        self.presentTexture = presentTexture
    }

    func start() {
        flushRelay?.bind { [weak self] in self?.requestCapture() }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.timerTick() }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        flushRelay?.bind(nil)
        timer?.cancel()
        timer = nil
    }

    /// Captures now, on the capture queue. Several calls before the queue runs coalesce
    /// into one tick; a call made during a tick queues one more.
    func requestCapture() {
        requestLock.lock()
        let alreadyPending = requestPending
        requestPending = true
        requestLock.unlock()
        guard !alreadyPending else { return }
        queue.async { [weak self] in self?.runRequestedTick() }
    }

    private func runRequestedTick() {
        requestLock.lock()
        requestPending = false
        requestLock.unlock()
        tick()
    }

    /// A timer tick. While timer ticks are skipped it captures only once per safety interval.
    func timerTick() {
        if skipsTimerTick() {
            let now = clock()
            guard now >= lastSafetyTick + Self.safetyInterval else { return }
            lastSafetyTick = now
        }
        tick()
    }

    /// Runs a timer tick on the capture queue, as the timer does. For tests.
    func simulateTimerTick() {
        queue.sync { timerTick() }
    }

    /// Returns once every tick queued so far has run. For tests.
    func drainForTesting() {
        queue.sync {}
    }

    private func tick() {
        // The guest's texture is shown in the Metal layer: no copy of the pixels is made.
        switch presentTextureIfChanged() {
        case .presented, .unchanged, .skipped:
            return
        case .fallback:
            break
        }
        if let changedRows = captureSource(frame) {
            LatencyTrace.shared?.record(.captureChanged, changedRows.count)
            guard let surface = frame.surface else { return }
            deliveredTexture = false
            deliveredTextureSize = nil
            deliver(FrameImage.surface(surface: surface, width: frame.width, height: frame.height))
            return
        }
        // No row changed, or no frame is available. The Metal layer may still show the
        // last texture, so the surface replaces it once; the window keeps its image later.
        guard deliveredTexture, let surface = frame.surface,
              frame.width > 0, frame.height > 0 else { return }
        deliveredTexture = false
        deliveredTextureSize = nil
        deliver(FrameImage.surface(surface: surface, width: frame.width, height: frame.height))
    }

    /// The texture shown last, with the serial and the size it was shown at.
    private struct PresentedTexture {
        /// The texture itself: it is compared with `===`, so it is kept alive here.
        let texture: AnyObject
        /// How many times the shown frame changed.
        let serial: UInt64
        /// The width of the scanout when the texture was shown.
        let width: Int
        /// The height of the scanout when the texture was shown.
        let height: Int

        /// True when the texture is the same object and the serial and the size are the same.
        func isSame(texture: AnyObject, serial: UInt64, width: Int, height: Int) -> Bool {
            self.texture === texture && self.serial == serial
                && self.width == width && self.height == height
        }
    }

    /// What the texture step of a tick decided.
    private enum TextureStep {
        /// The texture is shown; the frame is not copied.
        case presented
        /// The texture holds the same frame as last time; nothing is shown or copied.
        case unchanged
        /// Presentation was transiently unavailable (e.g. drawable pool busy); skip this tick
        /// without falling back to the CPU copy so the next tick retries.
        case skipped
        /// There is no texture, or it cannot be shown: the frame is copied.
        case fallback
    }

    /// Shows the guest's texture when it changed since the last showing.
    private func presentTextureIfChanged() -> TextureStep {
        guard let textureSource, let presentTexture else { return .fallback }
        guard let snapshot = textureSource(), let texture = snapshot.texture else {
            // No texture: the copy is used, and the next texture is shown again.
            presentedTexture = nil
            return .fallback
        }
        if let shown = presentedTexture,
           shown.isSame(texture: texture, serial: snapshot.serial,
                        width: snapshot.width, height: snapshot.height) {
            // The texture holds the same frame: nothing to show.
            return .unchanged
        }
        switch presentTexture(texture, snapshot.width, snapshot.height) {
        case .presented:
            presentedTexture = PresentedTexture(texture: texture, serial: snapshot.serial,
                                                width: snapshot.width, height: snapshot.height)
            let needsDeliver = !deliveredTexture
                || deliveredTextureSize?.width != snapshot.width
                || deliveredTextureSize?.height != snapshot.height
            deliveredTexture = true
            deliveredTextureSize = (width: snapshot.width, height: snapshot.height)
            if needsDeliver {
                deliver(FrameImage.texture(width: snapshot.width, height: snapshot.height))
            } else {
                LatencyTrace.shared?.record(.present)
            }
            return .presented
        case .skipped:
            return .skipped
        case .unsupported:
            // The texture cannot be shown: the copy is used, and the next texture is tried again.
            presentedTexture = nil
            return .fallback
        }
    }
}

/// Carries the view to the main queue without making the view itself Sendable.
private final class ViewBox: @unchecked Sendable {
    weak var view: DisplayView?

    init(_ view: DisplayView) {
        self.view = view
    }
}

/// The view that shows the guest display and turns host input into guest input.
///
/// The view keeps AppKit's bottom-left origin. Points are converted to the
/// frame's top-left origin before they are mapped, so the image is drawn with
/// its first row at the top.
///
/// Keyboard and mouse events are sent straight to the USB devices, from the
/// main thread, the same way the `--control-fifo` thread sends them: the
/// devices take their own locks.
@MainActor
final class DisplayView: NSView {
    /// When set, the window title is this name followed by the frame size, not the default.
    var titlePrefix: String?

    /// Asked for the size the view settles on after a change: the view's pixel size
    /// (points multiplied by `backingScaleFactor` when `retinaScalingEnabled` is true),
    /// once no further change has come for 300 ms (see `DisplaySizeDebouncer`). Nil keeps the
    /// guest's size as it is.
    var onDisplaySizeRequest: ((_ width: Int, _ height: Int) -> Void)?

    /// When true, display size requests multiply view points by the window's
    /// `backingScaleFactor` so Retina displays get crisp native-pixel guest rendering.
    var retinaScalingEnabled: Bool = true

    /// Called when the user drops local files or folders onto the display view.
    var onFileDrop: (([URL]) -> Void)?

    /// Computes the pixel dimensions to request from the guest for the given view bounds.
    static func requestedPixelSize(boundsSize: NSSize,
                                   backingScaleFactor: CGFloat,
                                   retinaEnabled: Bool) -> (width: Int, height: Int) {
        let scale = retinaEnabled ? max(CGFloat(1.0), backingScaleFactor) : CGFloat(1.0)
        return (
            width: Int((boundsSize.width * scale).rounded()),
            height: Int((boundsSize.height * scale).rounded())
        )
    }

    /// Passes settled sizes to `onDisplaySizeRequest`. Only used once size requests are enabled.
    private lazy var sizeDebouncer = DisplaySizeDebouncer { [weak self] width, height in
        self?.onDisplaySizeRequest?(width, height)
    }

    /// Off until the window has opened, so that the size the window opens at is not a change.
    private var sizeRequestsEnabled = false

    /// Starts reporting size changes. The size the view has now is the baseline: it is not
    /// reported, and only changes made after this call are.
    func enableSizeRequests() {
        sizeRequestsEnabled = true
    }

    /// The window title for a frame of this size.
    func frameWindowTitle(width: Int, height: Int) -> String {
        guard let titlePrefix else { return DisplayWindowController.windowTitle(width: width, height: height) }
        return "\(titlePrefix) — \(width)×\(height)"
    }

    /// Copies the current guest frame into a `BGRXFrame` and returns the changed rows,
    /// or nil when nothing changed or there is no frame, in which case the last image
    /// stays on screen. Called on the capture queue, and once on the main thread
    /// when the window opens.
    var captureSource: @Sendable (BGRXFrame) -> ClosedRange<Int>? = { _ in nil }
    /// The guest's scanout texture, when the source has one. Nil: no texture to show.
    var scanoutTexture: (@Sendable () -> GPUScanoutTextureSlot.Snapshot?)?
    /// True while timer ticks should not capture (the source is the scanout). Nil: never skip.
    var skipsTimerTick: (@Sendable () -> Bool)?
    /// Scanout flushes request a capture through this relay. Nil: timer only.
    var flushRelay: CaptureRequestRelay?
    /// The guest's hardware cursor, drawn over the frame. Nil: no overlay.
    var cursorOverlay: CursorOverlaySource?

    private let keyboard: USBKeyboard?
    private let tablet: USBTablet?
    /// The size of the frame on screen, nil before the first image.
    private var frameSize: (width: Int, height: Int)?
    private var pump: FramePump?
    /// The generation of the cursor image on `cursorLayer`; nil until one is drawn.
    private var cursorImageGeneration: UInt64?
    /// Non-modifier usages the guest sees as held.
    private var pressedKeys = Set<UInt8>()
    /// Modifier usages the guest sees as held.
    private var heldModifiers = Set<UInt8>()
    /// Tablet button bits the guest sees as pressed.
    private var buttons: UInt8 = 0
    /// The last tablet position sent, for wheel reports and releases.
    private var lastPointer: (x: UInt16, y: UInt16)?
    /// Scroll distance not yet turned into wheel detents.
    private var scrollAccumulator = ScrollAccumulator()

    /// A 1x1 transparent cursor that replaces the host cursor over the guest image.
    /// The guest draws its own cursor into the frame, so one of them is enough.
    private static let hiddenCursor: NSCursor = {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 4, bitsPerPixel: 32)!
        let image = NSImage(size: NSSize(width: 1, height: 1))
        image.addRepresentation(rep)
        return NSCursor(image: image, hotSpot: .zero)
    }()

    init(frame: NSRect, keyboard: USBKeyboard?, tablet: USBTablet?) {
        self.keyboard = keyboard
        self.tablet = tablet
        super.init(frame: frame)
        // The frame is shown by a sublayer whose frame is exactly the rectangle
        // ViewportMapping computes for input, so drawing and pointer mapping share one
        // formula. The image layer is stretched to that frame (`.resize`), not fitted.
        wantsLayer = true
        layer?.backgroundColor = CGColor(gray: 0, alpha: 1)
        imageLayer.contentsGravity = .resize
        imageLayer.magnificationFilter = .linear
        layer?.addSublayer(imageLayer)
        // The guest's texture is shown in the Metal layer, below the image and the cursor.
        layer?.addSublayer(presenter.layer)
        // Above the image: the guest's hardware cursor, hidden until the guest shows one.
        cursorLayer.isHidden = true
        cursorLayer.magnificationFilter = .nearest
        layer?.addSublayer(cursorLayer)
        // Visual highlight shown while dragging files from macOS over the VM window.
        dropOverlayLayer.isHidden = true
        dropOverlayLayer.borderWidth = 4
        dropOverlayLayer.borderColor = NSColor.controlAccentColor.cgColor
        dropOverlayLayer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
        layer?.addSublayer(dropOverlayLayer)
        registerForDraggedTypes([.fileURL])
    }

    /// Holds the guest image. Its frame is set by `layoutImageLayer()`. Its actions
    /// switch off implicit animation, so new frames do not crossfade into each other.
    private let imageLayer = DisplayImageLayer.make()

    /// Shows the guest's scanout texture, with no copy of the pixels on the CPU.
    private let presenter = MetalScanoutPresenter()

    /// Holds the guest's hardware cursor, drawn over `imageLayer`. Its actions are off too, so
    /// a moved cursor jumps to its new place rather than sliding.
    private let cursorLayer = DisplayImageLayer.make()

    /// Highlight border displayed while a file drag hovers over the view.
    private let dropOverlayLayer = DisplayImageLayer.make()

    /// Places the image layer on the aspect-fit rectangle of the current frame size.
    /// Implicit animations are off, so a resize does not slide the image. The cursor
    /// overlay follows the new rectangle.
    private func layoutImageLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let rect = imageRectInView() ?? .zero
        let scale = window?.backingScaleFactor ?? imageLayer.contentsScale
        imageLayer.frame = rect
        imageLayer.contentsScale = scale
        presenter.layer.frame = rect
        presenter.layer.contentsScale = scale
        dropOverlayLayer.frame = bounds
        dropOverlayLayer.contentsScale = scale
        CATransaction.commit()
        presentCursor()
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override var acceptsFirstResponder: Bool { true }

    override var isOpaque: Bool { true }

    // MARK: - Frames

    /// Starts the 60 Hz capture. Images arrive on the main thread and are set as the
    /// layer's contents; nothing is drawn in `draw(_:)`.
    func start() {
        let box = ViewBox(self)
        // A frame that arrives while one is already waiting for the main queue
        // replaces it, so the main thread shows the newest frame and no stale one.
        let slot = LatestFrameSlot<FrameImage>()
        let pump = FramePump(captureSource: captureSource, deliver: { packet in
            guard slot.post(packet) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let latest = slot.take() else { return }
                    box.view?.present(latest)
                }
            }
        }, skipsTimerTick: skipsTimerTick ?? { false }, flushRelay: flushRelay,
           textureSource: scanoutTexture,
           presentTexture: { [presenter] texture, width, height in
               presenter.present(texture: texture, width: width, height: height) })
        self.pump = pump
        pump.start()
        if let overlay = cursorOverlay {
            let box = ViewBox(self)
            let coalescer = CursorChangeCoalescer()
            // Runs on the vCPU thread: it only schedules one main-thread update at a time.
            overlay.relay.bind {
                guard coalescer.request() else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        coalescer.take()
                        box.view?.presentCursor()
                    }
                }
            }
        }
    }

    func stop() {
        pump?.stop()
        pump = nil
        cursorOverlay?.relay.bind(nil)
        hideCursorLayer()
    }

    /// Shows the guest's hardware cursor over the image while the frame is the virtio-gpu
    /// scanout, and hides it otherwise. Runs on the main thread, on every cursor change and
    /// after every frame. Its image is rebuilt only when the guest changed it.
    fileprivate func presentCursor() {
        // The snapshot comes first: it is cheap, and the source check takes the frame gate's lock.
        guard let overlay = cursorOverlay,
              let cursor = overlay.snapshot(), cursor.visible, cursor.width > 0, cursor.height > 0,
              overlay.isScanoutSource() else {
            hideCursorLayer()
            return
        }
        if cursorImageGeneration != cursor.generation {
            guard let image = CursorOverlayImage.make(cursor) else {
                hideCursorLayer()
                return
            }
            cursorImageGeneration = cursor.generation
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cursorLayer.contents = image
            CATransaction.commit()
        }
        guard let size = frameSize,
              let rect = viewportMapping(width: size.width, height: size.height).cursorRect(
                  x: cursor.x, y: cursor.y, hotX: cursor.hotX, hotY: cursor.hotY,
                  width: cursor.width, height: cursor.height) else {
            hideCursorLayer()
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.frame = NSRect(x: rect.x, y: Double(bounds.height) - rect.y - rect.height,
                                   width: rect.width, height: rect.height)
        cursorLayer.contentsScale = window?.backingScaleFactor ?? cursorLayer.contentsScale
        cursorLayer.isHidden = false
        CATransaction.commit()
        LatencyTrace.shared?.record(.cursorPresent, 1)
    }

    private func hideCursorLayer() {
        guard !cursorLayer.isHidden else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.isHidden = true
        CATransaction.commit()
        LatencyTrace.shared?.record(.cursorPresent, 0)
    }

    /// Shows a new image. Runs on the main thread.
    fileprivate func present(_ packet: FrameImage) {
        switch packet {
        case .surface(let surface, let width, let height):
            presentSurface(surface, width: width, height: height)
        case .texture(let width, let height):
            presentTexture(width: width, height: height)
        }
    }

    /// Shows the guest's copy of the frame in the image layer, and hides the Metal layer.
    private func presentSurface(_ surface: IOSurfaceRef, width: Int, height: Int) {
        let sizeChanged = frameSize.map { $0.width != width || $0.height != height } ?? true
        frameSize = (width: width, height: height)
        // No implicit animation for the new image, even if the layer's actions change.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = surface
        imageLayer.isHidden = false
        presenter.layer.isHidden = true
        LatencyTrace.shared?.record(.present)
        CATransaction.commit()
        if sizeChanged {
            layoutImageLayer()
            window?.title = frameWindowTitle(width: width, height: height)
            window?.invalidateCursorRects(for: self)
        } else {
            // Also after a frame, so the overlay follows the source once it changes to or from the scanout.
            presentCursor()
        }
    }

    /// Shows the guest's texture in the Metal layer, and hides the image layer.
    private func presentTexture(width: Int, height: Int) {
        let sizeChanged = frameSize.map { $0.width != width || $0.height != height } ?? true
        frameSize = (width: width, height: height)
        // No implicit animation for the new frame, even if the layer's actions change.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        presenter.layer.isHidden = false
        imageLayer.isHidden = true
        LatencyTrace.shared?.record(.present)
        CATransaction.commit()
        if sizeChanged {
            layoutImageLayer()
            window?.title = frameWindowTitle(width: width, height: height)
            window?.invalidateCursorRects(for: self)
        } else {
            presentCursor()
        }
    }

    private func viewportMapping(width: Int, height: Int) -> ViewportMapping {
        ViewportMapping(viewWidth: Double(bounds.width), viewHeight: Double(bounds.height),
                        frameWidth: width, frameHeight: height)
    }

    // MARK: - Cursor

    /// The guest image's rectangle in this view's bottom-left coordinates, or nil
    /// before the first frame.
    private func imageRectInView() -> NSRect? {
        guard let size = frameSize,
              let rect = viewportMapping(width: size.width, height: size.height).imageRect else {
            return nil
        }
        return NSRect(x: rect.x, y: Double(bounds.height) - rect.y - rect.height,
                      width: rect.width, height: rect.height)
    }

    /// Over the image the host cursor is hidden; over the bars around it the
    /// normal arrow shows. Cursor rects also end when the window loses focus.
    override func resetCursorRects() {
        discardCursorRects()
        if let rect = imageRectInView() {
            addCursorRect(rect.intersection(bounds), cursor: DisplayView.hiddenCursor)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let previousSize = bounds.size
        super.setFrameSize(newSize)
        layoutImageLayer()
        window?.invalidateCursorRects(for: self)
        if sizeRequestsEnabled, bounds.size != previousSize {
            requestCurrentDisplaySize()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layoutImageLayer()
        if sizeRequestsEnabled {
            requestCurrentDisplaySize()
        }
    }

    private func requestCurrentDisplaySize() {
        let requested = Self.requestedPixelSize(
            boundsSize: bounds.size,
            backingScaleFactor: window?.backingScaleFactor ?? 1.0,
            retinaEnabled: retinaScalingEnabled
        )
        sizeDebouncer.sizeChanged(width: requested.width, height: requested.height)
    }

    // MARK: - Drag and Drop (Host -> Guest)

    private func fileURLs(from draggingInfo: NSDraggingInfo) -> [URL] {
        let classes: [AnyClass] = [NSURL.self]
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard let urls = draggingInfo.draggingPasteboard.readObjects(forClasses: classes, options: options) as? [URL] else {
            return []
        }
        return urls
    }

    private func setDropOverlayVisible(_ visible: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dropOverlayLayer.isHidden = !visible
        CATransaction.commit()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard onFileDrop != nil, !fileURLs(from: sender).isEmpty else { return [] }
        setDropOverlayVisible(true)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        setDropOverlayVisible(false)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onFileDrop != nil && !fileURLs(from: sender).isEmpty
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        setDropOverlayVisible(false)
        guard let onFileDrop else { return false }
        let urls = fileURLs(from: sender)
        guard !urls.isEmpty else { return false }
        onFileDrop(urls)
        return true
    }

    // MARK: - Pointer

    /// The tablet position under an event. Outside the image it is nil, or,
    /// when `clamped`, the nearest pixel on the image's edge, so that a drag
    /// that leaves the image still ends on it.
    private func tabletPosition(for event: NSEvent, clamped: Bool) -> (x: UInt16, y: UInt16)? {
        guard let size = frameSize else { return nil }
        let mapping = viewportMapping(width: size.width, height: size.height)
        guard let rect = mapping.imageRect else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        var x = Double(point.x)
        var y = Double(bounds.height) - Double(point.y)
        if clamped {
            x = min(max(x, rect.x), rect.x + rect.width - 0.001)
            y = min(max(y, rect.y), rect.y + rect.height - 0.001)
        }
        guard let pixel = mapping.framePixel(x: x, y: y) else { return nil }
        return ControlCommand.scaled(x: pixel.x, y: pixel.y, width: size.width, height: size.height)
    }

    private func sendPointer(_ position: (x: UInt16, y: UInt16), wheel: Int8 = 0) {
        lastPointer = position
        tablet?.pointerMove(x: position.x, y: position.y, buttons: buttons, wheel: wheel)
    }

    private func pressButton(_ button: PointerButton, _ event: NSEvent) {
        guard let position = tabletPosition(for: event, clamped: false) else { return }
        buttons |= button.mask
        sendPointer(position)
    }

    private func releaseButton(_ button: PointerButton, _ event: NSEvent) {
        buttons &= ~button.mask
        guard let position = tabletPosition(for: event, clamped: true) ?? lastPointer else { return }
        sendPointer(position)
    }

    private func dragPointer(_ event: NSEvent) {
        guard let position = tabletPosition(for: event, clamped: true) else { return }
        sendPointer(position)
    }

    override func mouseDown(with event: NSEvent) { pressButton(.left, event) }
    override func mouseUp(with event: NSEvent) { releaseButton(.left, event) }
    override func mouseDragged(with event: NSEvent) { dragPointer(event) }
    override func rightMouseDown(with event: NSEvent) { pressButton(.right, event) }
    override func rightMouseUp(with event: NSEvent) { releaseButton(.right, event) }
    override func rightMouseDragged(with event: NSEvent) { dragPointer(event) }

    override func mouseMoved(with event: NSEvent) {
        guard let position = tabletPosition(for: event, clamped: false) else { return }
        sendPointer(position)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let pointer = lastPointer else { return }
        // The guest's units per detent, read on every event: 120 once it has set
        // its resolution multiplier (Enhanced Wheel Support), otherwise 1.
        let wheelUnits = tablet?.wheelUnitsPerDetent ?? 1
        let panUnits = tablet?.panUnitsPerDetent ?? 1
        // The deltas are used as delivered, so the user's natural-scrolling setting
        // applies. Momentum events are dropped by the accumulator in detent mode.
        // A new trackpad gesture starts with .began, or .mayBegin when the fingers
        // touch down before any movement. The accumulator locks its axis from there.
        let units = scrollAccumulator.add(
            deltaX: Double(event.scrollingDeltaX),
            deltaY: Double(event.scrollingDeltaY),
            isPrecise: event.hasPreciseScrollingDeltas,
            isMomentum: !event.momentumPhase.isEmpty,
            horizontalUnitsPerDetent: panUnits,
            verticalUnitsPerDetent: wheelUnits,
            gestureBegan: event.phase.contains(.began) || event.phase.contains(.mayBegin)
        )
        if Self.traceScroll {
            let line = String(format: "[scroll] t=%.3f phase=%lu momentum=%lu precise=%d dx=%.2f dy=%.2f -> v=%d h=%d (units %d/%d)",
                              event.timestamp, event.phase.rawValue, event.momentumPhase.rawValue,
                              event.hasPreciseScrollingDeltas ? 1 : 0,
                              Double(event.scrollingDeltaX), Double(event.scrollingDeltaY),
                              units.vertical, units.horizontal, wheelUnits, panUnits)
            print(line + " rail=\(scrollAccumulator.rail)")
        }
        if wheelUnits == 1 && panUnits == 1 {
            // A classic wheel: whole detents, one step report and one neutral
            // report each.
            var vertical = units.vertical
            var horizontal = units.horizontal
            while vertical != 0 || horizontal != 0 {
                let wheel = Int8(vertical.signum())
                let pan = Int8(horizontal.signum())
                tablet?.scrollDetent(x: pointer.x, y: pointer.y, buttons: buttons, wheel: wheel, pan: pan)
                vertical -= Int(wheel)
                horizontal -= Int(pan)
            }
        } else {
            tablet?.scroll(
                x: pointer.x, y: pointer.y, buttons: buttons,
                wheelUnits: units.vertical, panUnits: units.horizontal
            )
        }
    }

    // MARK: - Keyboard

    /// Cmd+Q and Cmd+W stay with the host: the menu quits and closes.
    private func isHostShortcut(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command) else { return false }
        return event.keyCode == 0x0C || event.keyCode == 0x0D
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Command combinations reach the guest as Windows-key combinations, so
        // AppKit's menus do not see them, except the two host shortcuts.
        if isHostShortcut(event) { return false }
        guard MacKeyCodeMap.usage(forKeyCode: event.keyCode) != nil else { return false }
        keyDown(with: event)
        return true
    }

    /// Set by `VMM_TRACE_SCROLL=1`: one `[scroll]` line per scroll event the view gets.
    private static let traceScroll = ProcessInfo.processInfo.environment["VMM_TRACE_SCROLL"] == "1"

    /// Set by `VMM_TRACE_KEYS=1`: one `[keys]` line per key event the view gets.
    private static let traceKeys = ProcessInfo.processInfo.environment["VMM_TRACE_KEYS"] == "1"

    /// Logs an event with its key code, modifier flags and the HID usages sent
    /// for it (`none` when the event was dropped).
    private func traceKey(_ kind: String, _ event: NSEvent, usages: [UInt8]) {
        guard Self.traceKeys else { return }
        let sent = usages.isEmpty ? "none" : usages.map { String(format: "0x%02X", $0) }.joined(separator: ",")
        print("[keys] \(kind) keyCode=0x\(String(event.keyCode, radix: 16, uppercase: true))"
              + " modifierFlags=0x\(String(event.modifierFlags.rawValue, radix: 16))"
              + " usage=\(sent)")
    }

    override func keyDown(with event: NSEvent) {
        // Unmapped keys are dropped and never call super, so AppKit does not beep.
        guard !event.isARepeat, !isHostShortcut(event),
              let usage = MacKeyCodeMap.usage(forKeyCode: event.keyCode) else {
            traceKey("keyDown", event, usages: [])
            return
        }
        traceKey("keyDown", event, usages: [usage])
        pressedKeys.insert(usage)
        keyboard?.keyDown(usage: usage)
    }

    override func keyUp(with event: NSEvent) {
        guard let usage = MacKeyCodeMap.usage(forKeyCode: event.keyCode) else {
            traceKey("keyUp", event, usages: [])
            return
        }
        let wasHeld = pressedKeys.remove(usage) != nil
        switch LanguageKeyPolicy.keyUpAction(keyCode: event.keyCode, wasHeld: wasHeld) {
        case .release:
            traceKey("keyUp", event, usages: [usage])
            keyboard?.keyUp(usage: usage)
        case .tap:
            // macOS swallowed the keyDown (input-source switch): send the tap here.
            traceKey("keyUp tap", event, usages: [usage])
            keyboard?.keyDown(usage: usage)
            keyboard?.keyUp(usage: usage)
        case .none:
            traceKey("keyUp", event, usages: [])
        }
    }

    override func flagsChanged(with event: NSEvent) {
        let wanted = Set(MacKeyCodeMap.modifierUsages(forFlags: event.modifierFlags.rawValue))
        traceKey("flagsChanged", event, usages: heldModifiers.symmetricDifference(wanted).sorted())
        // AppKit does not deliver the key-up of a key pressed with Command, so
        // when Command is let go, the keys still held are released here.
        if heldModifiers.contains(0xE3), !wanted.contains(0xE3) {
            releasePressedKeys()
        }
        for usage in heldModifiers.subtracting(wanted).sorted() {
            keyboard?.keyUp(usage: usage)
        }
        for usage in wanted.subtracting(heldModifiers).sorted() {
            keyboard?.keyDown(usage: usage)
        }
        heldModifiers = wanted
    }

    private func releasePressedKeys() {
        for usage in pressedKeys.sorted() {
            keyboard?.keyUp(usage: usage)
        }
        pressedKeys.removeAll()
    }

    /// Releases every key and button the guest holds. Called when the window
    /// loses focus, so that no key stays down in the guest.
    func releaseAllInput() {
        keyboard?.releaseAll()
        pressedKeys.removeAll()
        heldModifiers.removeAll()
        scrollAccumulator.reset()
        if buttons != 0 {
            buttons = 0
            if let pointer = lastPointer {
                tablet?.pointerMove(x: pointer.x, y: pointer.y, buttons: 0, wheel: 0)
            }
        }
    }
}

/// Callbacks bridging the display window's USB titlebar menu to the VM's xHCI controller.
public struct USBMenuHandler: Sendable {
    public var listHostDevices: @Sendable () -> [USBPassthroughDeviceInfo]
    public var attachedLocationIDs: @Sendable () -> Set<UInt32>
    public var toggleDevice: @Sendable (_ info: USBPassthroughDeviceInfo) -> Result<Bool, Error>

    public init(
        listHostDevices: @escaping @Sendable () -> [USBPassthroughDeviceInfo],
        attachedLocationIDs: @escaping @Sendable () -> Set<UInt32>,
        toggleDevice: @escaping @Sendable (_ info: USBPassthroughDeviceInfo) -> Result<Bool, Error>
    ) {
        self.listHostDevices = listHostDevices
        self.attachedLocationIDs = attachedLocationIDs
        self.toggleDevice = toggleDevice
    }
}

/// Titlebar accessory button that lets the user attach/detach host USB devices to the VM.
@MainActor
private final class USBTitlebarAccessoryController: NSTitlebarAccessoryViewController, NSMenuDelegate {
    private let handler: USBMenuHandler
    private let button = NSButton(title: "USB", target: nil, action: nil)
    private let usbMenu = NSMenu()
    private var devicesByTag: [Int: USBPassthroughDeviceInfo] = [:]

    init(handler: USBMenuHandler) {
        self.handler = handler
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .right
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 24))
        button.bezelStyle = .accessoryBarAction
        button.image = NSImage(systemSymbolName: "cable.connector", accessibilityDescription: "USB Devices")
        button.imagePosition = .imageLeading
        button.font = .systemFont(ofSize: 11)
        button.target = self
        button.action = #selector(openMenu(_:))
        button.frame = NSRect(x: 4, y: 2, width: 56, height: 20)
        container.addSubview(button)
        usbMenu.delegate = self
        view = container
    }

    @objc private func openMenu(_ sender: NSButton) {
        rebuildMenu()
        usbMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 2), in: sender)
    }

    private func rebuildMenu() {
        usbMenu.removeAllItems()
        devicesByTag.removeAll()
        let hostDevices = handler.listHostDevices()
        let attached = handler.attachedLocationIDs()

        if hostDevices.isEmpty {
            let empty = NSMenuItem(title: "No external USB devices", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            usbMenu.addItem(empty)
            return
        }

        for (index, device) in hostDevices.enumerated() {
            let title = String(format: "%@ (%04X:%04X)", device.displayName, device.vendorID, device.productID)
            let item = NSMenuItem(title: title, action: #selector(toggleUSBDevice(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.state = attached.contains(device.locationID) ? .on : .off
            devicesByTag[index] = device
            usbMenu.addItem(item)
        }
    }

    @objc private func toggleUSBDevice(_ sender: NSMenuItem) {
        guard let device = devicesByTag[sender.tag] else { return }
        if case .failure(let error) = handler.toggleDevice(device) {
            let alert = NSAlert()
            alert.messageText = "USB Passthrough Error"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.runModal()
        }
    }
}

/// The display window: a plain titled window holding one `DisplayView`. Closing
/// it, or Cmd+Q, asks the VMM to stop through `onStop`.
@MainActor
public final class DisplayWindowController: NSObject, NSWindowDelegate {
    /// The window refers to its delegate weakly, so the controller is kept here.
    private static var current: DisplayWindowController?

    private let window: NSWindow
    private let view: DisplayView
    private let onStop: () -> Void

    public static func windowTitle(width: Int, height: Int) -> String {
        "Secant Engine — \(width)×\(height)"
    }

    private init(window: NSWindow, view: DisplayView, onStop: @escaping () -> Void) {
        self.window = window
        self.view = view
        self.onStop = onStop
        super.init()
    }

    /// Opens the window. The guest frame size sets the initial content size,
    /// scaled down when it is more than 90% of the screen, and 1024 by 768 is
    /// used until the first frame arrives.
    @discardableResult
    /// `title` names the window instead of "Secant Engine", and `installsMenu: false` leaves
    /// the application's menu bar alone (the app has its own).
    /// `skipsTimerTick` and `flushRelay` come from a `DisplayFrameGate`: they let a scanout
    /// source be captured on guest flushes instead of on every timer tick. `cursorOverlay`
    /// (also from the gate) draws the guest's hardware cursor over a scanout frame.
    /// `onDisplaySizeRequest` is called with the window's size in points once the window has
    /// settled on a new size (see `DisplayView.onDisplaySizeRequest`); nil leaves the size alone.
    public static func open(captureSource: @escaping @Sendable (BGRXFrame) -> ClosedRange<Int>?,
                            keyboard: USBKeyboard?, tablet: USBTablet?,
                            title: String? = nil, installsMenu: Bool = true,
                            skipsTimerTick: (@Sendable () -> Bool)? = nil,
                            flushRelay: CaptureRequestRelay? = nil,
                            cursorOverlay: CursorOverlaySource? = nil,
                            scanoutTexture: (@Sendable () -> GPUScanoutTextureSlot.Snapshot?)? = nil,
                            onDisplaySizeRequest: ((_ width: Int, _ height: Int) -> Void)? = nil,
                            retinaScaling: Bool = true,
                            onFileDrop: (([URL]) -> Void)? = nil,
                            usbMenuHandler: USBMenuHandler? = nil,
                            onStop: @escaping () -> Void) -> DisplayWindowController {
        let probe = BGRXFrame()
        _ = captureSource(probe)
        let width = probe.width > 0 ? probe.width : ControlCommand.defaultFrameWidth
        let height = probe.height > 0 ? probe.height : ControlCommand.defaultFrameHeight
        let screen = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
        let fit = min(1, screen.width * 0.9 / CGFloat(width), screen.height * 0.9 / CGFloat(height))
        let contentSize = NSSize(width: (CGFloat(width) * fit).rounded(.down),
                                 height: (CGFloat(height) * fit).rounded(.down))

        print("[ui] window content \(Int(contentSize.width))x\(Int(contentSize.height)) pt"
              + " for a guest frame of \(width)x\(height) (screen \(Int(screen.width))x\(Int(screen.height)))")
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: contentSize),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // The window keeps the size it was given: no state restoration from an
        // earlier run and no frame autosave, and it never shrinks below 320 by 240.
        window.isRestorable = false
        window.setFrameAutosaveName("")
        window.contentMinSize = NSSize(width: 320, height: 240)
        UserDefaults.standard.set(false, forKey: "NSQuitAlwaysKeepsWindows")
        window.acceptsMouseMovedEvents = true
        let view = DisplayView(frame: NSRect(origin: .zero, size: contentSize),
                               keyboard: keyboard, tablet: tablet)
        view.captureSource = captureSource
        view.skipsTimerTick = skipsTimerTick
        view.flushRelay = flushRelay
        view.cursorOverlay = cursorOverlay
        view.scanoutTexture = scanoutTexture
        view.onDisplaySizeRequest = onDisplaySizeRequest
        view.retinaScalingEnabled = retinaScaling
        view.onFileDrop = onFileDrop
        view.titlePrefix = title
        window.title = view.frameWindowTitle(width: width, height: height)

        let controller = DisplayWindowController(window: window, view: view, onStop: onStop)
        current = controller
        window.delegate = controller
        window.contentView = view
        if let usbMenuHandler {
            window.addTitlebarAccessoryViewController(USBTitlebarAccessoryController(handler: usbMenuHandler))
        }
        if installsMenu {
            installMenu(target: controller)
        }
        window.makeFirstResponder(view)
        window.makeKeyAndOrderFront(nil)
        // Set the size again once the window is on screen, then centre it, so
        // that no later layout pass can keep a size from before it was shown.
        window.setContentSize(contentSize)
        window.center()
        view.start()
        view.enableSizeRequests()
        print("[ui] window frame after open \(window.frame)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            MainActor.assumeIsolated {
                print("[ui] window frame 1 s after open \(window.frame)")
            }
        }
        return controller
    }

    /// A minimal menu: Quit (Cmd+Q) asks the VMM to stop, and Close (Cmd+W)
    /// closes the window, which does the same.
    private static func installMenu(target: DisplayWindowController) {
        let mainMenu = NSMenu()

        let applicationItem = NSMenuItem()
        let applicationMenu = NSMenu(title: "Secant Engine")
        let quit = NSMenuItem(title: "Quit Secant Engine",
                              action: #selector(quitRequested(_:)), keyEquivalent: "q")
        quit.target = target
        applicationMenu.addItem(quit)
        applicationItem.submenu = applicationMenu
        mainMenu.addItem(applicationItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(title: "Close Window",
                                      action: #selector(NSWindow.performClose(_:)),
                                      keyEquivalent: "w"))
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApplication.shared.mainMenu = mainMenu
    }

    @objc private func quitRequested(_ sender: Any?) {
        window.performClose(nil)
    }

    /// Brings the window to the front and makes it key.
    public func bringToFront() {
        NSApplication.shared.activate()
        window.makeKeyAndOrderFront(nil)
    }

    /// Closes the window from the VMM's side. Input is released and the frame pump
    /// stops first. `onStop` is not called: the caller is the one that stops.
    public func close() {
        view.releaseAllInput()
        view.stop()
        window.delegate = nil
        window.close()
        if Self.current === self { Self.current = nil }
    }

    public func windowWillClose(_ notification: Notification) {
        view.stop()
        onStop()
    }

    public func windowDidResignKey(_ notification: Notification) {
        view.releaseAllInput()
    }
}

/// Gives the display window its frames, and only while guest RAM is mapped.
///
/// The window's capture queue reads while the VMM tears down on the orchestrator
/// thread. `close()` waits for a capture in progress, and every later capture
/// returns nil, so no read follows the unmapping of guest RAM.
public final class DisplayFrameGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isClosed = false
    private let ramFB: RamFB?
    private let gpu: VirtioGPU?
    private let bootFramebuffer: BootFramebuffer?
    private let isPaused: @Sendable () -> Bool
    private let sourceLog = FrameSourceLog()

    /// `isPaused` is true while a warm reset puts the frame buffer back.
    /// The virtio-gpu scanout is shown first once the guest has transferred pixels
    /// to it, then the boot framebuffer when one is configured, then ramfb.
    public init(ramFB: RamFB?, gpu: VirtioGPU? = nil, bootFramebuffer: BootFramebuffer? = nil,
         isPaused: @escaping @Sendable () -> Bool) {
        self.ramFB = ramFB
        self.gpu = gpu
        self.bootFramebuffer = bootFramebuffer
        self.isPaused = isPaused
        let relay = CaptureRequestRelay()
        self.flushRelay = relay
        let cursorRelay = CaptureRequestRelay()
        self.cursorRelay = cursorRelay
        // Set before the guest runs: the gate is created before the machine starts.
        gpu?.onScanoutFlush = { relay.fire() }
        gpu?.onCursorChange = { cursorRelay.fire() }
    }

    /// Fires on every guest flush of the scanout. The window's pump binds to it while it runs.
    public let flushRelay: CaptureRequestRelay
    /// Fires on every change of the guest's hardware cursor. The window's overlay binds to it while it runs.
    private let cursorRelay: CaptureRequestRelay

    /// What the window needs to draw the guest's hardware cursor, or nil without a virtio-gpu.
    public var cursorOverlay: CursorOverlaySource? {
        guard let gpu else { return nil }
        return CursorOverlaySource(
            relay: cursorRelay,
            snapshot: { gpu.cursorSnapshot() },
            isScanoutSource: { [weak self] in self?.isScanoutSource ?? false })
    }

    /// Whether the frame comes from the virtio-gpu scanout right now. Its pixels change only
    /// when the guest flushes, so the window captures it on flushes rather than on every tick.
    public var isScanoutSource: Bool {
        if case .virtioScanout = currentSourceLocked() { return true }
        return false
    }

    /// `currentSource()` under the gate's lock, for callers outside `capture`.
    private func currentSourceLocked() -> FrameSource {
        lock.lock()
        defer { lock.unlock() }
        return currentSource()
    }

    /// Copies the frame on screen into `frame` and returns the changed rows, or nil
    /// when no row changed or no frame is available.
    public func capture(into frame: BGRXFrame) -> ClosedRange<Int>? {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed, !isPaused() else { return nil }
        let source = currentSource()
        if let line = sourceLog.record(source) {
            print(line)
        }
        switch source {
        case .virtioScanout:
            return gpu?.captureScanout(into: frame)
        case .bootFramebuffer:
            return bootFramebuffer?.captureFrame(into: frame)
        case .ramFB:
            return ramFB?.captureFrame(into: frame)
        case .none:
            return nil
        }
    }

    /// The guest's scanout texture, when the scanout is the source and it has one.
    ///
    /// The snapshot is cheap, so the display asks for it on every tick. Nil when the gate
    /// is closed, while the machine is paused, when the frame comes from somewhere else,
    /// or when the scanout has no texture to share.
    public func scanoutTexture() -> GPUScanoutTextureSlot.Snapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed, !isPaused() else { return nil }
        guard case .virtioScanout = currentSource() else { return nil }
        guard let gpu else { return nil }
        let snapshot = gpu.scanoutTextureSlot.snapshot()
        guard snapshot.texture != nil else { return nil }
        return snapshot
    }

    /// The source the frame is taken from: the scanout once it has content, then
    /// the configured boot framebuffer, then a configured ramfb.
    private func currentSource() -> FrameSource {
        if let gpu, gpu.hasScanoutContent, gpu.hasScanout { return .virtioScanout }
        if let bootFramebuffer, bootFramebuffer.config != nil { return .bootFramebuffer }
        if let ramFB, ramFB.config != nil { return .ramFB }
        return .none
    }

    public func close() {
        lock.lock()
        isClosed = true
        lock.unlock()
    }
}
