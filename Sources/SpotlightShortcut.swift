import Cocoa
import Carbon.HIToolbox

/// The global key that grows the camera bubble to presenter size and back. It is only registered while
/// the bubble is showing (placing it, or recording), so it never takes the key from other apps otherwise.
/// Default ⌃⌥⌘C: C for camera, one hand, and not used by macOS or common apps.
enum SpotlightShortcut {
    struct Combo: Equatable {
        var keyCode: UInt32
        /// Carbon modifier bits (cmdKey, optionKey, controlKey, shiftKey).
        var modifiers: UInt32
        var key: String

        var display: String {
            var s = ""
            if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
            if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
            if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
            if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
            return s + key
        }
    }

    static let defaultCombo = Combo(keyCode: UInt32(kVK_ANSI_C),
                                    modifiers: UInt32(controlKey | optionKey | cmdKey), key: "C")
    private static let codeKey = "cameraSpotlightKeyCode", modsKey = "cameraSpotlightModifiers", nameKey = "cameraSpotlightKeyName"

    static var combo: Combo {
        get {
            let d = UserDefaults.standard
            guard d.object(forKey: codeKey) != nil, let name = d.string(forKey: nameKey) else { return defaultCombo }
            return Combo(keyCode: UInt32(d.integer(forKey: codeKey)), modifiers: UInt32(d.integer(forKey: modsKey)), key: name)
        }
        set {
            let d = UserDefaults.standard
            if newValue == defaultCombo {
                [codeKey, modsKey, nameKey].forEach { d.removeObject(forKey: $0) }
            } else {
                d.set(Int(newValue.keyCode), forKey: codeKey)
                d.set(Int(newValue.modifiers), forKey: modsKey)
                d.set(newValue.key, forKey: nameKey)
            }
            if ref != nil { unregister(); register() }
        }
    }

    private static var ref: EventHotKeyRef?
    private static var handler: EventHandlerRef?
    /// True while the key is live (the bubble is showing and nothing else holds the combo).
    static var isRegistered: Bool { ref != nil }

    static func register() {
        guard ref == nil else { return }
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                DispatchQueue.main.async { CameraBubble.shared.toggleSpotlight() }
                return noErr
            }, 1, &spec, nil, &handler)
        }
        let c = combo
        var hotKeyRef: EventHotKeyRef?
        let id = EventHotKeyID(signature: OSType(0x5153_7370), id: 1) // 'QSsp'
        if RegisterEventHotKey(c.keyCode, c.modifiers, id, GetApplicationEventTarget(), 0, &hotKeyRef) == noErr {
            ref = hotKeyRef
        }
    }

    static func unregister() {
        guard let r = ref else { return }
        UnregisterEventHotKey(r)
        ref = nil
    }

    // MARK: Choosing the key

    /// A small dialog that takes the next key pressed with ⌃, ⌥ or ⌘ (or a function key alone).
    static func edit() {
        var picked = combo
        let alert = NSAlert()
        alert.messageText = "Camera spotlight shortcut"
        alert.informativeText = "Press the keys to use. They work while the camera bubble shows."
        let field = NSTextField(labelWithString: picked.display)
        field.font = .systemFont(ofSize: 22, weight: .medium)
        field.alignment = .center
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 32)
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Default")
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let c = Self.combo(from: event) else { return event }
            picked = c
            field.stringValue = c.display
            return nil
        }
        // While choosing, the current key must not fire.
        let wasRegistered = isRegistered
        unregister()
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if let monitor { NSEvent.removeMonitor(monitor) }
        if wasRegistered { register() }
        switch response {
        case .alertFirstButtonReturn: combo = picked
        case .alertThirdButtonReturn: combo = defaultCombo
        default: break
        }
    }

    private static let functionKeys: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7",
        kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13",
        kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19",
    ]
    private static let namedKeys: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
    ]

    static func combo(from event: NSEvent) -> Combo? {
        let code = Int(event.keyCode)
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var mods: UInt32 = 0
        if flags.contains(.command) { mods |= UInt32(cmdKey) }
        if flags.contains(.option) { mods |= UInt32(optionKey) }
        if flags.contains(.control) { mods |= UInt32(controlKey) }
        if flags.contains(.shift) { mods |= UInt32(shiftKey) }
        let fn = functionKeys[code]
        // Plain keys and Shift alone would type into whatever is in front.
        guard fn != nil || mods & UInt32(cmdKey | optionKey | controlKey) != 0 else { return nil }
        let name = fn ?? namedKeys[code] ?? (event.charactersIgnoringModifiers ?? "").uppercased()
        guard !name.isEmpty, code != kVK_Escape else { return nil }
        return Combo(keyCode: UInt32(code), modifiers: mods, key: name)
    }
}
