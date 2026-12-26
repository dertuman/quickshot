import Cocoa
import ScreenCaptureKit

// Both ⌘ keys (and `quickshotctl quickchat`): screenshot the screen under the pointer (or the
// front window), queue the PNG in ~/.kingdoms/quickshot/ for the main Ask Pushkin draft, and
// activate the Kingdoms Mac app with no QuickShot dialogue.
enum QuickChat {
    private static var busy = false

    /// What both ⌘ captures: the whole screen under the pointer (default) or the front window.
    enum Capture: String { case screen, window }
    static var captureMode: Capture {
        get { Capture(rawValue: UserDefaults.standard.string(forKey: "QuickChatCapture") ?? "") ?? .screen }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "QuickChatCapture") }
    }

    static func captureForPushkin(completion: ((Result<String, Error>) -> Void)? = nil) {
        guard !busy else {
            completion?(.failure(ControlError("A capture is already in progress")))
            return
        }
        guard CGPreflightScreenCaptureAccess() else {
            notice("Allow Screen Recording for QuickShot in System Settings.")
            completion?(.failure(ControlError("Grant QuickShot Screen Recording permission in System Settings, then relaunch it")))
            return
        }
        busy = true
        captureSelected { image in
            defer { busy = false }
            guard let image, let png = pngData(image) else {
                notice("QuickShot couldn’t capture the screen.")
                completion?(.failure(ControlError("Failed to capture screenshot")))
                return
            }
            HistoryStore.shared.saveImage(png)
            HistoryWindowController.shared?.reload()
            deliverToKingdoms(png, completion: completion)
        }
    }

    // Publish before activating the app. A cold renderer can pick up the same file on mount.
    private static func deliverToKingdoms(_ png: Data, completion: ((Result<String, Error>) -> Void)?) {
        let fm = FileManager.default
        let inbox = fm.homeDirectoryForCurrentUser.appendingPathComponent(".kingdoms/quickshot", isDirectory: true)
        let id = UUID().uuidString.lowercased()
        let file = inbox.appendingPathComponent(id + ".png")
        do {
            try fm.createDirectory(at: inbox, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try png.write(to: file, options: .atomic)
        } catch {
            // History may be disabled. Retain a private copy without a save dialogue.
            let recovery = fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/QuickShot/Recovery", isDirectory: true)
            do {
                try fm.createDirectory(at: recovery, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
                try png.write(to: recovery.appendingPathComponent(file.lastPathComponent), options: .atomic)
                notice("Screenshot saved in ~/Library/Application Support/QuickShot/Recovery")
            } catch {
                notice("Couldn’t save the screenshot. Check available disk space.")
            }
            completion?(.failure(error))
            return
        }
        func activationFailed(_ error: Error) {
            if fm.fileExists(atPath: file.path) {
                notice("Screenshot queued. Open Kingdoms to attach it.")
            }
            completion?(.failure(error))
        }
        let bundleID = "io.kingdoms.v3"
        let installed = URL(fileURLWithPath: "/Applications/Kingdoms.app")
        guard let app = Bundle(url: installed)?.bundleIdentifier == bundleID
                ? installed : NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            activationFailed(ControlError("Kingdoms app not found"))
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: app, configuration: config) { running, error in
            DispatchQueue.main.async {
                guard let running, error == nil else {
                    activationFailed(error ?? ControlError("Failed to activate Kingdoms"))
                    return
                }
                running.unhide()
                guard running.isActive || running.activate() else {
                    activationFailed(ControlError("Kingdoms could not come to the front"))
                    return
                }
                completion?(.success(id))
            }
        }
    }

    private static func notice(_ message: String) {
        let label = NSTextField(labelWithString: message)
        label.sizeToFit()
        label.setFrameOrigin(NSPoint(x: 16, y: 12))
        let panel = NSPanel(contentRect: label.frame.insetBy(dx: -16, dy: -12),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView?.addSubview(label)
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.center()
        panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { panel.orderOut(nil) }
    }

    private static func captureSelected(_ finish: @escaping (CGImage?) -> Void) {
        if captureMode == .screen {
            let mouse = NSEvent.mouseLocation
            guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.screens.first else {
                finish(nil)
                return
            }
            captureScreen(screen, done: finish)
            return
        }
        let front = NSWorkspace.shared.frontmostApplication
        let windows = CaptureSession.onScreenAppWindows()
        guard let source = windows.first(where: { $0.pid == front?.processIdentifier }) ?? windows.first else {
            finish(nil)
            return
        }
        capture(source, done: finish)
    }

    // MARK: Capture

    private static func capture(_ window: AppWindow, done: @escaping (CGImage?) -> Void) {
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, _ in
            guard let scWindow = content?.windows.first(where: { $0.windowID == window.windowID }) else {
                DispatchQueue.main.async { done(nil) }
                return
            }
            let scale = NSScreen.screens.first(where: { $0.frame.intersects(window.rect) })?.backingScaleFactor ?? 2
            let cfg = SCStreamConfiguration()
            cfg.width = Int(scWindow.frame.width * scale)
            cfg.height = Int(scWindow.frame.height * scale)
            cfg.showsCursor = false
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) { image, _ in
                DispatchQueue.main.async { done(image) }
            }
        }
    }

    private static func captureScreen(_ screen: NSScreen, done: @escaping (CGImage?) -> Void) {
        let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, _ in
            guard let content, let display = content.displays.first(where: { $0.displayID == id }) else {
                DispatchQueue.main.async { done(nil) }
                return
            }
            let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.width = Int(CGFloat(display.width) * screen.backingScaleFactor)
            cfg.height = Int(CGFloat(display.height) * screen.backingScaleFactor)
            cfg.showsCursor = false
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) { image, _ in
                DispatchQueue.main.async { done(image) }
            }
        }
    }

    private static func pngData(_ image: CGImage) -> Data? {
        NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
}
