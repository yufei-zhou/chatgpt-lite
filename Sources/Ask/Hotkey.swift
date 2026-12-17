import AppKit
import Carbon.HIToolbox

/// The global shortcut: a key with modifiers pressed once (F18, ⌥Space) or twice in a row (⌘C C), or a modifier key
/// tapped twice on its own (⌘ ⌘). Same model as Sayso's, so the two apps store shortcuts the same way.
struct Hotkey: Codable, Equatable {
    var keyCode: UInt16
    /// Device-independent modifier flags (command, control, option, shift).
    var modifiers: UInt
    var doubleTap: Bool
    /// The key's label as typed, e.g. "X", "Space", "F18".
    var key: String

    /// Stands for "no key": the shortcut is a modifier key on its own.
    static let noKey = UInt16.max

    static let `default` = Hotkey(keyCode: UInt16(kVK_F18), modifiers: 0, doubleTap: false, key: "F18")

    /// A modifier key tapped twice on its own.
    static func modifierTap(_ flag: NSEvent.ModifierFlags) -> Hotkey {
        Hotkey(keyCode: noKey, modifiers: flag.rawValue, doubleTap: true, key: "")
    }

    var isModifierOnly: Bool { keyCode == Self.noKey }

    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers).intersection(Self.relevant) }
    static let relevant: NSEvent.ModifierFlags = [.control, .option, .shift, .command]

    /// Same keys pressed the same way (the label doesn't count).
    func sameKeys(as other: Hotkey) -> Bool {
        keyCode == other.keyCode && flags == other.flags && doubleTap == other.doubleTap
    }

    /// Modifier symbols in the standard macOS order.
    var modifierSymbols: [String] {
        var symbols: [String] = []
        if flags.contains(.control) { symbols.append("⌃") }
        if flags.contains(.option) { symbols.append("⌥") }
        if flags.contains(.shift) { symbols.append("⇧") }
        if flags.contains(.command) { symbols.append("⌘") }
        return symbols
    }

    /// e.g. "F18", "⌘C C", "⌥Space" or "⌘ ⌘".
    var display: String {
        if isModifierOnly { return modifierSymbols.joined() + " " + modifierSymbols.joined() }
        return modifierSymbols.joined() + key + (doubleTap ? " " + key : "")
    }

    /// The same combination as a single press (what the first of two presses does in other apps).
    var single: Hotkey { Hotkey(keyCode: keyCode, modifiers: modifiers, doubleTap: false, key: key) }

    var cgFlags: CGEventFlags {
        var result: CGEventFlags = []
        if flags.contains(.control) { result.insert(.maskControl) }
        if flags.contains(.option) { result.insert(.maskAlternate) }
        if flags.contains(.shift) { result.insert(.maskShift) }
        if flags.contains(.command) { result.insert(.maskCommand) }
        return result
    }

    var carbonModifiers: UInt32 {
        var result: UInt32 = 0
        if flags.contains(.control) { result |= UInt32(controlKey) }
        if flags.contains(.option) { result |= UInt32(optionKey) }
        if flags.contains(.shift) { result |= UInt32(shiftKey) }
        if flags.contains(.command) { result |= UInt32(cmdKey) }
        return result
    }

    static let functionKeys: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7",
        kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14",
        kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]

    private static let namedKeys: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_ANSI_KeypadEnter: "⌤", kVK_Tab: "⇥", kVK_Delete: "⌫",
        kVK_ForwardDelete: "⌦", kVK_Escape: "Esc", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑",
        kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
    ]

    static func isFunctionKey(_ keyCode: UInt16) -> Bool { functionKeys[Int(keyCode)] != nil }

    static func keyName(for event: NSEvent) -> String {
        if let name = functionKeys[Int(event.keyCode)] ?? namedKeys[Int(event.keyCode)] { return name }
        // The key's own character, so ⇧⌘1 reads "⇧⌘1" rather than "⇧⌘!".
        let plain = (event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        return plain.isEmpty ? "Key \(event.keyCode)" : plain.uppercased()
    }
}

// MARK: - Conflicts

struct HotkeyConflict: Equatable {
    enum Level: String { case info, warning, error }
    let level: Level
    let message: String
}

@MainActor
enum HotkeyConflicts {
    /// Common shortcuts inside apps. For a double-press shortcut the first press still reaches the app.
    private static let common: [String: String] = [
        "⌘C": "Copy", "⌘V": "Paste", "⌘X": "Cut", "⌘Z": "Undo", "⌘A": "Select All", "⌘S": "Save",
        "⌘W": "Close Window", "⌘Q": "Quit", "⌘T": "New Tab", "⌘N": "New Window", "⌘F": "Find", "⌘P": "Print",
        "⌘O": "Open", "⌘H": "Hide", "⌘M": "Minimize", "⌘R": "Reload", "⌘L": "Address Bar", "⌘B": "Bold",
        "⌘I": "Italic", "⌘U": "Underline", "⌘E": "Use Selection for Find", "⌘G": "Find Next", "⌘K": "Insert Link",
        "⌘,": "Settings", "⌘⇧Z": "Redo", "⌘⇧T": "Reopen Tab", "⌘⇧N": "New Folder / Private Window",
        "⌃A": "Line Start", "⌃E": "Line End", "⌃K": "Delete to Line End", "⌃D": "Forward Delete",
        "⌃F": "Cursor Right", "⌃B": "Cursor Left", "⌃N": "Next Line", "⌃P": "Previous Line", "⌃H": "Backspace",
        "⌃T": "Transpose", "⌃O": "Insert Line", "⌃Y": "Yank", "⌃C": "Interrupt (Terminal)", "⌃Z": "Suspend (Terminal)",
        "⌃X": "nano / Emacs prefix", "⌃R": "Shell History Search", "⌃L": "Clear Screen (Terminal)", "⌃W": "Delete Word (Terminal)",
        "⌃U": "Delete Line (Terminal)",
    ]
    /// Single presses that do something hard to undo when they slip through as the first of two presses.
    private static let risky: Set<String> = ["⌘Q", "⌘W", "⌘V", "⌘X", "⌘Z", "⌘⇧Z", "⌘P", "⌘N", "⌘T", "⌘R", "⌘H", "⌘M",
                                             "⌃C", "⌃Z", "⌃D", "⌃K", "⌃U", "⌃W", "⌃H", "⌃T"]

    /// Other apps' global shortcuts can't be looked up, but they never reach the recorder either: the other app takes
    /// the press. So only shortcuts of apps whose settings Ask can read are named here.
    static func check(_ hotkey: Hotkey) -> [HotkeyConflict] {
        var result: [HotkeyConflict] = []
        // Both apps get the press, but whichever window opens last takes the focus and Ask's panel closes when it loses
        // focus, so the shortcut ends up doing the other app's thing.
        if let app = otherApp(using: hotkey) {
            result.append(HotkeyConflict(level: .warning, message: "\(app) also uses \(hotkey.display)."))
        }
        if hotkey.isModifierOnly {
            // Only a quick tap with nothing pressed in between counts, so normal shortcuts (⌘C, ⇧A…) never trigger it.
            if hotkey.flags == .shift {
                result.append(HotkeyConflict(level: .info, message: "Tapping ⇧ twice can happen while typing; another key may be safer."))
            }
            return result
        }
        let combo = hotkey.single.display

        if hotkey.flags.intersection([.command, .control, .option]).isEmpty, !Hotkey.isFunctionKey(hotkey.keyCode) {
            return [HotkeyConflict(level: .error, message: "Include ⌘ ⌃ or ⌥ so normal typing can't trigger it.")]
        }
        if let name = systemShortcut(hotkey.single) {
            result.append(HotkeyConflict(level: hotkey.doubleTap ? .warning : .error,
                                         message: hotkey.doubleTap
                                            ? "\(combo) is a system shortcut (\(name)); the first press will trigger it."
                                            : "\(combo) is already a system shortcut (\(name))."))
        }
        if hotkey.doubleTap {
            if let action = common[combo] {
                let level: HotkeyConflict.Level = risky.contains(combo) ? .warning : .info
                result.append(HotkeyConflict(level: level, message: "The first press still reaches the app: \(action)."))
            }
        } else if let action = common[combo] {
            result.append(HotkeyConflict(level: .warning, message: "Overrides \(action) in every app."))
        }
        return result
    }

    /// Other installed apps that answer a global shortcut.
    private static func otherApp(using hotkey: Hotkey) -> String? {
        func installedName(_ id: String) -> String? {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
            let name = FileManager.default.displayName(atPath: url.path)
            return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
        }
        func pref(_ key: String, _ app: String) -> Any? { CFPreferencesCopyAppValue(key as CFString, app as CFString) }

        // ChatGPT Classic's launcher shortcuts, stored by the KeyboardShortcuts library as {"carbonKeyCode":79,"carbonModifiers":0}.
        if !hotkey.doubleTap, let app = installedName("com.openai.chat") {
            for key in ["KeyboardShortcuts_toggleLauncher", "KeyboardShortcuts_toggleAttachedLauncher"] {
                if let json = pref(key, "com.openai.chat") as? String,
                   let saved = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                   (saved["carbonKeyCode"] as? Int) == Int(hotkey.keyCode),
                   (saved["carbonModifiers"] as? Int) == Int(hotkey.carbonModifiers) {
                    return app
                }
            }
        }
        // Sayso stores the same Hotkey format; ⌘ ⌘ until it was changed.
        if let app = installedName("local.nano.Sayso") {
            let saved = (pref("hotkey", "local.nano.Sayso") as? Data).flatMap { try? JSONDecoder().decode(Hotkey.self, from: $0) }
            if (saved ?? .modifierTap(.command)).sameKeys(as: hotkey) { return app }
        }
        if let app = installedName("local.nano.ClaudeTranslate"),
           hotkey.sameKeys(as: Hotkey(keyCode: UInt16(kVK_ANSI_C), modifiers: NSEvent.ModifierFlags.command.rawValue, doubleTap: true, key: "C")) {
            return app
        }
        return nil
    }

    /// Enabled shortcuts from System Settings › Keyboard Shortcuts (Spotlight, input sources, screenshots…).
    private static func systemShortcut(_ hotkey: Hotkey) -> String? {
        var unmanaged: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&unmanaged) == noErr, let array = unmanaged?.takeRetainedValue() as? [[String: Any]] else { return nil }
        for entry in array {
            guard (entry[kHISymbolicHotKeyEnabled as String] as? Bool) == true,
                  let code = (entry[kHISymbolicHotKeyCode as String] as? NSNumber)?.intValue,
                  let mods = (entry[kHISymbolicHotKeyModifiers as String] as? NSNumber)?.uint32Value,
                  code == Int(hotkey.keyCode),
                  mods & UInt32(cmdKey | optionKey | controlKey | shiftKey) == hotkey.carbonModifiers else { continue }
            return knownSystemName(code: code, modifiers: mods) ?? "System Settings › Keyboard Shortcuts"
        }
        return nil
    }

    private static func knownSystemName(code: Int, modifiers: UInt32) -> String? {
        switch (code, modifiers) {
        case (kVK_Space, UInt32(cmdKey)): "Spotlight"
        case (kVK_Space, UInt32(controlKey)): "Input Source"
        case (kVK_Space, UInt32(controlKey | cmdKey)): "Emoji & Symbols"
        case (kVK_ANSI_3, UInt32(cmdKey | shiftKey)), (kVK_ANSI_4, UInt32(cmdKey | shiftKey)), (kVK_ANSI_5, UInt32(cmdKey | shiftKey)): "Screenshot"
        case (kVK_ANSI_Q, UInt32(controlKey | cmdKey)): "Lock Screen"
        default: nil
        }
    }
}

// MARK: - Recorder

/// Records a new shortcut from the settings page, as in Sayso: click the field, then press the shortcut. Press the same
/// keys twice quickly for a double press (⌘C C), or tap ⌘ ⌥ ⌃ ⇧ twice on its own. Esc or a click cancels.
/// Shortcuts that can't work are refused with the reason; risky ones are saved with a warning.
@MainActor
final class HotkeyRecorder {
    /// What the field shows changed.
    var onChange: (() -> Void)?
    /// Recording started or stopped, or a new shortcut was saved: the registered shortcut has to follow.
    var onApply: (() -> Void)?
    /// Tries a newly recorded shortcut with the system: false if it can't be had (another app holds it). Set by the
    /// app; a shortcut is saved only once it works, so a refused one never replaces the one in use.
    var register: ((Hotkey) -> Bool)?
    /// The shortcut in use could not be registered (when the app started, or after a change elsewhere).
    var activeFailed = false { didSet { if activeFailed != oldValue { onChange?() } } }
    static let takenMessage = "Another app is using this shortcut. Choose another."

    private(set) var recording = false
    private var held: NSEvent.ModifierFlags = []
    private var pending: Hotkey?
    private var refused: (hotkey: Hotkey, conflicts: [HotkeyConflict])?
    private var monitor: Any?
    private var finishWork: DispatchWorkItem?
    /// When a click ended the recording: the same click then reaches the field and must not start a new one.
    private var stoppedByClick = Date.distantPast
    /// Recording a modifier tapped on its own: when it went down, and the previous clean tap.
    private var modifierDown: (flag: NSEvent.ModifierFlags, time: Date)?
    private var modifierTap: (flag: NSEvent.ModifierFlags, time: Date)?

    /// A click on the field.
    func toggle() {
        if recording { stop() } else if Date().timeIntervalSince(stoppedByClick) > 0.3 { start() }
    }

    func start() {
        guard !recording else { return }
        refused = nil
        pending = nil
        held = []
        recording = true
        // Local monitors run on the main thread, before the panel's own key handling.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .leftMouseDown]) { [weak self] event in
            // Not `self?.handle(event) ?? event`: that hands a used-up event (nil) on to the window after all. The
            // settings page is a web view, which sends a key it has no use for through the app a second time, so
            // one press was recorded as two.
            guard let self else { return event }
            return self.handle(event)
        }
        onApply?()
        onChange?()
    }

    func stop() {
        guard recording else { return }
        finishWork?.cancel()
        modifierDown = nil
        modifierTap = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
        pending = nil
        held = []
        onApply?()
        onChange?()
    }

    func reset() {
        stop()
        refused = nil
        Settings.hotkey = .default
        onApply?()
        onChange?()
    }

    /// Returns nil for events the recorder used up.
    private func handle(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .leftMouseDown:
            stoppedByClick = Date()
            stop()
            return event
        case .flagsChanged:
            let now = event.modifierFlags.intersection(Hotkey.relevant)
            let single = [NSEvent.ModifierFlags.command, .control, .option, .shift].first { $0 == now }
            if held.isEmpty, let single {
                modifierDown = (single, Date())
            } else if now.isEmpty, let down = modifierDown, held == down.flag, Date().timeIntervalSince(down.time) < 0.4 {
                // A clean tap of one modifier; two in a row record "that modifier, twice".
                if let tap = modifierTap, tap.flag == down.flag, Date().timeIntervalSince(tap.time) < 0.45 {
                    held = []
                    commit(.modifierTap(down.flag))
                    return nil
                }
                modifierTap = (down.flag, Date())
                modifierDown = nil
            } else {
                modifierDown = nil
            }
            held = now
            onChange?()
            return nil
        default:
            break
        }
        let flags = event.modifierFlags.intersection(Hotkey.relevant)
        modifierDown = nil
        modifierTap = nil
        if Int(event.keyCode) == kVK_Escape, flags.isEmpty { stop(); return nil }
        guard !event.isARepeat else { return nil }
        let candidate = Hotkey(keyCode: event.keyCode, modifiers: flags.rawValue, doubleTap: false, key: Hotkey.keyName(for: event))
        if let first = pending, first.keyCode == candidate.keyCode, first.modifiers == candidate.modifiers {
            var double = candidate
            double.doubleTap = true
            commit(double)
        } else {
            pending = candidate
            finishWork?.cancel()
            let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.commit(candidate) } }
            finishWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
            onChange?()
        }
        return nil
    }

    func commit(_ hotkey: Hotkey) {
        finishWork?.cancel()
        var found = HotkeyConflicts.check(hotkey)
        if !found.contains(where: { $0.level == .error }), let register, !register(hotkey) {
            found = [HotkeyConflict(level: .error, message: Self.takenMessage)]
        }
        if found.contains(where: { $0.level == .error }) {
            refused = (hotkey, found)
            // Show why for a moment, then go back to the shortcut that is really in use.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.refused?.hotkey == hotkey, !self.recording else { return }
                    self.refused = nil
                    self.onChange?()
                }
            }
        } else {
            refused = nil
            Settings.hotkey = hotkey
        }
        stop()
    }

    /// What the settings page shows: the field's keys, notes under it, and the reset button.
    func state() -> [String: Any] {
        let current = Settings.hotkey
        let shown: Hotkey? = recording ? pending : (refused?.hotkey ?? current)
        var conflicts = recording ? [] : (refused?.conflicts ?? HotkeyConflicts.check(current))
        if !recording, refused == nil, activeFailed { conflicts.insert(HotkeyConflict(level: .error, message: Self.takenMessage), at: 0) }
        var caps: Any = NSNull()
        if let shown {
            caps = ["mods": shown.modifierSymbols, "key": shown.key, "double": shown.doubleTap] as [String: Any]
        } else if !held.isEmpty {
            caps = ["mods": Hotkey(keyCode: 0, modifiers: held.rawValue, doubleTap: false, key: "").modifierSymbols, "key": "", "double": false] as [String: Any]
        }
        return [
            "recording": recording,
            "refused": refused != nil,
            "caps": caps,
            "notes": conflicts.filter { $0.level != .info }.map { ["level": $0.level.rawValue, "text": $0.message] },
            "info": conflicts.first { $0.level == .info }?.message ?? NSNull(),
            "reset": current != .default && !recording && refused == nil ? "Reset to \(Hotkey.default.display)" : NSNull(),
            "permission": !recording && current.doubleTap && !HotkeyMonitor.hasPermission,
            "tip": "Click, then press a shortcut. Press it twice for a double press, or tap ⌘, ⌥, ⌃ or ⇧ twice on its own.",
        ]
    }
}
