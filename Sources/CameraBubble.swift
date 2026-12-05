import Cocoa
import AVFoundation

/// The camera picked in the Record toolbar, remembered between recordings. Off by default.
/// The camera only runs while a recording is going or while the user is placing the bubble,
/// never for a plain screenshot.
enum RecordingCamera {
    private static let key = "recordCamera"

    static var cameras: [AVCaptureDevice] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera]
        if #available(macOS 14.0, *) { types += [.external, .continuityCamera] }
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified).devices
    }

    static var savedID: String? {
        get { UserDefaults.standard.string(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// The saved camera when it is connected. Access is checked when it starts.
    static var saved: AVCaptureDevice? {
        guard let id = savedID else { return nil }
        return cameras.first { $0.uniqueID == id }
    }

    static var denied: Bool {
        [.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .video))
    }

    static func popup(target: AnyObject, action: Selector) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.target = target
        popup.action = action
        popup.toolTip = "Show your camera in a bubble you can drag (it is recorded with the screen)"
        fill(popup)
        popup.widthAnchor.constraint(lessThanOrEqualToConstant: 170).isActive = true
        return popup
    }

    static func fill(_ popup: NSPopUpButton) {
        let menu = popup.menu!
        menu.removeAllItems()
        let off = NSMenuItem(title: "No camera", action: nil, keyEquivalent: "")
        off.image = RecordingAudio.symbol("video.slash")
        menu.addItem(off)
        if denied {
            let allow = NSMenuItem(title: "Allow Camera Access…", action: nil, keyEquivalent: "")
            allow.representedObject = "settings"
            menu.addItem(allow)
        } else {
            for device in cameras {
                let item = NSMenuItem(title: device.localizedName, action: nil, keyEquivalent: "")
                item.image = RecordingAudio.symbol("video.fill")
                item.representedObject = device.uniqueID
                menu.addItem(item)
            }
        }
        let current = denied ? nil : saved?.uniqueID
        popup.selectItem(at: max(0, menu.items.firstIndex { current != nil && ($0.representedObject as? String) == current } ?? 0))
    }

    static func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
    }
}

/// A round live camera bubble. The picture is a QuickShot window that a recording lets through on
/// purpose, so what you see is exactly what lands in the video. Its hover controls (close, resize)
/// sit in a second window that recordings leave out, so they never show in the video.
final class CameraBubble: NSObject {
    static let shared = CameraBubble()
    /// Posted when the user closes the bubble with its × (the camera choice is then off).
    static let closedNotification = Notification.Name("QuickShotCameraBubbleClosed")

    private static let xKey = "cameraBubbleX", yKey = "cameraBubbleY", sizeKey = "cameraBubbleSize"
    static let minSize: CGFloat = 80, maxSize: CGFloat = 480, defaultSize: CGFloat = 180, margin: CGFloat = 24
    /// How far the controls window reaches past the circle, so the knob and × fit on its edge.
    static let controlsPad: CGFloat = 16

    private var panel: NSPanel?
    private var view: CameraBubbleView?
    private var controls: NSPanel?
    private var controlsView: CameraBubbleControlsView?
    private var session: AVCaptureSession?
    private var device: AVCaptureDevice?
    private let queue = DispatchQueue(label: "quickshot.camera")
    /// Global rect the bubble must stay inside (the selection or the recorded region).
    private var area: NSRect = .zero
    private var generation = 0
    private var ready = false
    private var waiters: [(Bool) -> Void] = []

    var isShowing: Bool { panel?.isVisible == true }
    /// Only valid while showing. The recording lets this window through its filter.
    var windowID: CGWindowID? { panel.map { CGWindowID($0.windowNumber) } }
    /// True once the camera delivers a picture (false when access is off or it failed).
    var isLive: Bool { ready && session != nil }

    /// Whether a global point is over the bubble or its controls, so the selection overlay leaves
    /// the pointer to the bubble there.
    func owns(_ global: NSPoint) -> Bool {
        guard isShowing, let c = controls else { return false }
        return c.frame.contains(global) && controlsView?.hitPart(c.convertPoint(fromScreen: global)) != nil
    }

    func refreshCursor() { controlsView?.refreshCursor() }

    /// Shows the bubble inside `area` and starts the camera. `completion(true)` once the picture is live,
    /// `false` when access is off or the camera failed; it is called on the main thread.
    func show(device: AVCaptureDevice, in area: NSRect, completion: ((Bool) -> Void)? = nil) {
        self.area = area
        if panel == nil { buildPanels() }
        place()
        panel?.orderFrontRegardless()
        controls?.orderFrontRegardless()
        if self.device?.uniqueID == device.uniqueID, session != nil {
            if let completion { ready ? completion(true) : waiters.append(completion) }
            return
        }
        stopCamera()
        self.device = device
        if let completion { waiters.append(completion) }
        generation += 1
        let gen = generation
        view?.state = .starting
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            startCamera(device, gen: gen)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    guard gen == self.generation else { return }
                    if granted { self.startCamera(device, gen: gen) } else { self.showDenied() }
                }
            }
        default:
            showDenied()
        }
    }

    /// Moves the bubble with the selection while the user is still adjusting it.
    func follow(_ area: NSRect) {
        guard isShowing, area.width >= 5, area.height >= 5 else { return }
        self.area = area
        place()
    }

    /// Turns the camera off (the light goes out) and hides the bubble.
    func hide() {
        generation += 1
        stopCamera()
        controlsView?.hovered = nil
        panel?.orderOut(nil)
        controls?.orderOut(nil)
    }

    /// The × on the bubble: off now and for later recordings, until a camera is picked again.
    fileprivate func closeByUser() {
        hide()
        RecordingCamera.savedID = nil
        NSCursor.arrow.set()
        NotificationCenter.default.post(name: Self.closedNotification, object: nil)
    }

    private func showDenied() {
        view?.state = .denied
        resolve(false)
    }

    private func resolve(_ ok: Bool) {
        let w = waiters
        waiters.removeAll()
        w.forEach { $0(ok) }
    }

    private func startCamera(_ device: AVCaptureDevice, gen: Int) {
        let session = AVCaptureSession()
        do {
            let input = try AVCaptureDeviceInput(device: device)
            session.beginConfiguration()
            if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
            guard session.canAddInput(input) else { throw ControlError("The camera is busy") }
            session.addInput(input)
            session.commitConfiguration()
        } catch {
            view?.state = .failed
            resolve(false)
            return
        }
        self.session = session
        view?.attach(session)
        queue.async {
            session.startRunning()
            let ok = session.isRunning
            // The first frames land a moment after the session reports running.
            DispatchQueue.main.asyncAfter(deadline: .now() + (ok ? 0.35 : 0)) {
                guard gen == self.generation else { return }
                self.ready = ok
                self.view?.state = ok ? .live : .failed
                self.resolve(ok)
            }
        }
    }

    private func stopCamera() {
        ready = false
        resolve(false)
        view?.detach()
        if let session {
            self.session = nil
            queue.async {
                session.stopRunning()
                for input in session.inputs { session.removeInput(input) }
            }
        }
        device = nil
    }

    // MARK: Placement

    private var size: CGFloat {
        let saved = CGFloat(UserDefaults.standard.double(forKey: Self.sizeKey))
        return limited(saved > 0 ? saved : Self.defaultSize)
    }

    private func limited(_ d: CGFloat) -> CGFloat {
        max(Self.minSize, min(d, Self.maxSize, max(Self.minSize, min(area.width, area.height) - 8)))
    }

    /// Remembered as the center's fraction of the area, so it lands in the same spot on any region.
    private func place() {
        let d = size
        var center: NSPoint
        if UserDefaults.standard.object(forKey: Self.xKey) != nil {
            center = NSPoint(x: area.minX + area.width * CGFloat(UserDefaults.standard.double(forKey: Self.xKey)),
                             y: area.minY + area.height * CGFloat(UserDefaults.standard.double(forKey: Self.yKey)))
        } else {
            let m = min(Self.margin, max(0, (min(area.width, area.height) - d) / 2))
            center = NSPoint(x: area.minX + m + d / 2, y: area.minY + m + d / 2)
        }
        setFrame(clamped(NSRect(x: center.x - d / 2, y: center.y - d / 2, width: d, height: d)))
    }

    var frame: NSRect { panel?.frame ?? .zero }

    private func setFrame(_ r: NSRect) {
        panel?.setFrame(r, display: true)
        view?.updateShape()
        controls?.setFrame(r.insetBy(dx: -Self.controlsPad, dy: -Self.controlsPad), display: true)
        controlsView?.needsDisplay = true
    }

    private func clamped(_ r: NSRect) -> NSRect {
        var r = r
        r.origin.x = max(area.minX, min(r.minX, area.maxX - r.width))
        r.origin.y = max(area.minY, min(r.minY, area.maxY - r.height))
        return r
    }

    fileprivate func moved(to r: NSRect) { setFrame(clamped(r)) }

    /// Keeps the center where it is.
    fileprivate func resized(to diameter: CGFloat) {
        let old = frame
        let d = limited(diameter)
        guard d != old.width else { return }
        setFrame(clamped(NSRect(x: old.midX - d / 2, y: old.midY - d / 2, width: d, height: d)))
        UserDefaults.standard.set(Double(d), forKey: Self.sizeKey)
        remember()
    }

    fileprivate func remember() {
        guard area.width > 0, area.height > 0 else { return }
        let f = frame
        UserDefaults.standard.set(Double((f.midX - area.minX) / area.width), forKey: Self.xKey)
        UserDefaults.standard.set(Double((f.midY - area.minY) / area.height), forKey: Self.yKey)
    }

    private func makePanel(level: Int) -> NSPanel {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Self.defaultSize, height: Self.defaultSize),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        // Above the selection overlay and the recording border.
        p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + level)
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.animationBehavior = .none
        return p
    }

    private func buildPanels() {
        let p = makePanel(level: 1)
        p.ignoresMouseEvents = true
        let v = CameraBubbleView(frame: p.contentLayoutRect)
        v.autoresizingMask = [.width, .height]
        p.contentView = v
        panel = p
        view = v

        let c = makePanel(level: 2)
        c.acceptsMouseMovedEvents = true
        let cv = CameraBubbleControlsView(frame: c.contentLayoutRect)
        cv.bubble = self
        cv.autoresizingMask = [.width, .height]
        c.contentView = cv
        controls = c
        controlsView = cv
    }

    fileprivate var isDenied: Bool { view?.state == .denied }
}

/// The picture: camera preview clipped to a circle, or a short message when there is none.
final class CameraBubbleView: NSView {
    enum State { case starting, live, denied, failed }

    var state: State = .starting { didSet { updateState() } }
    private let preview = AVCaptureVideoPreviewLayer()
    private let label = NSTextField(wrappingLabelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1).cgColor
        layer?.masksToBounds = true
        layer?.borderColor = NSColor(white: 1, alpha: 0.85).cgColor
        layer?.borderWidth = 2
        preview.videoGravity = .resizeAspectFill
        layer?.addSublayer(preview)
        label.alignment = .center
        label.textColor = .white
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.isSelectable = false
        addSubview(label)
        updateShape()
        updateState()
    }

    required init?(coder: NSCoder) { fatalError() }

    func attach(_ session: AVCaptureSession) {
        preview.session = session
        // A selfie view, the way every video call shows you.
        if let c = preview.connection, c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = true
        }
    }

    func detach() { preview.session = nil }

    func updateShape() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.cornerRadius = bounds.width / 2
        preview.frame = bounds
        CATransaction.commit()
        let inset = bounds.width * 0.16
        let h = min(bounds.height - inset * 2, 64)
        label.frame = NSRect(x: inset, y: (bounds.height - h) / 2, width: bounds.width - inset * 2, height: h)
    }

    override func layout() {
        super.layout()
        updateShape()
    }

    private func updateState() {
        preview.isHidden = state != .live
        switch state {
        case .starting, .live: label.stringValue = ""
        case .denied: label.stringValue = "Camera access is off. Click to allow."
        case .failed: label.stringValue = "Camera unavailable"
        }
        label.isHidden = label.stringValue.isEmpty
    }
}

/// Hover controls over the bubble, in their own window so recordings leave them out: a ring and a
/// close button and resize knob on the edge. Drag the middle to move, the knob or the edge to resize.
final class CameraBubbleControlsView: NSView {
    enum Part { case body, edge, knob, close }

    weak var bubble: CameraBubble?
    var hovered: Part? { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var dragging: Part?
    private var dragStart: NSPoint = .zero
    private var frameStart: NSRect = .zero
    private var moved = false

    private static let knobRadius: CGFloat = 11, closeRadius: CGFloat = 12

    override var isFlipped: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var circle: NSRect { bounds.insetBy(dx: CameraBubble.controlsPad, dy: CameraBubble.controlsPad) }
    private var radius: CGFloat { circle.width / 2 }
    private var center: NSPoint { NSPoint(x: circle.midX, y: circle.midY) }
    /// On the edge at 45 degrees: × top right, knob bottom right.
    private var closeCenter: NSPoint { NSPoint(x: center.x + radius * 0.7071, y: center.y + radius * 0.7071) }
    private var knobCenter: NSPoint { NSPoint(x: center.x + radius * 0.7071, y: center.y - radius * 0.7071) }

    func hitPart(_ p: NSPoint) -> Part? {
        if hypot(p.x - closeCenter.x, p.y - closeCenter.y) <= Self.closeRadius + 3 { return .close }
        if hypot(p.x - knobCenter.x, p.y - knobCenter.y) <= Self.knobRadius + 3 { return .knob }
        let d = hypot(p.x - center.x, p.y - center.y)
        if d > radius + 4 { return nil }
        return d > radius - max(10, radius * 0.14) ? .edge : .body
    }

    override func draw(_ dirtyRect: NSRect) {
        // Nearly invisible fill over the circle: fully clear pixels would let clicks fall through.
        NSColor(white: 0, alpha: 0.02).setFill()
        NSBezierPath(ovalIn: circle.insetBy(dx: -4, dy: -4)).fill()
        guard hovered != nil || dragging != nil else { return }

        let ring = NSBezierPath(ovalIn: circle.insetBy(dx: 1, dy: 1))
        ring.lineWidth = (hovered == .edge || dragging == .edge) ? 4 : 2.5
        NSColor.white.setStroke()
        ring.stroke()

        func disc(_ c: NSPoint, _ r: CGFloat, symbol: String, highlighted: Bool) {
            let rect = NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 3
            shadow.shadowColor = NSColor(white: 0, alpha: 0.5)
            shadow.set()
            NSColor(white: highlighted ? 0.28 : 0.15, alpha: 0.95).setFill()
            NSBezierPath(ovalIn: rect).fill()
            NSGraphicsContext.restoreGraphicsState()
            NSColor(white: 1, alpha: 0.9).setStroke()
            let border = NSBezierPath(ovalIn: rect.insetBy(dx: 0.75, dy: 0.75))
            border.lineWidth = 1.5
            border.stroke()
            if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: r * 0.8, weight: .bold)
                    .applying(.init(paletteColors: [.white])))
            {
                let s = img.size
                img.draw(in: NSRect(x: c.x - s.width / 2, y: c.y - s.height / 2, width: s.width, height: s.height))
            }
        }
        disc(closeCenter, Self.closeRadius, symbol: "xmark", highlighted: hovered == .close)
        disc(knobCenter, Self.knobRadius, symbol: "arrow.up.left.and.arrow.down.right",
             highlighted: hovered == .knob || dragging == .knob)
    }

    // MARK: Pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect, .cursorUpdate],
                                       owner: self, userInfo: nil))
    }

    private func cursor(for part: Part?) -> NSCursor {
        switch part {
        case .body: return dragging == .body ? .closedHand : .openHand
        case .close: return .pointingHand
        case .knob, .edge:
            if #available(macOS 15.0, *) { return .frameResize(position: .bottomRight, directions: .all) }
            return .crosshair
        case nil: return .arrow
        }
    }

    /// Called by the selection overlay too, which otherwise keeps setting its crosshair.
    func refreshCursor() {
        guard let window else { return }
        let p = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let part = dragging ?? hitPart(p)
        hovered = part.map { $0 == .edge ? .edge : $0 } ?? (dragging != nil ? hovered : nil)
        if part != nil { cursor(for: part).set() }
    }

    override func mouseMoved(with event: NSEvent) { refreshCursor() }
    override func mouseEntered(with event: NSEvent) { refreshCursor() }
    override func cursorUpdate(with event: NSEvent) { refreshCursor() }
    override func mouseExited(with event: NSEvent) {
        guard dragging == nil else { return }
        hovered = nil
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard let part = hitPart(p) else { return }
        dragging = part
        dragStart = NSEvent.mouseLocation
        frameStart = bubble?.frame ?? .zero
        moved = false
        cursor(for: part).set()
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let part = dragging, part != .close else { return }
        let p = NSEvent.mouseLocation
        if hypot(p.x - dragStart.x, p.y - dragStart.y) > 2 { moved = true }
        switch part {
        case .knob, .edge:
            // The edge follows the pointer: the diameter grows by twice its change in distance from the center.
            let c = NSPoint(x: frameStart.midX, y: frameStart.midY)
            let grabbed = hypot(dragStart.x - c.x, dragStart.y - c.y)
            let now = hypot(p.x - c.x, p.y - c.y)
            bubble?.resized(to: frameStart.width + (now - grabbed) * 2)
        default:
            bubble?.moved(to: frameStart.offsetBy(dx: p.x - dragStart.x, dy: p.y - dragStart.y))
        }
        cursor(for: part).set()
    }

    override func mouseUp(with event: NSEvent) {
        let part = dragging
        dragging = nil
        let p = convert(event.locationInWindow, from: nil)
        if part == .close, hitPart(p) == .close {
            bubble?.closeByUser()
            return
        }
        if moved {
            bubble?.remember()
        } else if part == .body, bubble?.isDenied == true {
            RecordingCamera.openSettings()
        }
        refreshCursor()
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        guard let bubble else { return }
        let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 8
        bubble.resized(to: bubble.frame.width + dy)
    }

    override func magnify(with event: NSEvent) {
        guard let bubble else { return }
        bubble.resized(to: bubble.frame.width * (1 + event.magnification))
    }
}
