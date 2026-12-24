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
    var state = AppState() {
        didSet { if stateUnread, state.currentConversation != oldValue.currentConversation { choseConversation = true } }
    }
    /// state.json was there when the app started and its bytes could not be had (permissions, a disk that refused
    /// for a moment). Until it has been read, or is gone, nothing is written in its place: what it holds is what
    /// the user left. `readStateAgain()` settles it.
    private(set) var stateUnread = false
    /// While `stateUnread`: this launch opened a conversation or began a new one itself.
    private var choseConversation = false
    /// Told (main thread) when the state file has been read after all and `state` has taken from it what this
    /// launch had not set itself.
    var onStateRead: (() -> Void)?

    // Main thread. Saved versions not yet known to be on disk (queued, or a write that failed); each is the newest
    // version of its conversation and is what opening it gives.
    private var unsaved: [UUID: (version: Int, conversation: Conversation)] = [:]
    private var saveVersion = 0
    /// Conversations whose last write failed. They are written again with the next save, when the window is shown
    /// or hidden, and on quit.
    private(set) var failed: Set<UUID> = []
    /// The history list (index.json) or the draft and what is open (state.json) could not be written. Neither
    /// stops a conversation being saved, and each is written again as the conversations are.
    private(set) var listFailed = false
    private(set) var stateFailed = false
    /// Told whenever what could not be written changes (`failed`, `listFailed`, `stateFailed`).
    var onSaveProblem: (() -> Void)?
    /// Told (main thread) when a save changed what the history lists of a conversation, or what a search finds in
    /// it: an answer ended, here or behind another chat. A list on screen is then no longer the list. Not told of a
    /// removal, which only the window asks for.
    var onListChange: (() -> Void)?
    /// What a search reads of each conversation saved since launch, as a digest: tells a save that changes nothing
    /// a list or a search could show from one that does.
    private var bodyDigests: [UUID: Int] = [:]
    /// The listing of what is on disk, as last heard from the io queue (its `seq` orders the copies).
    private var committed: [ConversationSummary] = []
    private var committedSeq = 0

    /// What can't be saved just now, for the window to say.
    struct Problems: Equatable {
        var chats: Set<UUID> = []
        var list = false
        var draft = false
        var isEmpty: Bool { chats.isEmpty && !list && !draft }
    }
    var problems: Problems { Problems(chats: failed, list: listFailed, draft: stateFailed) }

    // io queue only. `disk` lists the conversation files written in full, as index.json should hold it;
    // `indexDirty` while index.json does not (its last write failed).
    private var disk: [ConversationSummary] = []
    private var diskSeq = 0
    private var indexDirty = false
    /// state.json could not be written the last time.
    private var stateDirty = false
    /// state.json holds something this version can make nothing of (cut off, or not a state at all). It is not
    /// written over: before a new state is written it is put aside, whole, under a name of its own.
    private var damagedState = false
    /// The newest version of each conversation that is known to be in its file.
    private var landed: [UUID: Int] = [:]
    /// Images the drafts in state.json name, as that file is on disk: a restart would bring them back, so they are
    /// kept until a newer state is written. Nil while nobody can say (the file is there but can't be read).
    private var draftImagesOnDisk: Set<String>? = []
    /// Images each conversation file refers to, keyed by file name and checked against its date and size.
    private var fileImages: [String: (date: Date, size: Int, images: [String])] = [:]

    /// What the io queue tells the main thread after each write: the listing on disk and what could not be written.
    private struct Report {
        var seq: Int
        var list: [ConversationSummary]
        var listFailed: Bool
        var stateFailed: Bool
    }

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

    /// How summaries are made. Raised when that changes (the preview line, say), so that listings made the old way
    /// are made again from the conversations.
    private static let summaryFormat = 4

    /// A conversation file as a listing remembers it. Any other write to the file changes it.
    /// Every launch asks this of every file, so it asks the file system directly: FileManager's attributes also look
    /// up the owner's and group's names and cost twenty times as much (95 ms against 4 for 1,500 chats). The time
    /// goes through a Date as it always has (seconds since 2001 in a Double, which rounds some nanoseconds another
    /// way than whole numbers would), so the lists written before are still believed.
    static func stamp(_ url: URL) -> String? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        let date = Date(timeIntervalSinceReferenceDate: Double(st.st_mtimespec.tv_sec - 978_307_200) + Double(st.st_mtimespec.tv_nsec) / 1e9)
        return "\(summaryFormat).\(st.st_size).\(Int64((date.timeIntervalSince1970 * 1_000_000).rounded()))"
    }

    /// What there is of state.json.
    private enum StateOnDisk {
        /// No file (a first launch), or an empty one: nothing to keep.
        case none
        case read(AppState)
        /// The file is there and its bytes can't be had just now.
        case unreadable
        /// The bytes are there and are not a state.
        case damaged
    }

    private static func stateOnDisk(_ url: URL) -> StateOnDisk {
        guard FileManager.default.fileExists(atPath: url.path) else { return .none }
        guard let data = try? Data(contentsOf: url) else { return .unreadable }
        if let s = try? decoder.decode(AppState.self, from: data) { return .read(s) }
        return data.isEmpty ? .none : .damaged
    }

    private func load() {
        let fm = FileManager.default
        switch Self.stateOnDisk(stateURL) {
        case .none:
            draftImagesOnDisk = []
        case .read(let s):
            state = s
            state.bringHeldForward()
            draftImagesOnDisk = s.imageNames
        case .unreadable:
            stateUnread = true
            draftImagesOnDisk = nil
        case .damaged:
            damagedState = true
            draftImagesOnDisk = nil
        }
        // The conversation files are what there is. A line of the index is believed only for a file that is still the
        // one it was made from; any other (a title changed while the index could not be written, a file put back
        // from the Trash or a backup, an index from an earlier version) is made again from its file.
        let files = ((try? fm.contentsOfDirectory(atPath: conversationsDir.path)) ?? [])
            .filter { $0.hasSuffix(".json") }.compactMap { UUID(uuidString: String($0.dropLast(5))) }
        var listed: [UUID: ConversationSummary] = [:]
        var same = false
        if let data = try? Data(contentsOf: indexURL), let i = try? Self.decoder.decode([ConversationSummary].self, from: data) {
            for s in i { listed[s.id] = s }
            same = i.count == files.count
        }
        var list: [ConversationSummary] = []
        for id in files {
            let file = url(for: id)
            let stamp = Self.stamp(file)
            if let s = listed[id], let stamp, s.stamp == stamp, s.images != nil, s.preview != nil {
                list.append(s)
                continue
            }
            same = false
            if let c = readConversation(file) {
                var s = Self.summary(c)
                s.stamp = stamp
                list.append(s)
            }
        }
        disk = list.sorted { $0.updated > $1.updated }
        if !same { writeDiskIndex() }
        listFailed = indexDirty
        committed = disk
        index = disk
    }

    /// The listing: what is on disk, with the versions still waiting to be written put in their place.
    private func relist() {
        var byId = Dictionary(committed.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for (id, u) in unsaved { byId[id] = Self.summary(u.conversation) }
        index = byId.values.sorted { $0.updated > $1.updated }
    }

    /// io queue: what the main thread is told next.
    private func report() -> Report {
        diskSeq += 1
        return Report(seq: diskSeq, list: disk, listFailed: indexDirty, stateFailed: stateDirty)
    }

    /// Main thread: takes in what the io queue reported; a report arriving after a newer one is ignored.
    private func take(_ r: Report) {
        guard r.seq > committedSeq else { return }
        committedSeq = r.seq
        committed = r.list
        listFailed = r.listFailed
        stateFailed = r.stateFailed
        relist()
    }

    /// Main thread: runs `change` and tells the window if what can't be saved is no longer the same.
    private func noting(_ change: () -> Void) {
        let before = problems
        change()
        if problems != before { onSaveProblem?() }
    }

    // MARK: Conversations

    private static func summary(_ c: Conversation) -> ConversationSummary {
        let first = c.turns.first { !$0.answer.isEmpty }
        return ConversationSummary(id: c.id, title: c.title, updated: c.updated, turns: c.turns.count,
                                   images: c.turns.flatMap { $0.images.map(\.id) },
                                   preview: preview(first?.answer ?? "", sources: Set(first?.citations.map(\.url) ?? [])))
    }

    /// One plain line from the start of an answer, reading as the answer does on the page: Markdown marks and
    /// sources are taken out, a formula is written out as plain text, and everything that is shown as written
    /// stays as written. That is code (with its asterisks, underscores, pipes and dollars), a character written
    /// with a backslash, a pipe that is not dividing the cells of a table, and what only looks like markup (prices
    /// in dollars, snake_case names, a lone asterisk).
    ///
    /// `sources`: the addresses the answer cites. A link to one of them is a source, which the page draws as a
    /// small label and this line leaves out, with the brackets around it when it stands alone in them. Every other
    /// link keeps its words, in brackets or not, as on the page.
    static func preview(_ answer: String, sources: Set<String> = []) -> String {
        // Text that stands for itself waits behind one private character each while the marks around it are
        // taken out, and comes back at the end. A private character of the answer's own in that range would be
        // taken for one of them.
        var kept: [String] = []
        func stand(_ text: String) -> String {
            guard kept.count < 256 else { return "" }
            kept.append(text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression))
            return String(UnicodeScalar(UInt32(0xE000 + kept.count - 1))!)
        }
        func restore(_ text: String) -> String {
            var r = ""
            for u in text.unicodeScalars {
                let n = Int(u.value) - 0xE000
                if n >= 0, n < kept.count { r += kept[n] } else { r.unicodeScalars.append(u) }
            }
            return r
        }
        // One private character more stands for a source while what is around it is looked at.
        let cited = "\u{E100}"
        var scalars = String.UnicodeScalarView()
        for u in String(answer.prefix(600)).unicodeScalars { scalars.append((0xE000...0xE100).contains(u.value) ? "\u{FFFD}" : u) }
        let source = String(scalars).replacingOccurrences(of: "\r\n", with: "\n")

        /// The formula that begins at `i`, as the page finds one: \( \), \[ \], $$ $$, and a single dollar that is
        /// not a price (nothing after it that is a space or a digit, no space before the closing one, no digit
        /// after it). A formula stays within its paragraph, unless it is one set apart, which begins its line with
        /// \[ or $$. Its source, and where the text goes on.
        func formula(_ c: [Character], _ i: Int) -> (String, Int)? {
            func digit(_ ch: Character) -> Bool { ch.isASCII && ch.isNumber }
            /// From `i + 2` to the closing pair, which is two characters as well.
            func until(_ a: Character, _ b: Character, apart: Bool) -> (String, Int)? {
                var j = i + 2
                while j + 1 < c.count {
                    if c[j] == a, c[j + 1] == b {
                        let inside = String(c[(i + 2)..<j])
                        if inside.isEmpty && a == "$" { return nil }
                        if !apart, inside.range(of: #"\n[ \t]*\n"#, options: .regularExpression) != nil { return nil }
                        return (inside, j + 2)
                    }
                    j += 1
                }
                return nil
            }
            /// Whether `i` begins its line (after no more than three spaces).
            var beginsLine: Bool {
                var k = i
                while k > 0, c[k - 1] == " " { k -= 1 }
                return i - k <= 3 && (k == 0 || c[k - 1] == "\n")
            }
            if c[i] == "\\" {
                guard i + 1 < c.count, c[i + 1] == "(" || c[i + 1] == "[" else { return nil }
                return c[i + 1] == "(" ? until("\\", ")", apart: false) : until("\\", "]", apart: beginsLine)
            }
            guard c[i] == "$", i + 1 < c.count else { return nil }
            if c[i + 1] == "$" { return until("$", "$", apart: beginsLine) }
            guard !c[i + 1].isWhitespace, !digit(c[i + 1]) else { return nil }
            var j = i + 1
            while j < c.count, !(c[j] == "$" && c[j - 1] != "\\") { j += 1 }
            guard j < c.count else { return nil }
            let inside = String(c[(i + 1)..<j])
            if inside.last?.isWhitespace == true || inside.contains("\n\n") { return nil }
            if j + 1 < c.count, digit(c[j + 1]) { return nil }
            return (inside, j + 1)
        }

        /// Formulas, backslashed marks and code spans, found from left to right as the page finds them.
        func literal(_ text: String) -> String {
            let c = Array(text)
            var r = "", i = 0
            while i < c.count {
                if c[i] == "\\" || c[i] == "$", let (tex, next) = formula(c, i) {
                    r += stand(plainMath(restore(tex)))
                    i = next
                    continue
                }
                if c[i] == "\\", i + 1 < c.count, "*_`#|~$".contains(c[i + 1]) {
                    r += stand(String(c[i + 1]))
                    i += 2
                    continue
                }
                guard c[i] == "`" else { r.append(c[i]); i += 1; continue }
                var n = 0
                while i + n < c.count, c[i + n] == "`" { n += 1 }
                // A span ends at the next run of as many backticks.
                var j = i + n, close = -1
                while j < c.count {
                    guard c[j] == "`" else { j += 1; continue }
                    var m = 0
                    while j + m < c.count, c[j + m] == "`" { m += 1 }
                    if m == n { close = j; break }
                    j += m
                }
                if close < 0 {
                    r += stand(String(repeating: "`", count: n))      // backticks that open nothing are shown
                    i += n
                    continue
                }
                var code = restore(String(c[(i + n)..<close])).replacingOccurrences(of: "\n", with: " ")
                if code.hasPrefix(" "), code.hasSuffix(" "), code.contains(where: { $0 != " " }) { code = String(code.dropFirst().dropLast()) }
                r += stand(code)
                i = close + n
            }
            return r
        }

        /// The cells of a table's row. A pipe divides them wherever it stands, unless written with a backslash.
        func split(_ line: String) -> [String] {
            var t = Substring(line.trimmingCharacters(in: .whitespaces))
            if t.hasPrefix("|") { t = t.dropFirst() }
            let c = Array(t)
            var parts: [String] = [], cur = "", i = 0
            while i < c.count {
                if c[i] == "\\", i + 1 < c.count, c[i + 1] == "|" { cur += stand("|"); i += 2; continue }
                if c[i] == "|" { parts.append(cur); cur = "" } else { cur.append(c[i]) }
                i += 1
            }
            if !cur.trimmingCharacters(in: .whitespaces).isEmpty { parts.append(cur) }
            return parts
        }
        func matches(_ line: String, _ pattern: String) -> Bool { line.range(of: pattern, options: .regularExpression) != nil }
        /// The fence a line opens: its character and length.
        func fence(_ line: String) -> (Character, Int)? {
            let t = line.drop { $0 == " " }
            guard line.count - t.count <= 3, let ch = t.first, ch == "`" || ch == "~" else { return nil }
            let n = t.prefix { $0 == ch }.count
            guard n >= 3, !(ch == "`" && t.dropFirst(n).contains("`")) else { return nil }
            return (ch, n)
        }

        // Line by line: what is inside a code fence is code, and a pipe divides cells only in a table (a row with a
        // pipe, then a row of dashes with as many cells).
        var lines: [String] = []
        let all = source.components(separatedBy: "\n")
        var i = 0
        while i < all.count {
            if let (ch, n) = fence(all[i]) {
                var body: [String] = []
                i += 1
                while i < all.count {
                    let t = all[i].trimmingCharacters(in: .whitespaces)
                    if t.count >= n, t.allSatisfy({ $0 == ch }) { break }
                    body.append(all[i])
                    i += 1
                }
                i += 1
                lines.append(stand(body.joined(separator: " ").trimmingCharacters(in: .whitespaces)))
                continue
            }
            if i + 1 < all.count, all[i].contains("|"),
               matches(all[i + 1], #"^\s*\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?\s*$"#) {
                let head = split(all[i])
                if !head.isEmpty, head.count == split(all[i + 1]).count {
                    lines.append(head.map(literal).joined(separator: " "))
                    i += 2
                    while i < all.count, !all[i].trimmingCharacters(in: .whitespaces).isEmpty, fence(all[i]) == nil,
                          !matches(all[i], #"^\s{0,3}(#{1,6}\s|>)"#) {
                        lines.append(split(all[i]).prefix(head.count).map(literal).joined(separator: " "))
                        i += 1
                    }
                    continue
                }
            }
            lines.append(all[i])
            i += 1
        }
        var s = literal(lines.joined(separator: "\n"))

        // An address may hold brackets of its own, and may be followed by a title.
        let address = #"\(((?:[^()\s]|\((?:[^()\s]|\([^()\s]*\))*\))*)(?:\s+"[^"]*")?\)"#
        let link = #"\[([^\]]*)\]"# + address
        s = replacing(s, "!" + link, template: "")                      // images
        // A link to what the answer cites is a source (so is one ChatGPT marks as such in the address); any
        // other keeps its words, also one that happens to stand in brackets.
        if sources.isEmpty, !s.contains("utm_source=openai") {
            s = replacing(s, link, template: "$1")
        } else {
            var found = false
            s = replacing(s, link) { m in
                guard sources.contains(m[2]) || Self.matches(m[2], whole: #".*[?&]utm_source=openai\b.*"#) else { return m[1] }
                found = true
                return cited
            }
            if found {
                // Sources alone in brackets, one or several, go with the brackets, as the page draws them:
                // "([site](url))". Elsewhere each goes by itself.
                s = replacing(s, #"\s*[(（]\s*(?:"# + cited + #"[\s,;，、]*)+[)）]"#, template: "")
                s = replacing(s, #"\s*"# + cited, template: "")
            }
        }
        let rules: [(String, String)] = [
            (#"\\([()\[\]])"#, "$1"),                                    // a formula that never ends is no formula
            (#"\\cdot(?![A-Za-z])"#, "·"), (#"\\times(?![A-Za-z])"#, "×"), (#"\\pi(?![A-Za-z])"#, "π"),
            (#"\\leq?(?![A-Za-z])"#, "≤"), (#"\\geq?(?![A-Za-z])"#, "≥"), (#"\\neq?(?![A-Za-z])"#, "≠"),
            (#"\\approx(?![A-Za-z])"#, "≈"), (#"\\to(?![A-Za-z])"#, "→"), (#"\\infty(?![A-Za-z])"#, "∞"),
            (#"\\(?:mathbf|mathrm|mathit|textbf|text|operatorname|boldsymbol)\{([^{}]*)\}"#, "$1"),
            (#"(?m)^[ \t]*(?:(?:-[ \t]*){3,}|(?:\*[ \t]*){3,}|(?:_[ \t]*){3,}|=+)[ \t]*$"#, " "),   // rules, heading underlines
            (#"(?m)^\s*(?:#{1,6}|[-*+]|\d{1,3}[.)]|>+)\s+"#, ""),
            (#"(?<!\*)(\*{1,3})(?=[^\s*])(.+?)(?<=[^\s*])\1(?!\*)"#, "$2"),    // **bold**, also inside Chinese; not 3 * 4
            (#"(?<![\w_])(_{1,3})(?=[^\s_])(.+?)(?<=[^\s_])\1(?![\w_])"#, "$2"),  // _em_, not snake_case
            (#"\s+"#, " "),
        ]
        for (pattern, with) in rules {
            s = replacing(s, pattern, template: with)
            // A fraction or a root written without the marks of a formula is read the same way.
            if pattern.contains("operatorname") { s = fractionsAndRoots(s, scripts: false) }
        }
        s = replacing(restore(s), #"\s+"#, template: " ")
        return String(s.trimmingCharacters(in: .whitespaces).prefix(140))
    }

    /// Patterns are compiled once; a preview is made on every save and for every line of a list made again.
    private static let patterns = NSCache<NSString, NSRegularExpression>()
    private static func pattern(_ p: String) -> NSRegularExpression? {
        if let r = patterns.object(forKey: p as NSString) { return r }
        guard let r = try? NSRegularExpression(pattern: p) else { return nil }
        patterns.setObject(r, forKey: p as NSString)
        return r
    }

    /// Replaces every match of `pattern` by what `with` makes of its groups (0: the whole match).
    private static func replacing(_ s: String, _ pattern: String, _ with: ([String]) -> String) -> String {
        guard let re = Self.pattern(pattern) else { return s }
        let ns = s as NSString
        let found = re.matches(in: s, range: NSRange(location: 0, length: ns.length))
        guard !found.isEmpty else { return s }
        var out = "", at = 0
        for m in found {
            out += ns.substring(with: NSRange(location: at, length: m.range.location - at))
            out += with((0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) })
            at = m.range.location + m.range.length
        }
        return out + ns.substring(from: at)
    }

    /// The characters next to a match: `last` and `next` touch it, `before` and `after` are the nearest that
    /// are not spaces.
    private struct Around { var last, before, next, after: Character? }

    /// The same, with what stands around the match.
    private static func replacing(_ s: String, _ pattern: String, around with: ([String], Around) -> String) -> String {
        guard let re = Self.pattern(pattern) else { return s }
        let ns = s as NSString
        let found = re.matches(in: s, range: NSRange(location: 0, length: ns.length))
        guard !found.isEmpty else { return s }
        var out = "", at = 0
        for m in found {
            out += ns.substring(with: NSRange(location: at, length: m.range.location - at))
            let end = m.range.location + m.range.length
            let rest = ns.substring(from: end)
            // What stands before is read from what has been written so far, so a fraction just written counts.
            out += with((0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) },
                        Around(last: out.last, before: out.last { !$0.isWhitespace }, next: rest.first, after: rest.first { !$0.isWhitespace }))
            at = end
        }
        return out + ns.substring(from: at)
    }

    private static func replacing(_ s: String, _ pattern: String, template: String) -> String {
        guard let re = Self.pattern(pattern) else { return s }
        return re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: template)
    }

    private static func matches(_ s: String, whole pattern: String) -> Bool {
        guard let re = Self.pattern("^(?:" + pattern + ")$") else { return false }
        return re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }

    /// The signs a formula names, as characters.
    private static let mathSigns: [String: String] = [
        "cdot": "·", "times": "×", "div": "÷", "pm": "±", "mp": "∓", "leq": "≤", "le": "≤", "geq": "≥", "ge": "≥",
        "neq": "≠", "ne": "≠", "approx": "≈", "equiv": "≡", "sim": "∼", "propto": "∝", "to": "→",
        "rightarrow": "→", "leftarrow": "←", "Rightarrow": "⇒", "Leftarrow": "⇐", "leftrightarrow": "↔",
        "Leftrightarrow": "⇔", "implies": "⇒", "iff": "⇔", "infty": "∞", "partial": "∂", "nabla": "∇",
        "sum": "∑", "prod": "∏", "int": "∫", "in": "∈", "notin": "∉", "subseteq": "⊆", "subset": "⊂",
        "cup": "∪", "cap": "∩", "forall": "∀", "exists": "∃", "emptyset": "∅", "varnothing": "∅",
        "ldots": "…", "cdots": "⋯", "dots": "…", "circ": "∘", "angle": "∠", "perp": "⊥", "parallel": "∥",
        "neg": "¬", "land": "∧", "lor": "∨", "mid": "|", "vert": "|", "lvert": "|", "rvert": "|",
        "Vert": "‖", "lVert": "‖", "rVert": "‖", "langle": "⟨", "rangle": "⟩", "ell": "ℓ", "hbar": "ℏ",
        "prime": "′", "degree": "°",
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ε", "varepsilon": "ε", "zeta": "ζ",
        "eta": "η", "theta": "θ", "vartheta": "ϑ", "iota": "ι", "kappa": "κ", "lambda": "λ", "mu": "μ",
        "nu": "ν", "xi": "ξ", "pi": "π", "rho": "ρ", "sigma": "σ", "tau": "τ", "upsilon": "υ", "phi": "φ",
        "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω", "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ",
        "Lambda": "Λ", "Xi": "Ξ", "Pi": "Π", "Sigma": "Σ", "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
    ]
    /// Names that are written as they are called.
    private static let mathWords: Set<String> = ["sin", "cos", "tan", "cot", "sec", "csc", "log", "ln", "lg", "exp", "lim", "max", "min",
                                                 "sup", "inf", "det", "gcd", "arg", "deg", "dim", "ker"]
    /// Commands that only say how large or how spaced something is drawn.
    private static let mathSizes: Set<String> = ["left", "right", "big", "Big", "bigg", "Bigg", "bigl", "bigr", "Bigl", "Bigr",
                                                 "displaystyle", "textstyle", "limits", "nolimits"]

    /// A formula as one plain line that says what the formula says. Signs become their characters; a fraction is
    /// written with a slash and a root with its sign, each part in brackets unless it is one thing (so (1+2)/(3+4)
    /// and √(9+16), but 3/7 and √2), and the fraction itself in brackets where something is multiplied onto it
    /// ((1/2)mv^2); an asterisk between numbers is a product. Whatever is not understood stays as it was written.
    static func plainMath(_ tex: String) -> String {
        // The end of a row (two backslashes) is kept as written, and is no space written with a backslash.
        let row = "\u{E0FE}"
        var s = tex.replacingOccurrences(of: row, with: "\u{FFFD}").replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\\\\", with: row)
        guard s.contains("\\") || s.contains("*") || s.contains("{") || s.contains("~") else {
            return replacing(s, #"\s+"#, template: " ").trimmingCharacters(in: .whitespaces)
        }
        s = replacing(s, #"\^\{?\\circ\}?"#, template: "°")
        s = replacing(s, #"\\(?:left|right)\."#, template: "")
        s = replacing(s, #"\\[,;:! ]|~"#, template: " ")
        s = s.replacingOccurrences(of: "\\|", with: "‖")
        // Names first, while each still ends where it was written to end (in "\cdot\mathbf{b}", not at "\cdotb").
        s = replacing(s, #"\\([A-Za-z]+)"#) { m in
            if let sign = mathSigns[m[1]] { return sign }
            if mathWords.contains(m[1]) { return m[1] }
            if mathSizes.contains(m[1]) { return "" }
            return m[1] == "quad" || m[1] == "qquad" ? " " : m[0]
        }
        s = replacing(s, #"\\(?:mathbf|mathrm|mathit|mathsf|mathtt|mathbb|mathcal|textbf|textit|text|operatorname|boldsymbol|bm)\{([^{}]*)\}"#,
                      template: "$1")
        s = replacing(s, #"∂\s+(?=\p{L})"#, template: "∂")
        s = fractionsAndRoots(s, scripts: true)
        // Between numbers an asterisk is a product. Between names it may be something else, and stays as written.
        s = replacing(s, #"(?<=[0-9]\s{0,2})\*(?=\s{0,2}[0-9])"#, template: "×")
        s = replacing(s, #"\\([{}%$&#_])"#, template: "$1")
        s = replacing(s, #"\s+"#, template: " ")
        return s.replacingOccurrences(of: row, with: "\\\\").trimmingCharacters(in: .whitespaces)
    }

    /// Fractions and roots, and with `scripts` what is raised or lowered in braces, from the innermost outwards.
    private static func fractionsAndRoots(_ text: String, scripts: Bool) -> String {
        guard text.contains("\\frac") || text.contains("\\dfrac") || text.contains("\\tfrac") || text.contains("\\sqrt")
                || (scripts && (text.contains("^{") || text.contains("_{"))) else { return text }
        /// Wholly inside one pair of brackets or bars.
        func enclosed(_ t: String) -> Bool {
            let c = Array(t)
            guard c.count >= 2, let first = c.first, let last = c.last else { return false }
            if first == "|" || first == "‖" { return last == first && !c.dropFirst().dropLast().contains(first) }
            guard let close = ["(": ")", "[": "]"][first] as Character?, last == close else { return false }
            var depth = 0
            for (i, ch) in c.enumerated() {
                if ch == first { depth += 1 } else if ch == close { depth -= 1 }
                if depth == 0, i < c.count - 1 { return false }
            }
            return depth == 0
        }
        let script = #"(?:[\^_](?:[\p{L}\p{N}*′]+|\([^()]*\)))*"#
        let root = #"[√∛∜](?:[\p{L}\p{N}.]+|\([^()]*\))"#
        /// One thing above a fraction bar: a number, a name, a product written without a sign (2x), a root, a
        /// call; signed or not.
        func oneAbove(_ t: String) -> Bool {
            enclosed(t) || matches(t, whole: #"[-+−]?(?:[\p{L}\p{N}.′∂]+|"# + root + ")" + script + "!?") || matches(t, whole: #"\p{L}+\([^()]*\)"#)
        }
        /// One thing below it: a number or a single name (2a below a bar is a product, and needs its brackets),
        /// a root, a call, the dx of dy/dx, a word in Chinese, Japanese or Korean.
        func oneBelow(_ t: String) -> Bool {
            enclosed(t) || matches(t, whole: #"(?:\d+(?:\.\d+)?|\p{L}′?|"# + root + ")" + script) || matches(t, whole: #"\p{L}+\([^()]*\)"#)
                || matches(t, whole: #"[d∂]\p{L}|[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}]+"#)
        }
        func wrap(_ t: String, _ bare: Bool) -> String { bare ? t : "(" + t + ")" }
        /// What a factor written without a sign begins with: a name, a number, a bracket, a root, a command.
        func factor(_ c: Character?) -> Bool { c.map { $0.isLetter || $0.isNumber || "([√∛∜\\".contains($0) } ?? false }
        /// A root or a raised or lowered thing written bare needs a space before a name or number that follows it
        /// directly, or the two would read as one: √2 x, e^x y, a_i b.
        func gap(_ bare: Bool, _ next: Character?) -> String { bare && next.map { $0.isLetter || $0.isNumber } == true ? " " : "" }
        var s = text
        for _ in 0..<12 {
            let before = s
            s = replacing(s, #"\\[dt]?frac\s*\{([^{}]*)\}\s*\{([^{}]*)\}"#, around: { m, at in
                let a = m[1].trimmingCharacters(in: .whitespaces), b = m[2].trimmingCharacters(in: .whitespaces)
                let fraction = wrap(a, oneAbove(a)) + "/" + wrap(b, oneBelow(b))
                // A fraction that is itself divided, raised, or multiplied by what follows is one thing: (1/2)mv^2.
                if factor(at.after) || at.after == "^" || at.after == "!" || at.before.map({ "/÷^".contains($0) }) == true {
                    return "(" + fraction + ")"
                }
                // Right after a number or a name it stands apart, so that two and a half is 2 1/2 and not 21/2.
                let apart = !fraction.hasPrefix("(") && at.last.map { $0.isLetter || $0.isNumber || $0 == ")" } == true
                return (apart ? " " : "") + fraction
            })
            s = replacing(s, #"\\sqrt\s*(?:\[([^\[\]{}]*)\])?\s*\{([^{}]*)\}"#, around: { m, at in
                let n = m[1].trimmingCharacters(in: .whitespaces), x = m[2].trimmingCharacters(in: .whitespaces)
                let one = matches(x, whole: #"\d+(?:\.\d+)?|\p{L}"#)
                let bare = one || enclosed(x)
                switch n {
                case "", "2": return "√" + wrap(x, bare) + gap(one, at.next)
                case "3": return "∛" + wrap(x, bare) + gap(one, at.next)
                case "4": return "∜" + wrap(x, bare) + gap(one, at.next)
                default: return wrap(x, bare) + "^(1/" + n + ")"
                }
            })
            if scripts {
                s = replacing(s, #"([\^_])\{([^{}]*)\}"#, around: { m, at in
                    let x = m[2].trimmingCharacters(in: .whitespaces)
                    // One thing: a number, a name of one letter, any single sign (Na^+, x^*, ∫^∞); below, also a
                    // run of letters and numbers (a_ij).
                    let one = matches(x, whole: m[1] == "_" ? #"[\p{L}\p{N}]+|\S"# : #"\d+|\S"#)
                    // A number is not read on into a name (x^2y, H_2O); anything else needs the space (e^x y).
                    let tight = x.last?.isNumber == true && at.next?.isLetter == true
                    return m[1] + wrap(x, one || enclosed(x)) + (tight ? "" : gap(one, at.next))
                })
            }
            if s == before { break }
        }
        return s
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

    /// Writes a conversation's file, and the listing with it. `sync`: before returning, and then the result is the
    /// return value and is known here at once (nothing of it waits for the main thread's next turn).
    @discardableResult
    private func write(_ c: Conversation, sync: Bool = false) -> Bool {
        guard let data = try? Self.encoder.encode(c) else { return false }
        saveVersion += 1
        let version = saveVersion
        let listed = index.first { $0.id == c.id }
        unsaved[c.id] = (version, c)
        relist()
        let body = Self.searchBody(c)
        searchQueue.async { [weak self] in self?.searchBodies[c.id] = body }
        let summary = Self.summary(c)
        // A list or a search made before this save may no longer be right (the searchable text above is in place
        // before any search this starts).
        let digest = body.hashValue
        let changed = listed.map { $0.title != summary.title || $0.preview != summary.preview || $0.updated != summary.updated } ?? true
            || bodyDigests[c.id] != digest
        bodyDigests[c.id] = digest
        defer { if changed { onListChange?() } }
        let target = url(for: c.id)
        var result: (ok: Bool, report: Report)?
        let work = { [weak self] in
            guard let self else { return }
            let ok = (try? data.write(to: target, options: .atomic)) != nil
            if ok {
                var listed = summary
                listed.stamp = Self.stamp(target)
                self.landed[c.id] = version
                self.disk.removeAll { $0.id == c.id }
                self.disk.append(listed)
                self.disk.sort { $0.updated > $1.updated }
                self.writeDiskIndex()
            }
            let report = self.report()
            if sync { result = (ok, report); return }
            DispatchQueue.main.async { [weak self] in self?.wrote(c.id, version, ok, report) }
        }
        guard sync else { io.async(execute: work); return true }
        io.sync(execute: work)
        guard let result else { return false }
        wrote(c.id, version, result.ok, result.report)
        return result.ok
    }

    /// Main thread: a conversation's file was written, or could not be.
    private func wrote(_ id: UUID, _ version: Int, _ ok: Bool, _ report: Report) {
        noting {
            take(report)
            // A newer save of the same conversation, or its removal, has taken over.
            guard unsaved[id]?.version == version else { return }
            if ok {
                unsaved[id] = nil
                failed.remove(id)
            } else {
                NSLog("ChatGPT Lite: could not save conversation \(id)")
                failed.insert(id)
            }
            relist()
        }
    }

    /// Writes again what could not be written: conversations, the listing, the draft.
    func retryFailed(except id: UUID? = nil, sync: Bool = false) {
        for f in failed where f != id {
            if let c = unsaved[f]?.conversation { write(c, sync: sync) }
        }
        if listFailed {
            io.async { [weak self] in
                guard let self else { return }
                if self.indexDirty { self.writeDiskIndex() }
                let report = self.report()
                DispatchQueue.main.async { [weak self] in self?.noting { self?.take(report) } }
            }
        }
        if stateFailed { saveState() }
    }

    /// io queue: index.json as `disk` has it.
    private func writeDiskIndex() {
        guard let data = try? Self.encoder.encode(disk), (try? data.write(to: indexURL, options: .atomic)) != nil else {
            if !indexDirty { NSLog("ChatGPT Lite: could not save the history list") }
            indexDirty = true
            return
        }
        indexDirty = false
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
        var keep = inUse.union(state.imageNames)
        for (other, u) in unsaved where other != id {
            for t in u.conversation.turns { keep.formUnion(t.images.map(\.id)) }
            keep.formUnion(u.conversation.returnedEdit?.images.map(\.id) ?? [])
        }
        let target = url(for: id)
        var moved: Report?
        io.sync { [imagesDir, discard] in
            let fm = FileManager.default
            // The file on disk says which images it had; the listing can lag behind it.
            let own = (try? Data(contentsOf: target)).flatMap { try? Self.decoder.decode(References.self, from: $0) }?.images ?? []
            if fm.fileExists(atPath: target.path) {
                guard discard(target), !fm.fileExists(atPath: target.path) else { return }
            }
            disk.removeAll { $0.id == id }
            landed[id] = nil
            writeDiskIndex()
            moved = report()
            // Only once the conversation itself is gone, and only images no other file names (nor the draft a
            // restart would bring back).
            guard let others = referencedImages(excluding: id), let drafted = draftImagesOnDisk, let aside = asideStates() else { return }
            for name in Set(own) where !keep.contains(name) && !others.contains(name) && !drafted.contains(name)
                && !aside.contains(where: { $0.contains(name) }) {
                _ = discard(imagesDir.appendingPathComponent(name))
            }
        }
        guard let moved else { return false }
        noting {
            unsaved[id] = nil
            failed.remove(id)
            take(moved)
            relist()
        }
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

    /// A picture as it can be sent: the bytes of its file, and the kind of picture they are (which is what a
    /// request names, whatever was noted when it was attached). Nil if the file is gone, can't be read, or does not
    /// hold a picture the services take (see `ImageProcessing.sendableKind`). The check before a question is sent
    /// and the request itself both go by this, so what is checked is what is sent.
    func sendableImage(_ ref: ImageRef) -> (data: Data, mime: String)? {
        guard let data = try? Data(contentsOf: imageURL(ref.id)), let mime = ImageProcessing.sendableKind(data) else { return nil }
        return (data, mime)
    }

    /// The picture's bytes; nil if it can't be sent.
    func imageData(_ ref: ImageRef) -> Data? { sendableImage(ref)?.data }

    /// Whether the picture can be sent: its file is there and holds a picture.
    func imageReadable(_ ref: ImageRef) -> Bool {
        guard let data = try? Data(contentsOf: imageURL(ref.id), options: .mappedIfSafe) else { return false }
        return ImageProcessing.sendableKind(data) != nil
    }

    /// Deletes image files nothing refers to any more: taken off a question before it was sent, or replaced when a
    /// question was edited. `attached`: images on the question being written and in conversations open in memory.
    /// What the files on disk name (the conversations, and the draft a restart would bring back) is taken from the
    /// files themselves, after every queued write; while any of them can't be read, nothing is deleted.
    func sweepImages(attached: Set<String>) {
        retryFailed()
        let keep = attached.union(state.imageNames).union(unsavedImages)
        io.async { [weak self] in
            guard let self, let onDisk = self.referencedImages(), let drafted = self.draftImagesOnDisk,
                  let aside = self.asideStates() else { return }
            let used = keep.union(onDisk).union(drafted)
            let fm = FileManager.default
            // An image pasted this very moment may not be on a question yet.
            let cutoff = Date().addingTimeInterval(-60)
            for name in (try? fm.contentsOfDirectory(atPath: self.imagesDir.path)) ?? [] where !used.contains(name) && !name.hasPrefix(".") {
                // A state file put aside because it could not be read names its pictures somewhere in its text.
                if aside.contains(where: { $0.contains(name) }) { continue }
                let url = self.imagesDir.appendingPathComponent(name)
                guard let changed = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                      changed < cutoff else { continue }
                try? fm.removeItem(at: url)
            }
        }
    }

    // MARK: State

    private static let asidePrefix = "state.damaged-"

    /// io queue: the text of every state file put aside (see `putDamagedStateAside()`); nil if one can't be read,
    /// and then nobody can say which pictures it names.
    private func asideStates() -> [String]? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return nil }
        var texts: [String] = []
        for name in names where name.hasPrefix(Self.asidePrefix) {
            guard let data = try? Data(contentsOf: root.appendingPathComponent(name)) else { return nil }
            texts.append(String(decoding: data, as: UTF8.self))
        }
        return texts
    }

    /// io queue: moves a state.json that is not a state out of the way, as it is, to "state.damaged-<when>.json"
    /// beside it. Whatever can still be made of it by hand stays, and so do the pictures it names. False if it
    /// could not be moved; nothing is written in its place then.
    private func putDamagedStateAside() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: stateURL.path) else { return true }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let when = f.string(from: Date())
        var name = Self.asidePrefix + when + ".json"
        var n = 1
        while fm.fileExists(atPath: root.appendingPathComponent(name).path) {
            n += 1
            name = Self.asidePrefix + when + "-\(n).json"
        }
        guard (try? fm.moveItem(at: stateURL, to: root.appendingPathComponent(name))) != nil else { return false }
        NSLog("ChatGPT Lite: state.json could not be read and was kept as \(name)")
        return true
    }

    /// The state file that could not be read when the app started is read again. What it holds is taken where this
    /// launch has left things as it found them: the question being written if there is none now (otherwise it waits
    /// behind the one there is, see `AppState.held`), the conversation that was open if none was chosen since, the
    /// service if none was. True once the file is settled (read, or gone), and the state is then written; false
    /// while it still can't be read, and nothing is written.
    ///
    /// The window asks for this while it is not on screen, so nothing changes under a question being written, and
    /// `flush()` asks on the way out.
    @discardableResult
    func readStateAgain() -> Bool {
        guard stateUnread else { return true }
        guard settleUnreadState() else { return false }
        saveState()
        return true
    }

    private func settleUnreadState() -> Bool {
        guard stateUnread else { return true }
        switch Self.stateOnDisk(stateURL) {
        case .unreadable:
            return false
        case .none:
            stateUnread = false
            io.sync { self.draftImagesOnDisk = [] }
        case .damaged:
            stateUnread = false
            io.sync { self.damagedState = true }
        case .read(let left):
            stateUnread = false
            let named = left.imageNames
            io.sync { self.draftImagesOnDisk = named }
            var waiting = left.held ?? []
            if state.draft == Draft() {
                state.draft = left.draft
            } else if left.draft != Draft(), left.draft != state.draft {
                waiting.insert(left.draft, at: 0)
            }
            waiting += state.held ?? []
            if !choseConversation {
                state.currentConversation = left.currentConversation
                state.scrollY = left.scrollY
            }
            if state.provider == nil { state.provider = left.provider }
            state.held = waiting.isEmpty ? nil : waiting
            state.bringHeldForward()
            choseConversation = false
            onStateRead?()
        }
        choseConversation = false
        return true
    }

    /// What quitting now would lose, as the next launch would find things: chats whose latest version is not in
    /// its file, and whether the question being written is not in the state file as it is. Nil if nothing.
    func atRisk() -> (chats: Int, draft: Bool)? {
        var saved: Draft?
        if case .read(let onDisk) = Self.stateOnDisk(stateURL) { saved = onDisk.draft }
        let draft = state.draft != Draft() && saved != state.draft
        return failed.isEmpty && !draft ? nil : (failed.count, draft)
    }

    /// The question waiting behind the one being written (see `AppState.held`) becomes the one being written, if
    /// that place is empty. True if one did; the window then shows it.
    func bringHeldDraftForward() -> Bool {
        guard state.bringHeldForward() else { return false }
        saveState()
        return true
    }

    func saveState() {
        // Over a file that has not been read nothing is written; the window says that the draft is not saved.
        let data = stateUnread ? nil : try? Self.encoder.encode(state)
        guard stateUnread || data != nil else { return }
        let images = state.imageNames
        io.async { [weak self] in
            guard let self else { return }
            if let data { self.writeState(data, images) } else { self.stateDirty = true }
            let report = self.report()
            DispatchQueue.main.async { [weak self] in self?.noting { self?.take(report) } }
        }
    }

    /// io queue: state.json. The images its drafts name are the ones a restart brings back, once it is written.
    private func writeState(_ data: Data, _ images: Set<String>) {
        if damagedState {
            guard putDamagedStateAside() else {
                if !stateDirty { NSLog("ChatGPT Lite: could not save the draft") }
                stateDirty = true
                return
            }
            damagedState = false
        }
        guard (try? data.write(to: stateURL, options: .atomic)) != nil else {
            if !stateDirty { NSLog("ChatGPT Lite: could not save the draft") }
            stateDirty = true
            return
        }
        stateDirty = false
        draftImagesOnDisk = images
    }

    /// Writes everything still queued, then again whatever is not on disk, then the listing and the state as they
    /// are now (quit, and when the window closes). In the queue's order, so an older state written earlier can't
    /// land after this one. True if all of it is on disk on return: what was just written is asked of the queue,
    /// not of what it has told the main thread so far.
    @discardableResult
    func flush() -> Bool {
        var onDisk: [UUID: Int] = [:]
        io.sync { onDisk = self.landed }
        var ok = true
        for (id, u) in unsaved where onDisk[id] != u.version {
            if !write(u.conversation, sync: true) { ok = false }
        }
        // A state file that could not be read is read now if it can be. Over one that still can't, nothing is
        // written, and the state is reported as not saved.
        let unread = !settleUnreadState()
        let data = unread ? nil : try? Self.encoder.encode(state)
        let images = state.imageNames
        var report: Report?
        io.sync {
            if self.indexDirty { self.writeDiskIndex() }
            if let data { self.writeState(data, images) } else if unread { self.stateDirty = true }
            report = self.report()
        }
        guard let report else { return false }
        noting { take(report) }
        return ok && !report.listFailed && !report.stateFailed
    }
}
