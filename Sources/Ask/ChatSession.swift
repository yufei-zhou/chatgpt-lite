import Foundation

@MainActor
protocol ChatSessionDelegate: AnyObject {
    /// The displayed conversation changed (opened, new, or first load).
    func session(didLoad conversation: Conversation)
    /// A turn was appended or restarted (regenerate / edit); render it from scratch with a thinking indicator.
    func session(didStart turn: Turn, replacing: Bool)
    func session(turn: UUID, didAppend delta: String)
    /// The answer so far, whole, in place of what was appended until now.
    func session(turn: UUID, didRewrite text: String)
    func session(turn: UUID, searching: Bool)
    func session(turn: UUID, didCite citation: Citation)
    /// `restored`: answering again came to nothing and this is the earlier answer, back as it was.
    func session(didFinish turn: Turn, restored: Bool)
    /// The service rejected the stored key (401): ask for a new one.
    func sessionKeyRejected(_ provider: Provider)
    /// An edited question could not be answered and the earlier question is back: the edit returns to the input box.
    func sessionReturnEdit(text: String, images: [ImageRef])
}

/// Owns the current conversation and any answers being streamed (including ones for conversations
/// that are no longer on screen). History is append-only; the API's raw output is kept for replay.
@MainActor
final class ChatSession {
    static let shared = ChatSession()
    weak var delegate: ChatSessionDelegate?

    private(set) var conversation: Conversation
    /// Conversations with an answer still streaming that are not on screen.
    private var background: [UUID: Conversation] = [:]
    private var running: [UUID: Running] = [:]

    private final class Running {
        let turnId: UUID
        var task: Task<Void, Never>?
        var phases: [String: String] = [:]      // message item id → phase
        var answerItems: Set<String> = []       // final-answer item ids that produced text
        var done: [Int: JSONValue] = [:]         // output index → finished item
        var searches: Set<String> = []
        /// The question and answer this attempt is meant to replace (⌘R, or an edited question). They come back if
        /// the new attempt fails or produces nothing.
        var previous: Turn?
        /// The edited question, when this attempt answers one.
        var edit: (text: String, images: [ImageRef])?
        /// The conversation's title before an edited first question renamed it; it comes back with `previous`.
        var previousTitle: String?
        init(turnId: UUID) { self.turnId = turnId }

        /// Forgets what a failed attempt reported, before the request is sent again.
        func restart() {
            phases = [:]
            answerItems = []
            done = [:]
            searches = []
        }
    }

    let store: Store
    private let keys: (Provider) -> String?

    /// Tests make their own, with storage in a folder of their own and keys that are never real.
    init(store: Store = .shared, keys: @escaping (Provider) -> String? = Keychain.key) {
        self.store = store
        self.keys = keys
        if let id = store.state.currentConversation, let c = store.conversation(id) {
            conversation = Self.prepared(c)
        } else {
            conversation = PromptBuilder.newConversation()
        }
    }

    var isStreaming: Bool { running[conversation.id] != nil }
    /// Any answer at all still being written, on screen or not.
    var isBusy: Bool { !running.isEmpty }
    var lastTurn: Turn? { conversation.turns.last }

    // MARK: Conversation switching

    func newConversation(keepCurrent: Bool = true) {
        if keepCurrent { park() }
        conversation = PromptBuilder.newConversation()
        store.state.currentConversation = nil
        store.saveState()
        delegate?.session(didLoad: conversation)
    }

    /// A conversation as it is kept in memory: a file from before About me was kept apart loses the notes in it
    /// here, so they are never sent again and the file is written without them when it is next saved.
    private static func prepared(_ c: Conversation) -> Conversation {
        var c = c
        c.developerPrompt = PromptBuilder.basePrompt(c.developerPrompt)
        return c
    }

    /// The conversation to show for `id`, read once; nil if it can't be read. Nothing changes until `open(_:)`.
    func load(_ id: UUID) -> Conversation? {
        if id == conversation.id { return conversation }
        return background[id] ?? store.conversation(id).map(Self.prepared)
    }

    /// False if the conversation could not be read; nothing changes then.
    @discardableResult
    func open(_ id: UUID) -> Bool {
        guard let next = load(id) else { return false }
        return open(next)
    }

    /// Shows a conversation got from `load(_:)`.
    @discardableResult
    func open(_ next: Conversation) -> Bool {
        let id = next.id
        guard id != conversation.id else { delegate?.session(didLoad: conversation); return true }
        background[id] = nil
        park()
        conversation = next
        store.state.currentConversation = id
        store.saveState()
        delegate?.session(didLoad: conversation)
        return true
    }

    /// Images of the conversations held in memory: the one on screen and any still answering in the background.
    func imagesInUse(except id: UUID? = nil) -> Set<String> {
        var used = Set<String>()
        for c in [conversation] + Array(background.values) where c.id != id {
            for t in c.turns { used.formUnion(t.images.map(\.id)) }
            used.formUnion(c.returnedEdit?.images.map(\.id) ?? [])
            if let r = running[c.id], let p = r.previous { used.formUnion(p.images.map(\.id)) }
        }
        return used
    }

    /// False, with nothing changed, if the conversation's file could not be moved to the Trash.
    @discardableResult
    func trash(_ id: UUID, keepingImages: [ImageRef] = []) -> Bool {
        guard store.trash(id, inUse: imagesInUse(except: id).union(keepingImages.map(\.id))) else { return false }
        if let r = running[id] { r.task?.cancel(); running[id] = nil }
        background[id] = nil
        // The trashed conversation must not be parked (that would save it right back).
        if id == conversation.id { newConversation(keepCurrent: false) }
        return true
    }

    /// An edit left unsent when the conversation is put away (another one opened, ⌘N): kept with it, to come back
    /// when it is shown again.
    func keepEdit(_ edit: Draft, elsewhere: Bool = false) {
        guard !edit.text.isEmpty || !edit.images.isEmpty, let turn = edit.editingTurn else { return }
        if !elsewhere {
            guard turn == conversation.turns.last?.id else { return }
            var kept = edit
            kept.conversation = conversation.id
            conversation.returnedEdit = kept
            return
        }
        // Restoring after the app ended with an edit of another conversation in the box: it goes to that one.
        let owner = edit.conversation.flatMap { id in background[id] != nil ? nil : store.conversation(id) }
            ?? store.conversation(endingWith: turn)
        guard var c = owner, c.turns.last?.id == turn, c.id != conversation.id else { return }
        if c.returnedEdit == nil {
            var kept = edit
            kept.conversation = c.id
            c.returnedEdit = kept
            store.save(c)
        }
    }

    /// Hands over the edit kept with the conversation on screen, which then no longer keeps it. Only one for its
    /// last question counts; any other is dropped.
    func takeReturnedEdit() -> Draft? {
        guard let e = conversation.returnedEdit else { return nil }
        conversation.returnedEdit = nil
        if !conversation.isEmpty { store.save(conversation) }
        return e.editingTurn == conversation.turns.last?.id ? e : nil
    }

    /// The edit kept with the conversation on screen, if there is one for its last question, without taking it.
    var returnedEdit: Draft? {
        guard let e = conversation.returnedEdit, e.editingTurn == conversation.turns.last?.id else { return nil }
        return e
    }

    /// Keeps a conversation that is still streaming alive in memory while another one is shown.
    private func park() {
        if running[conversation.id] != nil { background[conversation.id] = conversation }
        else if !conversation.isEmpty { store.save(conversation) }
    }

    // MARK: Sending

    /// Sends a new question, or replaces the last one when `replacingLast` is true (edit last question).
    func send(text: String, images: [ImageRef], provider: Provider = .openai, replacingLast: Bool = false) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !images.isEmpty else { return }
        if replacingLast, isStreaming { stop() }
        guard !isStreaming else { return }

        if replacingLast, var last = conversation.turns.popLast() {
            // The earlier question and answer stay saved, and come back, until the edited one is answered.
            let original = last
            let originalTitle = conversation.title
            last.userText = text
            last.images = images
            last.provider = provider
            applySettingsChanges(into: &last)
            reset(&last)
            conversation.turns.append(last)
            // A new edit takes the place of one kept from before.
            conversation.returnedEdit = nil
            if conversation.turns.count == 1 { conversation.title = Self.title(from: text, hasImages: !images.isEmpty) }
            begin(replacing: true, previous: original, edit: (text, images), previousTitle: conversation.title != originalTitle ? originalTitle : nil)
            return
        }

        if conversation.turns.isEmpty, !conversation.developerPrompt.isEmpty {
            // An empty chat may have been waiting since before the style or the date changed.
            conversation.promptStyle = Settings.style
            conversation.developerPrompt = PromptBuilder.basePrompt(PromptBuilder.developerPrompt(style: Settings.style))
            conversation.dateTold = PromptBuilder.localDate()
        }
        var turn = Turn(userText: text, images: images)
        turn.provider = provider
        applySettingsChanges(into: &turn)
        if conversation.turns.isEmpty {
            conversation.title = Self.title(from: text, hasImages: !images.isEmpty)
            conversation.created = Date()
        }
        conversation.turns.append(turn)
        store.state.currentConversation = conversation.id
        store.saveState()
        begin(replacing: false)
    }

    /// Answers the last question again, with whichever service is chosen now.
    func regenerate(provider: Provider) {
        guard !isStreaming, var last = conversation.turns.popLast() else { return }
        let previous = Self.blank(last.answer) ? nil : last
        last.provider = provider
        applySettingsChanges(into: &last)
        reset(&last)
        conversation.turns.append(last)
        begin(replacing: true, previous: previous)
    }

    /// Stops the answer being streamed for the current conversation, keeping what arrived so far.
    func stop() {
        guard let r = running[conversation.id] else { return }
        r.task?.cancel()
        finish(conversation.id, r, status: .cancelled, error: nil)
    }

    private func reset(_ t: inout Turn) {
        t.output = []
        t.answer = ""
        t.citations = []
        t.status = .streaming
        t.error = nil
        t.usage = nil
        t.searches = 0
        t.started = Date()
        t.finished = nil
        t.model = nil
    }

    /// Settings changed since the conversation started go in as appended items, never as edits.
    private func applySettingsChanges(into turn: inout Turn) {
        if conversation.model != Settings.model {
            conversation.model = Settings.model
        }
        let reasoning = !conversation.model.hasPrefix("chat-")
        if reasoning, conversation.effort != Settings.effort {
            turn.preItems.append(.object([
                "type": .string("configuration_update"),
                "reasoning": .object(["effort": .string(Settings.effort)]),
            ]))
            conversation.effort = Settings.effort
        }
        let today = PromptBuilder.localDate()
        if !conversation.developerPrompt.isEmpty, conversation.dateTold != today {
            turn.preItems.append(PromptBuilder.developerMessage("Current date: " + PromptBuilder.dateLine()))
            conversation.dateTold = today
        }
    }

    static func title(from text: String, hasImages: Bool) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        if line.isEmpty { return hasImages ? "Image" : "New chat" }
        return line.count > 80 ? String(line.prefix(80)) + "…" : line
    }

    // MARK: Streaming

    private func begin(replacing: Bool, previous: Turn? = nil, edit: (text: String, images: [ImageRef])? = nil,
                       previousTitle: String? = nil) {
        guard let turn = conversation.turns.last else { return }
        conversation.updated = Date()
        // Conversations saved before About me was kept out of the file lose the notes from it now.
        conversation.developerPrompt = PromptBuilder.basePrompt(conversation.developerPrompt)
        // While an answer is being written again, the saved file keeps the earlier one.
        if previous == nil { store.save(conversation) }
        delegate?.session(didStart: turn, replacing: replacing)

        let convId = conversation.id
        let state = Running(turnId: turn.id)
        state.previous = previous
        state.edit = edit
        state.previousTitle = previousTitle
        running[convId] = state

        let provider = turn.answeredBy
        guard let key = keys(provider) else {
            finish(convId, state, status: .failed, error: provider == .openai ? "No API key. Press ⌘, to add one." : "No \(provider.name) API key. Press ⌘, to add one.")
            return
        }
        if provider == .claude {
            beginClaude(convId, state, key: key)
            return
        }
        if provider == .gemini {
            beginGemini(convId, state, key: key)
            return
        }
        let body = PromptBuilder.requestBody(for: conversation, webSearch: Settings.webSearch)
        state.task = Task { @MainActor [weak self] in
            var retried = false
            while true {
                do {
                    try await OpenAIClient.stream(body: body, apiKey: key) { ev in
                        self?.handle(ev, convId: convId, state: state)
                    }
                    self?.finish(convId, state, status: .failed, error: "The answer ended unexpectedly. Press ⌘R to retry.")
                } catch is CancellationError {
                    self?.finish(convId, state, status: .cancelled, error: nil)
                } catch let e as URLError where e.code == .cancelled {
                    self?.finish(convId, state, status: .cancelled, error: nil)
                } catch {
                    // A dropped connection or a busy server before any of the answer was shown: ask once more, quietly.
                    // Once text is on screen the answer is kept as it is instead, so nothing already read changes.
                    if !retried, let self, self.nothingShown(convId, state), OpenAIClient.isTransient(error) {
                        retried = true
                        state.restart()
                        self.clearShown(convId, state)
                        if self.conversation.id == convId { self.delegate?.session(turn: state.turnId, searching: false) }
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        if Task.isCancelled {
                            self.finish(convId, state, status: .cancelled, error: nil)
                            return
                        }
                        continue
                    }
                    self?.finish(convId, state, status: .failed, error: OpenAIClient.describe(error))
                    if (error as? APIError)?.status == 401, !Keychain.keyFromEnvironment { self?.delegate?.sessionKeyRejected(.openai) }
                }
                return
            }
        }
    }

    // MARK: Claude

    private func beginClaude(_ convId: UUID, _ state: Running, key: String) {
        var body = PromptBuilder.claudeRequestBody(for: conversation, model: Settings.claudeModel, effort: Settings.effort,
                                                   style: Settings.style, webSearch: Settings.webSearch)
        let messages = body["messages"] as? [Any] ?? []
        state.task = Task { @MainActor [weak self] in
            var retried = false
            // What the answer's earlier parts contained, when a long search had to be continued in a new request.
            var carried: [JSONValue] = []
            var usage: JSONValue?
            var searches = 0
            var pauses = 0
            while true {
                do {
                    let answered = !(self?.nothingShown(convId, state) ?? true)
                    let r = try await ClaudeClient.stream(body: body, apiKey: key, answered: answered) { ev in
                        self?.handle(ev, convId: convId, state: state)
                    }
                    guard let self else { return }
                    usage = r.usage ?? usage
                    searches += r.searches
                    self.mutate(convId) { c in
                        guard let i = self.turnIndex(c, state.turnId) else { return }
                        c.turns[i].usage = usage
                        c.turns[i].model = r.model
                        c.turns[i].searches = searches
                    }
                    switch r.stopReason {
                    case "pause_turn":
                        // The search ran long and the server paused it: send back what it has so far and it goes on.
                        // A pause that brought nothing new would only repeat itself, and a long run of pauses is cut
                        // short too; ⌘R asks again.
                        pauses += 1
                        if r.content.isEmpty || pauses > Self.maxPauses || Task.isCancelled {
                            let shown = !self.nothingShown(convId, state)
                            self.finish(convId, state, status: shown ? .incomplete : .failed,
                                        error: "Claude paused without finishing the answer. Press ⌘R to retry.")
                            return
                        }
                        carried += r.content
                        body["messages"] = messages + [["role": "assistant", "content": carried.map { $0.any }]]
                        continue
                    case "end_turn", "stop_sequence":
                        if self.nothingShown(convId, state) {
                            self.finish(convId, state, status: .failed, error: "Claude returned an empty answer. Press ⌘R to retry.")
                        } else {
                            self.finish(convId, state, status: .completed, error: nil)
                        }
                    case "max_tokens", "model_context_window_exceeded":
                        self.finish(convId, state, status: .incomplete, error: "The answer hit the output limit and was cut off.")
                    case "refusal":
                        let about = r.stopCategory.map { " (\($0))" } ?? ""
                        self.finish(convId, state, status: .incomplete, error: "Claude's safety filter stopped this answer\(about).")
                    default:
                        self.finish(convId, state, status: .incomplete, error: "The answer stopped early (\(r.stopReason)).")
                    }
                } catch is CancellationError {
                    self?.finish(convId, state, status: .cancelled, error: nil)
                } catch let e as URLError where e.code == .cancelled {
                    self?.finish(convId, state, status: .cancelled, error: nil)
                } catch {
                    // As with ChatGPT: one quiet retry while nothing of the answer is on screen.
                    if !retried, let self, self.nothingShown(convId, state), OpenAIClient.isTransient(error) {
                        retried = true
                        self.clearShown(convId, state)
                        if self.conversation.id == convId { self.delegate?.session(turn: state.turnId, searching: false) }
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        if Task.isCancelled {
                            self.finish(convId, state, status: .cancelled, error: nil)
                            return
                        }
                        continue
                    }
                    self?.finish(convId, state, status: .failed, error: OpenAIClient.describe(error, provider: .claude))
                    if (error as? APIError)?.status == 401, !Keychain.keyFromEnvironment { self?.delegate?.sessionKeyRejected(.claude) }
                }
                return
            }
        }
    }

    // MARK: Gemini

    private func beginGemini(_ convId: UUID, _ state: Running, key: String) {
        let model = Settings.geminiModel
        let body = PromptBuilder.geminiRequestBody(for: conversation, model: model, effort: Settings.effort,
                                                   style: Settings.style, webSearch: Settings.webSearch)
        state.task = Task { @MainActor [weak self] in
            var retried = false
            while true {
                do {
                    let r = try await GeminiClient.stream(model: model, body: body, apiKey: key) { ev in
                        self?.handle(ev, convId: convId, state: state)
                    }
                    guard let self else { return }
                    self.mutate(convId) { c in
                        guard let i = self.turnIndex(c, state.turnId) else { return }
                        c.turns[i].usage = r.usage
                        c.turns[i].model = r.model ?? model
                        c.turns[i].searches = r.searches
                    }
                    if let blocked = r.blockReason {
                        self.finish(convId, state, status: .failed, error: "Gemini declined this question (\(blocked.lowercased())).")
                        return
                    }
                    switch r.finishReason {
                    case "STOP" where self.nothingShown(convId, state):
                        // Gemini now and then ends normally without a word (seen on the real API, 2026-12-09: the same
                        // question answered in full on the next try). Ask once more quietly; a second blank is an error.
                        if !retried {
                            retried = true
                            self.clearShown(convId, state)
                            try? await Task.sleep(nanoseconds: 500_000_000)
                            if Task.isCancelled {
                                self.finish(convId, state, status: .cancelled, error: nil)
                                return
                            }
                            continue
                        }
                        self.finish(convId, state, status: .failed, error: "Gemini returned an empty answer. Press ⌘R to retry.")
                    case "STOP":
                        self.finish(convId, state, status: .completed, error: nil)
                    case "MAX_TOKENS":
                        self.finish(convId, state, status: .incomplete, error: "The answer hit the output limit and was cut off.")
                    case "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII", "LANGUAGE":
                        self.finish(convId, state, status: .incomplete, error: "Gemini's safety filter stopped this answer (\(r.finishReason.lowercased())).")
                    default:
                        self.finish(convId, state, status: .incomplete, error: "The answer stopped early (\(r.finishReason.lowercased())).")
                    }
                } catch is CancellationError {
                    self?.finish(convId, state, status: .cancelled, error: nil)
                } catch let e as URLError where e.code == .cancelled {
                    self?.finish(convId, state, status: .cancelled, error: nil)
                } catch {
                    // As with the others: one quiet retry while nothing of the answer is on screen.
                    if !retried, let self, self.nothingShown(convId, state), OpenAIClient.isTransient(error) {
                        retried = true
                        self.clearShown(convId, state)
                        if self.conversation.id == convId { self.delegate?.session(turn: state.turnId, searching: false) }
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        if Task.isCancelled {
                            self.finish(convId, state, status: .cancelled, error: nil)
                            return
                        }
                        continue
                    }
                    self?.finish(convId, state, status: .failed, error: OpenAIClient.describe(error, provider: .gemini))
                    if (error as? APIError)?.status == 401, !Keychain.keyFromEnvironment { self?.delegate?.sessionKeyRejected(.gemini) }
                }
                return
            }
        }
    }

    private func handle(_ ev: ClaudeEvent, convId: UUID, state: Running) {
        guard running[convId] === state else { return }
        let turnId = state.turnId
        let visible = conversation.id == convId
        switch ev {
        case .text(let delta):
            mutate(convId) { c in
                if let i = turnIndex(c, turnId) { c.turns[i].answer += delta }
            }
            if visible { delegate?.session(turn: turnId, didAppend: delta) }
        case .replace(let text):
            mutate(convId) { c in
                if let i = turnIndex(c, turnId) { c.turns[i].answer = text }
            }
            if visible { delegate?.session(turn: turnId, didRewrite: text) }
        case .searching(let on):
            if visible { delegate?.session(turn: turnId, searching: on) }
        case .citation(let cite):
            var added = false
            mutate(convId) { c in
                if let i = turnIndex(c, turnId), !c.turns[i].citations.contains(cite) {
                    c.turns[i].citations.append(cite)
                    added = true
                }
            }
            if visible && added { delegate?.session(turn: turnId, didCite: cite) }
        }
    }

    /// The stream is still the current one for its conversation and nothing of its answer has arrived that can be
    /// read: spaces and line breaks alone don't count.
    private func nothingShown(_ convId: UUID, _ state: Running) -> Bool {
        guard running[convId] === state else { return false }
        let c = conversation.id == convId ? conversation : background[convId]
        guard let c, let i = turnIndex(c, state.turnId) else { return false }
        return Self.blank(c.turns[i].answer)
    }

    /// Text with nothing to read in it.
    nonisolated static func blank(_ s: String) -> Bool { s.allSatisfy(\.isWhitespace) }

    /// How many times in a row Claude may pause a long search before the answer is given up on.
    static let maxPauses = 8

    /// Takes back whatever blank text an attempt showed, before it is asked again.
    private func clearShown(_ convId: UUID, _ state: Running) {
        var had = false
        mutate(convId) { c in
            if let i = turnIndex(c, state.turnId), !c.turns[i].answer.isEmpty { c.turns[i].answer = ""; had = true }
        }
        if had, conversation.id == convId { delegate?.session(turn: state.turnId, didRewrite: "") }
    }

    /// Applies a change to the conversation that owns a stream, wherever it currently lives.
    private func mutate(_ convId: UUID, _ body: (inout Conversation) -> Void) {
        if conversation.id == convId { body(&conversation) }
        else if background[convId] != nil { body(&background[convId]!) }
    }

    private func turnIndex(_ c: Conversation, _ id: UUID) -> Int? {
        c.turns.lastIndex { $0.id == id }
    }

    private func handle(_ ev: StreamEvent, convId: UUID, state: Running) {
        guard running[convId] === state else { return }
        let turnId = state.turnId
        let visible = conversation.id == convId

        switch ev {
        case .created:
            break
        case .itemAdded(_, let item):
            if item["type"]?.string == "message", let id = item["id"]?.string {
                state.phases[id] = item["phase"]?.string ?? "final_answer"
            }
        case .textDelta(let itemId, var delta):
            guard state.phases[itemId] != "commentary", !delta.isEmpty else { return }
            if !state.answerItems.contains(itemId) {
                // A second answer message continues as a new paragraph.
                if !state.answerItems.isEmpty { delta = "\n\n" + delta }
                state.answerItems.insert(itemId)
            }
            mutate(convId) { c in
                if let i = turnIndex(c, turnId) { c.turns[i].answer += delta }
            }
            if visible { delegate?.session(turn: turnId, didAppend: delta) }
        case .itemDone(let index, let item):
            state.done[index] = item
            if item["type"]?.string == "web_search_call", let id = item["id"]?.string {
                state.searches.insert(id)
            }
        case .searching(let on):
            if visible { delegate?.session(turn: turnId, searching: on) }
        case .annotation(_, let a):
            guard a["type"]?.string == "url_citation", let url = a["url"]?.string else { return }
            let cite = Citation(url: url, title: a["title"]?.string ?? "")
            var added = false
            mutate(convId) { c in
                if let i = turnIndex(c, turnId), !c.turns[i].citations.contains(cite) {
                    c.turns[i].citations.append(cite)
                    added = true
                }
            }
            if visible && added { delegate?.session(turn: turnId, didCite: cite) }
        case .finished(let response):
            let statusText = response["status"]?.string ?? "completed"
            // The finished response lists the whole answer; the items seen finishing one by one stand in only when
            // it lists none.
            var output = response["output"]?.array ?? []
            if output.isEmpty { output = state.done.keys.sorted().compactMap { state.done[$0] } }
            let final = Self.answerText(output)
            var shown = ""
            mutate(convId) { c in
                guard let i = turnIndex(c, turnId) else { return }
                c.turns[i].output = output
                c.turns[i].usage = response["usage"]
                c.turns[i].model = response["model"]?.string
                c.turns[i].searches = state.searches.count
                shown = c.turns[i].answer
            }
            // Parts of the answer may never have arrived as it was written (only its start, only blank space, or a
            // refusal said only at the end): the finished text is what is shown, saved and sent back later.
            if statusText != "failed", !Self.blank(final), final != shown {
                var added: [Citation] = []
                mutate(convId) { c in
                    guard let i = turnIndex(c, turnId) else { return }
                    c.turns[i].answer = final
                    for cite in Self.citations(output) where !c.turns[i].citations.contains(cite) {
                        c.turns[i].citations.append(cite)
                        added.append(cite)
                    }
                }
                if visible {
                    delegate?.session(turn: turnId, didRewrite: final)
                    for cite in added { delegate?.session(turn: turnId, didCite: cite) }
                }
            }
            switch statusText {
            case "completed" where nothingShown(convId, state):
                // Say so, as for Claude and Gemini, rather than leave a blank answer marked as done.
                finish(convId, state, status: .failed, error: "ChatGPT returned an empty answer. Press ⌘R to retry.")
            case "completed":
                finish(convId, state, status: .completed, error: nil)
            case "incomplete":
                let reason = response["incomplete_details"]?["reason"]?.string ?? "unknown"
                finish(convId, state, status: .incomplete, error: reason == "max_output_tokens"
                       ? "The answer hit the output limit and was cut off." : "The answer stopped early (\(reason)).")
            default:
                let msg = response["error"]?["message"]?.string ?? "The request failed."
                finish(convId, state, status: .failed, error: msg)
            }
        case .error(let message, _):
            finish(convId, state, status: .failed, error: message)
        }
    }

    /// The visible answer in a finished response's output: its messages (text, or a refusal), leaving out
    /// commentary. Joined as the stream shows them.
    nonisolated static func answerText(_ output: [JSONValue]) -> String {
        output.compactMap { item -> String? in
            guard item["type"]?.string == "message", item["phase"]?.string != "commentary" else { return nil }
            let parts = (item["content"]?.array ?? []).compactMap { part -> String? in
                switch part["type"]?.string {
                case "output_text": return part["text"]?.string
                case "refusal": return part["refusal"]?.string
                default: return nil
                }
            }
            let text = parts.joined()
            return text.isEmpty ? nil : text
        }.joined(separator: "\n\n")
    }

    /// The sources a finished response's answer cites.
    nonisolated static func citations(_ output: [JSONValue]) -> [Citation] {
        var out: [Citation] = []
        for item in output where item["type"]?.string == "message" && item["phase"]?.string != "commentary" {
            for part in item["content"]?.array ?? [] {
                for a in part["annotations"]?.array ?? [] where a["type"]?.string == "url_citation" {
                    guard let url = a["url"]?.string else { continue }
                    let c = Citation(url: url, title: a["title"]?.string ?? "")
                    if !out.contains(c) { out.append(c) }
                }
            }
        }
        return out
    }

    /// Ends a stream once; later calls for the same (or an older) stream are ignored.
    private func finish(_ convId: UUID, _ state: Running, status: TurnStatus, error: String?) {
        guard running[convId] === state else { return }
        running[convId] = nil
        var finished: Turn?
        var restored = false
        mutate(convId) { c in
            guard let i = turnIndex(c, state.turnId) else { return }
            // Answering again that fails, even part-way, or ends with nothing to show leaves the earlier answer in
            // place; the reason is shown under it this once without being saved with it. Only an answer the user
            // stopped part-way, or one cut off by the length limit, stays as far as it got.
            if restorePrevious(&c, i, state, evenIfShown: status == .failed) {
                restored = true
                c.updated = Date()
                finished = c.turns[i]
                if status != .cancelled { finished?.error = "Couldn't answer again: " + (error ?? "the new answer was empty.") }
                return
            }
            if c.turns[i].output.isEmpty && !state.done.isEmpty {
                c.turns[i].output = state.done.keys.sorted().compactMap { state.done[$0] }
            }
            c.turns[i].status = status
            c.turns[i].error = error
            c.turns[i].finished = Date()
            c.updated = Date()
            finished = c.turns[i]
        }
        if conversation.id == convId {
            store.save(conversation)
            if let t = finished { delegate?.session(didFinish: t, restored: restored) }
            if restored, let edit = state.edit { delegate?.sessionReturnEdit(text: edit.text, images: edit.images) }
            // Shown elsewhere meanwhile, the edit stays kept with its conversation (`returnedEdit`).
        } else if let c = background.removeValue(forKey: convId) {
            store.save(c)
        }
    }

    /// Puts back the question and answer a new attempt was meant to replace, if that attempt has shown nothing (or
    /// regardless), with the title they had. An edited question that goes unanswered is kept with the conversation
    /// to send again (`returnedEdit`).
    private func restorePrevious(_ c: inout Conversation, _ i: Int, _ state: Running, evenIfShown: Bool = false) -> Bool {
        guard var old = state.previous, Self.blank(c.turns[i].answer) || evenIfShown else { return false }
        // Settings changes noted for the new attempt still hold for the conversation.
        old.preItems = c.turns[i].preItems
        c.turns[i] = old
        if let title = state.previousTitle { c.title = title }
        if let edit = state.edit {
            c.returnedEdit = Draft(text: edit.text, images: edit.images, editingTurn: old.id, conversation: c.id)
        }
        return true
    }

    /// Waits for running answers to be written (app quit).
    func flushForQuit() {
        for (id, r) in running {
            r.task?.cancel()
            mutate(id) { c in
                // Quitting part-way through: the complete earlier answer is worth more than a fragment.
                if let i = turnIndex(c, r.turnId) { _ = restorePrevious(&c, i, r, evenIfShown: true) }
            }
        }
        if !conversation.isEmpty { store.save(conversation, sync: true) }
        for (_, c) in background { store.save(c, sync: true) }
    }
}
