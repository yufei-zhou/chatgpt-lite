import XCTest
@testable import Ask

final class LongChatTests: XCTestCase {
    private func turn(_ provider: Provider, usage: String, searches: Int = 0) throws -> Turn {
        var t = Turn(userText: "q")
        t.provider = provider
        t.searches = searches
        t.usage = JSONValue(any: try JSONSerialization.jsonObject(with: Data(usage.utf8)))
        return t
    }

    func testRequestSize() throws {
        // Claude: what isn't cached, what is written to the cache and what is read from it.
        XCTAssertEqual(try turn(.claude, usage: #"{"input_tokens":4,"cache_creation_input_tokens":98,"cache_read_input_tokens":5768,"output_tokens":900}"#).requestTokens, 5870)
        // Claude with searches: the totals repeat the conversation per step, the first step is the request.
        XCTAssertEqual(try turn(.claude, usage: #"{"input_tokens":14,"cache_creation_input_tokens":18312,"cache_read_input_tokens":59449,"iterations":[{"input_tokens":4,"cache_creation_input_tokens":8916,"cache_read_input_tokens":0},{"input_tokens":2,"cache_creation_input_tokens":620,"cache_read_input_tokens":8916}]}"#, searches: 8).requestTokens, 8920)
        XCTAssertEqual(try turn(.openai, usage: #"{"input_tokens":6398,"output_tokens":42}"#).requestTokens, 6398)
        XCTAssertEqual(try turn(.openai, usage: #"{"input_tokens":14777,"output_tokens":667}"#, searches: 2).requestTokens, 5777)
        XCTAssertNil(Turn(userText: "q").requestTokens)
    }

    func testLongChat() throws {
        var c = PromptBuilder.newConversation()
        c.turns = [try turn(.openai, usage: #"{"input_tokens":49999}"#), Turn(userText: "failed, no usage")]
        XCTAssertFalse(c.isLong)
        c.turns.insert(try turn(.claude, usage: #"{"input_tokens":4,"cache_read_input_tokens":50000}"#), at: 1)
        XCTAssertTrue(c.isLong)
    }
}

final class PasteTests: XCTestCase {
    func testEveryCopiedImageIsRead() {
        // A pasteboard of its own, never the general one.
        let pb = NSPasteboard(name: NSPasteboard.Name("AskTests-" + UUID().uuidString))
        defer { pb.releaseGlobally() }
        let items = ["one", "two", "three"].map { name -> NSPasteboardItem in
            let item = NSPasteboardItem()
            item.setData(Data(name.utf8), forType: .png)
            item.setData(Data("tiff".utf8), forType: .tiff)
            return item
        }
        pb.clearContents()
        pb.writeObjects(items)
        XCTAssertEqual(ImageProcessing.images(from: pb).map { String(decoding: $0, as: UTF8.self) }, ["one", "two", "three"])
    }
}

final class ReplayTests: XCTestCase {
    private func message(_ text: String, status: String = "completed") -> JSONValue {
        .object(["type": .string("message"), "status": .string(status), "role": .string("assistant"),
                 "content": .array([.object(["type": .string("output_text"), "text": .string(text)])])])
    }
    private let reasoning = JSONValue.object(["type": .string("reasoning"), "encrypted_content": .string("xyz")])
    private let note = PromptBuilder.developerMessage("Current date: 2026-12-08 (Tuesday)")

    private func types(_ items: [JSONValue]) -> [String] {
        items.map { $0["type"]?.string ?? $0["role"]?.string ?? "?" }
    }

    func testCompletedTurnReplaysItsOutputExactly() {
        var t = Turn(userText: "q")
        t.preItems = [note]
        t.output = [reasoning, message("a")]
        t.status = .completed
        let items = PromptBuilder.replayItems(t)
        XCTAssertEqual(types(items), ["developer", "user", "reasoning", "message"])
        XCTAssertEqual(Array(items.suffix(2)), t.output)
    }

    func testStoppedTurnReplaysEverythingTheUserSaw() {
        var t = Turn(userText: "q")
        t.output = [reasoning, message("done"), message("half", status: "in_progress")]
        t.answer = "donehalf"
        t.status = .cancelled
        let items = PromptBuilder.replayItems(t)
        XCTAssertEqual(types(items), ["user", "message"])
        XCTAssertEqual(items.last?["content"]?[0]?["text"]?.string, "donehalf")
    }

    func testStoppedTurnDoesNotReplayAProgressNoteInPlaceOfTheAnswer() {
        // The progress note finished, the answer was cut short: what was on screen is the answer's first half.
        var t = Turn(userText: "q")
        t.output = [reasoning, message("Looking that up.")]
        t.answer = "The first half of the answer"
        t.status = .failed
        let items = PromptBuilder.replayItems(t)
        XCTAssertEqual(types(items), ["user", "message"])
        XCTAssertEqual(items.last?["content"]?[0]?["text"]?.string, "The first half of the answer")
        // A note alone, with no answer shown, is nothing the user saw.
        t.answer = ""
        XCTAssertEqual(PromptBuilder.replayItems(t), [])
    }

    func testStoppedTurnWithOnlyVisibleTextReplaysThatText() {
        var t = Turn(userText: "q")
        t.answer = "partial answer"
        t.status = .cancelled
        let items = PromptBuilder.replayItems(t)
        XCTAssertEqual(types(items), ["user", "message"])
        XCTAssertEqual(items.last?["content"]?[0]?["text"]?.string, "partial answer")
        XCTAssertEqual(items.last?["phase"]?.string, "final_answer")
    }

    func testFailedTurnWithNothingShownDropsTheQuestionButKeepsNotes() {
        var t = Turn(userText: "q")
        t.preItems = [note]
        t.status = .failed
        XCTAssertEqual(PromptBuilder.replayItems(t), [note])
    }
}

final class RetryTests: XCTestCase {
    func testTransientFailures() {
        for status in [500, 502, 503, 504] {
            XCTAssertTrue(OpenAIClient.isTransient(APIError(message: "", code: nil, status: status)), "\(status)")
        }
        XCTAssertTrue(OpenAIClient.isTransient(APIError(message: "", code: "rate_limit_exceeded", status: 429)))
        XCTAssertTrue(OpenAIClient.isTransient(APIError(message: "", code: "stream_ended", status: nil)))
        XCTAssertTrue(OpenAIClient.isTransient(URLError(.networkConnectionLost)))
        XCTAssertTrue(OpenAIClient.isTransient(URLError(.cannotConnectToHost)))
    }

    func testFailuresThatARetryCannotFix() {
        XCTAssertFalse(OpenAIClient.isTransient(APIError(message: "", code: "insufficient_quota", status: 429)))
        XCTAssertFalse(OpenAIClient.isTransient(APIError(message: "", code: "invalid_api_key", status: 401)))
        XCTAssertFalse(OpenAIClient.isTransient(APIError(message: "", code: nil, status: 400)))
        // Ten silent minutes already passed; a second wait that long would look like a hang.
        XCTAssertFalse(OpenAIClient.isTransient(URLError(.timedOut)))
        XCTAssertFalse(OpenAIClient.isTransient(URLError(.cancelled)))
        XCTAssertFalse(OpenAIClient.isTransient(CancellationError()))
    }
}

final class ModelTests: XCTestCase {
    func testJSONValueSurvivesARoundTrip() throws {
        let raw = #"{"a":1,"b":1.5,"c":true,"d":null,"e":["x",{"f":false}],"g":"text/with/slashes"}"#
        let any = try JSONSerialization.jsonObject(with: Data(raw.utf8))
        let value = JSONValue(any: any)
        XCTAssertEqual(value["a"], .int(1))
        XCTAssertEqual(value["b"], .double(1.5))
        XCTAssertEqual(value["c"], .bool(true))
        XCTAssertEqual(value["d"], .null)
        XCTAssertEqual(value["e"]?[1]?["f"], .bool(false))
        let decoded = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
        XCTAssertEqual(decoded, value)
        XCTAssertEqual(JSONValue(any: value.any), value)
    }

    func testIndexWrittenBeforeImagesWereRecordedStillLoads() throws {
        let old = #"[{"id":"9A9E996A-FAE4-4593-BF4F-705DAA9F1493","title":"t","updated":"2026-12-08T10:00:00Z","turns":2}]"#
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        let index = try d.decode([ConversationSummary].self, from: Data(old.utf8))
        XCTAssertNil(index[0].images)
    }

    func testNewChatsShareTheCachedPrompt() {
        var c = PromptBuilder.newConversation()
        c.turns = [Turn(userText: "hi")]
        let body = PromptBuilder.requestBody(for: c, webSearch: true)
        // A key per chat kept every new chat from reading the prompt another had cached.
        XCTAssertNil(body["prompt_cache_key"])
        XCTAssertEqual((body["prompt_cache_options"] as? [String: String])?["ttl"], "12h")
        XCTAssertNotNil(body["reasoning"])

        // ChatGPT Instant refuses both the reasoning controls and the cache lifetime option.
        c.model = "chat-latest"
        let instant = PromptBuilder.requestBody(for: c, webSearch: true)
        XCTAssertNil(instant["reasoning"])
        XCTAssertNil(instant["prompt_cache_options"])
        XCTAssertNil(instant["prompt_cache_key"])
    }

    @MainActor
    func testTitles() {
        XCTAssertEqual(ChatSession.title(from: "  first line  \nsecond", hasImages: false), "first line")
        XCTAssertEqual(ChatSession.title(from: "", hasImages: true), "Image")
        XCTAssertEqual(ChatSession.title(from: "", hasImages: false), "New chat")
        let long = String(repeating: "字", count: 100)
        XCTAssertEqual(ChatSession.title(from: long, hasImages: false), String(repeating: "字", count: 80) + "…")
    }
}

final class ClaudeTests: XCTestCase {
    private func turn(_ q: String, _ a: String, _ p: Provider?, status: TurnStatus = .completed) -> Turn {
        var t = Turn(userText: q)
        t.answer = a
        t.provider = p
        t.status = status
        return t
    }

    private func conversation(_ turns: [Turn]) -> Conversation {
        var c = Conversation(model: "gpt-6.2-sol", requestEffort: "medium", effort: "medium", promptStyle: "plain",
                             developerPrompt: "", dateTold: "2026-12-08")
        c.turns = turns
        return c
    }

    func testClaudeReadsChatGPTAnswersAsSomeoneElses() {
        let c = conversation([turn("q1", "from gpt", nil), turn("q2", "from claude", .claude),
                              turn("q3", "", .openai, status: .failed), turn("q4", "", .claude, status: .streaming)])
        let m = PromptBuilder.claudeMessages(for: c)
        XCTAssertEqual(m.map { $0["role"]?.string }, ["user", "system", "assistant", "user", "assistant", "user"])
        XCTAssertEqual(m[1]["content"]?.string, PromptBuilder.noteForClaude(about: .openai))
        XCTAssertEqual(m[2]["content"]?.string, "from gpt")
        XCTAssertEqual(m[4]["content"]?.string, "from claude")
        // The unanswered question is left out; the last message is the one to answer.
        XCTAssertEqual(m[5]["content"]?[0]?["text"]?.string, "q4")
    }

    func testChatGPTReadsClaudeAnswersAsSomeoneElses() {
        let items = PromptBuilder.replayItems(turn("q", "from claude", .claude))
        XCTAssertEqual(items.map { $0["role"]?.string }, ["user", "developer", "assistant"])
        XCTAssertEqual(items[1], PromptBuilder.developerMessage(PromptBuilder.noteForChatGPT(about: .claude)))
        XCTAssertEqual(items[2]["content"]?[0]?["text"]?.string, "from claude")
        XCTAssertEqual(PromptBuilder.replayItems(turn("q", "", .claude, status: .failed)), [])
    }

    func testClaudeRequest() {
        let c = conversation([turn("q", "", .claude, status: .streaming)])
        let body = PromptBuilder.claudeRequestBody(for: c, model: "claude-opus-5-5", effort: "high", style: "plain", webSearch: true)
        XCTAssertEqual(body["model"] as? String, "claude-opus-5-5")
        XCTAssertEqual((body["output_config"] as? [String: Any])?["effort"] as? String, "high")
        XCTAssertEqual((body["tools"] as? [[String: Any]])?.first?["type"] as? String, "web_search_20260209")
        XCTAssertEqual((body["tools"] as? [[String: Any]])?.first?["allowed_callers"] as? [String], ["direct"])
        XCTAssertEqual(body["fallbacks"] as? String, "default")
        XCTAssertNil(body["system"])
        let plain = PromptBuilder.claudeRequestBody(for: c, model: "claude-haiku-5-5", effort: "low", style: "plain", webSearch: false)
        XCTAssertNil(plain["tools"])
        XCTAssertNil(plain["fallbacks"])
        // Opus 5.6 and Sonnet 5.6 take the same request, fallback included.
        for model in ["claude-opus-5-6", "claude-sonnet-5-6"] {
            let b = PromptBuilder.claudeRequestBody(for: c, model: model, effort: "medium", style: "plain", webSearch: false)
            XCTAssertEqual(b["model"] as? String, model)
            XCTAssertEqual((b["thinking"] as? [String: Any])?["type"] as? String, "adaptive")
            XCTAssertEqual(b["fallbacks"] as? String, "default", model)
        }
    }

    /// Opus and Sonnet 5.6 replace 5.5: they are what is offered, the default, and what a saved 5.5 choice means.
    func testClaudeModelsAreCurrent() {
        XCTAssertEqual(Settings.claudeModels, ["claude-opus-5-6", "claude-fable-5-2", "claude-sonnet-5-6", "claude-haiku-5-5"])
        XCTAssertEqual(Settings.currentClaudeModel(nil), "claude-opus-5-6")
        XCTAssertEqual(Settings.currentClaudeModel(""), "claude-opus-5-6")
        XCTAssertEqual(Settings.currentClaudeModel("claude-opus-5-5"), "claude-opus-5-6")
        XCTAssertEqual(Settings.currentClaudeModel("claude-sonnet-5-5"), "claude-sonnet-5-6")
        for kept in ["claude-fable-5-2", "claude-haiku-5-5", "claude-opus-5-6", "claude-opus-5"] {
            XCTAssertEqual(Settings.currentClaudeModel(kept), kept)
        }
        XCTAssertEqual(PromptBuilder.claudeDisplayName("claude-opus-5-6"), "Claude Opus 5.6")
        XCTAssertEqual(PromptBuilder.claudeDisplayName("claude-sonnet-5-6"), "Claude Sonnet 5.6")
    }

    func testModelNames() {
        XCTAssertEqual(PromptBuilder.claudeDisplayName("claude-opus-5-5"), "Claude Opus 5.5")
        XCTAssertEqual(PromptBuilder.claudeDisplayName("claude-sonnet-5"), "Claude Sonnet 5")
        XCTAssertEqual(PromptBuilder.claudeDisplayName("claude-haiku-4-5-20251001"), "claude-haiku-4-5-20251001")
        XCTAssertEqual(PromptBuilder.claudeDisplayName("my-model"), "my-model")
    }

    func testSourcesFollowTheFullStop() throws {
        func cited(_ i: Int, _ text: String, _ url: String) -> [String] {
            [#"{"type":"content_block_start","index":\#(i),"content_block":{"type":"text","text":"","citations":[]}}"#,
             #"{"type":"content_block_delta","index":\#(i),"delta":{"type":"citations_delta","citation":{"type":"web_search_result_location","url":"\#(url)","title":"T"}}}"#,
             #"{"type":"content_block_delta","index":\#(i),"delta":{"type":"text_delta","text":"\#(text)"}}"#,
             #"{"type":"content_block_stop","index":\#(i)}"#]
        }
        func plain(_ i: Int, _ text: String) -> [String] {
            [#"{"type":"content_block_start","index":\#(i),"content_block":{"type":"text","text":""}}"#,
             #"{"type":"content_block_delta","index":\#(i),"delta":{"type":"text_delta","text":"\#(text)"}}"#,
             #"{"type":"content_block_stop","index":\#(i)}"#]
        }
        let end = [#"{"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#, #"{"type":"message_stop"}"#]
        let (_, text, _, _) = try events(cited(0, "发布于11月", "https://a.example") + plain(1, "，是安全更新") + cited(2, "修了八个漏洞", "https://b.example")
            + plain(3, "。下一版") + cited(4, "is 27.3", "https://c.example") + plain(5, ". Next") + cited(6, "costs 1", "https://d.example")
            + plain(7, ".5 dollars") + cited(8, "the end", "https://e.example") + end)
        XCTAssertEqual(text, "发布于11月 [T](https://a.example)，是安全更新修了八个漏洞。 [T](https://b.example) 下一版is 27.3. [T](https://c.example) Next"
            + "costs 1 [T](https://d.example).5 dollars" + "the end [T](https://e.example)")
    }

    private func events(_ lines: [String]) throws -> (ClaudeResult, String, [Citation], [Bool]) {
        var p = ClaudeStreamParser()
        var text = "", cites: [Citation] = [], searching: [Bool] = []
        for l in lines {
            let obj = try JSONSerialization.jsonObject(with: Data(l.utf8))
            for ev in try p.feed(JSONValue(any: obj)) {
                switch ev {
                case .text(let t): text += t
                case .citation(let c): cites.append(c)
                case .searching(let on): searching.append(on)
                case .replace(let t): text = t
                }
            }
        }
        XCTAssertTrue(p.finished)
        return (p.result, text, cites, searching)
    }

    func testStreamWithASearchInTheMiddle() throws {
        let (r, text, cites, searching) = try events([
            #"{"type":"message_start","message":{"model":"claude-opus-5-5","usage":{"input_tokens":10}}}"#,
            #"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig"}}"#,
            #"{"type":"content_block_stop","index":0}"#,
            #"{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"#,
            #"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Before."}}"#,
            #"{"type":"content_block_stop","index":1}"#,
            #"{"type":"content_block_start","index":2,"content_block":{"type":"server_tool_use","id":"s1","name":"web_search","input":{}}}"#,
            #"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"query\":"}}"#,
            #"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"\"x\"}"}}"#,
            #"{"type":"content_block_stop","index":2}"#,
            #"{"type":"content_block_start","index":3,"content_block":{"type":"web_search_tool_result","tool_use_id":"s1","content":[]}}"#,
            #"{"type":"content_block_stop","index":3}"#,
            #"{"type":"content_block_start","index":4,"content_block":{"type":"text","text":""}}"#,
            #"{"type":"content_block_delta","index":4,"delta":{"type":"citations_delta","citation":{"type":"web_search_result_location","url":"https://a.example","title":"A"}}}"#,
            #"{"type":"content_block_delta","index":4,"delta":{"type":"text_delta","text":"After"}}"#,
            #"{"type":"content_block_stop","index":4}"#,
            #"{"type":"content_block_start","index":5,"content_block":{"type":"text","text":""}}"#,
            #"{"type":"content_block_delta","index":5,"delta":{"type":"text_delta","text":" the search."}}"#,
            #"{"type":"content_block_stop","index":5}"#,
            #"{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":7}}"#,
            #"{"type":"message_stop"}"#,
        ])
        XCTAssertEqual(text, "Before.\n\nAfter [A](https://a.example) the search.")
        XCTAssertEqual(cites, [Citation(url: "https://a.example", title: "A")])
        XCTAssertEqual(searching, [false, true, false, false, false])
        XCTAssertEqual(r.stopReason, "end_turn")
        XCTAssertEqual(r.model, "claude-opus-5-5")
        XCTAssertEqual(r.searches, 1)
        XCTAssertEqual(r.usage?["input_tokens"], .int(10))
        XCTAssertEqual(r.usage?["output_tokens"], .int(7))
        // The blocks are rebuilt whole, so a paused turn can be sent back as it was.
        XCTAssertEqual(r.content.count, 6)
        XCTAssertEqual(r.content[0]["signature"]?.string, "sig")
        XCTAssertEqual(r.content[2]["input"]?["query"]?.string, "x")
        XCTAssertEqual(r.content[4]["text"]?.string, "After")
        XCTAssertEqual(r.content[4]["citations"]?[0]?["url"]?.string, "https://a.example")
    }

    func testStreamErrorAndRefusal() throws {
        var p = ClaudeStreamParser()
        XCTAssertThrowsError(try p.feed(JSONValue(any: ["type": "error", "error": ["type": "overloaded_error", "message": "Overloaded"]]))) { e in
            XCTAssertTrue(OpenAIClient.isTransient(e))
        }
        let (r, _, _, _) = try events([
            #"{"type":"message_delta","delta":{"stop_reason":"refusal","stop_details":{"type":"refusal","category":"cyber"}}}"#,
            #"{"type":"message_stop"}"#,
        ])
        XCTAssertEqual(r.stopReason, "refusal")
        XCTAssertEqual(r.stopCategory, "cyber")
    }

    func testBothKeysShareOneKeychainItem() {
        // The item first held the OpenAI key on its own.
        XCTAssertEqual(Keychain.decode("sk-old"), [.openai: "sk-old"])
        let both: [Provider: String] = [.openai: "sk-a", .claude: "sk-ant-b"]
        XCTAssertEqual(Keychain.decode(Keychain.encode(both)), both)
        XCTAssertEqual(Keychain.decode(""), [:])
    }

    func testTurnsSavedBeforeClaudeCountAsChatGPT() throws {
        let old = #"{"id":"9A9E996A-FAE4-4593-BF4F-705DAA9F1493","userText":"q","images":[],"preItems":[],"output":[],"answer":"a","citations":[],"status":"completed","started":"2026-12-08T10:00:00Z","searches":0}"#
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try d.decode(Turn.self, from: Data(old.utf8)).answeredBy, .openai)
    }
}

final class GeminiTests: XCTestCase {
    private func turn(_ q: String, _ a: String, _ p: Provider?, status: TurnStatus = .completed) -> Turn {
        var t = Turn(userText: q)
        t.answer = a
        t.provider = p
        t.status = status
        return t
    }

    private func conversation(_ turns: [Turn]) -> Conversation {
        var c = Conversation(model: "gpt-6.2-sol", requestEffort: "medium", effort: "medium", promptStyle: "plain",
                             developerPrompt: "", dateTold: "2026-12-09")
        c.turns = turns
        return c
    }

    private func chunk(_ json: String) throws -> JSONValue {
        JSONValue(any: try JSONSerialization.jsonObject(with: Data(json.utf8)))
    }

    func testTheSwitchStepsThroughAllThree() {
        XCTAssertEqual([Provider.openai.next, Provider.claude.next, Provider.gemini.next], [.claude, .gemini, .openai])
        XCTAssertEqual([Provider.openai.previous, Provider.claude.previous, Provider.gemini.previous], [.gemini, .openai, .claude])
        XCTAssertEqual(Keychain.decode(Keychain.encode([.openai: "a", .claude: "b", .gemini: "c"])), [.openai: "a", .claude: "b", .gemini: "c"])
    }

    func testGeminiReadsTheOthersAnswersAsSomeoneElses() {
        var cited = turn("q2", "Fact. [site.com](https://vertexaisearch.cloud.google.com/grounding-api-redirect/abc) More.", .gemini)
        cited.citations = [Citation(url: "https://vertexaisearch.cloud.google.com/grounding-api-redirect/abc", title: "site.com")]
        let c = conversation([turn("q1", "from claude", .claude), cited, turn("q3", "", .openai, status: .failed),
                              turn("q4", "", .gemini, status: .streaming)])
        let m = PromptBuilder.geminiContents(for: c)
        XCTAssertEqual(m.map { $0["role"]?.string }, ["user", "model", "user", "model", "user"])
        XCTAssertEqual(m[0]["parts"]?.array?.map { $0["text"]?.string }, ["q1", PromptBuilder.noteForGemini(about: .claude)])
        XCTAssertEqual(m[1]["parts"]?[0]?["text"]?.string, "from claude")
        // Its own earlier answer goes back without the redirect links.
        XCTAssertEqual(m[2]["parts"]?.array?.count, 1)
        XCTAssertEqual(m[3]["parts"]?[0]?["text"]?.string, "Fact. More.")
        XCTAssertEqual(m[4]["parts"]?[0]?["text"]?.string, "q4")
        // The others read a Gemini answer as someone else's, also without the links.
        let items = PromptBuilder.replayItems(cited)
        XCTAssertEqual(items[1], PromptBuilder.developerMessage(PromptBuilder.noteForChatGPT(about: .gemini)))
        XCTAssertEqual(items[2]["content"]?[0]?["text"]?.string, "Fact. More.")
        let forClaude = PromptBuilder.claudeMessages(for: conversation([cited, turn("q", "", .claude, status: .streaming)]))
        XCTAssertEqual(forClaude[1]["content"]?.string, PromptBuilder.noteForClaude(about: .gemini))
        XCTAssertEqual(forClaude[2]["content"]?.string, "Fact. More.")
    }

    func testGeminiRequest() {
        let c = conversation([turn("q", "", .gemini, status: .streaming)])
        let body = PromptBuilder.geminiRequestBody(for: c, model: "gemini-4-carbon", effort: "medium", style: "plain", webSearch: true)
        XCTAssertNotNil((body["tools"] as? [[String: Any]])?.first?["googleSearch"])
        let level = { (b: [String: Any]) in ((b["generationConfig"] as? [String: Any])?["thinkingConfig"] as? [String: Any])?["thinkingLevel"] as? String }
        // Gemini's levels sit a step above the others', so the setting maps one down.
        XCTAssertEqual(Settings.efforts.map(PromptBuilder.geminiThinkingLevel), ["low", "low", "medium"])
        XCTAssertEqual(level(body), "low")
        XCTAssertNil(body["systemInstruction"])
        let high = PromptBuilder.geminiRequestBody(for: c, model: "gemini-4-carbon", effort: "high", style: "plain", webSearch: false)
        XCTAssertEqual(level(high), "medium")
        XCTAssertNil(high["tools"])
        XCTAssertNil(PromptBuilder.geminiRequestBody(for: c, model: "gemini-2.5-flash-lite", effort: "low", style: "plain", webSearch: false)["generationConfig"])
        XCTAssertEqual(PromptBuilder.geminiDisplayName("gemini-4-neon"), "Gemini 4 Neon")
        XCTAssertEqual(PromptBuilder.geminiDisplayName("gemini-3.8-flash"), "Gemini 3.8 Flash")
        XCTAssertEqual(GeminiClient.endpoint(model: "gemini-4-neon").absoluteString,
                       "https://generativelanguage.googleapis.com/v1beta/models/gemini-4-neon:streamGenerateContent?alt=sse")
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: body))
    }

    func testStreamSetsSourcesInAfterTheTextTheySupport() throws {
        var p = GeminiStreamParser()
        var text = "", cites: [Citation] = []
        func run(_ json: String) throws {
            for ev in try p.feed(try chunk(json)) {
                switch ev {
                case .text(let t): text += t
                case .replace(let t): text = t
                case .citation(let c): cites.append(c)
                case .searching: break
                }
            }
        }
        try run(#"{"candidates":[{"content":{"role":"model","parts":[{"text":"想法","thought":true},{"text":"东京是**日本首都**"}]}}],"modelVersion":"gemini-4-neon"}"#)
        try run(#"{"candidates":[{"content":{"role":"model","parts":[{"text":"。人口约 1400 万。结束"}]}}]}"#)
        XCTAssertFalse(p.finished)
        XCTAssertEqual(text, "东京是**日本首都**。人口约 1400 万。结束")
        // Positions are bytes: "东京是**日本首都" is 9 + 2 + 12 = 23 of them. The second stretch is found by its text.
        try run(#"{"candidates":[{"content":{"role":"model","parts":[{"text":""}]},"finishReason":"STOP","groundingMetadata":{"webSearchQueries":["东京 人口"],"groundingChunks":[{"web":{"uri":"https://r.example/a","title":"a.com"}},{"web":{"uri":"https://r.example/b","title":"b.org"}}],"groundingSupports":[{"segment":{"startIndex":0,"endIndex":23,"text":"东京是**日本首都"},"groundingChunkIndices":[0]},{"segment":{"startIndex":900,"endIndex":950,"text":"人口约 1400 万。"},"groundingChunkIndices":[1,0]}]}}],"usageMetadata":{"promptTokenCount":1200,"candidatesTokenCount":30}}"#)
        XCTAssertTrue(p.finished)
        XCTAssertEqual(text, "东京是**日本首都**。 [a.com](https://r.example/a) 人口约 1400 万。 [b.org](https://r.example/b) [a.com](https://r.example/a) 结束")
        XCTAssertEqual(cites.map(\.title), ["a.com", "b.org"])
        let r = p.result
        XCTAssertEqual(r.finishReason, "STOP")
        XCTAssertEqual(r.searches, 1)
        XCTAssertEqual(r.model, "gemini-4-neon")
        var t = turn("q", text, .gemini)
        t.usage = r.usage
        XCTAssertEqual(t.requestTokens, 1200)
    }

    func testSourcesForTextThatCannotBeFoundGoLast() {
        let sources = [Citation(url: "https://r.example/a", title: "a.com")]
        let s = GeminiStreamParser.Support(start: 0, end: 4000, text: "not there", sources: [0, 7])
        XCTAssertEqual(GeminiStreamParser.linked("Answer.", supports: [s], sources: sources), "Answer.\n\n[a.com](https://r.example/a)")
    }

    func testBlockedQuestionsAndErrors() throws {
        var p = GeminiStreamParser()
        XCTAssertTrue(try p.feed(try chunk(#"{"promptFeedback":{"blockReason":"SAFETY"}}"#)).isEmpty)
        XCTAssertTrue(p.finished)
        XCTAssertEqual(p.result.blockReason, "SAFETY")
        var q = GeminiStreamParser()
        XCTAssertThrowsError(try q.feed(try chunk(#"{"error":{"code":503,"message":"The model is overloaded.","status":"UNAVAILABLE"}}"#))) {
            XCTAssertTrue(OpenAIClient.isTransient($0))
        }
        let bad = GeminiClient.parseError(Data(#"{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}"#.utf8), status: 400)
        XCTAssertEqual(bad.status, 401)
        XCTAssertEqual(OpenAIClient.describe(bad, provider: .gemini), "The Gemini API key was rejected. Press ⌘, to change it.")
        let quota = GeminiClient.parseError(Data(#"{"error":{"code":429,"message":"You exceeded your current quota. Please check your plan and billing details.\nMore text","status":"RESOURCE_EXHAUSTED"}}"#.utf8), status: 429)
        XCTAssertEqual(OpenAIClient.describe(quota, provider: .gemini), "Google: You exceeded your current quota.")
    }
}

final class AboutMeTests: XCTestCase {
    func testEveryPromptEndsWithWhatTheUserWrote() {
        let about = PromptBuilder.aboutUser(notes: "  I live in Lyon.\n", region: "FR", timeZone: "Europe/Paris")
        XCTAssertTrue(about.hasPrefix("# About the user\n\nFrom the Mac's settings: region FR, time zone Europe/Paris."))
        XCTAssertTrue(about.hasSuffix("<user_notes>\nI live in Lyon.\n</user_notes>"))
        for prompt in [
            PromptBuilder.developerPrompt(style: "chatgpt", about: about),
            PromptBuilder.claudePrompt(style: "efficient", model: "claude-opus-5-5", about: about),
            PromptBuilder.geminiPrompt(style: "chatgpt", model: "gemini-4-carbon", about: about),
        ] {
            XCTAssertTrue(prompt.hasSuffix(about))
            XCTAssertEqual(prompt.components(separatedBy: "# About the user").count, 2)
        }
        XCTAssertEqual(PromptBuilder.claudePrompt(style: "plain", model: "claude-opus-5-5", about: about), "")
    }

    func testWithoutNotesOnlyThePlaceIsGiven() {
        let about = PromptBuilder.aboutUser(notes: " \n", region: nil, timeZone: "Asia/Shanghai")
        XCTAssertEqual(about, "# About the user\n\nFrom the Mac's settings: time zone Asia/Shanghai. The city is not known unless the conversation gives it.")
    }

    func testModelMenusNameEveryChoiceAndKeepAnUnlistedOne() {
        XCTAssertEqual(PromptBuilder.gptDisplayName("gpt-6.2-sol"), "GPT-6.2 Sol")
        XCTAssertEqual(PromptBuilder.gptDisplayName("chat-latest"), "Instant")
        XCTAssertEqual(PromptBuilder.gptDisplayName("o9"), "o9")
        let listed = PanelController.menu(["gpt-6.2-sol", "chat-latest"], "chat-latest", PromptBuilder.gptDisplayName)
        XCTAssertEqual(listed.map { $0["label"] }, ["GPT-6.2 Sol", "Instant"])
        let kept = PanelController.menu(["gpt-6.2-sol"], "gpt-7", PromptBuilder.gptDisplayName)
        XCTAssertEqual(kept.map { $0["value"] }, ["gpt-6.2-sol", "gpt-7"])
    }
}

/// Storage in a folder of its own; "trashed" files are deleted there instead of going to the Trash.
final class StoreTests: XCTestCase {
    private var dir: URL!
    private var store: Store!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("AskStoreTests-" + UUID().uuidString)
        store = Store(root: dir)
        store.discard = { (try? FileManager.default.removeItem(at: $0)) != nil }
    }

    override func tearDown() {
        store.flush()
        try? FileManager.default.removeItem(at: dir)
    }

    private func conversation(question: String, answer: String = "a", images: [ImageRef] = []) -> Conversation {
        var c = PromptBuilder.newConversation()
        var t = Turn(userText: question, images: images)
        t.answer = answer
        t.status = .completed
        c.turns = [t]
        return c
    }

    private func image() -> ImageRef {
        store.saveImage(Data("png".utf8), mime: "image/png", width: 1, height: 1)!
    }

    private func exists(_ ref: ImageRef) -> Bool {
        FileManager.default.fileExists(atPath: store.imageURL(ref.id).path)
    }

    func testTrashKeepsImagesAnotherConversationUses() {
        let shared = image(), own = image()
        let a = conversation(question: "a", images: [shared, own])
        let b = conversation(question: "b", images: [shared])
        store.save(a)
        store.save(b)
        store.trash(a.id)
        store.flush()
        XCTAssertTrue(exists(shared), "still used by b")
        XCTAssertFalse(exists(own))
        store.trash(b.id)
        store.flush()
        XCTAssertFalse(exists(shared))
    }

    func testTrashKeepsImagesInUseInMemory() {
        let img = image()
        let a = conversation(question: "a", images: [img])
        store.save(a)
        store.trash(a.id, inUse: [img.id])
        store.flush()
        XCTAssertTrue(exists(img))
    }

    func testOpeningReadsTheLatestSave() {
        var c = conversation(question: "q", answer: "")
        store.save(c)
        c.turns[0].answer = "the whole answer"
        store.save(c)
        // Read at once, as when a chat that finished in the background is opened straight away.
        XCTAssertEqual(store.conversation(c.id)?.turns.first?.answer, "the whole answer")
    }

    func testStateWrittenLastWins() {
        store.state.scrollY = 13
        store.saveState()
        store.state.scrollY = 333
        store.flush()
        let reread = Store(root: dir)
        XCTAssertEqual(reread.state.scrollY, 333)
    }

    func testPreviewDropsTableRulesAndMathMarks() {
        XCTAssertEqual(Store.preview("| a | b |\n|---|:---:|\n| 1 | 2 |"), "a b 1 2")
        XCTAssertEqual(Store.preview("Area is $\\pi r^2$ and $$x$$."), "Area is π r^2 and x.")
    }
}

final class AboutRefreshTests: XCTestCase {
    func testNotesAreCurrentForEachRequestAndNotSaved() {
        // As an earlier version saved it: the template, then the About section with the notes.
        let template = "You are ChatGPT.\n\nAnswers render as Markdown."
        let base = template + "\n\n" + PromptBuilder.aboutUser(notes: "I live in Lyon.", region: "FR", timeZone: "Europe/Paris")
        let saved = PromptBuilder.basePrompt(base)
        XCTAssertEqual(saved, template)
        XCTAssertFalse(saved.contains("Lyon"), "the notes are not kept with the conversation")
        XCTAssertFalse(saved.contains(PromptBuilder.aboutHeading), "nor the section they go in")
        XCTAssertEqual(PromptBuilder.withAbout(saved, about: "# About the user\n\nx"), saved + "\n\n# About the user\n\nx")
        let now = PromptBuilder.withAbout(base, about: PromptBuilder.aboutUser(notes: "I moved to Paris.", region: "FR", timeZone: "Europe/Paris"))
        XCTAssertTrue(now.contains("I moved to Paris."))
        XCTAssertFalse(now.contains("Lyon"))
        XCTAssertEqual(now.components(separatedBy: PromptBuilder.aboutHeading).count, 2, "one About section")
        let cleared = PromptBuilder.withAbout(base, about: PromptBuilder.aboutUser(notes: "", region: "FR", timeZone: "Europe/Paris"))
        XCTAssertFalse(cleared.contains("<user_notes>"))
        // A prompt from before the section existed gets one.
        XCTAssertTrue(PromptBuilder.withAbout("Be brief.", about: "# About the user\n\nx").hasSuffix("# About the user\n\nx"))
    }
}

final class AnswerTextTests: XCTestCase {
    func testTextOfAFinishedResponse() throws {
        let output = try JSONValue(any: JSONSerialization.jsonObject(with: Data(#"""
        [{"type":"reasoning","summary":[]},
         {"type":"message","phase":"commentary","content":[{"type":"output_text","text":"Searching…"}]},
         {"type":"message","phase":"final_answer","content":[{"type":"output_text","text":"Hello"},{"type":"output_text","text":" there."}]}]
        """#.utf8)))
        XCTAssertEqual(ChatSession.answerText(output.array ?? []), "Hello there.")
        XCTAssertEqual(ChatSession.answerText([]), "")
    }
}
