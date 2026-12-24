import Foundation

/// Lossless JSON value, used to keep raw API output items exactly as returned so they can be replayed.
enum JSONValue: Codable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let i = try? c.decode(Int.self) { self = .int(i); return }
        if let d = try? c.decode(Double.self) { self = .double(d); return }
        if let s = try? c.decode(String.self) { self = .string(s); return }
        if let a = try? c.decode([JSONValue].self) { self = .array(a); return }
        self = .object(try c.decode([String: JSONValue].self))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    /// Converts from JSONSerialization output.
    init(any: Any?) {
        switch any {
        case nil, is NSNull: self = .null
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue) }
            else if CFNumberIsFloatType(n) { self = .double(n.doubleValue) }
            else { self = .int(n.intValue) }
        case let s as String: self = .string(s)
        case let a as [Any]: self = .array(a.map { JSONValue(any: $0) })
        case let o as [String: Any]: self = .object(o.mapValues { JSONValue(any: $0) })
        default: self = .null
        }
    }

    /// Converts to a value JSONSerialization accepts.
    var any: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .int(let i): return i
        case .double(let d): return d
        case .string(let s): return s
        case .array(let a): return a.map { $0.any }
        case .object(let o): return o.mapValues { $0.any }
        }
    }

    subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    subscript(index: Int) -> JSONValue? {
        if case .array(let a) = self, index >= 0, index < a.count { return a[index] }
        return nil
    }

    var string: String? { if case .string(let s) = self { return s }; return nil }
    var int: Int? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int(d)
        default: return nil
        }
    }
    var array: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    var object: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }
}

struct ImageRef: Codable, Equatable {
    var id: String          // file name in the images folder, e.g. "4F3A….png"
    var mime: String
    var width: Int
    var height: Int
}

struct Citation: Codable, Equatable {
    var url: String
    var title: String
}

enum TurnStatus: String, Codable {
    case streaming, completed, incomplete, failed, cancelled
}

struct Turn: Codable, Identifiable {
    var id = UUID()
    var userText: String
    var images: [ImageRef] = []
    /// Items appended before the user message (configuration updates, date notes). Never edited once sent.
    var preItems: [JSONValue] = []
    /// Raw output items of the response, in output order, for exact replay.
    var output: [JSONValue] = []
    /// Visible answer (final_answer text), Markdown.
    var answer: String = ""
    var citations: [Citation] = []
    var status: TurnStatus = .streaming
    var error: String?
    var started = Date()
    var finished: Date?
    var usage: JSONValue?
    var searches: Int = 0
    var model: String?
    /// Who answers this question; nil in conversations saved before Claude could be chosen (ChatGPT).
    var provider: Provider?
    /// How many times an edit has replaced this question (nil: never). An edit being written says which version of
    /// the question it is an edit of, so one left behind from before the question changed is not taken for one of
    /// the question as it is now.
    var revision: Int?

    var answeredBy: Provider { provider ?? .openai }
    var questionRevision: Int { revision ?? 0 }

    /// Roughly how many tokens the request for this question carried: the whole conversation up to it.
    var requestTokens: Int? {
        guard let usage else { return nil }
        func count(_ v: JSONValue, _ key: String) -> Int { v[key]?.int ?? 0 }
        if answeredBy == .claude {
            // With searches the totals count the conversation once per step; the first step is the request as sent.
            let sent = usage["iterations"]?.array?.first ?? usage
            return count(sent, "input_tokens") + count(sent, "cache_creation_input_tokens") + count(sent, "cache_read_input_tokens")
        }
        // Gemini counts what it was sent apart from what its searches brought in.
        if answeredBy == .gemini { return count(usage, "promptTokenCount") }
        // Each search adds its results to the count (about 4,500 tokens, measured); they aren't kept in the conversation.
        return max(0, count(usage, "input_tokens") - 4_500 * searches)
    }
}

/// The services a question can go to, in the order the switch on the input bar steps through them.
enum Provider: String, Codable, CaseIterable {
    case openai, claude, gemini

    var next: Provider { Self.allCases[(Self.allCases.firstIndex(of: self)! + 1) % Self.allCases.count] }
    var previous: Provider { Self.allCases[(Self.allCases.firstIndex(of: self)! + Self.allCases.count - 1) % Self.allCases.count] }

    var name: String {
        switch self {
        case .openai: return "ChatGPT"
        case .claude: return "Claude"
        case .gemini: return "Gemini"
        }
    }

    /// The company whose API it is, as error messages name it.
    var service: String {
        switch self {
        case .openai: return "OpenAI"
        case .claude: return "Anthropic"
        case .gemini: return "Google"
        }
    }
}

struct Conversation: Codable, Identifiable {
    var id = UUID()
    var created = Date()
    var updated = Date()
    var title: String = ""
    var model: String
    /// Request-level effort, kept identical for the whole conversation (changes go in as configuration_update items).
    var requestEffort: String
    /// Effort currently in force after any configuration updates.
    var effort: String
    var verbosity: String = "medium"
    var promptStyle: String
    /// Frozen text of the first developer message.
    var developerPrompt: String
    /// Local date (yyyy-MM-dd) last told to the model.
    var dateTold: String
    var location: JSONValue?
    var turns: [Turn] = []
    /// An edited last question that could not be answered, kept with its conversation to be sent again: it comes
    /// back in the input box when the conversation is shown (or with ↑). Nil in files written before.
    var returnedEdit: Draft?

    var isEmpty: Bool { turns.isEmpty }

    /// Every new question sends the whole conversation again. From this size on, the input box suggests a new chat.
    static let longAt = 50_000
    var isLong: Bool { (turns.compactMap(\.requestTokens).max() ?? 0) >= Self.longAt }
}

struct ConversationSummary: Codable, Identifiable {
    var id: UUID
    var title: String
    var updated: Date
    var turns: Int
    /// File names of the images its questions use; nil in an index written before this was recorded.
    var images: [String]?
    /// The start of the first answer, shown under the title in the history list.
    var preview: String?
    /// Which version of the conversation's file this was made from (its size and date, and how summaries are made).
    /// A listing is only believed for a file that still has the same stamp; nil in memory, for versions not written yet.
    var stamp: String?
}

/// What the user left in the composer, restored on reopen.
struct Draft: Codable, Equatable {
    var text: String = ""
    var images: [ImageRef] = []
    var editingTurn: UUID?
    /// The conversation `editingTurn` belongs to (an edit is never restored into another one). Nil in older state.
    var conversation: UUID?
    /// The version of the question being edited (`Turn.revision`). Once the question has been replaced, what was
    /// written as an edit of the earlier version can't replace it any more. Nil: never edited, or older state.
    var editingRevision: Int?

    /// Whether this is an edit of `turn` as it is now.
    func edits(_ turn: Turn?) -> Bool {
        guard let turn, let e = editingTurn else { return false }
        return e == turn.id && (editingRevision ?? 0) == turn.questionRevision
    }
}

struct AppState: Codable {
    var currentConversation: UUID?
    var draft = Draft()
    var scrollY: Double = -1
    /// Who the next question goes to (the switch on the input bar); nil means ChatGPT.
    var provider: Provider?
    /// Questions that were being written when the app last ended and whose place in the box another one had taken
    /// by the time they could be read (see `Store.readStateAgain()`). The first comes back, with its pictures, as
    /// soon as the box is empty; the last one left is first.
    var held: [Draft]?

    init() {}

    /// A key that is not there has its default, and a service this version does not know is no service chosen:
    /// neither costs the rest of the file. Anything else that can't be read fails the file as a whole, which is
    /// then kept as it is rather than read in part.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        currentConversation = try c.decodeIfPresent(UUID.self, forKey: .currentConversation)
        draft = try c.decodeIfPresent(Draft.self, forKey: .draft) ?? Draft()
        scrollY = try c.decodeIfPresent(Double.self, forKey: .scrollY) ?? -1
        provider = ((try? c.decodeIfPresent(String.self, forKey: .provider)) ?? nil).flatMap(Provider.init(rawValue:))
        held = try c.decodeIfPresent([Draft].self, forKey: .held)
    }

    /// Every picture the state names: on the question being written and on those waiting behind it.
    var imageNames: Set<String> {
        Set(draft.images.map(\.id)).union((held ?? []).flatMap { $0.images.map(\.id) })
    }

    /// The first question waiting behind the one being written takes its place once that place is empty.
    /// True if one did.
    @discardableResult
    mutating func bringHeldForward() -> Bool {
        guard draft == Draft(), var waiting = held, !waiting.isEmpty else { return false }
        draft = waiting.removeFirst()
        held = waiting.isEmpty ? nil : waiting
        return true
    }
}
