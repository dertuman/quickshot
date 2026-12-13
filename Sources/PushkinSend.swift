import Cocoa

// Sends a screenshot to Pushkin in Kingdoms: a short prompt panel, then the image goes up as a
// Kingdoms attachment and the prompt to /chat/send, to the chosen target (Pushkin in Home by
// default, or a kingdom or an existing chat thread; Change picks another). The message also says
// which app, window and page the screenshot was taken in, and where the project's locator thinks
// that is in the code, so the agent starts at the right file instead of searching for it.
// Defaults (overridable with `defaults write com.alex.quickshot ...`):
//   Project  folder whose locator runs (default ~/Documents/GitHub, the home repo)
//   Locator  program that maps a screenshot to code (default <Project>/scripts/where).
//            Called as `<locator> --image <png> [--url <page>]`. Skipped when it is missing.
final class PushkinSender: NSObject, NSTextFieldDelegate {
    static var current: PushkinSender?
    private static var defaultPicker: QuickPicker?

    static func chooseDefaultTarget() {
        guard defaultPicker == nil else { return }
        let back = NSWorkspace.shared.frontmostApplication
        let p = QuickPicker(image: nil, sentTo: ChatTarget.standard, choosingDefault: true) { _, _ in
            defaultPicker = nil
            back?.activate()
        }
        defaultPicker = p
        p.show()
    }

    private let png: Data
    private let source: AppWindow?
    private var target: ChatTarget
    private var imageURL: URL?
    private let prepared = DispatchGroup()
    private let lock = NSLock()
    private var context: ScreenContext?
    private var located: String?
    private var panel: NSPanel?
    private var field: NSTextField?
    private var targetLabel: NSTextField?
    private var status: NSTextField?
    private var sendButton: NSButton?
    private var picker: QuickPicker?

    private static let home = FileManager.default.homeDirectoryForCurrentUser

    static var project: String {
        UserDefaults.standard.string(forKey: "Project")
            ?? home.appendingPathComponent("Documents/GitHub").path
    }

    static var locator: String {
        UserDefaults.standard.string(forKey: "Locator")
            ?? URL(fileURLWithPath: project).appendingPathComponent("scripts/where").path
    }

    static func begin(png: Data, source: AppWindow? = nil, target: ChatTarget = .standard, pick: Bool = false) {
        current?.close()
        let sender = PushkinSender(png: png, source: source, target: target)
        current = sender
        sender.present()
        sender.prepare()
        if pick { sender.changeTarget() }
    }

    private init(png: Data, source: AppWindow?, target: ChatTarget) {
        self.png = png
        self.source = source
        self.target = target
    }

    /// Runs while the prompt is being typed: saves the image for the locator, reads what it was
    /// taken in and asks the locator where that is in the code. Send waits a moment, then goes without.
    private func prepare() {
        guard let url = try? writeImage() else { return }
        imageURL = url
        let source = self.source
        prepared.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let context = source.map(ScreenContextReader.read)
            let located = Self.locate(image: url, page: context?.page)
            self.lock.lock()
            self.context = context
            self.located = located
            self.lock.unlock()
            self.prepared.leave()
        }
    }

    // MARK: Prompt panel

    private func present() {
        let width: CGFloat = 460
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 132),
                            styleMask: [.titled, .closable, .fullSizeContentView],
                            backing: .buffered, defer: false)
        panel.title = "Send to Pushkin"
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false

        let content = NSView(frame: panel.contentRect(forFrameRect: panel.frame))

        let thumb = NSImageView(frame: NSRect(x: 16, y: 44, width: 64, height: 64))
        thumb.image = NSImage(data: png)
        thumb.imageScaling = .scaleProportionallyUpOrDown
        thumb.wantsLayer = true
        thumb.layer?.cornerRadius = 6
        thumb.layer?.masksToBounds = true

        let field = NSTextField(frame: NSRect(x: 92, y: 76, width: width - 108, height: 24))
        field.placeholderString = "What should Pushkin do with this? (optional)"
        field.delegate = self
        field.target = self
        field.action = #selector(send)

        let change = NSButton(title: "Change", target: self, action: #selector(changeTarget))
        change.bezelStyle = .inline
        change.controlSize = .small
        change.sizeToFit()
        change.toolTip = "Send to another kingdom or chat (⌘D there makes it the default)"
        change.frame.origin = NSPoint(x: width - 16 - change.frame.width, y: 51)

        let targetLabel = NSTextField(labelWithString: "")
        targetLabel.font = .systemFont(ofSize: 11)
        targetLabel.textColor = .secondaryLabelColor
        targetLabel.frame = NSRect(x: 92, y: 52, width: change.frame.minX - 100, height: 16)
        targetLabel.lineBreakMode = .byTruncatingTail

        let status = NSTextField(labelWithString: "")
        status.font = .systemFont(ofSize: 11)
        status.textColor = .systemRed
        status.frame = NSRect(x: 16, y: 14, width: width - 200, height: 16)
        status.lineBreakMode = .byTruncatingTail

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        let send = NSButton(title: "Send", target: self, action: #selector(send))
        send.keyEquivalent = "\r"
        for b in [cancel, send] { b.bezelStyle = .rounded; b.sizeToFit() }
        send.frame.origin = NSPoint(x: width - 16 - send.frame.width, y: 8)
        cancel.frame.origin = NSPoint(x: send.frame.minX - 8 - cancel.frame.width, y: 8)

        for v in [thumb, field, targetLabel, change, status, cancel, send] { content.addSubview(v) }
        panel.contentView = content
        panel.center()

        self.panel = panel
        self.field = field
        self.targetLabel = targetLabel
        self.status = status
        self.sendButton = send
        showTarget()

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
    }

    private func showTarget() {
        let text = target.summary
        targetLabel?.stringValue = "To \(text)"
        targetLabel?.toolTip = "\(text) at \(KingdomsConfig.displayURL)"
    }

    /// Opens the Send to… picker for this screenshot; the choice applies to this send.
    @objc private func changeTarget() {
        guard picker == nil, let panel else { return }
        let p = QuickPicker(image: nil, sentTo: target) { [weak self] chosen, _ in
            guard let self else { return }
            self.picker = nil
            if let chosen { self.target = chosen; self.showTarget() }
            NSApp.activate(ignoringOtherApps: true)
            self.panel?.makeKeyAndOrderFront(nil)
            self.panel?.makeFirstResponder(self.field)
        }
        picker = p
        p.show(above: panel)
    }

    @objc private func cancel() { close() }

    private func close() {
        panel?.orderOut(nil)
        panel = nil
        // Kingdoms keeps its own copy of what was sent; the local file was only for the locator.
        if let imageURL { try? FileManager.default.removeItem(at: imageURL) }
        if PushkinSender.current === self { PushkinSender.current = nil }
    }

    // MARK: Sending

    @objc private func send() {
        guard sendButton?.isEnabled == true, picker == nil else { return }
        let prompt = field?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = imageURL?.lastPathComponent ?? Self.imageName()

        sendButton?.isEnabled = false
        field?.isEnabled = false
        status?.textColor = .secondaryLabelColor
        status?.stringValue = "Sending to \(target.label)…"

        let pngData = self.png, target = self.target
        DispatchQueue.global(qos: .userInitiated).async {
            _ = self.prepared.wait(timeout: .now() + 4)
            self.lock.lock()
            let context = self.context, located = self.located
            self.lock.unlock()
            let result = KingdomsClient.send(
                imageData: pngData,
                imageName: name,
                prompt: prompt,
                kingdom: target.kingdom,
                threadID: target.kind == .thread ? target.threadID : nil,
                context: context,
                located: located
            )
            DispatchQueue.main.async { self.finish(result) }
        }
    }

    private func finish(_ r: (code: Int32, out: String, err: String)) {
        guard r.code == 0 else {
            let detail = r.err.trimmingCharacters(in: .whitespacesAndNewlines)
            showError(detail.isEmpty ? "Kingdoms Pushkin request failed" : detail)
            sendButton?.isEnabled = true
            field?.isEnabled = true
            return
        }
        // Sent: Pushkin works on it in the background; nothing is pulled to the front.
        close()
    }

    private func showError(_ text: String) {
        status?.textColor = .systemRed
        status?.stringValue = text
        status?.toolTip = text
    }

    /// Asks the project's locator where the screenshot is in the code. nil when the project has
    /// no locator, it takes too long, or it exits nonzero (nothing found, or too weak a match
    /// to be worth the agent's attention: most screenshots of other things end up there).
    static func locate(image: URL, page: String?) -> String? {
        let tool = locator
        guard FileManager.default.isExecutableFile(atPath: tool) else { return nil }
        var args = ["--image", image.path]
        if let page { args += ["--url", page] }
        let r = run(tool, args, timeout: 6)
        let text = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard r.code == 0, !text.isEmpty else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.prefix(30).joined(separator: "\n") + (lines.count > 30 ? "\n..." : "")
    }

    private static func imageName() -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd-HHmmss"
        return "screenshot-\(df.string(from: Date())).png"
    }

    private func writeImage() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("QuickShot", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(UUID().uuidString.prefix(8) + "-" + Self.imageName())
        try png.write(to: url, options: .atomic)
        return url
    }

    private static func run(_ path: String, _ args: [String], timeout: TimeInterval) -> (code: Int32, out: String, err: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: project)
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (126, "", error.localizedDescription) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if p.isRunning { p.terminate() } }
        let o = out.fileHandleForReading.readDataToEndOfFile()
        let e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: o, as: UTF8.self), String(decoding: e, as: UTF8.self))
    }
}
