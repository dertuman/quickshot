import Cocoa
import ScreenCaptureKit
import AVFoundation

// Same-user file mailbox: no network listener, no remote access, no permission bypass.
// Requests expire so a timed-out client cannot unexpectedly begin recording later.
final class AutomationControl {
    static let shared = AutomationControl()
    private var timer: Timer?
    private let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/QuickShot/Control", isDirectory: true)
    private var starting = false
    var lastResult: [String: Any] = ["state": "idle"]

    func install() {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.poll() }
        } catch { NSLog("QuickShot controls unavailable: %@", error.localizedDescription) }
    }

    private func poll() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for url in files where url.lastPathComponent.hasSuffix(".request.json") {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  let data = try? Data(contentsOf: url), data.count < 16384 else { continue }
            try? FileManager.default.removeItem(at: url)
            let response = url.deletingPathExtension().deletingPathExtension().appendingPathExtension("response.json")
            let reply: ([String: Any]) -> Void = { result in
                guard let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) else { return }
                try? data.write(to: response, options: [.atomic])
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: response.path)
            }
            do {
                guard let request = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let expiry = request["expires"] as? Double, expiry > Date().timeIntervalSince1970 else {
                    throw ControlError("Expired or invalid request")
                }
                try handle(request, reply: reply)
            } catch { reply(["ok": false, "error": error.localizedDescription]) }
        }
    }

    private func handle(_ r: [String: Any], reply: @escaping ([String: Any]) -> Void) throws {
        if r["command"] as? String == "quickchat" {
            // Same as pressing both ⌘ keys. --capture also changes what it captures from now on.
            if let raw = r["capture"] as? String, let mode = QuickChat.Capture(rawValue: raw) { QuickChat.captureMode = mode }
            QuickChat.captureForPushkin { result in
                switch result {
                case .success(let id): reply(["ok": true, "id": id])
                case .failure(let error): reply(["ok": false, "error": error.localizedDescription])
                }
            }
            return
        }
        if r["command"] as? String == "overlay" {
            try overlay(r, reply: reply)
            return
        }
        if r["command"] as? String == "spotlight" {
            reply(spotlight(r))
            return
        }
        guard #available(macOS 15.0, *) else { throw ControlError("Recording requires macOS 15 or newer") }
        switch r["command"] as? String {
        case "status":
            var result = RecordingSession.current?.controlStatus ?? lastResult
            if starting { result["state"] = "starting" }
            result["ok"] = true
            reply(result)
        case "stop":
            guard let session = RecordingSession.current else { throw ControlError("No recording is active") }
            session.controlStops.append(reply)
            session.stop()
        case "mark":
            guard let session = RecordingSession.current else { throw ControlError("No recording is active") }
            guard let label = r["label"] as? String, !label.isEmpty, label.count <= 300 else { throw ControlError("A short marker label is required") }
            reply(session.mark(label))
        case "context":
            // What a screenshot taken now would be of: the frontmost normal window, or the
            // frontmost one of the named app. The same reading Send to Pushkin attaches.
            let wanted = (r["app"] as? String)?.lowercased()
            let windows = CaptureSession.onScreenAppWindows()
            guard let window = windows.first(where: { wanted == nil || $0.app.lowercased().contains(wanted!) }) else {
                throw ControlError(wanted == nil ? "No app window is on screen" : "No window of that app is on screen")
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let context = ScreenContextReader.read(window)
                var result: [String: Any] = ["ok": true, "app": context.app, "title": context.title]
                if let location = context.location { result["location"] = location }
                reply(result)
            }
        case "sources", "start":
            guard CGPreflightScreenCaptureAccess() else { throw ControlError("Grant QuickShot Screen Recording permission in System Settings, then relaunch it") }
            if r["command"] as? String == "start" {
                guard RecordingSession.current == nil, !starting, CaptureSession.current == nil else { throw ControlError("A recording or selection is already active") }
                starting = true
            }
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
                DispatchQueue.main.async {
                    defer { self.starting = false }
                    do {
                        guard let content = content else { throw error ?? ControlError("Cannot enumerate capture sources") }
                        if r["command"] as? String == "sources" {
                            reply(["ok": true, "displays": content.displays.map { d in
                                ["id": d.displayID, "x": d.frame.minX, "y": d.frame.minY,
                                 "width": d.frame.width, "height": d.frame.height] as [String: Any]
                            }, "windows": content.windows.filter { $0.windowLayer == 0 }.map { w in
                                ["id": w.windowID, "app": w.owningApplication?.applicationName ?? "",
                                 "title": w.title ?? "", "x": w.frame.minX, "y": w.frame.minY,
                                 "width": w.frame.width, "height": w.frame.height] as [String: Any]
                            }])
                        } else {
                            guard let expiry = r["expires"] as? Double, expiry > Date().timeIntervalSince1970 else { throw ControlError("Start request expired") }
                            try self.start(r, content: content, reply: reply)
                        }
                    } catch { reply(["ok": false, "error": error.localizedDescription]) }
                }
            }
        default: throw ControlError("Unknown command")
        }
    }

    @available(macOS 15.0, *)
    private func start(_ r: [String: Any], content: SCShareableContent, reply: @escaping ([String: Any]) -> Void) throws {
        guard RecordingSession.current == nil else { throw ControlError("A recording is already active") }
        guard let path = r["output"] as? String, path.hasPrefix("/"), path.hasSuffix(".mp4") else { throw ControlError("An absolute .mp4 output path is required") }
        let output = URL(fileURLWithPath: path)
        guard !FileManager.default.fileExists(atPath: path), !FileManager.default.fileExists(atPath: path + ".markers.json") else { throw ControlError("Output already exists; choose another filename") }
        guard FileManager.default.fileExists(atPath: output.deletingLastPathComponent().path) else { throw ControlError("Output folder does not exist") }
        let display: SCDisplay
        let region: CGRect
        if let windowID = r["window"] as? UInt32 {
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else { throw ControlError("Window is not available") }
            let inset = r["insets"] as? [Double] ?? [0,0,0,0]
            guard inset.count == 4, inset.allSatisfy({ $0.isFinite && $0 >= 0 }) else { throw ControlError("Insets must be nonnegative top,right,bottom,left") }
            let rect = CGRect(x: window.frame.minX + inset[3], y: window.frame.minY + inset[0],
                              width: window.frame.width - inset[1] - inset[3], height: window.frame.height - inset[0] - inset[2])
            guard let d = content.displays.first(where: { $0.frame.contains(rect) }) else { throw ControlError("Capture region must fit on one display") }
            display = d
            region = rect.offsetBy(dx: -d.frame.minX, dy: -d.frame.minY)
        } else {
            guard let displayID = r["display"] as? UInt32, let d = content.displays.first(where: { $0.displayID == displayID }),
                  let values = r["rect"] as? [Double], values.count == 4, values.allSatisfy({ $0.isFinite }) else { throw ControlError("Supply a window or display and x,y,width,height") }
            display = d
            region = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        }
        guard region.width >= 8, region.height >= 8,
              CGRect(origin: .zero, size: display.frame.size).contains(region) else { throw ControlError("Invalid or out-of-display capture region") }
        guard let screen = NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID }) else { throw ControlError("Display is unavailable") }
        let scale = screen.backingScaleFactor
        let global = CGRect(x: screen.frame.minX + region.minX, y: screen.frame.maxY - region.maxY,
                            width: region.width, height: region.height)
        RecordingSession.begin(displayID: display.displayID, sourceRect: region,
            pixelSize: CGSize(width: evenPixels(region.width, scale), height: evenPixels(region.height, scale)),
            globalRegion: global, output: output, audio: try Self.audio(r), camera: try Self.camera(r),
            quality: try Self.quality(r), options: Self.options(r), guides: r["guides"] as? Bool ?? false,
            controlReply: reply)
    }

    /// Automatic recordings are silent unless the request asks for audio, so the user's mic never turns on by surprise.
    private static func audio(_ r: [String: Any]) throws -> AudioChoice {
        var choice = AudioChoice(mic: nil, system: r["systemAudio"] as? Bool ?? false)
        if let id = r["mic"] as? String {
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw ControlError("Grant QuickShot Microphone access in System Settings first (pick a mic in the Record toolbar once)") }
            let device = id == "default" ? AVCaptureDevice.default(for: .audio) : RecordingAudio.microphones.first { $0.uniqueID == id || $0.localizedName == id }
            guard let device else { throw ControlError("Microphone not found: \(id)") }
            choice.mic = device
        }
        return choice
    }
}

extension AutomationControl {
    /// The menu's choice unless the request names one.
    static func quality(_ r: [String: Any]) throws -> RecordingQuality {
        guard let raw = r["quality"] as? String else { return .saved }
        guard let q = RecordingQuality(rawValue: raw) else { throw ControlError("Quality is standard or high") }
        return q
    }

    static func options(_ r: [String: Any]) -> RecordingOptions {
        var o = RecordingOptions()
        if let v = r["captureFps"] as? Double, v >= 0, v <= 240 { o.captureFPS = v }
        if let v = r["queueDepth"] as? Int, (3...8).contains(v) { o.queueDepth = v }
        o.keepTracks = r["keepTracks"] as? Bool ?? false
        return o
    }

    /// Automatic recordings never turn the camera on unless asked; it must already be allowed.
    static func camera(_ r: [String: Any]) throws -> AVCaptureDevice? {
        guard let id = r["camera"] as? String else { return nil }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw ControlError("Grant QuickShot Camera access in System Settings first (pick a camera in the Record toolbar once)") }
        let device = id == "default" ? (RecordingCamera.saved ?? AVCaptureDevice.default(for: .video))
            : RecordingCamera.cameras.first { $0.uniqueID == id || $0.localizedName == id }
        guard let device else { throw ControlError("Camera not found: \(id)") }
        return device
    }
}

extension AutomationControl {
    /// Opens the selection overlay on the main display with a selection (and optional line) already made,
    /// the same state a user reaches by dragging, so the toolbar, the camera bubble and the composite can be
    /// checked without moving the pointer. `close` dismisses it like Esc. Points are top-left, main display.
    func overlay(_ r: [String: Any], reply: @escaping ([String: Any]) -> Void) throws {
        if r["action"] as? String == "close" {
            CaptureSession.current?.dismiss()
            reply(["ok": true, "cameraShowing": CameraBubble.shared.isShowing])
            return
        }
        guard CaptureSession.current == nil, RecordingSession.current == nil else { throw ControlError("A selection or recording is already active") }
        guard let v = r["rect"] as? [Double], v.count == 4, v.allSatisfy({ $0.isFinite }), v[2] >= 5, v[3] >= 5 else { throw ControlError("--rect X Y WIDTH HEIGHT is required") }
        CaptureSession.begin()
        let deadline = Date().addingTimeInterval(8)
        func ready() {
            guard let view = CaptureSession.current?.primaryView else {
                if CaptureSession.current == nil || Date() > deadline { return reply(["ok": false, "error": "The overlay did not open"]) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: ready)
                return
            }
            let h = view.bounds.height
            var sel = NSRect(x: v[0], y: h - v[1] - v[3], width: v[2], height: v[3]).intersection(view.bounds)
            if let g = r["guides"] as? Bool { AspectGuides.isOn = g }
            if r["drag"] as? Bool == true {
                // The rect as a mouse drag from its top-left corner to its bottom-right one: snapping applies.
                view.dragSelection(from: NSPoint(x: sel.minX, y: sel.maxY), to: NSPoint(x: sel.maxX, y: sel.minY),
                                   snap: r["snap"] as? Bool ?? true)
            } else {
                view.selection = sel
            }
            if let name = r["ratio"] as? String {
                guard name == "free" || AspectRatio(name: name) != nil else {
                    CaptureSession.current?.dismiss()
                    return reply(["ok": false, "error": "Ratio is free, 16:9, 9:16, 1:1 or 4:5"])
                }
                view.applyRatio(AspectRatio(name: name))
            }
            sel = view.selection ?? sel
            if let l = r["line"] as? [Double], l.count == 4 {
                view.annotations.append(.line(from: NSPoint(x: sel.minX + l[0], y: sel.maxY - l[1]),
                                              to: NSPoint(x: sel.minX + l[2], y: sel.maxY - l[3])))
            }
            view.updateToolbar()
            view.needsDisplay = true
            var result: [String: Any] = ["ok": true, "selection": [sel.minX, h - sel.maxY, sel.width, sel.height],
                                         "display": view.displayID, "guides": AspectGuides.isOn,
                                         "ratio": view.ratioLock?.name ?? "free"]
            if let g = view.recordingGeometry() {
                // What Record would capture; pass to `start --display --rect` to record exactly this.
                result["record"] = ["rect": [g.sourceRect.minX, g.sourceRect.minY, g.sourceRect.width, g.sourceRect.height],
                                    "pixels": [Int(g.pixels.width), Int(g.pixels.height)]]
            }
            if let path = r["png"] as? String, path.hasPrefix("/") {
                if let png = view.renderComposite()?.representation(using: .png, properties: [:]),
                   (try? png.write(to: URL(fileURLWithPath: path))) != nil { result["png"] = path }
            }
            if let path = r["overlayPng"] as? String, path.hasPrefix("/") {
                // The overlay as the user sees it (dimming, label, guides, toolbar), without the camera window.
                if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    if let png = rep.representation(using: .png, properties: [:]),
                       (try? png.write(to: URL(fileURLWithPath: path))) != nil { result["overlayPng"] = path }
                }
            }
            let wantsCamera = !RecordingCamera.denied && RecordingCamera.saved != nil
            result["camera"] = RecordingCamera.saved?.localizedName ?? NSNull()
            guard wantsCamera, CameraBubble.shared.isShowing else {
                result["cameraShowing"] = CameraBubble.shared.isShowing
                return reply(result)
            }
            // Wait for the picture the same way a recording does.
            func live(_ tries: Int) {
                if CameraBubble.shared.isLive || tries == 0 {
                    result["cameraShowing"] = true
                    result["cameraLive"] = CameraBubble.shared.isLive
                    result["bubbleWindow"] = CameraBubble.shared.windowID.map { Int($0) } ?? NSNull()
                    reply(result)
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { live(tries - 1) }
                }
            }
            live(60)
        }
        ready()
    }
}

extension AutomationControl {
    /// Same as the spotlight key: grows the camera bubble to presenter size or back.
    func spotlight(_ r: [String: Any]) -> [String: Any] {
        let bubble = CameraBubble.shared
        switch r["action"] as? String {
        case "on": bubble.setSpotlight(true)
        case "off": bubble.setSpotlight(false)
        case "toggle": bubble.toggleSpotlight()
        default: break
        }
        func rect(_ g: NSRect) -> [Double] {
            // Top-left points on the main display, like every other rect here.
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            return [g.minX, top - g.maxY, g.width, g.height].map { Double($0) }
        }
        return ["ok": true, "showing": bubble.isShowing, "spotlight": bubble.spotlit,
                "bubble": rect(bubble.frame), "presenter": rect(bubble.presenterRect),
                "shortcut": SpotlightShortcut.combo.display, "shortcutActive": SpotlightShortcut.isRegistered]
    }
}

struct ControlError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
