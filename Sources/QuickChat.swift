import Cocoa
import ScreenCaptureKit

// Both ⌘ keys: screenshot the screen under the pointer (or the front window), queue the PNG in
// ~/.kingdoms/quickshot/ for the main Ask Pushkin draft, and activate the Kingdoms Mac app.
// `quickshotctl quickchat` still uses `trigger(pick:)` to open the Pushkin send panel aimed at
// the default target (ChatTarget.standard).
enum QuickChat {
    private static var busy = false
    private static var picker: QuickPicker?

    /// What both ⌘ captures: the whole screen under the pointer (default) or the front window.
    enum Capture: String { case screen, window }
    static var captureMode: Capture {
        get { Capture(rawValue: UserDefaults.standard.string(forKey: "QuickChatCapture") ?? "") ?? .screen }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "QuickChatCapture") }
    }

    /// `pick`: open the Send to… picker straight away.
    static func trigger(pick: Bool = false) {
        guard !busy else { return }
        busy = true
        let finish: (CGImage?, AppWindow?) -> Void = { image, source in
            busy = false
            guard let image, let png = pngData(image) else { NSSound.beep(); return }
            HistoryStore.shared.saveImage(png)
            HistoryWindowController.shared?.reload()
            PushkinSender.begin(png: png, source: source, pick: pick)
        }
        guard CGPreflightScreenCaptureAccess() else { busy = false; NSSound.beep(); return }
        captureSelected(finish)
    }

    static func captureForPushkin() {
        guard !busy else { return }
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            return
        }
        busy = true
        captureSelected { image, _ in
            defer { busy = false }
            guard let image, let png = pngData(image) else { NSSound.beep(); return }
            HistoryStore.shared.saveImage(png)
            HistoryWindowController.shared?.reload()
            deliverToKingdoms(png)
        }
    }

    // Publish before activating the app. A cold renderer can pick up the same file on mount.
    private static func deliverToKingdoms(_ png: Data) {
        let fm = FileManager.default
        let inbox = fm.homeDirectoryForCurrentUser.appendingPathComponent(".kingdoms/quickshot", isDirectory: true)
        let file = inbox.appendingPathComponent(UUID().uuidString.lowercased() + ".png")
        do {
            try fm.createDirectory(at: inbox, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try png.write(to: file, options: .atomic)
        } catch {
            // Keep a recoverable copy even with History disabled.
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "Screenshot.png"
            panel.message = "Couldn’t queue the screenshot for Kingdoms. Save a copy."
            if panel.runModal() == .OK, let url = panel.url {
                do { try png.write(to: url, options: .atomic) }
                catch { NSApp.presentError(error) }
            }
            return
        }
        func revealPending() {
            if fm.fileExists(atPath: file.path) {
                NSWorkspace.shared.activateFileViewerSelecting([file])
            }
        }
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.kingdoms.desktop") else {
            revealPending()
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: app, configuration: config) { running, _ in
            DispatchQueue.main.async {
                guard let running else { revealPending(); return }
                running.unhide()
                running.activate()
            }
        }
    }

    private static func captureSelected(_ finish: @escaping (CGImage?, AppWindow?) -> Void) {
        let front = NSWorkspace.shared.frontmostApplication
        let windows = CaptureSession.onScreenAppWindows()
        let frontWindow = windows.first(where: { $0.pid == front?.processIdentifier }) ?? windows.first
        if captureMode == .screen {
            let mouse = NSEvent.mouseLocation
            guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.screens.first else {
                finish(nil, frontWindow)
                return
            }
            captureScreen(screen) { finish($0, frontWindow) }
            return
        }
        guard let source = frontWindow else {
            finish(nil, nil)
            return
        }
        capture(source) { finish($0, source) }
    }

    /// The menu bar's Both ⌘ item: pick where both ⌘ sends from now on.
    static func chooseDefault() {
        guard picker == nil else { return }
        let back = NSWorkspace.shared.frontmostApplication
        let p = QuickPicker(image: nil, sentTo: ChatTarget.standard, choosingDefault: true) { _, _ in
            picker = nil
            back?.activate()
        }
        picker = p
        p.show()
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
