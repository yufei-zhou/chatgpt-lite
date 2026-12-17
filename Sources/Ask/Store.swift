import Foundation

/// Local persistence: one JSON file per conversation, processed images, a summary index and the UI state.
/// Everything lives in ~/Library/Application Support/ChatGPT Lite (override with ASK_DATA_DIR for tests).
final class Store {
    static let shared = Store(root: Store.defaultRoot)

    private static var defaultRoot: URL {
        if let override = ProcessInfo.processInfo.environment["ASK_DATA_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        // Unit tests never touch the real chats, whatever the environment says.
        if NSClassFromString("XCTestCase") != nil {
            return FileManager.default.temporaryDirectory.appendingPathComponent("AskTests-shared-" + UUID().uuidString, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ChatGPT Lite", isDirectory: true)
    }

    /// Where trashed files go: the Trash, so a deleted conversation can still be recovered. False when the file
    /// could not be moved. A test launch (its own data folder) never fills the real Trash: its files go to a folder
    /// of its own, "Removed".
    lazy var discard: (URL) -> Bool = { [root] url in
        let fm = FileManager.default
        guard Self.isTestLaunch else { return (try? fm.trashItem(at: url, resultingItemURL: nil)) != nil }
        let bin = root.appendingPathComponent("Removed", isDirectory: true)
        try? fm.createDirectory(at: bin, withIntermediateDirectories: true)
        return (try? fm.moveItem(at: url, to: bin.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent))) != nil
    }

    static var isTestLaunch: Bool {
        ProcessInfo.processInfo.environment["ASK_DATA_DIR"]?.isEmpty == false || NSClassFromString("XCTestCase") != nil
    }

    let root: URL
    let conversationsDir: URL
    let imagesDir: URL
    private let indexURL: URL
    private let stateURL: URL
    private let io = DispatchQueue(label: "ask.store.io", qos: .utility)
    /// Search runs here, one query at a time, and keeps each conversation's searchable text once it has read it.
    private let searchQueue = DispatchQueue(label: "ask.store.search", qos: .userInitiated)
    private var searchBodies: [UUID: String] = [:]
    private let searchLock = NSLock()
    private var latestSearch = 0
    /// Debug channel only: makes every search this much slower, to test a list waiting for its results.
    var debugSearchDelay: TimeInterval = 0

    /// The history as the window lists it: what is on disk, with any newer version still waiting to be written
    /// in its place. Every conversation listed can be opened.
    private(set) var index: [ConversationSummary] = []
    var state = AppState()

    // Main thread. Saved versions not yet known to be on disk (queued, or a write that failed); each is the newest
    // version of its conversation and is what opening it gives.
    private var unsaved: [UUID: (version: Int, conversation: Conversation)] = [:]
    private var saveVersion = 0
    /// Conversations whose last write failed. They are written again with the next save, on hide and on quit.
    private(set) var failed: Set<UUID> = []
    /// Told whenever `failed` changes.
    var onSaveProblem: (() -> Void)?
    /// The listing of what is on disk, as last heard from the io queue (its `seq` orders the copies).
    private var committed: [ConversationSummary] = []
    private var committedSeq = 0

    // io queue only. `disk` is exactly what index.json holds: summaries of conversation files written in full.
    private var disk: [ConversationSummary] = []
    private var diskSeq = 0
    /// Images each conversation file refers to, keyed by file name and checked against its date and size.
    private var fileImages: [String: (date: Date, size: Int, images: [String])] = [:]

    init(root: URL) {
        let fm = FileManager.default
        self.root = root
        conversationsDir = root.appendingPathComponent("Conversations", isDirectory: true)
        imagesDir = root.appendingPathComponent("Images", isDirectory: true)
        indexURL = root.appendingPathComponent("index.json")
        stateURL = root.appendingPathComponent("state.json")
        for dir in [root, conversationsDir, imagesDir] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        load()
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.withoutEscapingSlashes]
        return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private func load() {
        if let data = try? Data(contentsOf: stateURL), let s = try? Self.decoder.decode(AppState.self, from: data) {
            state = s
        }
        // The index is used only if it lists exactly the conversation files there are; otherwise (a write that
        // failed half-way, a file put back from the Trash) it is made again from the files.
        let files = Set(((try? FileManager.default.contentsOfDirectory(atPath: conversationsDir.path)) ?? [])
            .filter { $0.hasSuffix(".json") }.compactMap { UUID(uuidString: String($0.dropLast(5))) })
        if let data = try? Data(contentsOf: indexURL), let i = try? Self.decoder.decode([ConversationSummary].self, from: data),
           i.allSatisfy({ $0.images != nil && $0.preview != nil }), Set(i.map(\.id)) == files, i.count == files.count {
            disk = i
        } else {
            disk = files.compactMap { id -> ConversationSummary? in readConversation(url(for: id)).map(Self.summary) }
                .sorted { $0.updated > $1.updated }
            if let data = try? Self.encoder.encode(disk) { try? data.write(to: indexURL, options: .atomic) }
        }
        committed = disk
        index = disk
    }

    /// The listing: what is on disk, with the versions still waiting to be written put in their place.
    private func relist() {
        var byId = Dictionary(committed.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for (id, u) in unsaved { byId[id] = Self.summary(u.conversation) }
        index = byId.values.sorted { $0.updated > $1.updated }
    }

    /// Called on the main thread with a copy of the io queue's listing; older copies arriving late are ignored.
    private func publish(_ list: [ConversationSummary], seq: Int) {
        guard seq > committedSeq else { return }
        committedSeq = seq
        committed = list
        relist()
    }

    // MARK: Conversations

    private static func summary(_ c: Conversation) -> ConversationSummary {
        ConversationSummary(id: c.id, title: c.title, updated: c.updated, turns: c.turns.count,
                            images: c.turns.flatMap { $0.images.map(\.id) },
                            preview: preview(c.turns.first { !$0.answer.isEmpty }?.answer ?? ""))
    }

    /// One plain line from the start of an answer: Markdown marks, math markup and source links taken out, while
    /// what reads as plain text stays (prices in dollars, snake_case names, a lone asterisk, a link's words).
    static func preview(_ answer: String) -> String {
        var s = String(answer.prefix(600))
        let rules: [(String, String)] = [
            (#"!\[[^\]]*\]\([^)]*\)"#, ""),                              // images
            (#"\(\[[^\]]*\]\([^)]*\)\)"#, ""),                           // a source in brackets: ([site](url))
            (#"\[([^\]]*)\]\([^)]*\)"#, "$1"),                            // a link keeps its words
            (#"```[\w+#.-]*"#, " "),
            (#"\$\$(.+?)\$\$"#, "$1"),                                    // display math
            (#"(?<![\\\w$])\$(?=[^\s$])([^$\n]*?[^\s$\\])\$(?![\w$])"#, "$1"),  // inline math; never "$5 … $9"
            (#"\\[()\[\]]"#, ""),
            (#"\\cdot(?![A-Za-z])"#, "·"), (#"\\times(?![A-Za-z])"#, "×"), (#"\\pi(?![A-Za-z])"#, "π"),
            (#"\\leq?(?![A-Za-z])"#, "≤"), (#"\\geq?(?![A-Za-z])"#, "≥"), (#"\\neq?(?![A-Za-z])"#, "≠"),
            (#"\\approx(?![A-Za-z])"#, "≈"), (#"\\to(?![A-Za-z])"#, "→"), (#"\\infty(?![A-Za-z])"#, "∞"),
            (#"\\(?:mathbf|mathrm|mathit|textbf|text|operatorname|boldsymbol)\{([^{}]*)\}"#, "$1"),
            (#"\\frac\{([^{}]*)\}\{([^{}]*)\}"#, "$1/$2"),
            (#"\\sqrt\{([^{}]*)\}"#, "√$1"),
            (#"(?m)^\s*\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)*\|?\s*$"#, " "),
            (#"(?m)^\s*(?:#{1,6}|[-*+]|\d{1,3}[.)]|>+)\s+"#, ""),
            (#"(?<!\*)(\*{1,3})(?=[^\s*])(.+?)(?<=[^\s*])\1(?!\*)"#, "$2"),    // **bold**, also inside Chinese; not 3 * 4
            (#"(?<![\w_])(_{1,3})(?=[^\s_])(.+?)(?<=[^\s_])\1(?![\w_])"#, "$2"),  // _em_, not snake_case
            (#"`+"#, ""), (#"\s*\|\s*"#, " "), (#"\s+"#, " "),
        ]
        for (pattern, with) in rules {
            s = s.replacingOccurrences(of: pattern, with: with, options: .regularExpression)
        }
        return String(s.trimmingCharacters(in: .whitespaces).prefix(140))
    }

    private static func searchBody(_ c: Conversation) -> String {
        c.turns.map { $0.userText + "\n" + $0.answer }.joined(separator: "\n").lowercased()
    }

    private func url(for id: UUID) -> URL {
        conversationsDir.appendingPathComponent(id.uuidString + ".json")
    }

    private func readConversation(_ url: URL) -> Conversation? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? Self.decoder.decode(Conversation.self, from: data)
    }

    func conversation(_ id: UUID) -> Conversation? {
        // A save still queued (an answer that just finished in the background) is written before the file is read,
        // or the older file would be opened and then saved back over the newer one.
        io.sync {}
        // A version that could not be written yet is newer than the file.
        guard var c = unsaved[id]?.conversation ?? readConversation(url(for: id)) else { return nil }
        // A turn left "streaming" means the app quit mid-answer.
        for i in c.turns.indices where c.turns[i].status == .streaming {
            c.turns[i].status = .cancelled
        }
        return c
    }

    /// The conversation whose last question is `turn` (a state file from before drafts named their conversation).
    func conversation(endingWith turn: UUID) -> Conversation? {
        for s in index {
            if let c = conversation(s.id), c.turns.last?.id == turn { return c }
        }
        return nil
    }

    /// Saves a conversation (only once it has at least one turn). Its listing on disk changes only once its file
    /// is written; until then, and if writing fails, the window lists and opens the version kept here, and it is
    /// written again later.
    func save(_ c: Conversation, sync: Bool = false) {
        guard !c.turns.isEmpty else { return }
        retryFailed(except: c.id)
        write(c, sync: sync)
    }

    private func write(_ c: Conversation, sync: Bool = false) {
        guard let data = try? Self.encoder.encode(c) else { return }
        saveVersion += 1
        let version = saveVersion
        unsaved[c.id] = (version, c)
        relist()
        let body = Self.searchBody(c)
        searchQueue.async { [weak self] in self?.searchBodies[c.id] = body }
        let summary = Self.summary(c)
        let target = url(for: c.id)
        let work = { [weak self] in
            guard let self else { return }
            let ok = (try? data.write(to: target, options: .atomic)) != nil
            var list: [ConversationSummary]?
            if ok {
                self.disk.removeAll { $0.id == c.id }
                self.disk.append(summary)
                self.disk.sort { $0.updated > $1.updated }
                self.writeDiskIndex()
                list = self.disk
            }
            let seq = self.diskSeq
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let list { self.publish(list, seq: seq) }
                // A newer save of the same conversation, or its removal, has taken over.
                guard self.unsaved[c.id]?.version == version else { return }
                if ok { self.unsaved[c.id] = nil } else { NSLog("ChatGPT Lite: could not save conversation \(c.id)") }
                let before = self.failed
                if ok { self.failed.remove(c.id) } else { self.failed.insert(c.id) }
                self.relist()
                if self.failed != before { self.onSaveProblem?() }
            }
        }
        if sync { io.sync(execute: work) } else { io.async(execute: work) }
    }

    /// Writes again the conversations whose last write failed.
    func retryFailed(except id: UUID? = nil, sync: Bool = false) {
        for f in failed where f != id {
            if let c = unsaved[f]?.conversation { write(c, sync: sync) }
        }
    }

    /// io queue: index.json as `disk` has it.
    private func writeDiskIndex() {
        diskSeq += 1
        if let data = try? Self.encoder.encode(disk) { try? data.write(to: indexURL, options: .atomic) }
    }

    /// io queue: every image the conversation files on disk refer to (questions, and an edit kept to send again),
    /// nil if any file can't be read: then nobody can say which images are unused.
    private func referencedImages(excluding skip: UUID? = nil) -> Set<String>? {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: conversationsDir.path) else { return nil }
        var used = Set<String>()
        var seen = Set<String>()
        for name in names where name.hasSuffix(".json") {
            if let skip, name == skip.uuidString + ".json" { continue }
            seen.insert(name)
            let url = conversationsDir.appendingPathComponent(name)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path), let date = attrs[.modificationDate] as? Date,
                  let size = (attrs[.size] as? NSNumber)?.intValue else { return nil }
            if let known = fileImages[name], known.date == date, known.size == size {
                used.formUnion(known.images)
                continue
            }
            guard let data = try? Data(contentsOf: url), let refs = try? Self.decoder.decode(References.self, from: data) else { return nil }
            fileImages[name] = (date, size, refs.images)
            used.formUnion(refs.images)
        }
        for name in fileImages.keys where !seen.contains(name) && name != (skip?.uuidString ?? "") + ".json" { fileImages[name] = nil }
        return used
    }

    /// The parts of a conversation file that name images.
    private struct References: Decodable {
        struct T: Decodable { var images: [ImageRef] }
        var turns: [T]
        var returnedEdit: Draft?
        var images: [String] { turns.flatMap { $0.images.map(\.id) } + (returnedEdit?.images.map(\.id) ?? []) }
    }

    /// Images of the versions kept here that are not on disk yet.
    private var unsavedImages: Set<String> {
        var used = Set<String>()
        for (_, u) in unsaved {
            for t in u.conversation.turns { used.formUnion(t.images.map(\.id)) }
            used.formUnion(u.conversation.returnedEdit?.images.map(\.id) ?? [])
        }
        return used
    }

    /// Moves a conversation file to the Trash (recoverable), then its images, and drops it from the history.
    /// False, with nothing changed, if the file could not be moved. An image goes only if nothing else uses it:
    /// another conversation file (a question edited in one chat can be sent in another with the same image), the
    /// question being written, or a conversation open in memory (`inUse`).
    @discardableResult
    func trash(_ id: UUID, inUse: Set<String> = []) -> Bool {
        var keep = inUse.union(state.draft.images.map(\.id))
        for (other, u) in unsaved where other != id {
            for t in u.conversation.turns { keep.formUnion(t.images.map(\.id)) }
            keep.formUnion(u.conversation.returnedEdit?.images.map(\.id) ?? [])
        }
        let target = url(for: id)
        var moved = false
        var list: [ConversationSummary] = []
        var seq = 0
        io.sync { [imagesDir, discard] in
            let fm = FileManager.default
            // The file on disk says which images it had; the listing can lag behind it.
            let own = (try? Data(contentsOf: target)).flatMap { try? Self.decoder.decode(References.self, from: $0) }?.images ?? []
            if fm.fileExists(atPath: target.path) {
                guard discard(target), !fm.fileExists(atPath: target.path) else { return }
            }
            moved = true
            disk.removeAll { $0.id == id }
            writeDiskIndex()
            list = disk
            seq = diskSeq
            // Only once the conversation itself is gone, and only images no other file names.
            guard let others = referencedImages(excluding: id) else { return }
            for name in Set(own) where !keep.contains(name) && !others.contains(name) {
                _ = discard(imagesDir.appendingPathComponent(name))
            }
        }
        guard moved else { return false }
        unsaved[id] = nil
        if failed.remove(id) != nil { onSaveProblem?() }
        publish(list, seq: seq)
        relist()
        searchQueue.async { [weak self] in self?.searchBodies[id] = nil }
        return true
    }

    /// Full-text search over titles, questions and answers. Runs off the main thread; a search that a newer one
    /// has replaced stops early and never calls back.
    func search(_ query: String, completion: @escaping ([ConversationSummary]) -> Void) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let snapshot = index
        searchLock.lock()
        latestSearch += 1
        let mine = latestSearch
        searchLock.unlock()
        guard !q.isEmpty else { completion(snapshot); return }
        let terms = q.lowercased().split(separator: " ").map(String.init)
        searchQueue.async { [weak self] in
            guard let self else { return }
            if self.debugSearchDelay > 0 { Thread.sleep(forTimeInterval: self.debugSearchDelay) }
            var hits: [ConversationSummary] = []
            for s in snapshot {
                self.searchLock.lock()
                let replaced = self.latestSearch != mine
                self.searchLock.unlock()
                if replaced { return }
                let title = s.title.lowercased()
                if terms.allSatisfy({ title.contains($0) }) { hits.append(s); continue }
                let body: String
                if let known = self.searchBodies[s.id] {
                    body = known
                } else {
                    guard let c = self.readConversation(self.url(for: s.id)) else { continue }
                    body = Self.searchBody(c)
                    self.searchBodies[s.id] = body
                }
                if terms.allSatisfy({ title.contains($0) || body.contains($0) }) { hits.append(s) }
            }
            DispatchQueue.main.async { completion(hits) }
        }
    }

    // MARK: Images

    func imageURL(_ id: String) -> URL {
        imagesDir.appendingPathComponent(id)
    }

    func saveImage(_ data: Data, mime: String, width: Int, height: Int) -> ImageRef? {
        let ext = mime == "image/png" ? "png" : mime == "image/jpeg" ? "jpg" : mime == "image/webp" ? "webp" : "gif"
        let id = UUID().uuidString + "." + ext
        do {
            try data.write(to: imageURL(id), options: .atomic)
            return ImageRef(id: id, mime: mime, width: width, height: height)
        } catch {
            return nil
        }
    }

    func imageData(_ ref: ImageRef) -> Data? {
        try? Data(contentsOf: imageURL(ref.id))
    }

    /// Deletes image files nothing refers to any more: taken off a question before it was sent, or replaced when a
    /// question was edited. `attached`: images on the question being written and in conversations open in memory.
    /// What the conversation files on disk name is read from the files themselves, after every queued write.
    func sweepImages(attached: Set<String>) {
        retryFailed()
        let keep = attached.union(state.draft.images.map(\.id)).union(unsavedImages)
        io.async { [weak self] in
            guard let self, let onDisk = self.referencedImages() else { return }
            let used = keep.union(onDisk)
            let fm = FileManager.default
            // An image pasted this very moment may not be on a question yet.
            let cutoff = Date().addingTimeInterval(-60)
            for name in (try? fm.contentsOfDirectory(atPath: self.imagesDir.path)) ?? [] where !used.contains(name) && !name.hasPrefix(".") {
                let url = self.imagesDir.appendingPathComponent(name)
                guard let changed = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                      changed < cutoff else { continue }
                try? fm.removeItem(at: url)
            }
        }
    }

    // MARK: State

    func saveState() {
        guard let data = try? Self.encoder.encode(state) else { return }
        io.async { [stateURL] in try? data.write(to: stateURL, options: .atomic) }
    }

    /// Writes everything still queued and then the state as it is now (quit). In the queue's order, so an
    /// older state written earlier can't land after this one.
    func flush() {
        retryFailed(sync: true)
        let data = try? Self.encoder.encode(state)
        io.sync { [stateURL] in
            if let data { try? data.write(to: stateURL, options: .atomic) }
        }
    }
}
