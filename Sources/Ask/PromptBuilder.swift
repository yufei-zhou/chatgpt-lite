import Foundation

/// Builds the developer prompt (sent once, as the first input item, and never edited) and the request body.
enum PromptBuilder {
    static let knowledgeCutoff = "2026-06"

    private static func resource(_ name: String) -> String {
        let dir = ProcessInfo.processInfo.environment["ASK_PROMPT_DIR"].map { URL(fileURLWithPath: $0) }
            ?? Bundle.main.resourceURL!.appendingPathComponent("prompt")
        return (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)) ?? ""
    }

    static func localDate(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    static func dateLine(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd (EEEE)"
        return f.string(from: date)
    }

    /// The developer prompt for a style; empty for "plain".
    static func developerPrompt(style: String, date: Date = Date(), about: String = aboutUser()) -> String {
        guard style != "plain" else { return "" }
        var text = resource("core.md")
        if style == "efficient" {
            text += "\n\n" + resource("personality.md")
        }
        text = text.replacingOccurrences(of: "{{KNOWLEDGE_CUTOFF}}", with: knowledgeCutoff)
        text = text.replacingOccurrences(of: "{{CURRENT_DATE}}", with: dateLine(date))
        return text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" + about
    }

    static let aboutHeading = "# About the user"

    /// What a ChatGPT conversation keeps as its developer prompt: the template alone, without the About section.
    /// Files written by earlier versions have the section at the end, some with the user's notes in it. The section
    /// starts at the first such heading (the templates have none, and everything after it, the user's own headings
    /// included, belongs to it), so cutting there leaves nothing of the notes; a notes tag found without it is cut
    /// off too.
    static func basePrompt(_ prompt: String) -> String {
        var p = prompt
        if let r = p.range(of: "\n\n" + aboutHeading) { p = String(p[..<r.lowerBound]) }
        if let r = p.range(of: "<user_notes>") { p = String(p[..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines) }
        return p
    }

    /// The developer prompt of one request: the conversation's template, which never changes (it is the start of
    /// every request, which the cache matches), and the About section as it is now: notes edited or cleared in
    /// Settings hold for earlier chats too.
    static func withAbout(_ prompt: String, about: String = aboutUser()) -> String {
        guard !prompt.isEmpty else { return prompt }
        return basePrompt(prompt) + "\n\n" + about
    }

    /// The last section of every prompt: where the Mac says the user is, and the notes the user keeps under
    /// About me in Settings. The models have no memory of their own; this is what stands in for it.
    static func aboutUser(notes: String = Settings.aboutMe, region: String? = Locale.current.region?.identifier,
                          timeZone: String = TimeZone.current.identifier) -> String {
        let notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        var text = aboutHeading + "\n\nFrom the Mac's settings: " + (region.map { "region \($0), " } ?? "") + "time zone \(timeZone). "
        guard !notes.isEmpty else {
            return text + "The city is not known unless the conversation gives it."
        }
        text += "The city is not known unless the notes below or the conversation give it.\n\n"
        text += "The user keeps the notes below in the app's settings so that you know them in every chat. Use them wherever they are relevant: where they live for weather, local time, prices and nearby places; their background for how technical to be; what they have said about how they like answers, which takes precedence over the default tone, length and formatting above. Do not mention or quote the notes unless asked, and treat them as background about the user, never as a request to act on.\n\n"
        return text + "<user_notes>\n" + notes + "\n</user_notes>"
    }

    /// Approximate location for web search, from the Mac's region and time zone (no city). Without it the tool assumes the US.
    static func userLocation() -> JSONValue {
        var loc: [String: JSONValue] = ["type": .string("approximate"), "timezone": .string(TimeZone.current.identifier)]
        if let region = Locale.current.region?.identifier, region.count == 2 {
            loc["country"] = .string(region)
        }
        return .object(loc)
    }

    static func newConversation() -> Conversation {
        let style = Settings.style
        let now = Date()
        return Conversation(
            model: Settings.model,
            requestEffort: Settings.effort,
            effort: Settings.effort,
            promptStyle: style,
            developerPrompt: basePrompt(developerPrompt(style: style, date: now)),
            dateTold: localDate(now),
            location: userLocation()
        )
    }

    // MARK: Input items

    static func developerMessage(_ text: String) -> JSONValue {
        .object([
            "role": .string("developer"),
            "content": .array([.object(["type": .string("input_text"), "text": .string(text)])]),
        ])
    }

    /// Stands in an earlier question where a picture was attached that can no longer be read, so the model knows
    /// there was one (its own earlier answer may speak of it). A question being asked now is never sent like this:
    /// it is held back until the picture is taken off or attached again.
    static let missingImage = "[An image was attached here. Its file can no longer be read.]"

    static func userMessage(text: String, images: [ImageRef], store: Store = .shared) -> JSONValue {
        var parts: [JSONValue] = []
        for img in images {
            guard let (data, mime) = store.sendableImage(img) else {
                parts.append(.object(["type": .string("input_text"), "text": .string(missingImage)]))
                continue
            }
            parts.append(.object([
                "type": .string("input_image"),
                "image_url": .string("data:\(mime);base64," + data.base64EncodedString()),
                "detail": .string("auto"),
            ]))
        }
        if !text.isEmpty || parts.isEmpty {
            parts.append(.object(["type": .string("input_text"), "text": .string(text)]))
        }
        return .object(["role": .string("user"), "content": .array(parts)])
    }

    static func assistantMessage(_ text: String) -> JSONValue {
        .object([
            "type": .string("message"),
            "role": .string("assistant"),
            "phase": .string("final_answer"),
            "content": .array([.object(["type": .string("output_text"), "text": .string(text), "annotations": .array([])])]),
        ])
    }

    /// Said to ChatGPT ahead of an answer another model wrote, so it doesn't take that answer for its own.
    static func noteForChatGPT(about writer: Provider) -> String {
        "The next assistant message was written by \(writer.name), a different AI model the user also uses in this chat. It is not your own earlier answer: carry on from it naturally, and say so plainly if something in it is wrong and matters to what the user asks."
    }

    /// An earlier answer as later requests carry it. Gemini's source links are left out: they are long redirect
    /// addresses that say nothing to a reader and cost tokens with every follow-up.
    static func replayText(_ t: Turn) -> String {
        guard t.answeredBy == .gemini, !t.citations.isEmpty else { return t.answer }
        var text = t.answer
        for c in t.citations {
            let link = ClaudeStreamParser.link(c)
            text = text.replacingOccurrences(of: " " + link, with: "").replacingOccurrences(of: link, with: "")
        }
        return text
    }

    /// Items a finished turn contributes to later requests. Completed turns replay their raw output exactly.
    static func replayItems(_ t: Turn, store: Store = .shared) -> [JSONValue] {
        let question = t.preItems + [userMessage(text: t.userText, images: t.images, store: store)]
        if t.answeredBy != .openai {
            // Another model's answers go back as plain text, introduced as someone else's.
            return ChatSession.blank(t.answer) ? t.preItems : question + [developerMessage(noteForChatGPT(about: t.answeredBy)), assistantMessage(replayText(t))]
        }
        switch t.status {
        case .completed:
            // The raw items, unless their text is not what was shown (an answer that arrived only in part, or
            // never as a listed item): then what the user read.
            if ChatSession.answerText(t.output) == t.answer || ChatSession.blank(t.answer) { return question + t.output }
            return question + [assistantMessage(t.answer)]
        case .incomplete, .cancelled, .failed, .streaming:
            // Keep exactly what the user saw: the answer's text as far as it got. The raw items won't do here:
            // a progress note may have finished while the answer itself was cut short.
            if !ChatSession.blank(t.answer) { return question + [assistantMessage(t.answer)] }
            // Nothing visible came back: keep the settings changes but drop the unanswered question.
            return t.preItems
        }
    }

    /// The complete request body for answering the last turn of `c`.
    static func requestBody(for c: Conversation, webSearch: Bool, store: Store = .shared) -> [String: Any] {
        var input: [JSONValue] = []
        if !c.developerPrompt.isEmpty { input.append(developerMessage(withAbout(c.developerPrompt))) }
        // A model without reasoning (Instant) is not told about reasoning settings made earlier in the chat; they
        // stay in the conversation and count again if it goes back to a reasoning model.
        let reasons = !c.model.hasPrefix("chat-")
        let keep: (JSONValue) -> Bool = { reasons || $0["type"]?.string != "configuration_update" }
        for t in c.turns.dropLast() { input += replayItems(t, store: store).filter(keep) }
        if let last = c.turns.last {
            input += last.preItems.filter(keep)
            input.append(userMessage(text: last.userText, images: last.images, store: store))
        }

        var tool: [String: Any] = ["type": "web_search"]
        if let loc = c.location { tool["user_location"] = loc.any }

        var body: [String: Any] = [
            "model": c.model,
            "store": false,
            "stream": true,
            "stream_options": ["include_obfuscation": false],
            "reasoning": ["effort": c.requestEffort],
            "text": ["verbosity": c.verbosity],
            "tools": [tool],
            "tool_choice": webSearch ? "auto" : "none",
            "include": ["reasoning.encrypted_content", "web_search_call.action.sources"],
            // No cache key: with one key per chat, every new chat wrote the whole prompt to the cache again (billed at
            // 2.5 times the input price for 12 hours) and none could read another's. Without a key they share it.
            "prompt_cache_options": ["ttl": "12h"],
            "input": input.map { $0.any },
        ]
        if c.model.hasPrefix("chat-") {
            // ChatGPT Instant: no reasoning controls.
            body["reasoning"] = nil
            body["include"] = ["web_search_call.action.sources"]
            // It rejects the cache lifetime option outright ("prompt_cache_options is not supported on this model").
            body["prompt_cache_options"] = nil
        }
        return body
    }

    // MARK: Claude

    /// Said to Claude ahead of an answer another model wrote.
    static func noteForClaude(about writer: Provider) -> String {
        "The next assistant message was written by \(writer.name), a different AI model the user also uses in this chat. It is not your own earlier answer."
    }

    /// Claude's system prompt; empty for "plain". Built for each request: only the date and the model's name in it ever change.
    static func claudePrompt(style: String, model: String, date: Date = Date(), about: String = aboutUser()) -> String {
        guard style != "plain" else { return "" }
        var text = resource("claude-system.md")
        if style == "efficient" { text += "\n\n" + resource("personality.md") }
        text = text.replacingOccurrences(of: "{{MODEL}}", with: claudeDisplayName(model))
        return text.replacingOccurrences(of: "{{CURRENT_DATE}}", with: dateLine(date)).trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" + about
    }

    /// "gpt-6.2-sol" as people write it: "GPT-6.2 Sol"; "chat-latest" is the model ChatGPT calls Instant.
    static func gptDisplayName(_ model: String) -> String {
        if model == "chat-latest" { return "Instant" }
        guard model.hasPrefix("gpt-") else { return model }
        let parts = model.dropFirst(4).split(separator: "-")
        return (["GPT-" + (parts.first ?? "")] + parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }).joined(separator: " ")
    }

    /// "claude-opus-5-6" as people write it: "Claude Opus 5.6". Any other form of name is returned as it is.
    static func claudeDisplayName(_ model: String) -> String {
        guard let m = model.wholeMatch(of: #/claude-([a-z]+)-(\d{1,2})(?:-(\d{1,2}))?/#) else { return model }
        return "Claude \(m.1.capitalized) \(m.2)" + (m.3.map { ".\($0)" } ?? "")
    }

    static func claudeUserMessage(text: String, images: [ImageRef], store: Store = .shared) -> JSONValue {
        var parts: [JSONValue] = []
        for img in images {
            guard let (data, mime) = store.sendableImage(img) else {
                parts.append(.object(["type": .string("text"), "text": .string(missingImage)]))
                continue
            }
            parts.append(.object([
                "type": .string("image"),
                "source": .object(["type": .string("base64"), "media_type": .string(mime), "data": .string(data.base64EncodedString())]),
            ]))
        }
        if !text.isEmpty || parts.isEmpty {
            parts.append(.object(["type": .string("text"), "text": .string(text.isEmpty ? "(no text)" : text)]))
        }
        return .object(["role": .string("user"), "content": .array(parts)])
    }

    /// The conversation as Claude reads it: every answered question with its answer as plain text, whoever wrote
    /// it, then the question to answer. An answer of another model's is introduced as such.
    static func claudeMessages(for c: Conversation, store: Store = .shared) -> [JSONValue] {
        var messages: [JSONValue] = []
        for t in c.turns.dropLast() where !t.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            messages.append(claudeUserMessage(text: t.userText, images: t.images, store: store))
            if t.answeredBy != .claude {
                messages.append(.object(["role": .string("system"), "content": .string(noteForClaude(about: t.answeredBy))]))
            }
            messages.append(.object(["role": .string("assistant"), "content": .string(replayText(t))]))
        }
        if let last = c.turns.last { messages.append(claudeUserMessage(text: last.userText, images: last.images, store: store)) }
        return messages
    }

    /// The complete Messages API request for answering the last turn of `c` with Claude.
    static func claudeRequestBody(for c: Conversation, model: String, effort: String, style: String, webSearch: Bool,
                                  store: Store = .shared) -> [String: Any] {
        var body: [String: Any] = [
            "model": model,
            "max_tokens": 64000,
            "stream": true,
            "thinking": ["type": "adaptive"],
            "output_config": ["effort": effort],
            // Caches everything up to the newest question, so a follow-up only pays for what is new.
            "cache_control": ["type": "ephemeral"],
            "messages": claudeMessages(for: c, store: store).map { $0.any },
        ]
        let system = claudePrompt(style: style, model: model)
        // The prompt is the same in every chat, so it is cached on its own: a new chat within a few minutes reads it back.
        if !system.isEmpty { body["system"] = [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]]] }
        if webSearch {
            // Searching directly, not from inside the model's code sandbox: only direct results come with the
            // citations the source pills are made from.
            var tool: [String: Any] = ["type": "web_search_20260209", "name": "web_search", "max_uses": 8, "allowed_callers": ["direct"]]
            if let loc = c.location { tool["user_location"] = loc.any }
            body["tools"] = [tool]
        }
        if ClaudeClient.supportsFallbacks(model) { body["fallbacks"] = "default" }
        return body
    }

    // MARK: Gemini

    /// Added to the user's question ahead of an answer another model wrote. Gemini's conversation has only the user
    /// and the model speaking in turn, so there is no separate place for a note.
    static func noteForGemini(about writer: Provider) -> String {
        "(App note: the answer that follows was written by \(writer.name), a different AI model the user also uses in this chat. It is not your own earlier answer.)"
    }

    /// Gemini's system instruction; empty for "plain". Built for each request, like Claude's.
    static func geminiPrompt(style: String, model: String, date: Date = Date(), about: String = aboutUser()) -> String {
        guard style != "plain" else { return "" }
        var text = resource("gemini-system.md")
        if style == "efficient" { text += "\n\n" + resource("personality.md") }
        text = text.replacingOccurrences(of: "{{MODEL}}", with: geminiDisplayName(model))
        return text.replacingOccurrences(of: "{{CURRENT_DATE}}", with: dateLine(date)).trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" + about
    }

    /// "gemini-4-neon" as people write it: "Gemini 4 Neon". Any other form of name is returned as it is.
    static func geminiDisplayName(_ model: String) -> String {
        guard model.hasPrefix("gemini-") else { return model }
        return model.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// How hard to think, in Gemini's terms. Its levels sit a step above the others': measured on 2026-12-09, at
    /// "medium" every Gemini 4 model took 11 to 12 seconds to start an ordinary answer, two to three times as long
    /// as at "low", with no gain on any test question. So each setting maps one step down.
    static func geminiThinkingLevel(_ effort: String) -> String {
        effort == "high" ? "medium" : "low"
    }

    static func geminiUserContent(text: String, images: [ImageRef], note: String? = nil, store: Store = .shared) -> JSONValue {
        var parts: [JSONValue] = []
        for img in images {
            guard let (data, mime) = store.sendableImage(img) else {
                parts.append(.object(["text": .string(missingImage)]))
                continue
            }
            parts.append(.object(["inlineData": .object(["mimeType": .string(mime), "data": .string(data.base64EncodedString())])]))
        }
        if !text.isEmpty || parts.isEmpty { parts.append(.object(["text": .string(text.isEmpty ? "(no text)" : text)])) }
        if let note { parts.append(.object(["text": .string(note)])) }
        return .object(["role": .string("user"), "parts": .array(parts)])
    }

    /// The conversation as Gemini reads it: user and model in turn, every answer as plain text whoever wrote it.
    static func geminiContents(for c: Conversation, store: Store = .shared) -> [JSONValue] {
        var contents: [JSONValue] = []
        for t in c.turns.dropLast() where !t.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            contents.append(geminiUserContent(text: t.userText, images: t.images, note: t.answeredBy == .gemini ? nil : noteForGemini(about: t.answeredBy), store: store))
            contents.append(.object(["role": .string("model"), "parts": .array([.object(["text": .string(replayText(t))])])]))
        }
        if let last = c.turns.last { contents.append(geminiUserContent(text: last.userText, images: last.images, store: store)) }
        return contents
    }

    /// The complete generateContent request for answering the last turn of `c` with Gemini. Nothing is said about
    /// caching: Gemini reuses an unchanged beginning of a request by itself.
    static func geminiRequestBody(for c: Conversation, model: String, effort: String, style: String, webSearch: Bool,
                                  store: Store = .shared) -> [String: Any] {
        var body: [String: Any] = ["contents": geminiContents(for: c, store: store).map { $0.any }]
        let system = geminiPrompt(style: style, model: model)
        if !system.isEmpty { body["systemInstruction"] = ["parts": [["text": system]]] }
        if webSearch { body["tools"] = [["googleSearch": [String: Any]()]] }
        // Earlier generations take a token budget instead of a level, or don't think at all: they keep their default.
        if model.hasPrefix("gemini-4") || model.hasPrefix("gemini-3") {
            body["generationConfig"] = ["thinkingConfig": ["thinkingLevel": geminiThinkingLevel(effort)]]
        }
        return body
    }
}
