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
    /// The attempt came to nothing and the question is being asked once more: whatever the first try left under
    /// the answer (blank text, sources, the mark of a search) is gone.
    func session(turnStartedOver turn: UUID)
    /// `restored`: answering again came to nothing and this is the earlier answer, back as it was.
    /// `passing`: the turn's `error` is a remark for this moment only; the saved turn has none.
    func session(didFinish turn: Turn, restored: Bool, passing: Bool)
    /// The service rejected the stored key (401): ask for a new one.
    func sessionKeyRejected(_ provider: Provider)
    /// An edited question could not be answered and the earlier question is back: the edit returns to the input box.
    func sessionReturnEdit(text: String, images: [ImageRef])
    /// True while an edit of this question is being written in the input box (or put aside behind a search).
    func sessionIsEditing(_ turn: UUID) -> Bool
}

extension ChatSessionDelegate {
    func sessionIsEditing(_ turn: UUID) -> Bool { false }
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
        /// ChatGPT's answer as its stream has told of it so far: each message of it, in the order it was first
        /// heard of. An event names its message by id, by its place in the response's output, or both; the two
        /// lists below find it again either way.
        var messages: [Message] = []
        private var byId: [String: Int] = [:]
        private var byPlace: [Int: Int] = [:]
        /// The messages the finished response lists, in its order. Until it has listed any, the answer is the
        /// messages heard of, in the order of their places.
        var listed: [Int]?
        var done: [Int: JSONValue] = [:]         // output index → finished item
        var searches: Set<String> = []

        /// One message of the answer. What it is (the answer, or a progress note), its text and its sources are
        /// each taken from whichever event says them, and the finished response has the last word.
        struct Message {
            var id: String?
            /// Its place in the response's output.
            var place: Int?
            /// Taken into another message: an event tied the two together.
            var gone = false
            /// "commentary" for a progress note. Nil until an event says: its text then shows, as the answer's
            /// does, and is taken back if it turns out to be a note.
            var phase: String?
            /// Its text by content part: as far as it has arrived, or whole once a "done" event gave it.
            var parts: [Int: String] = [:]
            var citations: [Citation] = []
            var text: String { parts.keys.sorted().compactMap { parts[$0] }.joined() }
            var isNote: Bool { phase == "commentary" }

            /// The text and sources of a message's content, part by part.
            static func content(_ item: JSONValue) -> (parts: [Int: String], citations: [Citation]) {
                var whole: [Int: String] = [:]
                var cites: [Citation] = []
                for (i, part) in (item["content"]?.array ?? []).enumerated() {
                    switch part["type"]?.string {
                    case "output_text": whole[i] = part["text"]?.string ?? ""
                    case "refusal": whole[i] = part["refusal"]?.string ?? ""
                    default: continue
                    }
                    for c in ChatSession.cited(part["annotations"]?.array ?? []) where !cites.contains(c) { cites.append(c) }
                }
                return (whole, cites)
            }

            /// Takes a finished message, as its "done" event or the finished response gives it: what it is, its
            /// whole text and its sources.
            mutating func take(_ item: JSONValue) {
                phase = item["phase"]?.string ?? phase ?? "final_answer"
                let (whole, cites) = Self.content(item)
                // An item listed without its text (only the stream carried it) doesn't empty what was read.
                let finished = whole.keys.sorted().compactMap { whole[$0] }.joined()
                guard !ChatSession.blank(finished) || ChatSession.blank(text) else { return }
                parts = whole
                citations = cites
            }
        }

        /// The message an event is about, found by its id first and by its place otherwise; a new one when
        /// neither is known yet. An event that gives both ties a message heard of only by place (or only by id)
        /// to its other name.
        func find(id: String?, place: Int?) -> Int {
            if let id, let at = byId[id] {
                if let place {
                    if let other = byPlace[place], other != at, messages[other].id == nil { absorb(other, into: at) }
                    if messages[at].place == nil, byPlace[place] == nil || byPlace[place] == at {
                        messages[at].place = place
                        byPlace[place] = at
                    }
                }
                return at
            }
            if let place, let at = byPlace[place], id == nil || messages[at].id == nil {
                if let id {
                    messages[at].id = id
                    byId[id] = at
                }
                return at
            }
            // Text that comes with neither is taken to be one message's.
            if id == nil, place == nil,
               let at = messages.indices.first(where: { !messages[$0].gone && messages[$0].id == nil && messages[$0].place == nil }) {
                return at
            }
            // Not heard of before (or its place is known under another id, and ids come first).
            messages.append(Message(id: id, place: place.flatMap { byPlace[$0] == nil ? $0 : nil }))
            let at = messages.count - 1
            if let id { byId[id] = at }
            if let place = messages[at].place { byPlace[place] = at }
            return at
        }

        func message(id: String? = nil, place: Int? = nil, _ change: (inout Message) -> Void) {
            let at = find(id: id, place: place)
            change(&messages[at])
        }

        /// A finished message, by its "done" event or the finished response's list. Text that came with neither
        /// an id nor a place can still be tied to it: what a stream wrote of a message is the start of that
        /// message's finished text.
        @discardableResult
        func finished(_ item: JSONValue, place: Int?) -> Int {
            let at = find(id: item["id"]?.string.flatMap { $0.isEmpty ? nil : $0 }, place: place)
            let whole = Message.content(item).parts
            let text = whole.keys.sorted().compactMap { whole[$0] }.joined()
            if messages[at].parts.isEmpty, !text.isEmpty,
               let loose = messages.indices.first(where: { !messages[$0].gone && $0 != at && messages[$0].id == nil && messages[$0].place == nil
                                                            && !messages[$0].text.isEmpty && text.hasPrefix(messages[$0].text) }) {
                absorb(loose, into: at)
            }
            messages[at].take(item)
            return at
        }

        /// `other` was the same message as `at` all along: what only it had heard goes over, and it is no more.
        private func absorb(_ other: Int, into at: Int) {
            for (part, text) in messages[other].parts where messages[at].parts[part] == nil { messages[at].parts[part] = text }
            for c in messages[other].citations where !messages[at].citations.contains(c) { messages[at].citations.append(c) }
            if messages[at].phase == nil { messages[at].phase = messages[other].phase }
            // Whatever is said of its place from now on is said of this one.
            if let place = messages[other].place {
                if messages[at].place == nil { messages[at].place = place }
                byPlace[place] = at
            }
            messages[other].gone = true
            messages[other].parts = [:]
            messages[other].citations = []
            if let listed, let i = listed.firstIndex(of: other) {
                self.listed?.remove(at: i)
                if !listed.contains(at) { self.listed?.insert(at, at: i) }
            }
        }

        /// The messages of the answer, in the answer's order: as the finished response lists them, and until then
        /// by their places in the output (a message whose place nobody said, after those, as it was heard of).
        private var order: [Int] {
            if let listed { return listed }
            return messages.indices.filter { !messages[$0].gone }
                .sorted { (messages[$0].place ?? Int.max, $0) < (messages[$1].place ?? Int.max, $1) }
        }

        /// The answer as it stands: every message that is not a progress note, one paragraph after the other, and
        /// the sources those messages cite.
        var answer: (text: String, citations: [Citation]) {
            var texts: [String] = []
            var cites: [Citation] = []
            for at in order {
                let m = messages[at]
                guard !m.isNote else { continue }
                let text = m.text
                if !text.isEmpty { texts.append(text) }
                for c in m.citations where !cites.contains(c) { cites.append(c) }
            }
            return (texts.joined(separator: "\n\n"), cites)
        }
        /// The question and answer this attempt is meant to replace (⌘R, or an edited question). They come back if
        /// the new attempt fails or produces nothing.
        var previous: Turn?
        /// The edited question, when this attempt answers one.
        var edit: (text: String, images: [ImageRef])?
        /// The conversation's title before an edited first question renamed it; it comes back with `previous`.
        var previousTitle: String?
        /// Said under the answer this once, without being saved with it (a picture of an earlier question could
        /// not be read when the request was made).
        var note: String?
        init(turnId: UUID) { self.turnId = turnId }

        /// Forgets what a failed attempt reported, before the request is sent again.
        func restart() {
            messages = []
            byId = [:]
            byPlace = [:]
            listed = nil
            done = [:]
            searches = []
        }

        /// Keeps a finished item to send back later, at its place in the output; one whose place nobody said,
        /// after the others, in the order it finished.
        func keep(_ item: JSONValue, place: Int?) {
            done[place ?? (1_000_000 + done.count)] = item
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
            guard let last = conversation.turns.last, turn == last.id else { return }
            var kept = edit
            kept.conversation = conversation.id
            // What is in the box is an edit of the question as it is now.
            kept.editingRevision = last.revision
            conversation.returnedEdit = kept
            return
        }
        // Restoring after the app ended with an edit of another conversation in the box: it goes to that one. Whether
        // it is still an edit of the question there is decided when that conversation is shown (if the question has
        // changed since, it comes back as plain text); either way it is not lost.
        let owner = edit.conversation.flatMap { id in background[id] != nil ? nil : store.conversation(id) }
            ?? store.conversation(endingWith: turn)
        guard var c = owner, c.id != conversation.id else { return }
        if c.returnedEdit == nil {
            var kept = edit
            kept.conversation = c.id
            c.returnedEdit = kept
            store.save(c)
        }
    }

    /// Hands over the edit kept with the conversation on screen for its last question, which then no longer keeps it.
    /// One for a question that is no longer the last stays where it is (`takeStrandedEdit`).
    func takeReturnedEdit() -> Draft? {
        guard let e = returnedEdit else { return nil }
        conversation.returnedEdit = nil
        saveUnlessAnsweringAgain()
        return e
    }

    /// The edit kept with the conversation on screen, if there is one for its last question, without taking it.
    var returnedEdit: Draft? {
        guard let e = conversation.returnedEdit, e.edits(conversation.turns.last) else { return nil }
        return e
    }

    /// An edit kept with the conversation on screen whose question is no longer the last one: another question was
    /// asked before the box was free to take the edit back. It can't replace its question any more, and nothing
    /// else would ever show it again, so it is handed over to be written on as a question of its own (or deleted),
    /// and the conversation no longer keeps it.
    func takeStrandedEdit() -> Draft? {
        guard let e = conversation.returnedEdit, !e.edits(conversation.turns.last) else { return nil }
        conversation.returnedEdit = nil
        saveUnlessAnsweringAgain()
        return e
    }

    /// Saves the conversation on screen, unless its last answer is being written again: the file keeps the earlier
    /// answer until the new one is there, and is saved then.
    private func saveUnlessAnsweringAgain() {
        guard !conversation.isEmpty, running[conversation.id]?.previous == nil else { return }
        store.save(conversation)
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
        // A newer edit of the last question takes over from an attempt still being answered. That attempt is not
        // stopped as ⌘. stops one: nothing of it is handed back to the input box or kept to send again.
        var earlier: (turn: Turn, title: String)?
        if replacingLast, let r = running[conversation.id] { earlier = supersede(r) }
        guard !isStreaming else { return }

        if replacingLast, var last = conversation.turns.popLast() {
            // The earlier question and answer stay saved, and come back, until the edited one is answered. After an
            // edit that was itself replaced, they are still the ones from before it.
            let original = earlier?.turn ?? last
            let originalTitle = earlier?.title ?? conversation.title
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

    /// Ends an attempt that a newer edit of the same question replaces, without a word to the window. Returns what to
    /// go back to should the newer edit fail in its turn: the question and answer from before the attempt or, for a
    /// question that was new, the question with its answer as far as it got. Whatever the ended attempt still
    /// reports is ignored (`finish` and `handle` only listen to the attempt that is running).
    private func supersede(_ r: Running) -> (turn: Turn, title: String)? {
        r.task?.cancel()
        running[conversation.id] = nil
        guard let i = turnIndex(conversation, r.turnId) else { return nil }
        if let previous = r.previous { return (previous, r.previousTitle ?? conversation.title) }
        var t = conversation.turns[i]
        if t.output.isEmpty && !r.done.isEmpty { t.output = r.done.keys.sorted().compactMap { r.done[$0] } }
        t.status = .cancelled
        t.error = nil
        t.finished = Date()
        return (t, conversation.title)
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

        // A question is never asked without a picture it was meant to carry: nothing is sent, and what is to be
        // done is said (an answer being written again keeps the earlier one; an edit goes back to the input box).
        guard turn.images.allSatisfy(store.imageReadable) else {
            finish(convId, state, status: .failed, error: "An attached image can't be read. Press ↑ to remove it and ask again.")
            return
        }
        // A picture of an earlier question that is gone can't hold the conversation up for good: the request says
        // in its place that there was one, and the answer is marked as written without it.
        if conversation.turns.dropLast().contains(where: { !$0.images.allSatisfy(store.imageReadable) }) {
            state.note = "An earlier image can't be read, so this answer was written without it."
        }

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
        let body = PromptBuilder.requestBody(for: conversation, webSearch: Settings.webSearch, store: store)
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
                                                   style: Settings.style, webSearch: Settings.webSearch, store: store)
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
                        if !Self.goesOn(r.content) || pauses > Self.maxPauses || Task.isCancelled {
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
                                                   style: Settings.style, webSearch: Settings.webSearch, store: store)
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

    /// Text with nothing to read in it: blank space, characters that draw nothing (zero-width spaces and the like)
    /// and lines that are only a Markdown dividing line. Nothing is taken out of text that does have something to
    /// read: a joiner inside a word or an emoji belongs to it.
    nonisolated static func blank(_ s: String) -> Bool {
        func invisible(_ u: Unicode.Scalar) -> Bool {
            u.properties.isWhitespace || u.properties.isDefaultIgnorableCodePoint || u.properties.generalCategory == .control
        }
        if s.unicodeScalars.allSatisfy(invisible) { return true }
        // "---", "***", "___" (three or more of one mark, spaces allowed between): a line across the page.
        // And a line that only says where a link's name leads ("[name]: address"): the page draws nothing for it.
        return s.split(whereSeparator: \.isNewline).allSatisfy { line in
            let marks = line.unicodeScalars.filter { !invisible($0) }
            guard let first = marks.first else { return true }
            if marks.count >= 3 && "-*_".unicodeScalars.contains(first) && marks.allSatisfy({ $0 == first }) { return true }
            return definesLink(String(line))
        }
    }

    /// A line that is a Markdown link definition and nothing else, in its plainest form: a name in square
    /// brackets, a colon, an address without spaces, and perhaps a title in quotes. Anything less plain (brackets
    /// or a backslash in the name or the address, an address the page would refuse to link) is not taken for one,
    /// so text is never called blank that the page would show.
    nonisolated static func definesLink(_ line: String) -> Bool {
        let pattern = #"^ {0,3}\[([^\[\]\\]+)\]:[ \t]*(<[^<>\\\s]+>|[^\s<>()\[\]\\]+)(?:[ \t]+(?:"[^"\\]*"|'[^'\\]*'))?[ \t]*$"#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) else { return false }
        let ns = line as NSString
        guard !ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        let address = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: CharacterSet(charactersIn: "<>")).lowercased()
        return !["javascript:", "vbscript:", "file:", "data:"].contains { address.hasPrefix($0) }
    }

    /// How many times in a row Claude may pause a long search before the answer is given up on.
    static let maxPauses = 8

    /// Whether a paused response brought anything to go on from: text that can be read, or a step of its own
    /// work (a search asked for or answered, its thinking). A block of text with nothing in it is not: sent back,
    /// it would only be paused again.
    nonisolated static func goesOn(_ content: [JSONValue]) -> Bool {
        content.contains { block in
            switch block["type"]?.string {
            case nil: return false
            case "text": return !blank(block["text"]?.string ?? "")
            case "thinking": return !(block["thinking"]?.string ?? "").isEmpty || !(block["signature"]?.string ?? "").isEmpty
            default: return true
            }
        }
    }

    /// Takes back whatever an attempt left behind before it is asked again: blank text, the sources it named
    /// and its searches. What the second try says is then all there is, as if it had been the first.
    private func clearShown(_ convId: UUID, _ state: Running) {
        mutate(convId) { c in
            guard let i = turnIndex(c, state.turnId) else { return }
            c.turns[i].answer = ""
            c.turns[i].citations = []
            c.turns[i].searches = 0
        }
        if conversation.id == convId { delegate?.session(turnStartedOver: state.turnId) }
    }

    /// Applies a change to the conversation that owns a stream, wherever it currently lives.
    private func mutate(_ convId: UUID, _ body: (inout Conversation) -> Void) {
        if conversation.id == convId { body(&conversation) }
        else if background[convId] != nil { body(&background[convId]!) }
    }

    private func turnIndex(_ c: Conversation, _ id: UUID) -> Int? {
        c.turns.lastIndex { $0.id == id }
    }

    /// Brings the turn in line with what ChatGPT's messages say so far: its answer and its sources. Text that is
    /// simply more of the same is added on; anything else (a note taken back, the finished text taking the place of
    /// a part that never arrived) is written afresh.
    private func show(_ convId: UUID, _ state: Running) {
        let (text, cites) = state.answer
        var shown: String?
        var had: [Citation] = []
        mutate(convId) { c in
            guard let i = turnIndex(c, state.turnId) else { return }
            shown = c.turns[i].answer
            had = c.turns[i].citations
            c.turns[i].answer = text
            c.turns[i].citations = cites
        }
        guard let shown, conversation.id == convId else { return }
        if text != shown {
            if text.utf8.starts(with: shown.utf8), let more = String(text.utf8.dropFirst(shown.utf8.count)) {
                delegate?.session(turn: state.turnId, didAppend: more)
            } else {
                delegate?.session(turn: state.turnId, didRewrite: text)
            }
        }
        for cite in cites where !had.contains(cite) { delegate?.session(turn: state.turnId, didCite: cite) }
    }

    private func handle(_ ev: StreamEvent, convId: UUID, state: Running) {
        guard running[convId] === state else { return }
        let turnId = state.turnId
        let visible = conversation.id == convId

        switch ev {
        case .created:
            break
        case .itemAdded(let index, let item):
            guard item["type"]?.string == "message" else { break }
            state.message(id: item["id"]?.string.flatMap { $0.isEmpty ? nil : $0 }, place: index) { m in
                m.phase = item["phase"]?.string ?? "final_answer"
                // Text an announcement already carries is the start of the message, as if written since.
                if m.parts.isEmpty { m.parts = Running.Message.content(item).parts.filter { !$0.value.isEmpty } }
            }
            show(convId, state)
        case .textDelta(let at, let part, let delta):
            guard !delta.isEmpty else { return }
            state.message(id: at.id, place: at.index) { $0.parts[part, default: ""] += delta }
            show(convId, state)
        case .textDone(let at, let part, let text, let annotations):
            state.message(id: at.id, place: at.index) { m in
                m.parts[part] = text
                for c in Self.cited(annotations) where !m.citations.contains(c) { m.citations.append(c) }
            }
            show(convId, state)
        case .itemDone(let index, let item):
            state.keep(item, place: index)
            if item["type"]?.string == "web_search_call", let id = item["id"]?.string {
                state.searches.insert(id)
            }
            if item["type"]?.string == "message" {
                state.finished(item, place: index)
                show(convId, state)
            }
        case .searching(let on):
            if visible { delegate?.session(turn: turnId, searching: on) }
        case .annotation(let at, let a):
            guard let cite = Self.cited([a]).first else { return }
            state.message(id: at.id, place: at.index) { if !$0.citations.contains(cite) { $0.citations.append(cite) } }
            show(convId, state)
        case .finished(let response):
            let statusText = response["status"]?.string ?? "completed"
            let listed = response["output"]?.array ?? []
            // What is kept to send back later: the finished response's own list; the items seen finishing one by
            // one stand in only when it lists none.
            var output = listed
            if output.isEmpty { output = state.done.keys.sorted().compactMap { state.done[$0] } }
            for item in listed where item["type"]?.string == "web_search_call" {
                if let id = item["id"]?.string { state.searches.insert(id) }
            }
            // Parts of the answer may never have arrived as it was written (only its start, only blank space, a
            // refusal or a source said only at the end, a progress note nobody announced). The messages the finished
            // response lists are then the answer, each as it is listed; where it lists none (nothing at all, or
            // only the searches), the messages heard of on the way stand. A listed message is the one the stream
            // told of under the same id, or, where either went without an id, at the same place in the output.
            if statusText != "failed" {
                var order: [Int] = []
                for (place, item) in listed.enumerated() where item["type"]?.string == "message" {
                    let at = state.finished(item, place: place)
                    if !order.contains(at) { order.append(at) }
                }
                if !order.isEmpty { state.listed = order }
            }
            mutate(convId) { c in
                guard let i = turnIndex(c, turnId) else { return }
                c.turns[i].output = output
                c.turns[i].usage = response["usage"]
                c.turns[i].model = response["model"]?.string
                c.turns[i].searches = state.searches.count
            }
            if statusText != "failed" { show(convId, state) }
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

    /// The sources among a text's annotations.
    nonisolated static func cited(_ annotations: [JSONValue]) -> [Citation] {
        var out: [Citation] = []
        for a in annotations where a["type"]?.string == "url_citation" {
            guard let url = a["url"]?.string else { continue }
            let c = Citation(url: url, title: a["title"]?.string ?? "")
            if !out.contains(c) { out.append(c) }
        }
        return out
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
        var passing = false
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
            if state.edit != nil {
                // The edit has replaced the question for good. Whatever was written as an edit of the earlier
                // version and is still lying in a file somewhere is no longer an edit of this one; an edit begun
                // while this one was being answered (kept here, or in the box: `didFinish`) goes on being one.
                c.turns[i].revision = c.turns[i].questionRevision + 1
                if c.returnedEdit?.editingTurn == c.turns[i].id { c.returnedEdit?.editingRevision = c.turns[i].revision }
            }
            finished = c.turns[i]
            // Said this once under an answer that has nothing else to say; the file keeps the answer as it is.
            if finished?.error == nil, let note = state.note { finished?.error = note; passing = true }
        }
        if conversation.id == convId {
            store.save(conversation)
            if let t = finished { delegate?.session(didFinish: t, restored: restored, passing: passing) }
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
        // An edit begun after this one was sent is the newer writing, and it stays: one kept with the conversation
        // since, or one being written in the box right now. The version that went unanswered under it was already
        // replaced there, so it is not kept to come back once the newer one is sent or given up (it would bring
        // back what that one took out, a picture for one).
        if let edit = state.edit, c.returnedEdit == nil, delegate?.sessionIsEditing(old.id) != true {
            c.returnedEdit = Draft(text: edit.text, images: edit.images, editingTurn: old.id, conversation: c.id,
                                   editingRevision: old.revision)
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
