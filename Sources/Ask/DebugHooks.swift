import AppKit
import WebKit

/// Test-only control channel (enabled with `defaults write local.nano.ChatGPTLite debugHooks -bool true`).
/// Drop JSON files named cmd-*.json into <data>/debug; results are written as out-*.json.
/// Lets tests drive the panel without taking keyboard focus from the user or touching the clipboard.
@MainActor
final class DebugHooks {
    static let shared = DebugHooks()
    private var timer: Timer?
    private var traceSamples: [[Double]] = []
    private var traceWall: Double = 0
    private var traceSubmit: Double = 0
    private weak var controller: PanelController?
    private let dir = Store.shared.root.appendingPathComponent("debug", isDirectory: true)

    func start(_ c: PanelController) {
        controller = c
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    private func poll() {
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("cmd-") && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for f in files {
            let data = try? Data(contentsOf: f)
            try? FileManager.default.removeItem(at: f)
            guard let data, let cmd = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let name = f.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "cmd-", with: "")
            run(cmd) { [weak self] result in
                guard let self else { return }
                let out = self.dir.appendingPathComponent("out-\(name).json")
                if let d = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
                    try? d.write(to: out, options: .atomic)
                }
            }
        }
    }

    private func run(_ cmd: [String: Any], done: @escaping ([String: Any]) -> Void) {
        guard let c = controller else { done(["error": "no controller"]); return }
        let op = cmd["cmd"] as? String ?? ""
        switch op {
        case "show":
            c.show(makeKey: cmd["key"] as? Bool ?? false)
        case "hide":
            c.hide()
        case "text":
            c.composer.text = cmd["value"] as? String ?? ""
        case "image":
            if let p = cmd["path"] as? String, let d = try? Data(contentsOf: URL(fileURLWithPath: p)) { c.composer.addImages(from: [d]) }
        case "images":
            // Several pictures in one import, as one paste or drop brings them (some of them may not be pictures).
            c.composer.addImages(from: (cmd["paths"] as? [String] ?? []).compactMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) })
        case "removeImage":
            // What the remove button of the picture at "index" does.
            let i = cmd["index"] as? Int ?? 0
            if c.composer.images.indices.contains(i) { c.composer.removeImage(c.composer.images[i]) }
        case "undo", "redo":
            // The Edit menu's Undo and Redo, starting where the menu's action starts: at whatever has the keyboard
            // in this window, and on up from there. (The menu itself sends them to the key window, which a window
            // under test never is.)
            done(["taken": c.panel.firstResponder?.tryToPerform(Selector((op + ":")), with: nil) ?? false])
            return
        case "submit":
            c.composer.onSubmit?()
        case "new":
            c.newChat()
        case "provider":
            c.toggleProvider(back: cmd["back"] as? Bool ?? false)
        case "history":
            c.showHistory()
        case "settings":
            c.showSettings()
        case "chat":
            c.showChat()
        case "key":
            // Synthesized key event delivered straight to the panel (never posted system-wide). With "post", it is
            // queued in this app instead, so event monitors (the shortcut recorder) see it; "type": "flags" makes a
            // modifier change (keyCode 55 ⌘, 58 ⌥, 59 ⌃, 56 ⇧).
            let code = UInt16(cmd["code"] as? Int ?? 0)
            var flags: NSEvent.ModifierFlags = []
            for m in (cmd["mods"] as? [String] ?? []) {
                switch m { case "cmd": flags.insert(.command); case "shift": flags.insert(.shift); case "opt": flags.insert(.option); case "ctrl": flags.insert(.control); default: break }
            }
            let isFlags = (cmd["type"] as? String) == "flags"
            let chars = isFlags ? "" : cmd["chars"] as? String ?? ""
            if let e = NSEvent.keyEvent(with: isFlags ? .flagsChanged : .keyDown, location: .zero, modifierFlags: flags,
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: c.panel.windowNumber, context: nil, characters: chars,
                                        charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
                if cmd["post"] as? Bool == true { NSApp.postEvent(e, atStart: false) } else { c.panel.sendEvent(e) }
            }
        case "keys":
            // A timed sequence of queued key events: {"events": [{"code":, "mods":, "chars":, "type":}], "gap": ms}.
            let events = cmd["events"] as? [[String: Any]] ?? []
            let gap = (cmd["gap"] as? Double ?? 120) / 1000
            for (i, ev) in events.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + gap * Double(i)) {
                    var flags: NSEvent.ModifierFlags = []
                    for m in (ev["mods"] as? [String] ?? []) {
                        switch m { case "cmd": flags.insert(.command); case "shift": flags.insert(.shift); case "opt": flags.insert(.option); case "ctrl": flags.insert(.control); default: break }
                    }
                    let isFlags = (ev["type"] as? String) == "flags"
                    let chars = isFlags ? "" : ev["chars"] as? String ?? ""
                    if let e = NSEvent.keyEvent(with: isFlags ? .flagsChanged : .keyDown, location: .zero, modifierFlags: flags,
                                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: c.panel.windowNumber,
                                                context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false,
                                                keyCode: UInt16(ev["code"] as? Int ?? 0)) {
                        NSApp.postEvent(e, atStart: false)
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + gap * Double(events.count) + 0.7) {
                MainActor.assumeIsolated { done(c.recorder.state().merging(c.debugState()) { a, _ in a }) }
            }
            return
        case "hotkey":
            switch cmd["action"] as? String {
            case "toggle": c.recorder.toggle()
            case "reset": c.recorder.reset()
            default: break
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                MainActor.assumeIsolated { done(c.recorder.state().merging(c.debugState()) { a, _ in a }) }
            }
            return
        case "appearance":
            switch cmd["value"] as? String {
            case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
            case "light": NSApp.appearance = NSAppearance(named: .aqua)
            default: NSApp.appearance = nil
            }
        case "js":
            c.transcript.evaluate(cmd["code"] as? String ?? "") { r in
                done(["result": r.map { "\($0)" } ?? "nil"])
            }
            return
        case "snapshot":
            let path = cmd["path"] as? String ?? dir.appendingPathComponent("snapshot.png").path
            let cfg = WKSnapshotConfiguration()
            c.transcript.webView.takeSnapshot(with: cfg) { img, err in
                if let img, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: path))
                    done(["path": path])
                } else {
                    done(["error": err?.localizedDescription ?? "snapshot failed"])
                }
            }
            return
        case "bg":
            c.setBackground(cmd["style"] as? String ?? "frosted", tint: (cmd["tint"] as? Double).map { CGFloat($0) })
        case "pasteTest":
            // Feeds the composer's ⌘V path a private, uniquely named pasteboard; the user's clipboard is never touched.
            let pb = NSPasteboard(name: NSPasteboard.Name("local.nano.ChatGPTLite.test.\(UUID().uuidString)"))
            pb.clearContents()
            if let f = cmd["fileURL"] as? String {
                pb.writeObjects([NSURL(fileURLWithPath: f)])
                pb.setString((f as NSString).lastPathComponent, forType: .string)
            } else {
                let item = NSPasteboardItem()
                for (k, v) in cmd where k != "cmd" {
                    guard let v = v as? String else { continue }
                    switch k {
                    case "string": item.setString(v, forType: .string)
                    case "png": item.setData((try? Data(contentsOf: URL(fileURLWithPath: v))) ?? Data(), forType: .png)
                    case "tiff": item.setData((try? Data(contentsOf: URL(fileURLWithPath: v))) ?? Data(), forType: .tiff)
                    case "heic": item.setData((try? Data(contentsOf: URL(fileURLWithPath: v))) ?? Data(), forType: NSPasteboard.PasteboardType("public.heic"))
                    case "jpeg": item.setData((try? Data(contentsOf: URL(fileURLWithPath: v))) ?? Data(), forType: NSPasteboard.PasteboardType("public.jpeg"))
                    default: break
                    }
                }
                pb.writeObjects([item])
            }
            let before = c.composer.images.count
            let handled = c.composer.pasteImages(from: pb)
            let added = c.composer.images.dropFirst(before).map { ["mime": $0.mime, "w": $0.width, "h": $0.height] as [String: Any] }
            pb.releaseGlobally()
            c.composer.setImages([])
            done(["handled": handled, "added": added])
            return
        case "mark":
            // What an input method does while a word is being composed, then on commit.
            let v = cmd["value"] as? String ?? ""
            c.composer.textView.setMarkedText(v, selectedRange: NSRange(location: (v as NSString).length, length: 0),
                                              replacementRange: NSRange(location: NSNotFound, length: 0))
        case "commit":
            c.composer.textView.insertText(cmd["value"] as? String ?? "", replacementRange: NSRange(location: NSNotFound, length: 0))
        case "composer":
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                MainActor.assumeIsolated { done(c.composer.debugGeometry()) }
            }
            return
        case "searchDelay":
            Store.shared.debugSearchDelay = cmd["seconds"] as? Double ?? 0
        case "quit":
            // The real quit path (applicationShouldTerminate, applicationWillTerminate), a moment after answering.
            // "answers": what the question about unsaved work is answered with, in turn ("again", "stay", "quit").
            AppDelegate.scriptedQuitAnswers = (cmd["answers"] as? [String] ?? []).map {
                $0 == "again" ? .tryAgain : $0 == "stay" ? .stay : .quit
            }
            // "wait": only the answers are set, for a quit that is asked for from outside (an install script).
            if cmd["wait"] as? Bool == true { done(["waiting": true]); return }
            done(["quitting": true])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { NSApp.terminate(nil) }
            return
        case "quitAlert":
            // The question a quit asks, drawn into a picture without ever being on screen (so as a window that is
            // not the active one). The window's frame view is what draws all of it: the content view alone leaves
            // out the words and the buttons.
            let alert = AppDelegate.quitAlert(cmd["what"] as? String ?? "your draft")
            if cmd["dark"] as? Bool == true { alert.window.appearance = NSAppearance(named: .darkAqua) }
            alert.layout()
            if let content = alert.window.contentView, let path = cmd["path"] as? String {
                let view = content.superview ?? content
                if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
            }
        case "click":
            // A press and release of the mouse button at a point of the window (from its top left), delivered
            // straight to the panel as a real click is; never posted system-wide, and the pointer stays put.
            let p = NSPoint(x: cmd["x"] as? Double ?? 0, y: Double(c.panel.frame.height) - (cmd["y"] as? Double ?? 0))
            let hit = c.panel.contentView?.hitTest(p)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: c.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                              pressure: type == .leftMouseDown ? 1 : 0) {
                    if cmd["post"] as? Bool == true { NSApp.postEvent(e, atStart: false) } else { c.panel.sendEvent(e) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                MainActor.assumeIsolated {
                    done(c.debugState().merging(["hit": hit.map { String(describing: type(of: $0)) } ?? "nil"]) { a, _ in a })
                }
            }
            return
        case "focusPage":
            // As after a real click on the answer: the page has the keyboard.
            c.panel.makeFirstResponder(c.transcript.webView)
        case "thumbPoint":
            // The pointer at a point of the thumbnail row (its own coordinates): which image is in front, and
            // whether a click there would hit that image's remove button.
            let p = NSPoint(x: cmd["x"] as? Double ?? 0, y: cmd["y"] as? Double ?? 0)
            done(c.composer.debugThumbPoint(p))
            return
        case "pagePoint":
            // A point of the page (CSS pixels from its top left): which view a click there reaches.
            let wv = c.transcript.webView
            let p = NSPoint(x: cmd["x"] as? Double ?? 0, y: cmd["y"] as? Double ?? 0)
            let local = wv.isFlipped ? p : NSPoint(x: p.x, y: wv.bounds.height - p.y)
            let hit = c.panel.contentView?.hitTest(wv.convert(local, to: nil))
            done(["hit": hit.map { String(describing: type(of: $0)) } ?? "nil",
                  "reachesPage": hit.map { $0 === wv || $0.isDescendant(of: wv) } ?? false])
            return
        case "stripScroll":
            // A scroll-wheel turn over the drag strip, in lines (positive scrolls the content up).
            let lines = Int32(cmd["lines"] as? Int ?? 3)
            if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -lines, wheel2: 0, wheel3: 0),
               let e = NSEvent(cgEvent: cg) {
                c.dragStrip.scrollWheel(with: e)
            }
        case "trace":
            // Samples the window's height as often as the main thread lets it, for a while: gaps are main-thread
            // stalls, and the heights show how the window grows. Read back with traceResult.
            traceSamples = []
            let start = ProcessInfo.processInfo.systemUptime
            let secs = cmd["seconds"] as? Double ?? 1
            let t = Timer(timeInterval: 1.0 / 240, repeats: true) { [weak self, weak c] timer in
                MainActor.assumeIsolated {
                    guard let self, let c else { timer.invalidate(); return }
                    let now = ProcessInfo.processInfo.systemUptime
                    self.traceSamples.append([(now - start) * 1000, Double(c.panel.frame.height), c.card.isHidden ? 0 : 1])
                    if now - start > secs { timer.invalidate() }
                }
            }
            RunLoop.main.add(t, forMode: .common)
            traceWall = Date().timeIntervalSince1970 * 1000
            if cmd["submit"] as? Bool == true {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    MainActor.assumeIsolated {
                        self.traceSubmit = (ProcessInfo.processInfo.systemUptime - start) * 1000
                        c.composer.onSubmit?()
                    }
                }
            }
        case "windowState":
            done(["visible": c.panel.isVisible, "occluded": !c.panel.occlusionState.contains(.visible),
                  "onActiveSpace": c.panel.isOnActiveSpace, "screenAsleep": CGDisplayIsAsleep(CGMainDisplayID()) != 0])
            return
        case "traceResult":
            done(["samples": traceSamples, "wall": traceWall, "submitAt": traceSubmit])
            return
        case "deleteKey":
            Keychain.deleteKeys()
        case "state":
            break
        default:
            done(["error": "unknown command \(op)"])
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            MainActor.assumeIsolated { done(c.debugState()) }
        }
    }
}
