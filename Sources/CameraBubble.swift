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

/// A round, draggable live camera bubble. It is a QuickShot window that a recording lets through
/// on purpose, so what you see on screen is exactly what lands in the video.
final class CameraBubble: NSObject {
    static let shared = CameraBubble()

    private static let xKey = "cameraBubbleX", yKey = "cameraBubbleY", sizeKey = "cameraBubbleSize"
    static let minSize: CGFloat = 80, maxSize: CGFloat = 480, defaultSize: CGFloat = 180, margin: CGFloat = 24

    private var panel: NSPanel?
    private var view: CameraBubbleView?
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

    /// Shows the bubble inside `area` and starts the camera. `completion(true)` once the picture is live,
    /// `false` when access is off or the camera failed; it is called on the main thread.
    func show(device: AVCaptureDevice, in area: NSRect, completion: ((Bool) -> Void)? = nil) {
        self.area = area
        if panel == nil { buildPanel() }
        place()
        panel?.orderFrontRegardless()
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
        panel?.orderOut(nil)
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
        let wanted = saved > 0 ? saved : Self.defaultSize
        return max(Self.minSize, min(wanted, Self.maxSize, max(Self.minSize, min(area.width, area.height) - 8)))
    }

    /// Remembered as the center's fraction of the area, so it lands in the same spot on any region.
    private func place() {
        guard let panel else { return }
        let d = size
        var center: NSPoint
        if UserDefaults.standard.object(forKey: Self.xKey) != nil {
            center = NSPoint(x: area.minX + area.width * CGFloat(UserDefaults.standard.double(forKey: Self.xKey)),
                             y: area.minY + area.height * CGFloat(UserDefaults.standard.double(forKey: Self.yKey)))
        } else {
            let m = min(Self.margin, max(0, (min(area.width, area.height) - d) / 2))
            center = NSPoint(x: area.minX + m + d / 2, y: area.minY + m + d / 2)
        }
        panel.setFrame(clamped(NSRect(x: center.x - d / 2, y: center.y - d / 2, width: d, height: d)), display: true)
        view?.updateShape()
    }

    private func clamped(_ r: NSRect) -> NSRect {
        var r = r
        r.origin.x = max(area.minX, min(r.minX, area.maxX - r.width))
        r.origin.y = max(area.minY, min(r.minY, area.maxY - r.height))
        return r
    }

    fileprivate func dragged(to frame: NSRect) {
        guard let panel else { return }
        panel.setFrame(clamped(frame), display: true)
    }

    fileprivate func resized(by delta: CGFloat) {
        guard let panel else { return }
        resized(to: panel.frame.width + delta)
    }

    /// Keeps the center where it is.
    fileprivate func resized(to diameter: CGFloat) {
        guard let panel else { return }
        let old = panel.frame
        let limit = max(Self.minSize, min(Self.maxSize, min(area.width, area.height) - 8))
        let d = max(Self.minSize, min(diameter, limit))
        guard d != old.width else { return }
        panel.setFrame(clamped(NSRect(x: old.midX - d / 2, y: old.midY - d / 2, width: d, height: d)), display: true)
        view?.updateShape()
        UserDefaults.standard.set(Double(d), forKey: Self.sizeKey)
        remember()
    }

    fileprivate func remember() {
        guard let panel, area.width > 0, area.height > 0 else { return }
        let f = panel.frame
        UserDefaults.standard.set(Double((f.midX - area.minX) / area.width), forKey: Self.xKey)
        UserDefaults.standard.set(Double((f.midY - area.minY) / area.height), forKey: Self.yKey)
    }

    private func buildPanel() {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Self.defaultSize, height: Self.defaultSize),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        // Above the selection overlay and the recording border.
        p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.animationBehavior = .none
        p.acceptsMouseMovedEvents = true
        let v = CameraBubbleView(frame: p.contentLayoutRect)
        v.bubble = self
        v.autoresizingMask = [.width, .height]
        p.contentView = v
        panel = p
        view = v
    }
}

final class CameraBubbleView: NSView {
    enum State { case starting, live, denied, failed }

    weak var bubble: CameraBubble?
    var state: State = .starting { didSet { updateState() } }
    private let preview = AVCaptureVideoPreviewLayer()
    private let label = NSTextField(wrappingLabelWithString: "")
    private var dragStart: NSPoint?
    private var frameStart: NSRect = .zero
    private var moved = false
    private var resizing = false
    /// Width of the outer ring that resizes instead of moving.
    private var ringWidth: CGFloat { max(12, bounds.width * 0.12) }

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
        toolTip = "Drag to move, drag the edge to resize"
        updateShape()
        updateState()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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
        case .starting: label.stringValue = ""
        case .live: label.stringValue = ""
        case .denied: label.stringValue = "Camera access is off. Click to allow."
        case .failed: label.stringValue = "Camera unavailable"
        }
        label.isHidden = label.stringValue.isEmpty
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    private func onRing(_ p: NSPoint) -> Bool {
        let r = bounds.width / 2
        return hypot(p.x - bounds.midX, p.y - bounds.midY) > r - ringWidth
    }

    private func cursor(at p: NSPoint) -> NSCursor {
        guard onRing(p) else { return .openHand }
        // Diagonal resize cursors are not public; the crosshair reads as "grab the edge".
        return .crosshair
    }

    override func mouseMoved(with event: NSEvent) {
        guard dragStart == nil else { return }
        cursor(at: convert(event.locationInWindow, from: nil)).set()
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { if dragStart == nil { NSCursor.arrow.set() } }
    override func cursorUpdate(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseDown(with event: NSEvent) {
        dragStart = NSEvent.mouseLocation
        frameStart = window?.frame ?? .zero
        moved = false
        resizing = onRing(convert(event.locationInWindow, from: nil))
        (resizing ? NSCursor.crosshair : NSCursor.closedHand).push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart else { return }
        let p = NSEvent.mouseLocation
        if hypot(p.x - start.x, p.y - start.y) > 2 { moved = true }
        if resizing {
            // The edge follows the pointer: the diameter is twice its distance from the center.
            let center = NSPoint(x: frameStart.midX, y: frameStart.midY)
            let grabbed = hypot(start.x - center.x, start.y - center.y)
            let now = hypot(p.x - center.x, p.y - center.y)
            bubble?.resized(to: frameStart.width + (now - grabbed) * 2)
        } else {
            bubble?.dragged(to: frameStart.offsetBy(dx: p.x - start.x, dy: p.y - start.y))
        }
    }

    override func mouseUp(with event: NSEvent) {
        NSCursor.pop()
        dragStart = nil
        resizing = false
        if moved {
            bubble?.remember()
        } else if state == .denied {
            RecordingCamera.openSettings()
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 8
        bubble?.resized(by: dy)
    }

    override func magnify(with event: NSEvent) {
        bubble?.resized(by: event.magnification * (window?.frame.width ?? 180))
    }
}
