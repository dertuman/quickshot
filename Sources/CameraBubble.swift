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
///
/// The picture window spans the whole area (the selection or the recorded region) and the bubble is a
/// layer inside it, so moving it, resizing it and the spotlight animation are Core Animation work only:
/// no window is resized while a recording runs.
final class CameraBubble: NSObject {
    static let shared = CameraBubble()
    /// Posted when the user closes the bubble with its × (the camera choice is then off).
    static let closedNotification = Notification.Name("QuickShotCameraBubbleClosed")
    /// Posted when the spotlight turns on or off.
    static let spotlightNotification = Notification.Name("QuickShotCameraSpotlight")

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
    /// The small bubble, global. Kept while the spotlight is on so it grows back to the same place.
    private var bubbleRect: NSRect = .zero
    /// The bubble is grown to presenter size.
    private(set) var spotlit = false

    var isShowing: Bool { panel?.isVisible == true }
    /// Only valid while showing. The recording lets this window through its filter.
    var windowID: CGWindowID? { panel.map { CGWindowID($0.windowNumber) } }
    /// True once the camera delivers a picture (false when access is off or it failed).
    var isLive: Bool { ready && session != nil }

    /// Whether a global point is over the bubble or its controls, so the selection overlay leaves
    /// the pointer to the bubble there.
    func owns(_ global: NSPoint) -> Bool {
        guard isShowing, let c = controls, c.isVisible else { return false }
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
        if !spotlit { controls?.orderFrontRegardless() }
        SpotlightShortcut.register()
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
        SpotlightShortcut.unregister()
        controlsView?.hovered = nil
        panel?.orderOut(nil)
        controls?.orderOut(nil)
        if spotlit {
            spotlit = false
            layoutPicture(animated: false)
            NotificationCenter.default.post(name: Self.spotlightNotification, object: nil)
        }
    }

    // MARK: Spotlight

    /// Grows the bubble to presenter size (or back), animated, so a recording shows you big while you
    /// talk and then hands the frame back to the screen. Returns the new state.
    @discardableResult
    func setSpotlight(_ on: Bool, animated: Bool = true) -> Bool {
        guard isShowing, on != spotlit else { return spotlit }
        spotlit = on
        if on {
            controlsView?.hovered = nil
            controls?.orderOut(nil)
        }
        layoutPicture(animated: animated) { [weak self] in
            // The hover controls come back once the bubble is small again.
            guard let self, !self.spotlit, self.isShowing else { return }
            self.controls?.orderFrontRegardless()
        }
        NotificationCenter.default.post(name: Self.spotlightNotification, object: nil)
        return spotlit
    }

    @discardableResult
    func toggleSpotlight() -> Bool { setSpotlight(!spotlit) }

    /// Where the bubble grows to: about 70% of the area, shaped between square and the camera's own
    /// shape, toward the side the bubble sits on (centered when the bubble is).
    var presenterRect: NSRect {
        guard area.width > 0, area.height > 0 else { return bubbleRect }
        let shape = max(1, min(area.width / area.height, cameraAspect))
        let portrait = area.width < area.height
        let box = NSSize(width: area.width * (portrait ? 0.88 : 0.7), height: area.height * (portrait ? 0.6 : 0.7))
        var w = box.width, h = w / shape
        if h > box.height { h = box.height; w = h * shape }
        let fx = max(0, min(1, (bubbleRect.midX - area.minX) / area.width))
        let fy = max(0, min(1, (bubbleRect.midY - area.minY) / area.height))
        let mx = min(Self.margin, (area.width - w) / 2), my = min(Self.margin, (area.height - h) / 2)
        let x = max(area.minX + mx, min(area.minX + (area.width - w) * fx, area.maxX - mx - w))
        let y = max(area.minY + my, min(area.minY + (area.height - h) * fy, area.maxY - my - h))
        return NSRect(x: x, y: y, width: w, height: h)
    }

    private var cameraAspect: CGFloat {
        guard let device else { return 16 / 9 }
        let d = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        return d.width > 0 && d.height > 0 ? CGFloat(d.width) / CGFloat(d.height) : 16 / 9
    }

    /// Puts the picture where the state says, in the area window's own coordinates.
    private func layoutPicture(animated: Bool, completion: (() -> Void)? = nil) {
        let o = area.origin
        view?.apply(bubble: bubbleRect.offsetBy(dx: -o.x, dy: -o.y),
                    presenter: presenterRect.offsetBy(dx: -o.x, dy: -o.y),
                    spotlit: spotlit, animated: animated, completion: completion)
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
            // Sharp enough for the spotlight, where the picture fills most of the frame.
            if session.canSetSessionPreset(.hd1920x1080) { session.sessionPreset = .hd1920x1080 }
            else if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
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

    /// The small bubble, global coordinates.
    var frame: NSRect { bubbleRect }

    private func setFrame(_ r: NSRect) {
        bubbleRect = r
        if let panel, panel.frame != area { panel.setFrame(area, display: false) }
        layoutPicture(animated: false)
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

/// The picture: a layer the size of the bubble that clips the camera preview to its outline, inside a
/// clear view spanning the area. Small it is a circle; in the spotlight a rounded rectangle.
final class CameraBubbleView: NSView {
    enum State { case starting, live, denied, failed }

    var state: State = .starting { didSet { updateState() } }
    private let shape = CALayer()
    private let preview = AVCaptureVideoPreviewLayer()
    private let label = NSTextField(wrappingLabelWithString: "")
    private var bubble: NSRect = .zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        shape.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1).cgColor
        shape.masksToBounds = true
        shape.borderColor = NSColor(white: 1, alpha: 0.85).cgColor
        shape.borderWidth = 2
        preview.videoGravity = .resizeAspectFill
        shape.addSublayer(preview)
        layer?.addSublayer(shape)
        label.alignment = .center
        label.textColor = .white
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.isSelectable = false
        addSubview(label)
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

    /// The preview keeps the presenter's size and is scaled down to cover the bubble, so growing is a
    /// scale the render server animates (the camera picture is never re-laid out mid-animation). For any
    /// presenter between square and the camera's shape, the small circle shows the same crop as before.
    func apply(bubble b: NSRect, presenter p: NSRect, spotlit: Bool, animated: Bool, completion: (() -> Void)?) {
        bubble = b
        let target = spotlit ? p : b
        let radius = spotlit ? min(p.width, p.height) * 0.06 : b.width / 2
        let ref = NSSize(width: max(1, p.width), height: max(1, p.height))
        let scale = max(target.width / ref.width, target.height / ref.height)

        let shapeNow = animated ? (shape.presentation() ?? shape) : shape
        let previewNow = animated ? (preview.presentation() ?? preview) : preview
        let from: [(CALayer, String, Any)] = [
            (shape, "bounds", NSValue(rect: shapeNow.bounds)),
            (shape, "position", NSValue(point: shapeNow.position)),
            (shape, "cornerRadius", NSNumber(value: Double(shapeNow.cornerRadius))),
            (preview, "position", NSValue(point: previewNow.position)),
            (preview, "transform", NSValue(caTransform3D: previewNow.transform)),
        ]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock(completion)
        shape.bounds = CGRect(origin: .zero, size: target.size)
        shape.position = CGPoint(x: target.midX, y: target.midY)
        shape.cornerRadius = radius
        preview.bounds = CGRect(origin: .zero, size: ref)
        preview.position = CGPoint(x: target.width / 2, y: target.height / 2)
        preview.transform = CATransform3DMakeScale(scale, scale, 1)
        if animated {
            for (layer, key, value) in from {
                let a = Self.motion(key)
                a.fromValue = value
                a.toValue = layer.value(forKeyPath: key)
                layer.add(a, forKey: key)
            }
        } else {
            for (layer, key, _) in from { layer.removeAnimation(forKey: key) }
        }
        CATransaction.commit()
        updateLabel()
    }

    /// A critically damped spring: quick off the mark, settles without overshoot (an overshoot would
    /// open a gap between the picture and the edge).
    private static func motion(_ key: String) -> CABasicAnimation {
        if #available(macOS 14.0, *) {
            let s = CASpringAnimation(perceptualDuration: 0.36, bounce: 0)
            s.keyPath = key
            s.duration = s.settlingDuration
            return s
        }
        let a = CABasicAnimation(keyPath: key)
        a.duration = 0.36
        a.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
        return a
    }

    private func updateLabel() {
        let inset = bubble.width * 0.16
        let h = min(bubble.height - inset * 2, 64)
        label.frame = NSRect(x: bubble.minX + inset, y: bubble.minY + (bubble.height - h) / 2,
                             width: max(0, bubble.width - inset * 2), height: max(0, h))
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
