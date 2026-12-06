import Cocoa
import Carbon.HIToolbox

/// The global key that grows the camera bubble to presenter size and back. It is only live while the
/// bubble is showing (placing it, or recording), so it never takes the key from other apps otherwise.
/// Default: tap right ⌥ on its own, one finger. A right-side modifier tapped alone does nothing in macOS
/// or common apps, and ⌥ with another key (accents, shortcuts) cancels it. A chord like ⌃⌥⌘C also works.
enum SpotlightShortcut {
    struct Combo: Equatable {
        var keyCode: UInt32
        /// Carbon modifier bits (cmdKey, optionKey, controlKey, shiftKey).
        var modifiers: UInt32
        var key: String

        var display: String {
            var s = ""
            if let side = Self.sides[Int(keyCode)], modifiers == 0 { return "Right " + side }
            if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
            if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
            if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
            if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
            return s + key
        }

        /// A right-side modifier tapped alone, seen by the app's event tap instead of a Carbon hotkey.
        var isSideTap: Bool { modifiers == 0 && Self.sides[Int(keyCode)] != nil }

        static let sides: [Int: String] = [kVK_RightOption: "⌥", kVK_RightCommand: "⌘",
                                           kVK_RightControl: "⌃", kVK_RightShift: "⇧"]
    }

    static let defaultCombo = Combo(keyCode: UInt32(kVK_RightOption), modifiers: 0, key: "⌥")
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
            if isRegistered { unregister(); register() }
        }
    }

    private static var ref: EventHotKeyRef?
    private static var handler: EventHandlerRef?
    private static var sideTapArmed = false
    /// True while the key is live (the bubble is showing and nothing else holds the combo).
    static var isRegistered: Bool { ref != nil || sideTapArmed }

    /// From the app's event tap: a right-side modifier was pressed and let go with nothing else.
    static func sideTapped(keyCode: Int) {
        guard sideTapArmed, Int(combo.keyCode) == keyCode, CameraBubble.shared.isShowing else { return }
        CameraBubble.shared.toggleSpotlight()
    }

    static func register() {
        guard ref == nil, !sideTapArmed else { return }
        if combo.isSideTap { sideTapArmed = true; return }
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
        sideTapArmed = false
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
        alert.informativeText = "Tap one right-side key (⌥, ⌘, ⌃ or ⇧) on its own, or press a combination. It works while the camera bubble shows."
        let field = NSTextField(labelWithString: picked.display)
        field.font = .systemFont(ofSize: 22, weight: .medium)
        field.alignment = .center
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 32)
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Default")
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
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
        if event.type == .flagsChanged {
            // A right-side modifier going down on its own.
            guard let side = Combo.sides[code],
                  [NSEvent.ModifierFlags.command, .option, .control, .shift, .function]
                      .filter({ flags.contains($0) }).count == 1,
                  !flags.intersection([.command, .option, .control, .shift]).isEmpty else { return nil }
            return Combo(keyCode: UInt32(code), modifiers: 0, key: side)
        }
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
