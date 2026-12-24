import Foundation

/// Streams one Responses API request (SSE) and reports events. Cancel the task to stop; that closes the connection.
enum StreamEvent {
    /// Which message of the answer an event is about: by the message's id, by its place in the response's output,
    /// or both. Either may be missing from an event; nothing is put in its place here.
    struct Place: Equatable {
        var id: String?
        var index: Int?
        init(id: String? = nil, index: Int? = nil) {
            self.id = id?.isEmpty == false ? id : nil
            self.index = index
        }
    }
    case created(id: String)
    case itemAdded(index: Int?, item: JSONValue)
    /// `part`: which of the message's content parts the text belongs to.
    case textDelta(at: Place, part: Int, delta: String)
    /// A content part's whole text, said once it is complete, with the sources it names.
    case textDone(at: Place, part: Int, text: String, annotations: [JSONValue])
    case itemDone(index: Int?, item: JSONValue)
    case searching(Bool)
    case annotation(at: Place, annotation: JSONValue)
    /// Terminal: completed, incomplete or failed; carries the response object.
    case finished(response: JSONValue)
    case error(message: String, code: String?)
}

struct APIError: LocalizedError {
    var message: String
    var code: String?
    var status: Int?
    var errorDescription: String? { message }
}

/// The connection settings the three services share.
enum Transport {
    /// Tests put a stand-in here before the first request, so every request is answered in the process and none
    /// leaves the Mac.
    nonisolated(unsafe) static var testProtocols: [AnyClass]?

    static func session() -> URLSession {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 600
        cfg.timeoutIntervalForResource = 3600
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 4
        if let p = testProtocols { cfg.protocolClasses = p }
        return URLSession(configuration: cfg)
    }
}

enum OpenAIClient {
    static let endpoint: URL = {
        // Tests point this at a stand-in server on this Mac. Any other address is ignored, so the key can't be sent elsewhere.
        if let s = ProcessInfo.processInfo.environment["ASK_API_URL"], let url = URL(string: s), url.host == "127.0.0.1" { return url }
        return URL(string: "https://api.openai.com/v1/responses")!
    }()

    private static let session = Transport.session()

    /// Runs the request and calls `onEvent` on the main actor for every event. Throws APIError or CancellationError.
    static func stream(body: [String: Any], apiKey: String, onEvent: @escaping @MainActor (StreamEvent) -> Void) async throws {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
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

        var sawTerminal = false
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            let ev = JSONValue(any: obj)
            let place = StreamEvent.Place(id: ev["item_id"]?.string, index: ev["output_index"]?.int)
            switch type {
            case "response.created":
                await onEvent(.created(id: ev["response"]?["id"]?.string ?? ""))
            case "response.output_item.added":
                await onEvent(.itemAdded(index: ev["output_index"]?.int, item: ev["item"] ?? .null))
            case "response.output_text.delta", "response.refusal.delta":
                await onEvent(.textDelta(at: place, part: ev["content_index"]?.int ?? 0, delta: ev["delta"]?.string ?? ""))
            case "response.output_text.done", "response.refusal.done":
                if let text = ev["text"]?.string ?? ev["refusal"]?.string {
                    await onEvent(.textDone(at: place, part: ev["content_index"]?.int ?? 0, text: text, annotations: []))
                }
            case "response.content_part.done":
                // The finished part of a message: its whole text once more, and the only word of it when the
                // events before went missing.
                let part = ev["part"]
                let text = part?["type"]?.string == "output_text" ? part?["text"]?.string
                    : part?["type"]?.string == "refusal" ? part?["refusal"]?.string : nil
                if let text {
                    await onEvent(.textDone(at: place, part: ev["content_index"]?.int ?? 0, text: text, annotations: part?["annotations"]?.array ?? []))
                }
            case "response.output_item.done":
                await onEvent(.itemDone(index: ev["output_index"]?.int, item: ev["item"] ?? .null))
            case "response.web_search_call.in_progress", "response.web_search_call.searching":
                await onEvent(.searching(true))
            case "response.web_search_call.completed":
                await onEvent(.searching(false))
            case "response.output_text.annotation.added":
                await onEvent(.annotation(at: place, annotation: ev["annotation"] ?? .null))
            case "response.completed", "response.incomplete", "response.failed":
                sawTerminal = true
                await onEvent(.finished(response: ev["response"] ?? .null))
            case "error":
                sawTerminal = true
                let msg = ev["message"]?.string ?? ev["error"]?["message"]?.string ?? "Unknown error"
                await onEvent(.error(message: msg, code: ev["code"]?.string ?? ev["error"]?["code"]?.string))
            default:
                break
            }
            if sawTerminal && (type == "response.completed" || type == "response.incomplete" || type == "response.failed") { break }
        }
        try Task.checkCancellation()
        if !sawTerminal {
            throw APIError(message: "The connection closed before the answer finished. Press ⌘R to retry.", code: "stream_ended", status: nil)
        }
    }

    static func parseError(_ data: Data, status: Int) -> APIError {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = obj["error"] as? [String: Any] {
            let msg = (err["message"] as? String) ?? "HTTP \(status)"
            return APIError(message: msg, code: err["code"] as? String ?? err["type"] as? String, status: status)
        }
        let text = String(data: data, encoding: .utf8)?.prefix(300) ?? ""
        return APIError(message: "HTTP \(status) \(text)", code: nil, status: status)
    }

    /// Failures worth one quiet retry: the connection dropped or couldn't be made, or the server was busy.
    static func isTransient(_ error: Error) -> Bool {
        if let e = error as? APIError {
            if e.code == "stream_ended" { return true }
            switch e.status {
            case 500, 502, 503, 504, 529: return true
            case 429: return e.code != "insufficient_quota"
            default: return false
            }
        }
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return false }
        return [NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet, NSURLErrorCannotConnectToHost,
                NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorSecureConnectionFailed].contains(ns.code)
    }

    /// Friendly one-line message for the transcript.
    static func describe(_ error: Error, provider: Provider = .openai) -> String {
        let service = provider.service
        if let e = error as? APIError {
            switch e.status {
            case 401:
                return provider == .openai ? "The API key was rejected (401)." : "The \(provider.name) API key was rejected. Press ⌘, to change it."
            case 429 where e.code == "insufficient_quota": return "The OpenAI account is out of credit (insufficient_quota)."
            // Google's own wording says which limit it was (the free tier's, a model the key's plan doesn't cover).
            case 429 where provider == .gemini: return "Google: " + firstSentence(e.message)
            case 429: return "Rate limited by \(service). Press ⌘R to retry."
            case 529: return "\(service) is overloaded right now. Press ⌘R to retry."
            case 500, 502, 503, 504: return "\(service) had a server error (\(e.status!)). Press ⌘R to retry."
            default: return e.message
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorNotConnectedToInternet: return "No internet connection. Press ⌘R to retry."
            case NSURLErrorTimedOut: return "The request timed out. Press ⌘R to retry."
            case NSURLErrorNetworkConnectionLost: return "The connection was lost. Press ⌘R to retry."
            default: return ns.localizedDescription
            }
        }
        return error.localizedDescription
    }

    /// The opening of a long error text: its first sentence or line, at most 220 characters.
    static func firstSentence(_ message: String) -> String {
        let line = message.split(whereSeparator: \.isNewline).first.map(String.init) ?? message
        let end = line.range(of: ". ")?.lowerBound ?? line.endIndex
        let s = String(line[..<end]).trimmingCharacters(in: .whitespaces)
        return (s.count > 220 ? String(s.prefix(220)) + "…" : s) + (s.hasSuffix(".") ? "" : ".")
    }
}
