import Foundation

/// How one Gemini response ended.
struct GeminiResult {
    /// "STOP" for an answer that finished; "MAX_TOKENS", "SAFETY" and the like otherwise.
    var finishReason: String
    /// Set when the question itself was turned away and nothing was written.
    var blockReason: String?
    var usage: JSONValue?
    var model: String?
    var searches: Int
}

/// Streams one generateContent request (SSE) from the Gemini API, speaking HTTP directly as the other two clients do.
/// Cancel the task to stop; that closes the connection.
enum GeminiClient {
    static let base: URL = {
        // Tests point this at a stand-in server on this Mac. Any other address is ignored, so the key can't be sent elsewhere.
        if let s = ProcessInfo.processInfo.environment["ASK_GEMINI_URL"], let url = URL(string: s), url.host == "127.0.0.1" { return url }
        return URL(string: "https://generativelanguage.googleapis.com/v1beta/models")!
    }()

    static func endpoint(model: String) -> URL {
        var parts = URLComponents(url: base.appendingPathComponent(model + ":streamGenerateContent"), resolvingAgainstBaseURL: false)!
        parts.queryItems = [URLQueryItem(name: "alt", value: "sse")]
        return parts.url!
    }

    private static let session = Transport.session()

    /// Runs the request, calling `onEvent` on the main actor as the answer arrives, and returns how it ended.
    /// Throws APIError or CancellationError.
    static func stream(model: String, body: [String: Any], apiKey: String,
                       onEvent: @escaping @MainActor (ClaudeEvent) -> Void) async throws -> GeminiResult {
        var req = URLRequest(url: endpoint(model: model))
        req.httpMethod = "POST"
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await session.bytes(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            var data = Data()
            for try await b in bytes { data.append(b); if data.count > 64_000 { break } }
            throw parseError(data, status: status)
        }

        var parser = GeminiStreamParser()
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let data = payload.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) else { continue }
            for ev in try parser.feed(JSONValue(any: obj)) { await onEvent(ev) }
        }
        try Task.checkCancellation()
        // The stream has no closing event of its own: it is complete once a finish (or block) reason has come.
        guard parser.finished else {
            throw APIError(message: "The connection closed before the answer finished. Press ⌘R to retry.", code: "stream_ended", status: nil)
        }
        return parser.result
    }

    /// Google's error body: {"error": {"code": 400, "message": "…", "status": "INVALID_ARGUMENT", "details": […]}}.
    /// A key it doesn't accept comes back as a 400 (or 403); it is reported as 401 here, like the other services' answer.
    static func parseError(_ data: Data, status: Int) -> APIError {
        guard let obj = try? JSONSerialization.jsonObject(with: data),
              let err = JSONValue(any: obj)["error"] ?? JSONValue(any: obj)[0]?["error"] else {
            let text = String(data: data, encoding: .utf8)?.prefix(300) ?? ""
            return APIError(message: "HTTP \(status) \(text)", code: nil, status: status)
        }
        let message = err["message"]?.string ?? "HTTP \(status)"
        let reasons = (err["details"]?.array ?? []).compactMap { $0["reason"]?.string }
        let badKey = reasons.contains { $0.hasPrefix("API_KEY_") } || status == 401
            || (status == 400 || status == 403) && message.range(of: "API key", options: .caseInsensitive) != nil
        return APIError(message: message, code: err["status"]?.string, status: badKey ? 401 : status)
    }
}

/// Turns the stream's chunks into what the app shows.
///
/// Gemini says which sources back which stretch of the answer in separate notes ("grounding supports") that give
/// positions in the text, often only after that text has been sent. So the answer is kept here as written, and each
/// time such notes arrive it is issued again whole, with the sources set in as links.
struct GeminiStreamParser {
    private var text = ""
    private var sources: [Citation] = []
    private var supports: [Support] = []
    private var lastLinked: String?
    private var finishReason: String?
    private var blockReason: String?
    private var usage: JSONValue?
    private var model: String?
    private var queries: Set<String> = []
    private var searching = false

    struct Support: Equatable {
        var start: Int
        var end: Int
        var text: String
        var sources: [Int]
    }

    var finished: Bool { finishReason != nil || blockReason != nil }

    var result: GeminiResult {
        GeminiResult(finishReason: finishReason ?? "STOP", blockReason: blockReason, usage: usage, model: model, searches: queries.count)
    }

    mutating func feed(_ chunk: JSONValue) throws -> [ClaudeEvent] {
        if let err = chunk["error"] {
            let code = err["code"]?.int
            throw APIError(message: err["message"]?.string ?? "Unknown error", code: err["status"]?.string, status: code)
        }
        var events: [ClaudeEvent] = []
        if let u = chunk["usageMetadata"] { usage = u }
        if let m = chunk["modelVersion"]?.string { model = m }
        if let b = chunk["promptFeedback"]?["blockReason"]?.string { blockReason = b }
        guard let candidate = chunk["candidates"]?[0] else { return events }

        for part in candidate["content"]?["parts"]?.array ?? [] {
            if part["thought"] == .bool(true) { continue }
            if let t = part["text"]?.string {
                guard !t.isEmpty else { continue }
                if searching { searching = false; events.append(.searching(false)) }
                text += t
                events.append(.text(t))
            } else if !searching, part.object?.keys.contains(where: { $0.hasPrefix("toolCall") || $0.hasPrefix("executableCode") }) == true {
                // A step of its own work (a search) shows in the stream on some models.
                searching = true
                events.append(.searching(true))
            }
        }

        if let g = candidate["groundingMetadata"] {
            for q in g["webSearchQueries"]?.array ?? [] { if let q = q.string { queries.insert(q) } }
            // Each chunk of the stream carries only the sources not sent before; positions count across all of them.
            for c in g["groundingChunks"]?.array ?? [] {
                let cite = Citation(url: ClaudeStreamParser.linkable(c["web"]?["uri"]?.string ?? ""), title: c["web"]?["title"]?.string ?? "")
                sources.append(cite)
                if !cite.url.isEmpty { events.append(.citation(cite)) }
            }
            for s in g["groundingSupports"]?.array ?? [] {
                let seg = s["segment"]
                let support = Support(start: seg?["startIndex"]?.int ?? 0, end: seg?["endIndex"]?.int ?? 0, text: seg?["text"]?.string ?? "",
                                      sources: (s["groundingChunkIndices"]?.array ?? []).compactMap(\.int))
                if !supports.contains(support) { supports.append(support) }
            }
        }
        if let r = candidate["finishReason"]?.string, r != "FINISH_REASON_UNSPECIFIED" { finishReason = r }

        if !supports.isEmpty {
            let linked = Self.linked(text, supports: supports, sources: sources)
            if linked != (lastLinked ?? text) {
                lastLinked = linked
                events.append(.replace(linked))
            }
        }
        return events
    }

    /// `text` with each supported stretch followed by links to its sources.
    static func linked(_ text: String, supports: [Support], sources: [Citation]) -> String {
        let utf8 = Array(text.utf8)
        // Where links go (a byte position), and which sources at each place.
        var places: [Int: [Int]] = [:]
        var loose: [Int] = []
        for s in supports {
            let wanted = s.sources.filter { $0 >= 0 && $0 < sources.count && !sources[$0].url.isEmpty }
            guard !wanted.isEmpty else { continue }
            guard let end = endOffset(of: s, in: text, utf8: utf8) else { loose += wanted; continue }
            let at = settle(end, in: utf8)
            for i in wanted where places[at]?.contains(i) != true { places[at, default: []].append(i) }
        }

        var out = [UInt8]()
        out.reserveCapacity(utf8.count + places.count * 120)
        var from = 0
        for at in places.keys.sorted() {
            out += utf8[from..<at]
            from = at
            let links = places[at]!.map { ClaudeStreamParser.link(sources[$0]) }.joined(separator: " ")
            if let last = out.last, last != 0x20, last != 0x0A { out.append(0x20) }
            out += Array(links.utf8)
            // Words that follow directly get the same space after the links as there is before them.
            if at < utf8.count, let next = String(decoding: utf8[at...].prefix(4), as: UTF8.self).first, !next.isWhitespace, !next.isPunctuation {
                out.append(0x20)
            }
        }
        out += utf8[from...]
        var result = String(decoding: out, as: UTF8.self)
        // A stretch that couldn't be found in the text still gets its sources named, after everything else.
        let placed = Set(places.values.joined())
        var rest: [Int] = []
        for i in loose where !placed.contains(i) && !rest.contains(i) { rest.append(i) }
        if !rest.isEmpty { result += "\n\n" + rest.map { ClaudeStreamParser.link(sources[$0]) }.joined(separator: " ") }
        return result
    }

    /// The byte position just past the stretch a support names. The positions it gives are trusted only when the
    /// text there is the text it quotes; otherwise the quoted text is looked for.
    private static func endOffset(of s: Support, in text: String, utf8: [UInt8]) -> Int? {
        let quoted = Array(s.text.utf8)
        if s.end > s.start, s.end <= utf8.count, s.start >= 0, quoted.isEmpty || Array(utf8[s.start..<s.end]) == quoted { return s.end }
        guard !quoted.isEmpty, let r = text.range(of: s.text) else { return nil }
        return text.utf8.distance(from: text.utf8.startIndex, to: r.upperBound.samePosition(in: text.utf8) ?? text.utf8.endIndex)
    }

    /// Moves a position past what closes the stretch: emphasis marks, quotes, brackets and the sentence's full stop,
    /// so a link doesn't land inside "**…**" or ahead of the full stop. Never leaves it inside a character.
    private static func settle(_ end: Int, in utf8: [UInt8]) -> Int {
        var at = min(max(end, 0), utf8.count)
        while at < utf8.count, utf8[at] & 0xC0 == 0x80 { at += 1 }
        let rest = String(decoding: utf8[at...].prefix(64), as: UTF8.self)
        let closers = rest.prefix { "*_~`”’」』）)]\"'".contains($0) }
        let after = String(rest.dropFirst(closers.count))
        let stop = after[..<ClaudeStreamParser.sentenceEnd(after)]
        return at + closers.utf8.count + stop.utf8.count
    }
}
