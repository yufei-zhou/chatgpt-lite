import Foundation

/// What a Claude or Gemini answer reports while it streams.
enum ClaudeEvent {
    case text(String)
    case searching(Bool)
    case citation(Citation)
    /// The whole answer so far, again, now with its sources set in (Gemini names them after the text they support).
    case replace(String)
}

/// How one Messages API response ended.
struct ClaudeResult {
    var stopReason: String
    /// The refusal category, when the stop reason is "refusal".
    var stopCategory: String?
    /// The response's content blocks, complete, for continuing a paused turn.
    var content: [JSONValue]
    var usage: JSONValue?
    var model: String?
    var searches: Int
}

/// Streams one Messages API request (SSE). Swift has no official Anthropic SDK, so this speaks the HTTP API directly.
/// Cancel the task to stop; that closes the connection.
enum ClaudeClient {
    static let endpoint: URL = {
        // Tests point this at a stand-in server on this Mac. Any other address is ignored, so the key can't be sent elsewhere.
        if let s = ProcessInfo.processInfo.environment["ASK_CLAUDE_URL"], let url = URL(string: s), url.host == "127.0.0.1" { return url }
        return URL(string: "https://api.anthropic.com/v1/messages")!
    }()

    static let apiVersion = "2026-10-21"
    /// Lets a request the model's safety classifiers decline be answered by another Claude model in the same call.
    static let fallbackBeta = "server-side-fallback-2026-07-01"

    /// Models whose classifiers can decline a request and that accept the `fallbacks` parameter.
    static func supportsFallbacks(_ model: String) -> Bool {
        ["claude-opus-5", "claude-fable-5-1", "claude-fable-5-2", "claude-sonnet-5-5", "claude-sonnet-5-6"].contains { model.hasPrefix($0) }
    }

    private static let session = Transport.session()

    /// Runs the request, calling `onEvent` on the main actor as the answer arrives, and returns how it ended.
    /// Throws APIError or CancellationError. `answered` says whether earlier parts of this turn already produced text.
    static func stream(body: [String: Any], apiKey: String, answered: Bool = false,
                       onEvent: @escaping @MainActor (ClaudeEvent) -> Void) async throws -> ClaudeResult {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue(apiVersion, forHTTPHeaderField: "anthropic-version")
        if body["fallbacks"] != nil { req.setValue(fallbackBeta, forHTTPHeaderField: "anthropic-beta") }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await session.bytes(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            var data = Data()
            for try await b in bytes { data.append(b); if data.count > 64_000 { break } }
            throw OpenAIClient.parseError(data, status: status)
        }

        var parser = ClaudeStreamParser(answered: answered)
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let data = payload.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) else { continue }
            for ev in try parser.feed(JSONValue(any: obj)) { await onEvent(ev) }
            if parser.finished { break }
        }
        try Task.checkCancellation()
        guard parser.finished else {
            throw APIError(message: "The connection closed before the answer finished. Press ⌘R to retry.", code: "stream_ended", status: nil)
        }
        return parser.result
    }
}

/// Turns the stream's events into what the app shows, and rebuilds the response's content blocks from their pieces.
struct ClaudeStreamParser {
    private var blocks: [Int: [String: JSONValue]] = [:]
    private var partialInput: [Int: String] = [:]
    /// Sources cited by the text block being written; they are added to the text as links when the block ends.
    private var cited: [Int: [Citation]] = [:]
    /// Links of the block that just ended, waiting to see whether the sentence's full stop comes next.
    private var pendingLinks: String?
    private var stopReason: String?
    private var stopCategory: String?
    private var usage: [String: JSONValue] = [:]
    private var model: String?
    private var searches = 0
    /// Whether any answer text has been reported, and whether the block before the current one was text.
    private var answered: Bool
    private var afterOther = false
    private(set) var finished = false

    init(answered: Bool = false) { self.answered = answered }

    var result: ClaudeResult {
        ClaudeResult(stopReason: stopReason ?? "end_turn", stopCategory: stopCategory,
                     content: blocks.keys.sorted().compactMap { blocks[$0].map(JSONValue.object) },
                     usage: usage.isEmpty ? nil : .object(usage), model: model, searches: searches)
    }

    mutating func feed(_ ev: JSONValue) throws -> [ClaudeEvent] {
        switch ev["type"]?.string {
        case "message_start":
            model = ev["message"]?["model"]?.string
            usage.merge(ev["message"]?["usage"]?.object ?? [:]) { _, new in new }
        case "content_block_start":
            guard let i = ev["index"]?.int, let block = ev["content_block"]?.object else { break }
            blocks[i] = block
            let type = block["type"]?.string ?? ""
            if type == "text" {
                // Text the start of a block already carries is the block's first words: shown here, once.
                guard let text = block["text"]?.string, !text.isEmpty else { return [.searching(false)] }
                return [.searching(false)] + said(text)
            }
            let links = flushLinks()
            afterOther = true
            if type == "server_tool_use" {
                if block["name"]?.string == "web_search" { searches += 1 }
                return links + [.searching(true)]
            }
            return links + (type.hasSuffix("_tool_result") ? [.searching(false)] : [])
        case "content_block_delta":
            guard let i = ev["index"]?.int, let delta = ev["delta"], var block = blocks[i] else { break }
            defer { blocks[i] = block }
            switch delta["type"]?.string {
            case "text_delta":
                guard let text = delta["text"]?.string, !text.isEmpty else { break }
                block["text"] = .string((block["text"]?.string ?? "") + text)
                return said(text)
            case "thinking_delta":
                block["thinking"] = .string((block["thinking"]?.string ?? "") + (delta["thinking"]?.string ?? ""))
            case "signature_delta":
                block["signature"] = delta["signature"] ?? .null
            case "input_json_delta":
                partialInput[i, default: ""] += delta["partial_json"]?.string ?? ""
            case "citations_delta":
                guard let c = delta["citation"] else { break }
                block["citations"] = .array((block["citations"]?.array ?? []) + [c])
                guard let url = c["url"]?.string else { break }
                let cite = Citation(url: Self.linkable(url), title: c["title"]?.string ?? "")
                guard cited[i]?.contains(cite) != true else { break }
                cited[i, default: []].append(cite)
                return [.citation(cite)]
            default:
                break
            }
        case "content_block_stop":
            guard let i = ev["index"]?.int else { break }
            if let cites = cited.removeValue(forKey: i), !(blocks[i]?["text"]?.string ?? "").isEmpty {
                // The page shows a link to a cited source as a small source pill, as it does for ChatGPT's answers.
                let earlier = flushLinks()
                pendingLinks = cites.map(Self.link).joined(separator: " ")
                return earlier
            }
            guard let json = partialInput.removeValue(forKey: i), !json.isEmpty,
                  let parsed = try? JSONSerialization.jsonObject(with: Data(json.utf8)) else { break }
            blocks[i]?["input"] = JSONValue(any: parsed)
        case "message_delta":
            if let r = ev["delta"]?["stop_reason"]?.string { stopReason = r }
            if let c = ev["delta"]?["stop_details"]?["category"]?.string { stopCategory = c }
            usage.merge(ev["usage"]?.object ?? [:]) { _, new in new }
            return flushLinks()
        case "message_stop":
            finished = true
            return flushLinks()
        case "error":
            let type = ev["error"]?["type"]?.string
            throw APIError(message: ev["error"]?["message"]?.string ?? "Unknown error", code: type,
                           status: type == "overloaded_error" ? 529 : nil)
        default:
            break
        }
        return []
    }

    /// More of the answer's text, as the window is to add it.
    private mutating func said(_ more: String) -> [ClaudeEvent] {
        var text = more
        if let links = pendingLinks {
            // A source is named after the full stop of the sentence it supports, as in ChatGPT's answers.
            pendingLinks = nil
            let cut = Self.sentenceEnd(text)
            let rest = text[cut...]
            // Words that follow the pill directly get the same space after it as there is before it.
            let gap = rest.first.map { !$0.isWhitespace && !$0.isPunctuation } == true ? " " : ""
            text = String(text[..<cut]) + " " + links + gap + String(rest)
        }
        // Text that picks up again after a search starts a new paragraph.
        if afterOther, answered { text = "\n\n" + text }
        afterOther = false
        answered = true
        return [.text(text)]
    }

    private mutating func flushLinks() -> [ClaudeEvent] {
        guard let links = pendingLinks else { return [] }
        pendingLinks = nil
        return [.text(" " + links)]
    }

    /// Where the sentence-ending marks (and any closing quotes or brackets) at the start of `text` stop; its start
    /// if it doesn't begin with any. A "." only counts when it isn't the start of something like ".5".
    static func sentenceEnd(_ text: String) -> String.Index {
        var i = text.startIndex
        var last: Character?
        while i < text.endIndex, "。！？.!?…".contains(text[i]) { last = text[i]; i = text.index(after: i) }
        guard let last else { return text.startIndex }
        while i < text.endIndex, "”’」』）)]\"'".contains(text[i]) { i = text.index(after: i) }
        if ".!?".contains(last), i < text.endIndex, !text[i].isWhitespace { return text.startIndex }
        return i
    }

    /// A URL as it can stand inside a Markdown link.
    static func linkable(_ url: String) -> String {
        url.replacingOccurrences(of: "(", with: "%28").replacingOccurrences(of: ")", with: "%29").replacingOccurrences(of: " ", with: "%20")
    }

    static func link(_ c: Citation) -> String {
        let title = c.title.replacingOccurrences(of: #"[\[\]\n\r\\]"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        return "[\(title.isEmpty ? "source" : title)](\(c.url))"
    }
}
