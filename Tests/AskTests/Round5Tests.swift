import XCTest
@testable import Ask

// MARK: - A stand-in for the three services

/// Answers every request in the process from a list of prepared replies; nothing leaves the Mac.
final class StandIn: URLProtocol {
    /// `delay`: how long the service takes to answer; `.infinity` for a reply that never comes (the request waits
    /// until it is cancelled).
    /// `open`: the reply's events arrive and then the connection stays open, as while an answer is still being written.
    struct Reply { var status = 200; var body: Data; var delay: TimeInterval = 0; var open = false }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [Reply] = []
    nonisolated(unsafe) private static var bodies: [[String: Any]] = []
    nonisolated(unsafe) private static var addresses: [URL] = []
    nonisolated(unsafe) private static var dropped = 0
    private var stopped = false
    private var delivered = false

    static func install() {
        Transport.testProtocols = [StandIn.self]
        reset()
    }
    static func reset() { lock.lock(); replies = []; bodies = []; addresses = []; dropped = 0; lock.unlock() }
    static func queue(_ r: Reply) { lock.lock(); replies.append(r); lock.unlock() }
    static func queue(events: [Any], status: Int = 200, delay: TimeInterval = 0, open: Bool = false) {
        queue(Reply(status: status, body: sse(events), delay: delay, open: open))
    }
    /// The next request is never answered.
    static func hold() { queue(Reply(body: Data(), delay: .infinity)) }
    static var requests: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return bodies }
    /// Where each request went, in the order of `requests`.
    static var urls: [URL] { lock.lock(); defer { lock.unlock() }; return addresses }
    /// Requests given up by the app before their reply was due.
    static var cancelled: Int { lock.lock(); defer { lock.unlock() }; return dropped }

    static func sse(_ events: [Any]) -> Data {
        var d = Data()
        for e in events {
            d.append(Data("data: ".utf8))
            d.append(try! JSONSerialization.data(withJSONObject: e))
            d.append(Data("\n\n".utf8))
        }
        return d
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let s = request.httpBodyStream {
            s.open()
            var buf = [UInt8](repeating: 0, count: 65536)
            while s.hasBytesAvailable { let n = s.read(&buf, maxLength: buf.count); if n <= 0 { break }; data.append(buf, count: n) }
            s.close()
        }
        Self.lock.lock()
        Self.bodies.append((try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:])
        Self.addresses.append(request.url!)
        let reply = Self.replies.isEmpty ? Reply(status: 500, body: Data(#"{"error":{"message":"no reply queued"}}"#.utf8)) : Self.replies.removeFirst()
        Self.lock.unlock()
        if reply.delay == .infinity { return }
        if reply.delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + reply.delay) { [self] in deliver(reply) }
        } else {
            deliver(reply)
        }
    }

    private func deliver(_ reply: Reply) {
        Self.lock.lock()
        let gone = stopped
        if !gone { delivered = true }
        Self.lock.unlock()
        if gone { return }
        let resp = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": reply.status == 200 ? "text/event-stream" : "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        if !reply.open { client?.urlProtocolDidFinishLoading(self) }
    }

    override func stopLoading() {
        Self.lock.lock()
        if !stopped { stopped = true; if !delivered { Self.dropped += 1 } }
        Self.lock.unlock()
    }
}

/// Collects what the window would be told, and so what it would show.
@MainActor
final class Recorder: ChatSessionDelegate {
    var shown: [UUID: String] = [:]
    /// The sources the page would have under each answer: added as they are cited, and set afresh when the answer
    /// finishes (as the page takes them from the finished turn).
    var cites: [UUID: [Citation]] = [:]
    /// Everything that was on screen for a turn at some point while it was written.
    var seen: [UUID: [String]] = [:]
    var finished: [(turn: Turn, restored: Bool)] = []
    var returned: [(text: String, images: [ImageRef])] = []
    var loads = 0
    func session(didLoad conversation: Conversation) {
        loads += 1
        for t in conversation.turns { shown[t.id] = t.answer; cites[t.id] = t.citations }
    }
    func session(didStart turn: Turn, replacing: Bool) { shown[turn.id] = ""; cites[turn.id] = []; seen[turn.id] = [] }
    func session(turn: UUID, didAppend delta: String) { shown[turn, default: ""] += delta; seen[turn, default: []].append(shown[turn]!) }
    func session(turn: UUID, didRewrite text: String) { shown[turn] = text; seen[turn, default: []].append(text) }
    func session(turn: UUID, searching: Bool) {}
    func session(turn: UUID, didCite citation: Citation) { cites[turn, default: []].append(citation) }
    func session(turnStartedOver turn: UUID) { shown[turn] = ""; cites[turn] = []; seen[turn, default: []].append("") }
    func session(didFinish turn: Turn, restored: Bool, passing: Bool) {
        finished.append((turn, restored))
        if restored { shown[turn.id] = turn.answer }
        cites[turn.id] = turn.citations
    }
    func sessionKeyRejected(_ provider: Provider) {}
    func sessionReturnEdit(text: String, images: [ImageRef]) { returned.append((text, images)) }
}

/// Events for an answer that is simply `text`, as each service sends it.
enum Answer {
    static func events(_ text: String, _ p: Provider) -> [Any] {
        switch p {
        case .openai:
            let item: [String: Any] = ["type": "message", "id": "m", "role": "assistant", "phase": "final_answer", "status": "completed",
                                       "content": [["type": "output_text", "text": text, "annotations": []]]]
            return [["type": "response.output_item.added", "output_index": 0, "item": ["type": "message", "id": "m", "role": "assistant", "phase": "final_answer", "content": []]],
                    ["type": "response.output_text.delta", "item_id": "m", "delta": text],
                    ["type": "response.output_item.done", "output_index": 0, "item": item],
                    ["type": "response.completed", "response": ["status": "completed", "output": [item]]]]
        case .claude:
            return [["type": "message_start", "message": ["model": "test-claude"]],
                    ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
                    ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": text]],
                    ["type": "content_block_stop", "index": 0],
                    ["type": "message_delta", "delta": ["stop_reason": "end_turn"]],
                    ["type": "message_stop"]]
        case .gemini:
            return [["candidates": [["content": ["role": "model", "parts": [["text": text]]], "finishReason": "STOP"]], "modelVersion": "test-gemini"]]
        }
    }
}

struct StreamCase {
    let id: String, provider: Provider, action: String
    let events: [Any], repeatUpTo: Int, then: [Any]
    /// `file`: "stream-cases" (the 13 of the fifth review) or "edge-cases" (the 14 of the sixth).
    static func all(_ file: String = "stream-cases") throws -> [String: StreamCase] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(file).json")
        let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        var out: [String: StreamCase] = [:]
        for c in obj["cases"] as! [[String: Any]] {
            let p = c["provider"] as! String
            let s = StreamCase(id: c["id"] as! String, provider: p == "claude" ? .claude : p == "gemini" ? .gemini : .openai,
                               action: c["action"] as! String, events: c["events"] as! [Any],
                               repeatUpTo: c["repeat_up_to"] as? Int ?? 0, then: c["then_events"] as? [Any] ?? [])
            out[s.id] = s
        }
        return out
    }
}

/// Every text of every assistant message in a request body, as the service would read the conversation so far.
func assistantTexts(_ body: [String: Any]) -> [String] {
    var out: [String] = []
    func texts(_ content: Any?) -> [String] {
        if let s = content as? String { return [s] }
        return (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
    }
    for item in body["input"] as? [[String: Any]] ?? [] where item["role"] as? String == "assistant" { out += texts(item["content"]) }
    for m in body["messages"] as? [[String: Any]] ?? [] where m["role"] as? String == "assistant" { out += texts(m["content"]) }
    for m in body["contents"] as? [[String: Any]] ?? [] where m["role"] as? String == "model" {
        out += (m["parts"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
    }
    return out
}

func userTexts(_ body: [String: Any]) -> [String] {
    var out: [String] = []
    for item in body["input"] as? [[String: Any]] ?? [] where item["role"] as? String == "user" {
        out += (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
    }
    return out
}

// MARK: - The prepared stream cases, through the session that really handles them

@MainActor
final class StreamCaseTests: XCTestCase {
    private var dir: URL!
    private var store: Store!
    private var session: ChatSession!
    private var ui: Recorder!
    private var cases: [String: StreamCase] = [:]

    override func setUp() async throws {
        StandIn.install()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("AskStreamTests-" + UUID().uuidString)
        store = Store(root: dir)
        store.discard = { (try? FileManager.default.removeItem(at: $0)) != nil }
        session = ChatSession(store: store, keys: { _ in "test-key-not-real" })
        ui = Recorder()
        session.delegate = ui
        cases = try StreamCase.all()
    }

    override func tearDown() async throws {
        store.flush()
        try? FileManager.default.removeItem(at: dir)
        StandIn.reset()
    }

    private func settle(_ timeout: TimeInterval = 8) async {
        let end = Date().addingTimeInterval(timeout)
        while session.isBusy && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(session.isBusy, "the answer finished")
    }

    private func ask(_ text: String, _ p: Provider, answer: String) async {
        StandIn.queue(events: Answer.events(answer, p))
        session.send(text: text, images: [], provider: p)
        await settle()
    }

    private func saved() -> Conversation? { store.conversation(session.conversation.id) }

    private let originals: [Provider: String] = [.openai: "Saved original answer", .claude: "Claude fixture answer", .gemini: "Gemini fixture answer"]

    /// ⌘R that brings back only spaces and line breaks leaves the earlier answer, on screen and on disk.
    func testBlankRegenerationKeepsTheEarlierAnswer() async throws {
        for id in ["blank-gpt", "blank-claude", "blank-gemini"] {
            let c = cases[id]!
            session.newConversation(keepCurrent: false)
            await ask("Old question", c.provider, answer: originals[c.provider]!)
            StandIn.queue(events: c.events)
            StandIn.queue(events: c.events)     // Gemini asks once more after a blank answer
            session.regenerate(provider: c.provider)
            await settle()
            let t = session.conversation.turns.last!
            XCTAssertEqual(t.answer, originals[c.provider], id)
            XCTAssertEqual(t.status, .completed, id)
            XCTAssertEqual(saved()?.turns.last?.answer, originals[c.provider], "\(id) on disk")
            XCTAssertEqual(ui.shown[t.id], originals[c.provider], "\(id) on screen")
            XCTAssertNotNil(ui.finished.last?.turn.error, "\(id): says why")
        }
    }

    private func runNew(_ id: String) async -> (turn: Turn, shown: String) {
        let c = cases[id]!
        session.newConversation(keepCurrent: false)
        StandIn.queue(events: c.events)
        session.send(text: "Test question", images: [], provider: c.provider)
        await settle()
        let t = session.conversation.turns.last!
        return (t, ui.shown[t.id] ?? "")
    }

    /// The follow-up request carries the answer exactly as it was shown, once.
    private func replayed(after shown: String) async -> [String] {
        StandIn.queue(events: Answer.events("Follow-up answer", .openai))
        session.send(text: "And then?", images: [], provider: .openai)
        await settle()
        return assistantTexts(StandIn.requests.last ?? [:])
    }

    func testWhitespaceOnlyFinalIsNoAnswer() async {
        let r = await runNew("final-white-only")
        XCTAssertEqual(r.turn.status, .failed)
        XCTAssertNotNil(r.turn.error)
    }

    func testNoContentStaysAFailure() async {
        let r = await runNew("no-content")
        XCTAssertEqual(r.turn.status, .failed)
    }

    func testFinalTextWithoutDeltasIsShownSavedAndReplayed() async {
        let r = await runNew("completed-no-delta")
        XCTAssertEqual(r.turn.status, .completed)
        XCTAssertEqual(r.shown, "second part of a complete reply")
        XCTAssertEqual(saved()?.turns.first?.answer, "second part of a complete reply")
        let replay = await replayed(after: r.shown)
        XCTAssertEqual(replay, ["second part of a complete reply"])
    }

    func testRefusalOnlyInTheFinalEventIsShown() async {
        let r = await runNew("refusal-no-delta")
        XCTAssertNotEqual(r.turn.status, .failed)
        XCTAssertEqual(r.shown, "Cannot provide that answer")
        XCTAssertEqual(r.turn.answer, "Cannot provide that answer")
    }

    func testFinalAnswerAfterACommentaryItemIsShown() async {
        let r = await runNew("prelude-then-final")
        XCTAssertEqual(r.turn.status, .completed)
        XCTAssertEqual(r.shown, "second part of a complete reply")
        XCTAssertFalse(r.shown.contains("not an answer"))
        let replay = await replayed(after: r.shown)
        XCTAssertEqual(replay.filter { $0.contains("second part") }, ["second part of a complete reply"])
    }

    func testPartialDeltasGiveWayToTheWholeFinalText() async {
        for id in ["partial-delta", "whitespace-before-final"] {
            let r = await runNew(id)
            XCTAssertEqual(r.turn.status, .completed, id)
            XCTAssertEqual(r.shown, "second part of a complete reply", id)
            XCTAssertEqual(r.turn.answer, "second part of a complete reply", id)
            let replay = await replayed(after: r.shown)
            XCTAssertEqual(replay, ["second part of a complete reply"], "\(id): replayed as shown, once")
        }
    }

    func testShownTextWithoutOutputIsStillReplayed() async {
        let r = await runNew("delta-without-output")
        XCTAssertEqual(r.shown, "second")
        XCTAssertEqual(r.turn.answer, "second")
        let replay = await replayed(after: r.shown)
        XCTAssertEqual(replay, ["second"])
    }

    /// An edited first question answered with nothing: the earlier question, answer and title all come back, and
    /// the edit returns to be sent again.
    func testFailedEditRestoresTitleAndReturnsTheEdit() async {
        let c = cases["edit-rollback"]!
        session.newConversation(keepCurrent: false)
        await ask("Old question", .openai, answer: "Saved original answer")
        StandIn.queue(events: c.events)
        session.send(text: "Test question", images: [], provider: .openai, replacingLast: true)
        await settle()
        XCTAssertEqual(session.conversation.title, "Old question")
        XCTAssertEqual(session.conversation.turns.map(\.userText), ["Old question"])
        XCTAssertEqual(session.conversation.turns.last?.answer, "Saved original answer")
        XCTAssertEqual(saved()?.title, "Old question", "on disk")
        XCTAssertEqual(ui.returned.last?.text, "Test question")
    }

    /// The same, while another chat is on screen: the edit is kept with its conversation.
    func testFailedEditInTheBackgroundKeepsTitleAndEdit() async {
        session.newConversation(keepCurrent: false)
        await ask("Old question", .openai, answer: "Saved original answer")
        let id = session.conversation.id
        StandIn.queue(events: [["type": "response.completed", "response": ["status": "completed", "output": []]]])
        session.send(text: "Edited question", images: [], provider: .openai, replacingLast: true)
        session.newConversation()
        await settle()
        let disk = store.conversation(id)
        XCTAssertEqual(disk?.title, "Old question")
        XCTAssertEqual(disk?.turns.map(\.userText), ["Old question"])
        XCTAssertEqual(disk?.turns.last?.answer, "Saved original answer")
        XCTAssertTrue(session.open(id))
        XCTAssertEqual(session.conversation.title, "Old question")
    }

    /// Quitting while an edit is being answered keeps the earlier version whole, title included.
    func testQuitDuringAnEditKeepsTheEarlierVersion() async {
        session.newConversation(keepCurrent: false)
        await ask("Old question", .openai, answer: "Saved original answer")
        let id = session.conversation.id
        // A reply that never comes: the request waits until it is cancelled.
        session.send(text: "Edited question", images: [], provider: .openai, replacingLast: true)
        session.flushForQuit()
        let disk = Store(root: dir).conversation(id)
        XCTAssertEqual(disk?.title, "Old question")
        XCTAssertEqual(disk?.turns.map(\.userText), ["Old question"])
    }

    /// Claude pausing again and again with nothing in hand is not waited on forever.
    func testEmptyPausesStop() async {
        let c = cases["paused-without-blocks"]!
        session.newConversation(keepCurrent: false)
        for _ in 0..<c.repeatUpTo { StandIn.queue(events: c.events) }
        StandIn.queue(events: c.then)
        session.send(text: "Test question", images: [], provider: .claude)
        await settle(15)
        XCTAssertLessThanOrEqual(StandIn.requests.count, 2, "stops after no progress")
        XCTAssertNotEqual(session.conversation.turns.last?.status, .completed)
        XCTAssertNotNil(session.conversation.turns.last?.error)
    }
}

// MARK: - A1: what is saved, listed and cleaned up stays in step when writing fails

final class StoreFailureTests: XCTestCase {
    private var dir: URL!
    private var store: Store!
    private let fm = FileManager.default

    override func setUp() {
        dir = fm.temporaryDirectory.appendingPathComponent("AskStoreFailure-" + UUID().uuidString)
        store = Store(root: dir)
        store.discard = { (try? FileManager.default.removeItem(at: $0)) != nil }
    }

    override func tearDown() {
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.conversationsDir.path)
        store.flush()
        try? fm.removeItem(at: dir)
    }

    private func conversation(_ q: String, images: [ImageRef] = []) -> Conversation {
        var c = PromptBuilder.newConversation()
        var t = Turn(userText: q, images: images)
        t.answer = "answer to " + q
        t.status = .completed
        c.title = q
        c.turns = [t]
        return c
    }

    private func oldImage() -> ImageRef {
        // A real picture: "can be sent" means the file holds one (round 7, D6), not only that it is not empty.
        let ref = store.saveImage(Bench.png(), mime: "image/png", width: 24, height: 24)!
        try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(-180)], ofItemAtPath: store.imageURL(ref.id).path)
        return ref
    }

    private func file(_ id: UUID) -> URL { store.conversationsDir.appendingPathComponent(id.uuidString + ".json") }

    /// A new chat that cannot be written is never listed on disk, and the next save doesn't put it there.
    func testCreateFailure() {
        let a = conversation("A")
        // Something that is not a file stands where A's file would go.
        try? fm.createDirectory(at: file(a.id).appendingPathComponent("x"), withIntermediateDirectories: true)
        store.save(a)
        store.save(conversation("B"))
        store.flush()
        let reread = Store(root: dir)
        XCTAssertFalse(reread.index.contains { $0.id == a.id }, "not listed after a restart")
        XCTAssertTrue(reread.index.contains { $0.title == "B" })
        XCTAssertTrue(reread.index.allSatisfy { reread.conversation($0.id) != nil }, "every listed chat opens")
    }

    /// An update that cannot be written leaves the saved version, its listing and its images as they were,
    /// also after another chat is saved and unused images are cleaned up.
    func testUpdateFailureThenOtherSaveThenCleanup() {
        let img = oldImage()
        var a = conversation("Original with image", images: [img])
        store.save(a)
        store.flush()
        // Only this chat's file refuses to be replaced (it is locked); others can be saved beside it. Every save,
        // hide and quit tries it again, so the refusal has to last for the update to stay unwritten.
        try? fm.setAttributes([.immutable: true], ofItemAtPath: file(a.id).path)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: file(a.id).path) }
        a.title = "Edited text only"
        a.turns[0].images = []
        store.save(a)
        XCTAssertFalse(store.flush(), "the flush says that not everything is on disk")
        store.save(conversation("B"))
        store.sweepImages(attached: [])
        store.flush()
        XCTAssertEqual(store.failed, [a.id])
        XCTAssertTrue(fm.fileExists(atPath: store.imageURL(img.id).path), "the saved version still uses the image")
        let reread = Store(root: dir)
        let listed = reread.index.first { $0.id == a.id }
        let onDisk = reread.conversation(a.id)
        XCTAssertEqual(onDisk?.title, "Original with image")
        XCTAssertEqual(listed?.title, onDisk?.title, "listing and file agree")
        XCTAssertEqual(listed?.images ?? [], onDisk?.turns.flatMap { $0.images.map(\.id) } ?? [])
        XCTAssertTrue(reread.index.contains { $0.title == "B" })
        if let t = onDisk?.turns.first, !t.images.isEmpty {
            XCTAssertNotNil(reread.imageData(t.images[0]), "a follow-up can still send the image")
        }

        // Once the file can be replaced, the next flush writes the update, and only then is the image nobody's.
        try? fm.setAttributes([.immutable: false], ofItemAtPath: file(a.id).path)
        XCTAssertTrue(store.flush())
        XCTAssertTrue(store.failed.isEmpty)
        store.sweepImages(attached: [])
        store.flush()
        let later = Store(root: dir)
        XCTAssertEqual(later.conversation(a.id)?.title, "Edited text only")
        XCTAssertEqual(later.index.first { $0.id == a.id }?.title, "Edited text only")
        XCTAssertFalse(fm.fileExists(atPath: store.imageURL(img.id).path))
    }

    /// A conversation file that can't be moved away stays listed, and its images stay too.
    func testRemoveFailure() {
        let img = oldImage()
        let a = conversation("A", images: [img])
        store.save(a)
        store.flush()
        store.discard = { url in
            url.pathExtension != "json" && (try? FileManager.default.removeItem(at: url)) != nil
        }
        store.trash(a.id)
        store.flush()
        XCTAssertTrue(fm.fileExists(atPath: file(a.id).path))
        XCTAssertTrue(fm.fileExists(atPath: store.imageURL(img.id).path), "images stay with a chat that stayed")
        XCTAssertTrue(Store(root: dir).index.contains { $0.id == a.id }, "still listed")
    }
}

// MARK: - Edits that could not be answered stay with their conversation

@MainActor
final class ReturnedEditTests: XCTestCase {
    private var dir: URL!
    private var store: Store!
    private var session: ChatSession!
    private var ui: Recorder!

    override func setUp() async throws {
        StandIn.install()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("AskEditTests-" + UUID().uuidString)
        store = Store(root: dir)
        store.discard = { (try? FileManager.default.removeItem(at: $0)) != nil }
        session = ChatSession(store: store, keys: { _ in "test-key-not-real" })
        ui = Recorder()
        session.delegate = ui
    }

    override func tearDown() async throws {
        store.flush()
        try? FileManager.default.removeItem(at: dir)
        StandIn.reset()
    }

    private func settle() async {
        let end = Date().addingTimeInterval(8)
        while session.isBusy && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    private func ask(_ text: String, answer: String, _ p: Provider = .openai) async {
        StandIn.queue(events: Answer.events(answer, p))
        session.send(text: text, images: [], provider: p)
        await settle()
    }

    private let empty: [Any] = [["type": "response.completed", "response": ["status": "completed", "output": []]]]

    func testBackgroundFailureKeepsTheEditForWhenTheChatIsShownAgain() async {
        await ask("Saturday opening hours?", answer: "Saved original answer")
        let id = session.conversation.id
        let turn = session.conversation.turns[0].id
        StandIn.queue(events: empty)
        session.send(text: "Sunday opening hours?", images: [], provider: .openai, replacingLast: true)
        session.newConversation()
        await settle()
        let disk = Store(root: dir).conversation(id)
        XCTAssertEqual(disk?.returnedEdit?.text, "Sunday opening hours?", "kept on disk with its conversation")
        XCTAssertEqual(disk?.returnedEdit?.editingTurn, turn)
        XCTAssertTrue(session.open(id))
        XCTAssertEqual(session.returnedEdit?.text, "Sunday opening hours?")
        let taken = session.takeReturnedEdit()
        XCTAssertEqual(taken?.editingTurn, turn)
        store.flush()
        XCTAssertNil(Store(root: dir).conversation(id)?.returnedEdit, "handed over once")
    }

    func testVisibleFailureHandsTheEditBack() async {
        await ask("Old question", answer: "Saved original answer")
        StandIn.queue(events: empty)
        session.send(text: "Edited question", images: [], provider: .openai, replacingLast: true)
        await settle()
        XCTAssertEqual(ui.returned.map(\.text), ["Edited question"])
        XCTAssertEqual(session.returnedEdit?.text, "Edited question", "kept until the window takes it")
        XCTAssertEqual(ui.finished.last?.restored, true)
        XCTAssertTrue(ui.finished.last?.turn.error?.contains("Couldn't answer again") ?? false)
    }

    func testQuitDuringAnEditKeepsTheEdit() async {
        await ask("Old question", answer: "Saved original answer")
        let id = session.conversation.id
        session.send(text: "Edited question", images: [], provider: .openai, replacingLast: true)
        session.flushForQuit()
        let disk = Store(root: dir).conversation(id)
        XCTAssertEqual(disk?.title, "Old question")
        XCTAssertEqual(disk?.returnedEdit?.text, "Edited question")
    }

    func testSuccessfulEditRenamesAndKeepsNothingAside() async {
        await ask("Old question", answer: "Saved original answer")
        StandIn.queue(events: Answer.events("New answer", .openai))
        session.send(text: "New question", images: [], provider: .openai, replacingLast: true)
        await settle()
        XCTAssertEqual(session.conversation.title, "New question")
        XCTAssertEqual(session.conversation.turns.map(\.answer), ["New answer"])
        XCTAssertNil(session.returnedEdit)
    }

    /// Another conversation opened with an edit in the box: the edit stays with its own conversation (on disk too) and
    /// comes back with it.
    func testAnEditPutAsideWhenAnotherChatIsOpened() async {
        await ask("A's question", answer: "A's answer")
        let a = session.conversation.id, turn = session.conversation.turns[0].id
        session.newConversation()
        await ask("B's question", answer: "B's answer")
        let b = session.conversation.id
        XCTAssertTrue(session.open(a))
        session.keepEdit(Draft(text: "only for A", images: [], editingTurn: turn, conversation: nil))
        XCTAssertTrue(session.open(b))
        XCTAssertNil(session.returnedEdit)
        store.flush()
        XCTAssertEqual(Store(root: dir).conversation(a)?.returnedEdit?.conversation, a)
        XCTAssertTrue(session.open(a))
        XCTAssertEqual(session.takeReturnedEdit()?.text, "only for A")
    }

    func testAnEditLeftInTheBoxGoesBackToItsOwnConversation() async {
        // A state file from before drafts named their conversation: the edit is found by its question.
        await ask("A's question", answer: "A's answer")
        let a = session.conversation.id, turn = session.conversation.turns[0].id
        session.newConversation()
        await ask("B's question", answer: "B's answer")
        store.flush()
        session.keepEdit(Draft(text: "only for A", images: [], editingTurn: turn, conversation: nil), elsewhere: true)
        store.flush()
        XCTAssertEqual(Store(root: dir).conversation(a)?.returnedEdit?.text, "only for A")
        XCTAssertNil(session.conversation.returnedEdit, "never into B")
    }

    /// Claude pausing with something in hand still goes on and finishes.
    func testPausesWithProgressStillFinish() async {
        let pause: [Any] = [["type": "message_start", "message": ["model": "test-claude"]],
                            ["type": "content_block_start", "index": 0, "content_block": ["type": "server_tool_use", "id": "s1", "name": "web_search", "input": [:]]],
                            ["type": "content_block_stop", "index": 0],
                            ["type": "message_delta", "delta": ["stop_reason": "pause_turn"]],
                            ["type": "message_stop"]]
        StandIn.queue(events: pause)
        StandIn.queue(events: Answer.events("Found it", .claude))
        session.send(text: "Look it up", images: [], provider: .claude)
        await settle()
        XCTAssertEqual(StandIn.requests.count, 2)
        XCTAssertEqual(session.conversation.turns.last?.status, .completed)
        XCTAssertEqual(session.conversation.turns.last?.answer, "Found it")
    }

    /// Gemini's blank first try is asked again, and the second answer is shown without the first one's blanks.
    func testGeminiBlankThenAnswer() async {
        StandIn.queue(events: Answer.events(" \n  ", .gemini))
        StandIn.queue(events: Answer.events("Real answer", .gemini))
        session.send(text: "Question", images: [], provider: .gemini)
        await settle()
        let t = session.conversation.turns.last!
        XCTAssertEqual(t.status, .completed)
        XCTAssertEqual(t.answer, "Real answer")
        XCTAssertEqual(ui.shown[t.id], "Real answer")
    }
}

// MARK: - A1 more: what failed to save stays reachable and is written again

final class StoreRecoveryTests: XCTestCase {
    private var dir: URL!
    private var store: Store!
    private let fm = FileManager.default

    override func setUp() {
        dir = fm.temporaryDirectory.appendingPathComponent("AskStoreRecovery-" + UUID().uuidString)
        store = Store(root: dir)
        store.discard = { (try? FileManager.default.removeItem(at: $0)) != nil }
    }
    override func tearDown() {
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.conversationsDir.path)
        store.flush()
        try? fm.removeItem(at: dir)
    }

    private func conversation(_ q: String, images: [ImageRef] = []) -> Conversation {
        var c = PromptBuilder.newConversation()
        var t = Turn(userText: q, images: images)
        t.answer = "answer"
        t.status = .completed
        c.title = q
        c.turns = [t]
        return c
    }
    private func file(_ id: UUID) -> URL { store.conversationsDir.appendingPathComponent(id.uuidString + ".json") }
    private func oldImage() -> ImageRef {
        // A real picture: "can be sent" means the file holds one (round 7, D6), not only that it is not empty.
        let ref = store.saveImage(Bench.png(), mime: "image/png", width: 24, height: 24)!
        try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(-180)], ofItemAtPath: store.imageURL(ref.id).path)
        return ref
    }
    private func drain() {
        store.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    func testAFailedSaveIsListedOpensAndIsWrittenOnceItCanBe() {
        let a = conversation("A")
        let blocker = file(a.id).appendingPathComponent("x")
        try? fm.createDirectory(at: blocker, withIntermediateDirectories: true)
        store.save(a)
        drain()
        XCTAssertTrue(store.failed.contains(a.id))
        XCTAssertNotNil(store.conversation(a.id), "still opens: the version kept in memory")
        XCTAssertTrue(store.index.contains { $0.id == a.id })
        try? fm.removeItem(at: file(a.id))
        store.save(conversation("B"))
        drain()
        XCTAssertFalse(store.failed.contains(a.id), "written with the next save")
        XCTAssertTrue(Store(root: dir).index.contains { $0.id == a.id })
    }

    func testCleanupKeepsImagesOfAnEditKeptAside() {
        let img = oldImage()
        var a = conversation("A")
        a.returnedEdit = Draft(text: "with picture", images: [img], editingTurn: a.turns[0].id, conversation: a.id)
        store.save(a)
        store.sweepImages(attached: [])
        drain()
        XCTAssertTrue(fm.fileExists(atPath: store.imageURL(img.id).path))
    }

    func testCleanupSkipsWhenAFileCannotBeRead() {
        let img = oldImage()
        store.save(conversation("A"))
        drain()
        try? Data("not json".utf8).write(to: file(UUID()))
        store.sweepImages(attached: [])
        drain()
        XCTAssertTrue(fm.fileExists(atPath: store.imageURL(img.id).path), "nobody can say it's unused")
    }

    func testANeverWrittenChatCanBeRemoved() {
        let a = conversation("A")
        try? fm.createDirectory(at: file(a.id).appendingPathComponent("x"), withIntermediateDirectories: true)
        store.save(a)
        drain()
        try? fm.removeItem(at: file(a.id))
        XCTAssertTrue(store.trash(a.id))
        XCTAssertFalse(store.index.contains { $0.id == a.id })
        XCTAssertFalse(store.failed.contains(a.id))
    }

    func testAnIndexThatDisagreesWithTheFilesIsMadeAgain() throws {
        let a = conversation("A"), b = conversation("B")
        store.save(a)
        store.flush()
        // B's file is there but the index never heard of it (written by a run that ended before the index).
        let data = try JSONEncoder.iso.encode(b)
        try data.write(to: file(b.id))
        let reread = Store(root: dir)
        XCTAssertEqual(Set(reread.index.map(\.title)), ["A", "B"])
    }
}

extension JSONEncoder {
    static var iso: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }
}

// MARK: - A4: About me never leaks through a heading of the user's own

@MainActor
final class AboutBoundaryTests: XCTestCase {
    private let template = "You are ChatGPT.\n\nAnswers render as Markdown."
    private var savedNotes = ""

    override func setUp() async throws { savedNotes = Settings.aboutMe; Settings.aboutMe = "" }
    override func tearDown() async throws { Settings.aboutMe = savedNotes }

    private func about(_ notes: String) -> String { PromptBuilder.aboutUser(notes: notes, region: "FR", timeZone: "Europe/Paris") }

    /// What e45b020 saved: the section cut at the last About heading (one of the user's own, here) and refilled empty.
    private func savedByE45(_ notes: String) -> String {
        let full = template + "\n\n" + about(notes)
        let r = full.range(of: "\n\n" + PromptBuilder.aboutHeading, options: .backwards)!
        return String(full[..<r.lowerBound]) + "\n\n" + about("")
    }

    func testNotesWithHeadingsOfTheirOwn() {
        let cases = ["FICTIONAL_PROFILE_A65\n\n# About the user\nFICTIONAL_END_E45",
                     "FICTIONAL_PROFILE_A65\n\n# About the user's preferences\nFICTIONAL_END_E45",
                     "FICTIONAL_PROFILE_A65\n\n## About the user\nFICTIONAL_END_E45",
                     "FICTIONAL_PROFILE_A65 FICTIONAL_END_E45",
                     "   \n\n  "]
        for notes in cases {
            for stored in [template + "\n\n" + about(notes), savedByE45(notes), PromptBuilder.basePrompt(template + "\n\n" + about(notes))] {
                XCTAssertEqual(PromptBuilder.basePrompt(stored), template, notes)
                let cleared = PromptBuilder.withAbout(stored, about: about(""))
                XCTAssertFalse(cleared.contains("FICTIONAL"), notes)
                XCTAssertFalse(cleared.contains("<user_notes>"), notes)
                let changed = PromptBuilder.withAbout(stored, about: about("New note"))
                XCTAssertEqual(changed.components(separatedBy: "<user_notes>").count, 2, "one set of notes")
                XCTAssertFalse(changed.contains("FICTIONAL"), notes)
            }
        }
        // Older still: no About section at all.
        XCTAssertEqual(PromptBuilder.basePrompt("Be brief."), "Be brief.")
    }

    /// A conversation file in an old format, read by a session started afresh: nothing of the old notes is sent, and
    /// the file loses them once it is saved again.
    func testOldFormatFilesReadAfresh() async throws {
        StandIn.install()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AskAboutTests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let notes = "FICTIONAL_PROFILE_A65\n\n# About the user\nFICTIONAL_END_E45"
        for stored in [template + "\n\n" + about(notes), savedByE45(notes)] {
            var c = PromptBuilder.newConversation()
            c.developerPrompt = stored
            var t = Turn(userText: "Old question")
            t.answer = "Old answer"
            t.status = .completed
            c.turns = [t]
            let writer = Store(root: dir)
            writer.save(c, sync: true)
            writer.state.currentConversation = c.id
            writer.flush()

            let store = Store(root: dir)
            let session = ChatSession(store: store, keys: { _ in "test-key-not-real" })
            XCTAssertFalse(session.conversation.developerPrompt.contains("FICTIONAL"), "not even in memory")
            StandIn.queue(events: Answer.events("New answer", .openai))
            session.send(text: "Follow-up", images: [], provider: .openai)
            let end = Date().addingTimeInterval(5)
            while session.isBusy && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
            let body = try JSONSerialization.data(withJSONObject: StandIn.requests.last ?? [:])
            XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("FICTIONAL"), "not sent")
            store.flush()
            let file = try String(contentsOf: store.conversationsDir.appendingPathComponent(c.id.uuidString + ".json"), encoding: .utf8)
            XCTAssertFalse(file.contains("FICTIONAL"), "not kept")
            StandIn.reset()
        }
    }
}

// MARK: - Smaller fixes

final class Round5SmallTests: XCTestCase {
    /// A3: what was typed into the key field for one service is gone when the field asks for another's key.
    @MainActor func testKeyFieldIsClearedForAnotherService() {
        let c = ComposerView()
        c.keyProvider = .claude
        c.mode = .key
        c.text = "FICTIONAL-KEY-17-CH"
        c.keyProvider = .gemini
        XCTAssertEqual(c.text, "")
        c.text = "FICTIONAL-KEY-17-CH"
        c.keyProvider = .gemini
        XCTAssertEqual(c.text, "FICTIONAL-KEY-17-CH", "the same service keeps it")
    }

    /// The Keychain item holds every key: one that can't be read is never written over.
    func testKeychainTextThatCannotBeReadIsNotTakenForNoKeys() {
        XCTAssertNil(Keychain.strictDecode(#"{"openai": 3"#))
        XCTAssertEqual(Keychain.strictDecode("sk-bare"), [.openai: "sk-bare"])
        XCTAssertEqual(Keychain.strictDecode(#"{"openai":"a","claude":"b"}"#), [.openai: "a", .claude: "b"])
    }

    /// B7: a shortcut the system won't register is not saved, and the field says why.
    @MainActor func testShortcutThatCannotBeRegisteredIsRefused() throws {
        let before = Settings.hotkey
        defer { Settings.hotkey = before }
        let r = HotkeyRecorder()
        r.register = { _ in false }
        // A shortcut this Mac has no known use for (the system's own shortcuts differ from Mac to Mac).
        let candidates = [(0x69, "F13"), (0x6B, "F14"), (0x71, "F15"), (0x6A, "F16"), (0x40, "F17"), (0x50, "F19"), (0x5A, "F20")]
            .map { Hotkey(keyCode: UInt16($0.0), modifiers: 0, doubleTap: false, key: $0.1) }
        guard let wanted = candidates.first(where: { $0 != before && !HotkeyConflicts.check($0).contains { $0.level == .error } }) else {
            throw XCTSkip("every candidate shortcut is taken on this Mac")
        }
        r.commit(wanted)
        XCTAssertEqual(Settings.hotkey, before)
        let notes = r.state()["notes"] as? [[String: Any]] ?? []
        XCTAssertTrue(notes.contains { $0["text"] as? String == HotkeyRecorder.takenMessage })
        XCTAssertEqual(r.state()["refused"] as? Bool, true)
        r.register = { _ in true }
        r.commit(wanted)
        XCTAssertEqual(Settings.hotkey, wanted)
    }

    /// B4: previews keep plain text that only looks like markup.
    func testPreviewKeepsWhatIsPlainText() {
        XCTAssertEqual(Store.preview("原价 $49.99，现价 $29。"), "原价 $49.99，现价 $29。")
        XCTAssertEqual(Store.preview("Set MY_PROJ_ID and v2_backup_path"), "Set MY_PROJ_ID and v2_backup_path")
        XCTAssertEqual(Store.preview("3 * 4 = 12"), "3 * 4 = 12")
        XCTAssertEqual(Store.preview("3 * 4 * 5 = 60"), "3 * 4 * 5 = 60")
        XCTAssertEqual(Store.preview("彩虹是阳光在雨滴中**折射、反射再折射**形成的，*斜体*也行。"), "彩虹是阳光在雨滴中折射、反射再折射形成的，斜体也行。")
        XCTAssertEqual(Store.preview("Use __init__ and ***very*** _quiet_ words"), "Use init and very quiet words")
        XCTAssertEqual(Store.preview("📕 跳转到 [官方手册](https://site.example.com/guide) 了解详情。"), "📕 跳转到 官方手册 了解详情。")
        // Round 7 (D7): a link in brackets is a source only when the answer cites its address. Until then every
        // link in half-width brackets was taken for one and left out.
        XCTAssertEqual(Store.preview("It rose ([example.com](https://example.com/a)). **Bold** and _em_."), "It rose (example.com). Bold and em.")
        XCTAssertEqual(Store.preview("It rose ([example.com](https://example.com/a)). **Bold** and _em_.", sources: ["https://example.com/a"]),
                       "It rose. Bold and em.")
        XCTAssertEqual(Store.preview(#"\(\mathbf{a}\cdot\mathbf{b}\)"#), "a·b")
        XCTAssertEqual(Store.preview(#"$\frac{1}{2}$ of $x$"#), "1/2 of x")
    }

    /// Instant is not sent reasoning settings changed earlier in the chat; switching back sends them again.
    func testInstantLeavesOutReasoningChanges() {
        var c = PromptBuilder.newConversation()
        var t1 = Turn(userText: "one")
        t1.preItems = [.object(["type": .string("configuration_update"), "reasoning": .object(["effort": .string("high")])])]
        t1.answer = "a"
        t1.status = .completed
        t1.output = [PromptBuilder.assistantMessage("a")]
        c.turns = [t1, Turn(userText: "two")]
        func updates(_ model: String) -> Int {
            c.model = model
            let input = PromptBuilder.requestBody(for: c, webSearch: false)["input"] as? [Any] ?? []
            return input.filter { ($0 as? [String: Any])?["type"] as? String == "configuration_update" }.count
        }
        XCTAssertEqual(updates("chat-latest"), 0)
        XCTAssertEqual(updates("gpt-6.2-sol"), 1)
    }

    /// B3: with twelve images, each one's remove button can be clicked once the pointer is on that image. The
    /// button sits on the image's top right corner and reaches a little past it.
    @MainActor func testEveryThumbnailCanBeRemoved() {
        let over = ThumbView.overhang
        let strip = ThumbStrip(frame: NSRect(x: 0, y: 0, width: 400 + over, height: 56 + over))
        let n = 12
        let step = (400 - 56) / CGFloat(n - 1)
        var thumbs: [ThumbView] = []
        for i in 0..<n {
            let t = ThumbView(ref: ImageRef(id: "none-\(i).png", mime: "image/png", width: 1, height: 1))
            t.frame = NSRect(x: CGFloat(i) * step, y: 0, width: 56, height: 56)
            strip.addSubview(t)
            t.layoutSubtreeIfNeeded()
            thumbs.append(t)
        }
        let side = 22
        let from = 56 + over - CGFloat(side)
        for (i, t) in thumbs.enumerated() {
            // The pointer comes from outside onto the part of the image that shows, then moves to its button.
            strip.point(at: NSPoint(x: 200, y: 80))
            strip.point(at: NSPoint(x: t.frame.minX + min(step, 56) / 2, y: 28))
            XCTAssertTrue(strip.hovered === t, "image \(i)")
            var clickable = 0
            for dx in 0..<side { for dy in 0..<side {
                let p = NSPoint(x: t.frame.minX + from + CGFloat(dx) + 0.5, y: from + CGFloat(dy) + 0.5)
                strip.point(at: p)
                if let hit = strip.hitTest(p), hit is NSButton, hit.superview === t { clickable += 1 }
            } }
            XCTAssertEqual(clickable, side * side, "image \(i): the whole button")
            // The very corner of the image, where its rounding leaves nothing of the image itself.
            let corner = NSPoint(x: t.frame.maxX - 0.5, y: 55.5)
            strip.point(at: corner)
            XCTAssertTrue(strip.hovered === t, "image \(i): still in front at its corner")
            XCTAssertTrue(strip.hitTest(corner) is NSButton, "image \(i): the corner is the button")
        }
        strip.point(at: NSPoint(x: 399, y: 70))
        XCTAssertNil(strip.hovered)
    }

    /// Without images the row of thumbnails is not there: left in place it lay over the text and took its clicks,
    /// so a click on the input could not give it the keyboard back.
    @MainActor func testClickOnTheTextReachesTheText() {
        let composer = ComposerView(frame: NSRect(x: 0, y: 0, width: 440, height: 56))
        composer.layoutSubtreeIfNeeded()
        // ComposerView is flipped: the one line of text is 18 down from the top.
        let onText = NSPoint(x: 60, y: 26)
        XCTAssertTrue(composer.hitTest(onText) === composer.textView)
        XCTAssertTrue(composer.hitTest(NSPoint(x: 60, y: 50)) === composer, "the margin is the bar itself")
        XCTAssertFalse(composer.mouseDownCanMoveWindow, "a press on the margin reaches mouseDown, which focuses the text")
        XCTAssertFalse(composer.textView.mouseDownCanMoveWindow)
    }
}
