import AppKit

/// Borderless, non-activating floating panel: it takes keyboard focus without activating the app,
/// so the app you were in stays frontmost and the menu bar doesn't change.
final class Panel: NSPanel {
    var keyHandler: ((NSEvent) -> Bool)?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 440, height: 68),
                   styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .modalPanel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isReleasedWhenClosed = false
        animationBehavior = .none
        becomesKeyOnlyIfNeeded = false
        // Said outright, this also covers the see-through seam between the window's two pieces: a click there is a
        // click on the window, not on whatever lies behind it.
        ignoresMouseEvents = false
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, keyHandler?(event) == true { return }
        super.sendEvent(event)
    }
}

final class FlippedView: NSView {
    /// Called whenever the view changes size, so its owner can keep the contents pinned while the window animates.
    var onResize: (() -> Void)?
    override var isFlipped: Bool { true }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        onResize?()
    }
}

@MainActor
final class PanelController: NSObject, NSWindowDelegate, ChatSessionDelegate {
    enum Mode { case chat, history, settings }

    let panel = Panel()
    private let container = FlippedView()
    /// The window is two white pieces, neither inside the other: the input bar at the bottom and, opening above
    /// it, the card with everything that is read (answers, history, settings). On its own the bar is a capsule.
    /// Together they are one rounded card cut in two by a narrow seam: the outer corners keep the full radius and
    /// the corners along the seam are small, so the two read as one thing.
    private let bar: SurfaceView
    private(set) var card: SurfaceView
    let transcript = TranscriptView()
    let dragStrip = DragStrip()
    let composer = ComposerView()
    private let session = ChatSession.shared

    private(set) var mode: Mode = .chat
    /// Heights the composer and the transcript have once the window reaches its size.
    private var composerH: CGFloat = 0
    private var transcriptH: CGFloat = 0
    private var shownFull: Bool?
    private var animatingTo: NSRect?
    private var historyItems: [ConversationSummary] = []
    private var historyPending = false
    private var openWhenListed = false
    private var historySel = 0
    /// The search whose results are on screen; a hover or click on a list an unanswered search will replace is ignored.
    private var listedGeneration = 0
    /// The question being written while the input box shows something else (the history search, or a key being
    /// entered). The box holds it only in its chat mode; `setComposerMode` moves it in and out.
    private var chatDraftText = ""
    private var chatDraftImages: [ImageRef] = []
    private var switchingComposer = false
    private var editingTurn: UUID?
    private var wantVisible = false
    /// When the panel last took the keyboard, and whether it already took it back once since.
    private var keyTakenAt: TimeInterval = 0
    private var keyRetaken = false
    private var firstLoadDone = false
    private var draftTimer: Timer?
    private var searchGeneration = 0

    var onHotKeyChange: (() -> Void)?
    let recorder = HotkeyRecorder()

    // Geometry (points), matched to Classic's 440×540 card. The window has two sizes only: the input bar on its own
    // for a chat with no question yet, and the full card for everything else.
    let width: CGFloat = 440
    let fullHeight: CGFloat = 540
    private let radius: CGFloat = 28
    private let seamRadius: CGFloat = 9
    private let gap: CGFloat = 5

    override init() {
        bar = SurfaceView(radius: radius)
        card = SurfaceView(radius: radius)
        super.init()
        panel.contentView = container
        container.onResize = { [weak self] in self?.placeSubviews() }
        container.addSubview(card)
        container.addSubview(bar)
        card.content.onResize = { [weak self] in self?.placeTranscript() }
        card.content.addSubview(transcript)
        dragStrip.scrollTarget = transcript.webView
        card.content.addSubview(dragStrip)
        composer.frame = bar.content.bounds
        composer.autoresizingMask = [.width, .height]
        bar.content.addSubview(composer)
        card.isHidden = true
        panel.delegate = self
        panel.keyHandler = { [weak self] e in self?.handleKey(e) ?? false }

        transcript.onMessage = { [weak self] type, body in self?.handleMessage(type, body) }

        composer.onSubmit = { [weak self] in self?.submit() }
        composer.onChange = { [weak self] in self?.composerChanged() }
        composer.onComposing = { [weak self] in
            guard let self, self.composerVisible else { return }
            self.relayout()
        }
        composer.onKey = { [weak self] e in self?.composerKey(e) ?? false }
        recorder.onChange = { [weak self] in self?.refreshHotkey() }
        recorder.onApply = { [weak self] in self?.onHotKeyChange?() }

        session.delegate = self
        composer.onProviderToggle = { [weak self] in self?.toggleProvider() }
        composer.provider = Store.shared.state.provider ?? .openai
        restoreDraft()
        Store.shared.onSaveProblem = { [weak self] in self?.showSaveProblem() }
        askForKeyIfMissing()
        relayout()
        sweepImages()
    }

    /// Images in use: the question being written (shown or kept aside) and the conversations open in memory.
    private func imagesInUse() -> Set<String> {
        Set((composer.images + chatDraftImages).map(\.id)).union(session.imagesInUse())
    }

    private func sweepImages() {
        Store.shared.sweepImages(attached: imagesInUse())
    }

    /// Kept for the debug channel; the surfaces have fixed colours now.
    func setBackground(_ kind: String, tint: CGFloat? = nil) {
        panel.invalidateShadow()
    }

    // MARK: Show / hide

    var isShown: Bool { panel.isVisible && wantVisible }

    func toggle() {
        if isShown && panel.isKeyWindow { hide() } else { show() }
    }

    func show(makeKey: Bool = true) {
        wantVisible = true
        if mode == .chat { askForKeyIfMissing() }
        positionIfNeeded()
        relayout()
        if !panel.isVisible { panel.alphaValue = 0 }
        panel.orderFrontRegardless()
        if makeKey {
            panel.makeKey()
            keyTakenAt = ProcessInfo.processInfo.systemUptime
            keyRetaken = false
        }
        if mode == .settings { panel.makeFirstResponder(transcript.webView) } else { composer.focus() }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            panel.animator().alphaValue = 1
        }
    }

    func hide() {
        guard wantVisible else { return }
        wantVisible = false
        if mode != .chat { showChat() }
        transcript.call("closeOverlay")
        saveDraftNow()
        sweepImages()
        transcript.evaluate("Ask.scrollY()") { y in
            if let y = y as? Double { Store.shared.state.scrollY = y; Store.shared.saveState() }
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.1
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.wantVisible else { return }
                self.panel.orderOut(nil)
                self.panel.alphaValue = 1
            }
        })
    }

    func windowDidResignKey(_ notification: Notification) {
        guard wantVisible else { return }
        // Right after the panel opens, macOS sometimes hands the keyboard straight back to the app in front although
        // nothing was clicked (about every other first open after launch). Take it back once instead of closing.
        let justOpened = ProcessInfo.processInfo.systemUptime - keyTakenAt < 0.5
        // A click, or ⌘Tab and the like; the shortcut's own modifiers may still be held.
        let modifiers = NSEvent.modifierFlags.intersection([.command, .control, .option]).subtracting(Settings.hotkey.flags)
        let userAction = NSEvent.pressedMouseButtons != 0 || !modifiers.isEmpty
        if justOpened, !keyRetaken, !userAction {
            keyRetaken = true
            // Taking it back inside this callback doesn't stick; a moment later it does.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.wantVisible, !self.panel.isKeyWindow else { return }
                self.panel.makeKey()
            }
            return
        }
        // A click elsewhere closes the panel. Answers keep streaming in the background.
        hide()
    }

    func windowDidMove(_ notification: Notification) {
        // Only remember positions the user dragged to, not automatic adjustments.
        guard NSEvent.pressedMouseButtons & 1 != 0, animatingTo == nil else { return }
        Settings.panelBottomLeft = panel.frame.origin
    }

    // MARK: ChatGPT, Claude or Gemini

    /// Who the next question goes to. The switch on the input bar (or Tab) changes it at any point and it stays as
    /// set, new chats included; opening an earlier conversation continues with whoever answered it last.
    private(set) var provider: Provider {
        get { composer.provider }
        set {
            composer.provider = newValue
            guard Store.shared.state.provider != newValue else { return }
            Store.shared.state.provider = newValue
            Store.shared.saveState()
        }
    }

    /// The input bar asks for the chosen service's key when there is none yet.
    private func askForKeyIfMissing() {
        guard composer.mode != .key, !Keychain.hasKey(provider) else { return }
        composer.keyProvider = provider
        setComposerMode(.key)
    }

    /// The input bar as the chat wants it: the question field, or the key field while the chosen service has no key.
    private func resetComposerForChat() {
        composer.keyProvider = provider
        setComposerMode(Keychain.hasKey(provider) ? .chat : .key)
    }

    /// Switches what the input box shows. The question being written (text and images) is put aside when the box
    /// leaves its chat mode and comes back when it returns, so a search, a key or a switch between services never
    /// loses it or takes its place.
    private func setComposerMode(_ m: ComposerView.Mode) {
        guard composer.mode != m else { return }
        switchingComposer = true
        defer { switchingComposer = false }
        if composer.mode == .chat {
            chatDraftText = composer.committedText
            chatDraftImages = composer.images
        }
        composer.mode = m
        if m == .chat {
            composer.setImages(chatDraftImages)
            composer.text = chatDraftText
        } else {
            composer.setImages([])
            if m == .search { composer.text = "" }
        }
    }

    /// Steps the switch on: ChatGPT, Claude, Gemini and round again (the other way with `back`).
    func toggleProvider(back: Bool = false) {
        guard mode == .chat else { return }
        provider = back ? provider.previous : provider.next
        resetComposerForChat()
        relayout()
        composer.focus()
    }

    // MARK: Geometry

    /// Bottom-left corner of the window: the input box sits here and the card opens upward from it.
    private var anchor: NSPoint {
        if let p = Settings.panelBottomLeft, NSScreen.screens.contains(where: { $0.frame.insetBy(dx: -1, dy: -1).contains(NSPoint(x: p.x + 20, y: p.y + 20)) }) {
            return p
        }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens[0]
        let vf = screen.visibleFrame
        return NSPoint(x: round(vf.midX - width / 2), y: round(max(vf.minY + 40, vf.minY + vf.height * 0.78 - fullHeight)))
    }

    private func positionIfNeeded() {
        if Settings.panelBottomLeft == nil { Settings.panelBottomLeft = anchor }
    }

    private func fittedFrame(height: CGFloat) -> NSRect {
        let a = anchor
        let screen = NSScreen.screens.first { $0.frame.contains(NSPoint(x: a.x + 20, y: a.y + 20)) } ?? NSScreen.main ?? NSScreen.screens[0]
        let vf = screen.visibleFrame
        let x = min(max(a.x, vf.minX + 4), vf.maxX - width - 4)
        let h = min(height, vf.height - 8)
        var bottom = max(a.y, vf.minY + 4)
        if bottom + h > vf.maxY - 4 { bottom = vf.maxY - 4 - h }
        return NSRect(x: x, y: bottom, width: width, height: h).integral
    }

    private var composerVisible: Bool { mode != .settings }

    /// The full card shows as soon as there is anything to show above the input box.
    private var wantsFull: Bool { mode != .chat || !session.conversation.isEmpty }

    /// What the empty input box says. A long conversation costs more with every question, so it points to ⌘N.
    private func updateHint() {
        guard mode != .history else { return }
        let c = session.conversation
        let hint = c.isEmpty ? "Ask anything" : c.isLong ? "Long chat · ⌘N for a new one" : "Ask a follow-up"
        if composer.placeholder != hint { composer.placeholder = hint }
    }

    /// Sizes the window: the input bar alone, or the fixed card. Going from one to the other while the window is on
    /// screen is a short animation; the window's bottom edge, and with it the input box, never moves.
    func relayout() {
        updateHint()
        let full = wantsFull
        let ch = composerVisible ? composer.preferredHeight() : 0
        let frame = fittedFrame(height: full ? fullHeight : ch)
        composerH = ch
        // The transcript always has the size it has in the full card, also while only the input bar shows, so the
        // page is never laid out again on the way from one to the other.
        let whole = full ? frame.height : fittedFrame(height: fullHeight).height
        transcriptH = composerVisible ? max(0, whole - ch - gap) : whole
        if full {
            card.isHidden = false
            bar.topRadius = composerVisible ? seamRadius : radius
        }
        card.bottomRadius = composerVisible ? seamRadius : radius
        let changedKind = shownFull != nil && shownFull != full
        shownFull = full

        if animatingTo == frame {
            // Already on its way there.
        } else if panel.frame != frame || animatingTo != nil {
            let animate = changedKind && wantVisible && panel.isVisible
            animatingTo = animate ? frame : nil
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = animate ? 0.2 : 0
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(frame, display: true)
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.animatingTo == frame || self.animatingTo == nil else { return }
                    self.animatingTo = nil
                    self.settle()
                }
            })
            if !animate { settle() }
        } else {
            settle()
        }
        placeSubviews()
    }

    /// The window has reached its size.
    private func settle() {
        guard animatingTo == nil else { return }
        if shownFull == false { card.isHidden = true; bar.topRadius = radius }
        panel.invalidateShadow()
        placeSubviews()
    }

    /// The bar stays at the bottom edge. The card fills what is above it and the transcript, at its final size,
    /// hangs from the card's bottom: while the window grows or shrinks the card just uncovers or covers it, and
    /// nothing inside moves.
    private func placeSubviews() {
        let h = container.bounds.height
        bar.isHidden = !composerVisible
        bar.frame = NSRect(x: 0, y: h - composerH, width: width, height: composerH)
        card.frame = NSRect(x: 0, y: 0, width: width, height: max(0, composerVisible ? h - composerH - gap : h))
        placeTranscript()
    }

    private func placeTranscript() {
        transcript.frame = NSRect(x: 0, y: card.content.bounds.height - transcriptH, width: width, height: transcriptH)
        dragStrip.frame = NSRect(x: 0, y: 0, width: width, height: DragStrip.height)
    }

    // MARK: Keys

    private func handleKey(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection([.command, .shift, .option, .control])
        var chars = e.charactersIgnoringModifiers?.lowercased() ?? ""
        // With a Chinese input source the comma and full-stop keys give full-width marks, also with ⌘ held.
        if let ascii = ["，": ",", "。": "."][chars] { chars = ascii }
        let composing = composer.textView.hasMarkedText() && panel.firstResponder === composer.textView
        if composing { return false }

        if mods == [.command] {
            switch chars {
            case "w": hide(); return true
            case "n": newChat(); return true
            case "y": mode == .history ? showChat() : showHistory(); return true
            case ",": mode == .settings ? showChat() : showSettings(); return true
            case ".": session.stop(); return true
            case "r": if mode == .chat { regenerate() }; return true
            case "c": return NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self)
            case "x": return NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self)
            case "v": return NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self)
            case "a": return NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: self)
            case "z": return NSApp.sendAction(Selector(("undo:")), to: nil, from: self)
            case "q": return true
            default: break
            }
            if e.keyCode == 51, mode == .history { trashSelected(); return true }
            return false
        }
        if mods == [.command, .shift] {
            switch chars {
            case "c": copyLastAnswer(); return true
            case "z": return NSApp.sendAction(Selector(("redo:")), to: nil, from: self)
            default: return false
            }
        }
        if e.keyCode == 53, mods.isEmpty { escape(); return true }
        if e.keyCode == 48, mods.subtracting(.shift).isEmpty, mode == .chat { toggleProvider(back: mods == .shift); return true }

        // Typing while anything but the input has the keyboard (the answer after a click on it, or nothing at all)
        // goes to the input.
        if mode == .chat, mods.subtracting(.shift).isEmpty, composer.mode != .key,
           panel.firstResponder !== composer.textView,
           let c = e.characters?.unicodeScalars.first,
           !(0xF700...0xF8FF).contains(c.value), c.value >= 0x20, c.value != 0x7F {
            composer.focus()
        }
        return false
    }

    private func composerKey(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection([.command, .shift, .option, .control])
        switch mode {
        case .history:
            switch e.keyCode {
            case 125: moveHistorySelection(1); return true
            case 126: moveHistorySelection(-1); return true
            case 36, 76: openSelected(); return true
            default: return false
            }
        case .chat:
            if e.keyCode == 126, mods.isEmpty, composer.text.isEmpty, composer.images.isEmpty, let last = session.lastTurn {
                beginEditing(last)
                return true
            }
            return false
        case .settings:
            return false
        }
    }

    /// Esc closes what is open on the page first (a list of sources), then the history or settings, an edit, and
    /// last the window.
    private func escape() {
        transcript.evaluate("Ask.closeOverlay()") { [weak self] closed in
            MainActor.assumeIsolated {
                if closed as? Bool != true { self?.escapeLayer() }
            }
        }
    }

    private func escapeLayer() {
        switch mode {
        case .history, .settings:
            showChat()
        case .chat:
            if editingTurn != nil {
                cancelEditing()
            } else if composer.mode == .key, let usable = [provider.previous, provider.next].first(where: Keychain.hasKey) {
                // Backing out of a request for a key returns to a service that has one.
                provider = usable
                resetComposerForChat()
                relayout()
                composer.focus()
            } else {
                hide()
            }
        }
    }

    // MARK: Actions

    private func submit() {
        switch mode {
        case .history:
            openSelected()
        case .settings:
            break
        case .chat:
            if composer.mode == .key {
                // The key is for the service the field asks for, which is the one chosen.
                guard composer.keyProvider == provider else { NSSound.beep(); return }
                if Keychain.setKey(composer.text, for: composer.keyProvider) {
                    setComposerMode(.chat)
                    composer.focus()
                    relayout()
                } else {
                    NSSound.beep()
                }
                return
            }
            let text = composer.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let images = composer.images
            guard !text.isEmpty || !images.isEmpty else { return }
            let replacing = editingTurn != nil && editingTurn == session.lastTurn?.id
            if session.isStreaming && !replacing { return }
            editingTurn = nil
            transcript.call("setEditing", NSNull())
            composer.text = ""
            composer.setImages([])
            saveDraftNow()
            session.send(text: text, images: images, provider: provider, replacingLast: replacing)
        }
    }

    func newChat() {
        if mode != .chat { showChat() }
        keepEditAside()
        session.newConversation()
        composer.focus()
    }

    private func regenerate() {
        guard !session.isStreaming, let last = session.lastTurn else { return }
        // An edit of the last question in the box (one that could not be answered comes back there): ⌘R sends it,
        // as Return would, rather than answering the earlier question again.
        if editingTurn == last.id, composer.mode == .chat, !composer.text.isEmpty || !composer.images.isEmpty {
            submit()
            return
        }
        session.regenerate(provider: provider)
    }

    private func copyLastAnswer() {
        guard let answer = session.lastTurn?.answer, !answer.isEmpty else { NSSound.beep(); return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(answer, forType: .string)
    }

    private func beginEditing(_ turn: Turn) {
        // An edit of this question that could not be answered is what comes back, not the question as it was.
        let kept = session.returnedEdit?.editingTurn == turn.id ? session.takeReturnedEdit() : nil
        editingTurn = turn.id
        // Images first: with the text set first, a question that is only an image looked empty for a moment and
        // the edit was dropped, so sending it added a second question.
        composer.setImages(kept?.images ?? turn.images)
        composer.text = kept?.text ?? turn.userText
        transcript.call("setEditing", turn.id.uuidString)
        relayout()
    }

    /// Leaves an edit: the box held the question being edited, not one being written, so it is emptied.
    private func cancelEditing() {
        guard editingTurn != nil else { return }
        editingTurn = nil
        chatDraftText = ""
        chatDraftImages = []
        if composer.mode == .chat {
            composer.text = ""
            composer.setImages([])
        }
        transcript.call("setEditing", NSNull())
        // The saved draft must not keep the edit either: restored later, it would land in another conversation.
        saveDraftNow()
        relayout()
    }

    /// The edit in the box (or kept aside while the box shows a search), as it stands.
    private var editInProgress: Draft? {
        guard let e = editingTurn else { return nil }
        let inBox = composer.mode == .chat
        return Draft(text: inBox ? composer.committedText : chatDraftText, images: inBox ? composer.images : chatDraftImages,
                     editingTurn: e, conversation: session.conversation.id)
    }

    /// Another conversation is about to be shown: an unsent edit stays with the conversation it belongs to (it comes
    /// back when that one is shown again) and the box is emptied of it.
    private func keepEditAside() {
        if let e = editInProgress { session.keepEdit(e) }
        cancelEditing()
    }

    /// An edit kept with the conversation on screen comes back in the box, as an edit, when the box is free.
    private func restoreReturnedEdit() {
        let free = composer.mode == .chat ? composer.text.isEmpty && composer.images.isEmpty : chatDraftText.isEmpty && chatDraftImages.isEmpty
        guard editingTurn == nil, free, session.returnedEdit != nil, let e = session.takeReturnedEdit(), let turn = e.editingTurn else { return }
        editingTurn = turn
        chatDraftText = e.text
        chatDraftImages = e.images
        if composer.mode == .chat {
            composer.setImages(e.images)
            composer.text = e.text
        }
        transcript.call("setEditing", turn.uuidString)
        saveDraftNow()
        relayout()
    }

    // MARK: Modes

    func showChat() {
        recorder.stop()
        let wasHistory = mode == .history
        mode = .chat
        if wasHistory {
            composer.placeholder = "Ask anything"
            resetComposerForChat()
        }
        transcript.call("showChat")
        relayout()
        composer.focus()
    }

    func showHistory() {
        recorder.stop()
        // The input box holds the question being written in the chat and on the settings page alike.
        if mode != .history {
            // Text and attachments are saved together now: an image pasted a moment ago may not be on disk yet.
            saveDraftNow()
        }
        openWhenListed = false
        mode = .history
        setComposerMode(.search)
        composer.placeholder = "Search"
        historySel = 0
        refreshHistory(query: "")
        relayout()
        composer.focus()
    }

    func showSettings() {
        if mode == .history { showChat() }
        mode = .settings
        transcript.call("showSettings", [
            "hasKey": Keychain.hasKey(.openai),
            "hasClaudeKey": Keychain.hasKey(.claude),
            "claudeModel": Settings.claudeModel,
            "claudeModels": Self.menu(["claude-opus-5-5", "claude-fable-5-2", "claude-sonnet-5-5", "claude-haiku-5-5"], Settings.claudeModel, PromptBuilder.claudeDisplayName),
            "hasGeminiKey": Keychain.hasKey(.gemini),
            "geminiModel": Settings.geminiModel,
            "geminiModels": Self.menu(["gemini-4-carbon", "gemini-4-neon", "gemini-4-hydrogen"], Settings.geminiModel, PromptBuilder.geminiDisplayName),
            "model": Settings.model,
            "models": Self.menu(["gpt-6.2-sol", "gpt-6.2-astra", "chat-latest"], Settings.model, PromptBuilder.gptDisplayName),
            "effort": Settings.effort,
            "efforts": Settings.efforts,
            "style": Settings.style,
            "styles": [["value": "chatgpt", "label": "Default"], ["value": "efficient", "label": "Efficient"]],
            "webSearch": Settings.webSearch,
            "aboutMe": Settings.aboutMe,
            "hotkey": recorder.state(),
            "launchAtLogin": Settings.launchAtLogin,
        ] as [String: Any])
        relayout()
        panel.makeFirstResponder(transcript.webView)
    }

    /// The choices of a Model menu. A model saved earlier that is no longer listed stays selectable, so opening
    /// Settings never changes it.
    nonisolated static func menu(_ models: [String], _ current: String, _ name: (String) -> String) -> [[String: String]] {
        (models.contains(current) ? models : models + [current]).map { ["value": $0, "label": name($0)] }
    }

    /// Redraws the shortcut field (recording, a refused shortcut, or Input Monitoring granted later).
    func refreshHotkey() {
        if mode == .settings { transcript.call("hotkeyState", recorder.state()) }
    }

    /// `keepScroll`: the same list again with a row gone or changed, so it stays where it was scrolled to.
    private func refreshHistory(query: String, keepScroll: Bool = false) {
        searchGeneration += 1
        let gen = searchGeneration
        // Until this search answers, the list on screen belongs to an older query; a slow search dims it.
        historyPending = true
        transcript.call("historyPending", true)
        Store.shared.search(query) { [weak self] items in
            guard let self, gen == self.searchGeneration, self.mode == .history else { return }
            self.historyPending = false
            defer { if self.openWhenListed { self.openWhenListed = false; self.openSelected() } }
            // The newest few hundred are listed; anything older is found by searching.
            let items = Array(items.prefix(Self.historyRows))
            self.historyItems = items
            self.historySel = min(self.historySel, max(0, items.count - 1))
            self.listedGeneration = gen
            self.transcript.call("showHistory", items.map {
                ["id": $0.id.uuidString, "title": $0.title, "preview": $0.preview ?? "", "date": Self.shortDate($0.updated), "group": Self.dateGroup($0.updated)]
            }, self.historySel, keepScroll, gen, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func moveHistorySelection(_ delta: Int) {
        // The list on screen is about to be replaced: a move on it would pick a row of the old results (and a Return
        // already pressed opens the new first hit).
        guard !historyItems.isEmpty, !historyPending else { return }
        historySel = min(max(0, historySel + delta), historyItems.count - 1)
        transcript.call("historySelect", historySel)
    }

    private func openSelected() {
        // Return pressed before the search has answered opens its first hit once it does, not a row of the old list.
        if historyPending { openWhenListed = true; return }
        guard historyItems.indices.contains(historySel) else { return }
        open(historyItems[historySel].id)
    }

    private func open(_ id: UUID) {
        // Read once. A file that can't be read leaves the list as it is, rather than going to the chat with the
        // earlier conversation still loaded behind it.
        guard let next = session.load(id) else { NSSound.beep(); return }
        // An edit belongs to the conversation it was started in, and waits there.
        if next.id != session.conversation.id { keepEditAside() }
        mode = .chat
        composer.placeholder = "Ask anything"
        resetComposerForChat()
        session.open(next)
        transcript.call("showChat")
        relayout()
        composer.focus()
    }

    /// ⌘⌫ deletes the selected conversation, but only one that can be seen: the first press on a row scrolled out of
    /// view brings it into view instead.
    private func trashSelected() {
        guard !historyPending, historyItems.indices.contains(historySel) else { return }
        let i = historySel, id = historyItems[i].id, gen = listedGeneration
        transcript.evaluate("Ask.historyRowVisible(\(i))") { [weak self] visible in
            MainActor.assumeIsolated {
                guard let self, self.mode == .history, !self.historyPending, gen == self.listedGeneration,
                      self.historyItems.indices.contains(i), self.historyItems[i].id == id, self.historySel == i else { return }
                guard visible as? Bool == true else {
                    self.transcript.call("historySelect", i, true)
                    return
                }
                // A file that can't be moved to the Trash stays, listed as it was.
                guard self.session.trash(id, keepingImages: self.chatDraftImages) else { NSSound.beep(); return }
                self.refreshHistory(query: self.composer.text, keepScroll: true)
            }
        }
    }

    private static let historyRows = 300
    private static var dateFormatters: [String: DateFormatter] = [:]

    private static func dateFormatter(_ template: String) -> DateFormatter {
        if let f = dateFormatters[template] { return f }
        let f = DateFormatter()
        f.locale = Locale.current
        f.setLocalizedDateFormatFromTemplate(template)
        dateFormatters[template] = f
        return f
    }

    /// Heading a conversation is listed under.
    static func dateGroup(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return "Today" }
        if cal.isDateInYesterday(d) { return "Yesterday" }
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: Date())).day ?? 0
        return days <= 7 ? "Previous 7 Days" : "Earlier"
    }

    static func shortDate(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return dateFormatter("jmm").string(from: d) }
        if cal.isDateInYesterday(d) { return "Yesterday" }
        if let days = cal.dateComponents([.day], from: d, to: Date()).day, days < 6 { return dateFormatter("EEE").string(from: d) }
        if cal.component(.year, from: d) == cal.component(.year, from: Date()) { return dateFormatter("MMMd").string(from: d) }
        return dateFormatter("yMMMd").string(from: d)
    }

    // MARK: Composer state

    private func composerChanged() {
        if switchingComposer { relayout(); return }
        if mode == .history {
            historySel = 0
            // A Return still waiting for the previous search is dropped with it.
            openWhenListed = false
            refreshHistory(query: composer.text)
            return
        }
        relayout()
        if composer.mode == .chat {
            if editingTurn != nil && composer.text.isEmpty && composer.images.isEmpty {
                editingTurn = nil
                transcript.call("setEditing", NSNull())
            }
            draftTimer?.invalidate()
            draftTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.saveDraftNow() }
            }
        }
    }

    /// The question being written, as saved: wherever it is kept just now, and without an input method's word still
    /// being composed (a cancelled one would otherwise come back).
    private func saveDraftNow() {
        draftTimer?.invalidate()
        let inBox = composer.mode == .chat
        let draft = Draft(text: inBox ? composer.committedText : chatDraftText,
                          images: inBox ? composer.images : chatDraftImages, editingTurn: editingTurn,
                          conversation: editingTurn == nil ? nil : session.conversation.id)
        if Store.shared.state.draft != draft {
            Store.shared.state.draft = draft
            Store.shared.saveState()
        }
    }

    private func restoreDraft() {
        var d = Store.shared.state.draft
        let images = d.images.filter { FileManager.default.fileExists(atPath: Store.shared.imageURL($0.id).path) }
        if let e = d.editingTurn {
            if e == session.lastTurn?.id, d.conversation == nil || d.conversation == session.conversation.id {
                editingTurn = e
            } else {
                // An edit of another conversation's question (the app ended before the draft was saved again): it
                // goes back to that conversation, never into this one as a question of its own.
                session.keepEdit(Draft(text: d.text, images: images, editingTurn: e, conversation: d.conversation), elsewhere: true)
                d = Draft()
                Store.shared.state.draft = d
                Store.shared.saveState()
            }
        }
        chatDraftText = d.text
        chatDraftImages = d.text.isEmpty && d.images.isEmpty ? [] : images
        composer.setImages(chatDraftImages)
        composer.text = d.text
        restoreReturnedEdit()
    }

    // MARK: Page messages

    private func handleMessage(_ type: String, _ body: [String: Any]) {
        switch type {
        case "ready":
            relayout()
            let y: Any = firstLoadDone ? NSNull() : Store.shared.state.scrollY
            firstLoadDone = true
            transcript.call("load", payload(session.conversation, scrollY: y))
            if mode == .settings { showSettings() } else if mode == .history { refreshHistory(query: composer.text, keepScroll: true) }
        case "open":
            if let s = body["url"] as? String, let url = URL(string: s), ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                NSWorkspace.shared.open(url)
            }
        case "copy":
            if let s = body["text"] as? String {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(s, forType: .string)
            }
        case "image":
            if let id = body["id"] as? String { NSWorkspace.shared.open(Store.shared.imageURL(id)) }
        case "scroll":
            if let y = body["y"] as? Double, mode == .chat { Store.shared.state.scrollY = y }
        case "historyOpen":
            // Only a row of the list on screen, and not while a search is about to replace that list.
            if mode == .history, !historyPending, body["gen"] as? Int == listedGeneration,
               let s = body["id"] as? String, let id = UUID(uuidString: s) { open(id) }
        case "historyHover":
            // The pointer moved onto a row: it becomes the selection, which ⌘⌫ deletes and Return opens. The
            // selection is kept here alone and drawn from here, so a key pressed at the same moment can't leave the
            // highlight on one row and the selection on another.
            if mode == .history, !historyPending, body["gen"] as? Int == listedGeneration,
               let s = body["id"] as? String, let id = UUID(uuidString: s),
               let i = historyItems.firstIndex(where: { $0.id == id }) {
                historySel = i
                transcript.call("historySelect", i, false)
            }
        case "setting":
            applySetting(body["key"] as? String ?? "", body["value"])
        case "hotkey":
            switch body["action"] as? String {
            case "toggle": recorder.toggle()
            case "reset": recorder.reset()
            case "permission":
                HotkeyMonitor.requestPermission()
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
                    NSWorkspace.shared.open(url)
                }
            default: break
            }
        case "escape":
            escape()
        default:
            break
        }
    }

    /// A key typed in Settings. One the Keychain refuses beeps, and its field shows again whether a key is stored.
    private func saveKey(_ value: Any?, for p: Provider, field: String) {
        guard let s = value as? String else { return }
        guard Keychain.setKey(s, for: p) else {
            NSSound.beep()
            transcript.call("keyState", field, Keychain.hasKey(p), true)
            return
        }
        if composer.mode == .key, composer.keyProvider == p { setComposerMode(.chat) }
    }

    private func applySetting(_ key: String, _ value: Any?) {
        switch key {
        case "apiKey":
            saveKey(value, for: .openai, field: "apiKey")
        case "claudeKey":
            saveKey(value, for: .claude, field: "claudeKey")
        case "claudeModel":
            if let s = value as? String, !s.isEmpty { Settings.claudeModel = s }
        case "geminiKey":
            saveKey(value, for: .gemini, field: "geminiKey")
        case "geminiModel":
            if let s = value as? String, !s.isEmpty { Settings.geminiModel = s }
        case "model":
            if let s = value as? String, !s.isEmpty { Settings.model = s }
        case "effort":
            if let s = value as? String { Settings.effort = s }
        case "style":
            if let s = value as? String { Settings.style = s }
        case "webSearch":
            if let b = value as? Bool { Settings.webSearch = b }
        case "aboutMe":
            if let s = value as? String { Settings.aboutMe = s }
        case "launchAtLogin":
            if let b = value as? Bool { Settings.setLaunchAtLogin(b) }
        default:
            break
        }
    }

    // MARK: Session → page

    /// An answer is labelled with its writer only where the writer changes within a conversation.
    private func turnJSON(_ t: Turn, in c: Conversation) -> [String: Any] {
        var tag: Any = NSNull()
        if let i = c.turns.firstIndex(where: { $0.id == t.id }), i > 0, c.turns[i - 1].answeredBy != t.answeredBy { tag = t.answeredBy.name }
        return [
            "tag": tag,
            "id": t.id.uuidString,
            "userText": t.userText,
            "images": t.images.map { ["id": $0.id, "width": $0.width, "height": $0.height] },
            "answer": t.answer,
            "status": t.status.rawValue,
            "error": t.error ?? NSNull(),
            "citations": t.citations.map { ["url": $0.url, "title": $0.title] },
            "provider": t.answeredBy.rawValue,
        ]
    }

    private func payload(_ c: Conversation, scrollY: Any) -> [String: Any] {
        [
            "turns": c.turns.map { turnJSON($0, in: c) },
            "scrollY": scrollY,
            "editing": editingTurn?.uuidString ?? NSNull(),
            // Loaded behind the history or the settings (the open chat was deleted): the page stays where it is.
            "behind": mode != .chat,
        ]
    }

    func session(didLoad conversation: Conversation) {
        if editingTurn != nil, editingTurn != conversation.turns.last?.id { cancelEditing() }
        if let last = conversation.turns.last { provider = last.answeredBy }
        if mode == .chat { resetComposerForChat() }
        restoreReturnedEdit()
        transcript.call("load", payload(conversation, scrollY: NSNull()))
        showSaveProblem()
        relayout()
    }

    /// A conversation whose file could not be written says so under its last answer until a later write works.
    private func showSaveProblem() {
        let failed = Store.shared.failed.contains(session.conversation.id)
        transcript.call("saveProblem", failed ? "Couldn't save this chat to disk. It will be saved again with your next change." : NSNull())
    }

    func session(didStart turn: Turn, replacing: Bool) {
        if mode != .chat { showChat() }
        relayout()
        transcript.call("begin", turnJSON(turn, in: session.conversation), replacing)
    }

    func session(turn: UUID, didAppend delta: String) {
        transcript.call("append", turn.uuidString, delta)
    }

    func session(turn: UUID, didRewrite text: String) {
        transcript.call("rewrite", turn.uuidString, text)
    }

    func session(turn: UUID, searching: Bool) {
        transcript.call("searching", turn.uuidString, searching)
    }

    func session(turn: UUID, didCite citation: Citation) {
        transcript.call("cite", turn.uuidString, ["url": citation.url, "title": citation.title])
    }

    func session(didFinish turn: Turn, restored: Bool) {
        var json = turnJSON(turn, in: session.conversation)
        json["restored"] = restored
        transcript.call("finish", json)
        updateHint()
    }

    func sessionKeyRejected(_ rejected: Provider) {
        guard rejected == provider, mode == .chat, composer.mode == .chat, composer.text.isEmpty, composer.images.isEmpty else { return }
        composer.keyProvider = rejected
        setComposerMode(.key)
        relayout()
        composer.focus()
    }

    func sessionReturnEdit(text: String, images: [ImageRef]) {
        // The edited question goes back in the box, still an edit of the last question, to send again with Return or
        // ⌘R. If something new is being written there, it stays kept with the conversation and ↑ brings it back.
        restoreReturnedEdit()
    }

    /// Quit: the question being written is saved as it is now, not as it was when the last pause in typing saved it.
    func saveDraftForQuit() {
        saveDraftNow()
    }

    // MARK: Debug support

    func debugState() -> [String: Any] {
        [
            "visible": panel.isVisible,
            "key": panel.isKeyWindow,
            "firstResponder": panel.firstResponder.map { String(describing: type(of: $0)) } ?? "nil",
            "frame": NSStringFromRect(panel.frame),
            "mode": "\(mode)",
            "composerMode": "\(composer.mode)",
            "historySel": historySel,
            "editingTurn": editingTurn?.uuidString ?? NSNull(),
            "keptDraft": ["text": chatDraftText, "images": chatDraftImages.map(\.id)],
            "composerText": composer.text,
            "provider": provider.rawValue,
            "keyFor": composer.keyProvider.rawValue,
            "images": composer.images.map(\.id),
            "full": wantsFull,
            "hotkey": Settings.hotkey.display,
            "recording": recorder.recording,
            "streaming": session.isStreaming,
            "conversation": session.conversation.id.uuidString,
            "turns": session.conversation.turns.map { ["status": $0.status.rawValue, "answerChars": $0.answer.count, "error": $0.error ?? "", "output": $0.output.count, "citations": $0.citations.count, "searches": $0.searches] },
        ]
    }
}


/// One of the window's two pieces: a lightly frosted white (in dark mode: near-black) surface with rounded corners
/// and a hairline edge. Its top and bottom corners can have different radii. Whatever is put in `content` is
/// clipped to its shape.
final class SurfaceView: NSView {
    let content = FlippedView()
    private let wash: WashView
    var topRadius: CGFloat { didSet { if topRadius != oldValue { shape() } } }
    var bottomRadius: CGFloat { didSet { if bottomRadius != oldValue { shape() } } }
    private let effect = NSVisualEffectView()
    private let edge = CAShapeLayer()
    private let washMask = CAShapeLayer()
    private let contentMask = CAShapeLayer()
    private var shaped: [CGFloat] = []

    init(radius: CGFloat, light: NSColor = NSColor(white: 1, alpha: 0.86), dark: NSColor = NSColor(white: 0.13, alpha: 0.86), edge showsEdge: Bool = true) {
        topRadius = radius
        bottomRadius = radius
        wash = WashView(light: light, dark: dark)
        super.init(frame: NSRect(x: 0, y: 0, width: 440, height: radius * 2))
        wantsLayer = true
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.material = .popover
        for v in [effect, wash, content] as [NSView] {
            v.frame = bounds
            v.autoresizingMask = [.width, .height]
            addSubview(v)
        }
        content.wantsLayer = true
        wash.layer?.mask = washMask
        content.layer?.mask = contentMask
        edge.fillColor = nil
        edge.isHidden = !showsEdge
        edge.zPosition = 10
        layer?.addSublayer(edge)
        shape()
        colour()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        shape()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        colour()
    }

    private func colour() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edge.lineWidth = dark ? 1 : 0.5
        edge.strokeColor = (dark ? NSColor(white: 1, alpha: 0.12) : NSColor(white: 0, alpha: 0.09)).cgColor
        CATransaction.commit()
        shaped = []
        shape()
    }

    /// Outline with the top corners rounded by `top` and the bottom ones by `bottom`. `flipped`: y grows downward.
    private static func outline(_ r: CGRect, top: CGFloat, bottom: CGFloat, flipped: Bool) -> CGPath {
        let (lo, hi) = flipped ? (top, bottom) : (bottom, top)   // radii at minY and at maxY
        let p = CGMutablePath()
        p.move(to: CGPoint(x: r.minX + lo, y: r.minY))
        p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.maxY), radius: lo)
        p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.maxY), radius: hi)
        p.addArc(tangent1End: CGPoint(x: r.minX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.minY), radius: hi)
        p.addArc(tangent1End: CGPoint(x: r.minX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.minY), radius: lo)
        p.closeSubpath()
        return p
    }

    private func shape() {
        // A piece shorter than its corners (the card in the first moment of opening) gets rounder corners to fit.
        let h = bounds.height, w = bounds.width
        var top = topRadius, bottom = bottomRadius
        if top + bottom > h, top + bottom > 0 { let k = max(0, h) / (top + bottom); top = floor(top * k); bottom = floor(bottom * k) }
        let key = [w, h, top, bottom]
        guard key != shaped else { return }
        shaped = key
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        washMask.frame = bounds
        washMask.path = Self.outline(bounds, top: top, bottom: bottom, flipped: false)
        contentMask.frame = bounds
        contentMask.path = Self.outline(bounds, top: top, bottom: bottom, flipped: true)
        let half = edge.lineWidth / 2
        edge.frame = bounds
        edge.path = Self.outline(bounds.insetBy(dx: half, dy: half), top: max(0, top - half), bottom: max(0, bottom - half), flipped: false)
        CATransaction.commit()
        effect.maskImage = Self.mask(top: top, bottom: bottom)
    }

    private static var masks: [String: NSImage] = [:]
    /// Stretchable mask for the blur behind the piece.
    private static func mask(top: CGFloat, bottom: CGFloat) -> NSImage? {
        guard top + bottom > 0 else { return nil }
        let key = "\(top)/\(bottom)"
        if let m = masks[key] { return m }
        // The same inset on every side, so only the corners differ between top and bottom.
        let cap = max(top, bottom)
        let img = NSImage(size: NSSize(width: cap * 2 + 1, height: cap * 2 + 1), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.addPath(outline(rect, top: top, bottom: bottom, flipped: false))
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fillPath()
            return true
        }
        img.capInsets = NSEdgeInsets(top: cap, left: cap, bottom: cap, right: cap)
        img.resizingMode = .stretch
        masks[key] = img
        return img
    }
}

/// A wash over the blur, strong enough that a surface reads as one flat colour with only a trace of what is
/// behind the window.
final class WashView: NSView {
    private let light: NSColor, dark: NSColor
    init(light: NSColor, dark: NSColor) {
        self.light = light
        self.dark = dark
        super.init(frame: .zero)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        layer?.backgroundColor = (isDark ? dark : light).cgColor
    }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
}
