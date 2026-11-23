import AppKit
import Foundation
import VMMCore

/// One guest frame as the display window draws it: RGBA8, top row first.
typealias DisplayFrame = (width: Int, height: Int, pixels: [UInt8])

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
    /// Pulls the current frame. Nil means there is no frame to show yet, or the
    /// guest is in a warm reset, and the last frame stays on screen.
    var frameSource: () -> DisplayFrame? = { nil }

    private let keyboard: USBKeyboard?
    private let tablet: USBTablet?
    private var currentFrame: DisplayFrame?
    private var currentImage: CGImage?
    private var timer: Timer?
    /// Non-modifier usages the guest sees as held.
    private var pressedKeys = Set<UInt8>()
    /// Modifier usages the guest sees as held.
    private var heldModifiers = Set<UInt8>()
    /// Tablet button bits the guest sees as pressed.
    private var buttons: UInt8 = 0
    /// The last tablet position sent, for wheel reports and releases.
    private var lastPointer: (x: UInt16, y: UInt16)?
    /// Scroll distance not yet turned into wheel notches.
    private var scrollRemainder: CGFloat = 0

    init(frame: NSRect, keyboard: USBKeyboard?, tablet: USBTablet?) {
        self.keyboard = keyboard
        self.tablet = tablet
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override var acceptsFirstResponder: Bool { true }

    override var isOpaque: Bool { true }

    // MARK: - Frames

    /// Starts the 30 Hz pull of frames from the frame source.
    func start() {
        timer = Timer.scheduledTimer(timeInterval: 1.0 / 30.0, target: self,
                                     selector: #selector(tick(_:)), userInfo: nil, repeats: true)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    @objc private func tick(_ timer: Timer) {
        refreshFrame()
    }

    /// Pulls a frame and redraws only when its pixels changed.
    func refreshFrame() {
        guard let next = frameSource() else { return }
        if let current = currentFrame,
           current.width == next.width, current.height == next.height,
           current.pixels == next.pixels {
            return
        }
        let sizeChanged = currentFrame.map { $0.width != next.width || $0.height != next.height } ?? true
        currentFrame = next
        currentImage = makeImage(next)
        if sizeChanged {
            window?.title = DisplayWindowController.windowTitle(width: next.width, height: next.height)
        }
        needsDisplay = true
    }

    private func makeImage(_ frame: DisplayFrame) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(frame.pixels) as CFData) else { return nil }
        return CGImage(width: frame.width, height: frame.height,
                       bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: frame.width * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(bounds)
        guard let frame = currentFrame, let image = currentImage,
              let rect = viewportMapping(for: frame).imageRect else { return }
        // The origin is at the bottom left here, so the top offset is turned into a bottom offset.
        let target = CGRect(x: rect.x, y: bounds.height - rect.y - rect.height,
                            width: rect.width, height: rect.height)
        context.interpolationQuality = .high
        context.draw(image, in: target)
    }

    private func viewportMapping(for frame: DisplayFrame) -> ViewportMapping {
        ViewportMapping(viewWidth: Double(bounds.width), viewHeight: Double(bounds.height),
                        frameWidth: frame.width, frameHeight: frame.height)
    }

    // MARK: - Pointer

    /// The tablet position under an event. Outside the image it is nil, or,
    /// when `clamped`, the nearest pixel on the image's edge, so that a drag
    /// that leaves the image still ends on it.
    private func tabletPosition(for event: NSEvent, clamped: Bool) -> (x: UInt16, y: UInt16)? {
        guard let frame = currentFrame else { return nil }
        let mapping = viewportMapping(for: frame)
        guard let rect = mapping.imageRect else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        var x = Double(point.x)
        var y = Double(bounds.height) - Double(point.y)
        if clamped {
            x = min(max(x, rect.x), rect.x + rect.width - 0.001)
            y = min(max(y, rect.y), rect.y + rect.height - 0.001)
        }
        guard let pixel = mapping.framePixel(x: x, y: y) else { return nil }
        return ControlCommand.scaled(x: pixel.x, y: pixel.y, width: frame.width, height: frame.height)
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
        // A wheel notch is one report. Trackpad deltas come in points, so about
        // ten points count as one notch.
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 0.1 : 1
        scrollRemainder += event.scrollingDeltaY * scale
        while scrollRemainder >= 1 {
            tablet?.pointerMove(x: pointer.x, y: pointer.y, buttons: buttons, wheel: 1)
            scrollRemainder -= 1
        }
        while scrollRemainder <= -1 {
            tablet?.pointerMove(x: pointer.x, y: pointer.y, buttons: buttons, wheel: -1)
            scrollRemainder += 1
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

    override func keyDown(with event: NSEvent) {
        // Unmapped keys are dropped and never call super, so AppKit does not beep.
        guard !event.isARepeat, !isHostShortcut(event),
              let usage = MacKeyCodeMap.usage(forKeyCode: event.keyCode) else { return }
        pressedKeys.insert(usage)
        keyboard?.keyDown(usage: usage)
    }

    override func keyUp(with event: NSEvent) {
        guard let usage = MacKeyCodeMap.usage(forKeyCode: event.keyCode),
              pressedKeys.remove(usage) != nil else { return }
        keyboard?.keyUp(usage: usage)
    }

    override func flagsChanged(with event: NSEvent) {
        let wanted = Set(MacKeyCodeMap.modifierUsages(forFlags: event.modifierFlags.rawValue))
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
        scrollRemainder = 0
        if buttons != 0 {
            buttons = 0
            if let pointer = lastPointer {
                tablet?.pointerMove(x: pointer.x, y: pointer.y, buttons: 0, wheel: 0)
            }
        }
    }
}

/// The display window: a plain titled window holding one `DisplayView`. Closing
/// it, or Cmd+Q, asks the VMM to stop through `onStop`.
@MainActor
final class DisplayWindowController: NSObject, NSWindowDelegate {
    /// The window refers to its delegate weakly, so the controller is kept here.
    private static var current: DisplayWindowController?

    private let window: NSWindow
    private let view: DisplayView
    private let onStop: () -> Void

    static func windowTitle(width: Int, height: Int) -> String {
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
    static func open(frameSource: @escaping () -> DisplayFrame?,
                     keyboard: USBKeyboard?, tablet: USBTablet?,
                     onStop: @escaping () -> Void) {
        let guest = frameSource()
        let width = guest?.width ?? ControlCommand.defaultFrameWidth
        let height = guest?.height ?? ControlCommand.defaultFrameHeight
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
        window.title = windowTitle(width: width, height: height)

        let view = DisplayView(frame: NSRect(origin: .zero, size: contentSize),
                               keyboard: keyboard, tablet: tablet)
        view.frameSource = frameSource

        let controller = DisplayWindowController(window: window, view: view, onStop: onStop)
        current = controller
        window.delegate = controller
        window.contentView = view
        installMenu(target: controller)
        window.makeFirstResponder(view)
        window.makeKeyAndOrderFront(nil)
        // Set the size again once the window is on screen, then centre it, so
        // that no later layout pass can keep a size from before it was shown.
        window.setContentSize(contentSize)
        window.center()
        view.refreshFrame()
        view.start()
        print("[ui] window frame after open \(window.frame)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            MainActor.assumeIsolated {
                print("[ui] window frame 1 s after open \(window.frame)")
            }
        }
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

    func windowWillClose(_ notification: Notification) {
        view.stop()
        onStop()
    }

    func windowDidResignKey(_ notification: Notification) {
        view.releaseAllInput()
    }
}

/// Gives the display window its frames, and only while guest RAM is mapped.
///
/// The window's timer reads on the main thread while the VMM tears down on the
/// orchestrator thread. `close()` waits for a read in progress, and every later
/// read returns nil, so no read follows the unmapping of guest RAM.
final class DisplayFrameGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isClosed = false
    private let ramFB: RamFB?
    private let gpu: VirtioGPU?
    private let isPaused: @Sendable () -> Bool

    /// `isPaused` is true while a warm reset puts the frame buffer back.
    /// The virtio-gpu scanout is shown in preference to ramfb once the guest has
    /// transferred pixels to it.
    init(ramFB: RamFB?, gpu: VirtioGPU? = nil, isPaused: @escaping @Sendable () -> Bool) {
        self.ramFB = ramFB
        self.gpu = gpu
        self.isPaused = isPaused
    }

    func frame() -> DisplayFrame? {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed, !isPaused() else { return nil }
        if let gpu, gpu.hasScanoutContent, let frame = gpu.snapshotRGBA() { return frame }
        return ramFB?.snapshotRGBA()
    }

    func close() {
        lock.lock()
        isClosed = true
        lock.unlock()
    }
}

/// Runs the application event loop on the calling thread, which must be the
/// main thread. `startVMM` runs first, on this thread, and is expected to start
/// the VMM on a secondary thread: the loop does not return while the VMM runs,
/// and the VMM ends the process itself.
@MainActor
func runDisplayApplication(startVMM: () -> Void) {
    let application = NSApplication.shared
    application.setActivationPolicy(.regular)
    startVMM()
    application.activate()
    application.run()
}
