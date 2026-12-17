import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: PanelController!
    private let carbonHotkey = CarbonHotkey()
    private let hotkeyMonitor = HotkeyMonitor()

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        controller = PanelController()
        carbonHotkey.onPress = { [weak self] in MainActor.assumeIsolated { self?.controller.toggle() } }
        hotkeyMonitor.onTrigger = { [weak self] in MainActor.assumeIsolated { self?.controller.toggle() } }
        controller.onHotKeyChange = { [weak self] in self?.applyHotkey() }
        // A recorded single-press shortcut is tried with the system before it is saved.
        controller.recorder.register = { [weak self] hotkey in
            guard let self, !hotkey.doubleTap else { return true }
            return self.carbonHotkey.register(hotkey)
        }
        applyHotkey()
        Settings.updateLoginItem()
        if Settings.debugHooks { DebugHooks.shared.start(controller) }
    }

    /// Single presses are registered with the system; double presses and modifier taps are watched with an event
    /// tap, which needs Input Monitoring. Nothing fires while a new shortcut is being recorded.
    private func applyHotkey() {
        let hotkey = Settings.hotkey
        let recording = controller.recorder.recording
        hotkeyMonitor.paused = recording
        if hotkey.doubleTap {
            controller.recorder.activeFailed = false
            carbonHotkey.unregister()
            hotkeyMonitor.doubleTap = hotkey
            // Test launches never raise the permission prompt (the user answers it, not the tests).
            if HotkeyMonitor.hasPermission || !Settings.debugHooks, hotkeyMonitor.start() { return }
            if !Settings.debugHooks { HotkeyMonitor.requestPermission() }
            hotkeyMonitor.startWhenPermitted { [weak self] in self?.controller.refreshHotkey() }
        } else {
            hotkeyMonitor.doubleTap = nil
            hotkeyMonitor.stop()
            if recording { carbonHotkey.unregister() } else {
                // Taken by another app: Settings says so and offers to record another.
                controller.recorder.activeFailed = !carbonHotkey.register(hotkey)
            }
        }
    }

    /// Opening the app again (Finder, Spotlight) shows the panel.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        controller.show()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.saveDraftForQuit()
        ChatSession.shared.flushForQuit()
        Store.shared.flush()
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
