import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: PanelController!
    /// A test launch registers no shortcut with the system.
    private let carbonHotkey = CarbonHotkey(system: Settings.debugHooks ? .pretend : nil)
    private let hotkeyMonitor = HotkeyMonitor()

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        controller = PanelController()
        carbonHotkey.onPress = { [weak self] in MainActor.assumeIsolated { self?.controller.toggle() } }
        hotkeyMonitor.onTrigger = { [weak self] in MainActor.assumeIsolated { self?.controller.toggle() } }
        // The recorder changes the shortcut through these two, once per change; a shortcut is saved only when the
        // system has it.
        controller.recorder.register = { [weak self] hotkey in self?.activate(hotkey) ?? false }
        controller.recorder.suspend = { [weak self] in self?.suspendHotkey() }
        // Taken by another app: Settings says so and offers to record another.
        controller.recorder.activeFailed = !activate(Settings.hotkey)
        Settings.updateLoginItem()
        if Settings.debugHooks { DebugHooks.shared.start(controller) }
    }

    /// Makes the shortcut the one that opens the window. Single presses are registered with the system; double
    /// presses and modifier taps are watched with an event tap, which needs Input Monitoring. False when the system
    /// won't register it: what opened the window until now still does then.
    private func activate(_ hotkey: Hotkey) -> Bool {
        if hotkey.doubleTap {
            carbonHotkey.unregister()
            hotkeyMonitor.doubleTap = hotkey
            hotkeyMonitor.paused = false
            // Test launches never raise the permission prompt (the user answers it, not the tests).
            if HotkeyMonitor.hasPermission || !Settings.debugHooks, hotkeyMonitor.start() { return true }
            if !Settings.debugHooks { HotkeyMonitor.requestPermission() }
            hotkeyMonitor.startWhenPermitted { [weak self] in self?.controller.refreshHotkey() }
            return true
        }
        guard carbonHotkey.register(hotkey) else { return false }
        hotkeyMonitor.doubleTap = nil
        hotkeyMonitor.stop()
        hotkeyMonitor.paused = false
        return true
    }

    /// Nothing fires while a new shortcut is being recorded, and the keys of the one in use can be recorded.
    private func suspendHotkey() {
        hotkeyMonitor.paused = true
        carbonHotkey.unregister()
    }

    /// Opening the app again (Finder, Spotlight) shows the panel.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        controller.show()
        return false
    }

    /// Quit goes ahead once everything is on disk. If something of the user's can't be written, they are asked
    /// first; staying shows the window with it.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        controller.readyToQuit(ask: Self.askBeforeQuitting) ? .terminateNow : .terminateCancel
    }

    /// For test launches: the answers given to the question instead of a dialog, in turn (then "quit"), and what
    /// was asked.
    static var scriptedQuitAnswers: [PanelController.QuitAnswer] = []
    static var quitQuestions: [String] = []

    private static func askBeforeQuitting(_ what: String) -> PanelController.QuitAnswer {
        quitQuestions.append(what)
        if Settings.debugHooks { return scriptedQuitAnswers.isEmpty ? .quit : scriptedQuitAnswers.removeFirst() }
        let alert = quitAlert(what)
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .tryAgain
        case .alertSecondButtonReturn: return .quit
        default: return .stay
        }
    }

    /// The question asked before a quit that would lose something.
    static func quitAlert(_ what: String) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Couldn't save \(what) to disk."
        alert.informativeText = "What isn't saved will be lost if you quit now."
        alert.addButton(withTitle: "Try Again")
        alert.addButton(withTitle: "Quit Anyway")
        alert.addButton(withTitle: "Cancel")
        return alert
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.saveForQuit()
    }

    /// Never shown (no menu bar), but gives the text system its standard edit commands.
    private func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit ChatGPT Lite", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }
}
