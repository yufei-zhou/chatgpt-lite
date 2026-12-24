import XCTest
import AppKit
import WebKit
@testable import Ask

// MARK: - The window's own logic, driven as a user drives it

/// A whole copy of the app without its window on screen: the real input bar, session and storage in a folder of its
/// own, and the stand-in for the three services. Keys are pressed into the panel as events; nothing is shown,
/// nothing takes the keyboard, and no Keychain item or real chat is touched.
@MainActor
final class Bench {
    let dir: URL
    private(set) var store: Store
    private(set) var session: ChatSession
    private(set) var panel: PanelController
    static let key = "test-key-not-real"

    /// How often the app made its sound for something that can't be done (no sound is made in tests).
    static var beeps = 0
    /// What the app had a screen reader say, in order, and which of it at once (nothing is handed to one in tests).
    static var said: [String] = []
    static var saidAtOnce: [String] = []

    init() {
        Feedback.beep = { Bench.beeps += 1 }
        Feedback.announce = { text, _, now in
            Bench.said.append(text)
            if now { Bench.saidAtOnce.append(text) }
        }
        Keychain.standIn = [.openai: Bench.key, .claude: Bench.key, .gemini: Bench.key]
        AskSchemeHandler.testWebRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/web")
        StandIn.install()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("AskBench-" + UUID().uuidString)
        (store, session, panel) = Bench.launch(dir)
    }

    private static func launch(_ dir: URL) -> (Store, ChatSession, PanelController) {
        let store = Store(root: dir)
        store.discard = { (try? FileManager.default.removeItem(at: $0)) != nil }
        let session = ChatSession(store: store, keys: { _ in Bench.key })
        let panel = PanelController(session: session)
        // The window is never on screen, and a page that is not shown gets no animation frames, which is when this
        // one paints. Its frames run as ordinary tasks instead, so what it would draw can be read.
        let frames = "(() => { const q = [], ch = new MessageChannel(); ch.port1.onmessage = () => { const t = performance.now(); for (const f of q.splice(0)) f(t); }; window.requestAnimationFrame = (f) => { q.push(f); ch.port2.postMessage(0); return 0; }; })();"
        panel.transcript.webView.configuration.userContentController
            .addUserScript(WKUserScript(source: frames, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        panel.composer.focus()
        return (store, session, panel)
    }

    /// The app is quit and started again on the same folder.
    func restart() {
        quit()
        launch()
    }
    /// The app's own quit: everything is saved in the order the real one saves it.
    func quit() { panel.saveForQuit() }
    /// A new start on the folder as it is (after `quit()`, or without one: the app was killed).
    func launch() { (store, session, panel) = Bench.launch(dir) }

    func close() {
        let fm = FileManager.default
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        for name in (try? fm.subpathsOfDirectory(atPath: dir.path)) ?? [] { unlock(name) }
        store.flush()
        try? FileManager.default.removeItem(at: dir)
        StandIn.reset()
    }

    // What the user does

    func type(_ text: String) { panel.composer.text = text }

    func press(_ code: UInt16, _ mods: NSEvent.ModifierFlags = [], chars: String = "") {
        let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods,
                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.panel.windowNumber,
                                 context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
        panel.panel.sendEvent(e)
    }
    func pressReturn() { press(36, chars: "\r") }
    func pressUp() { press(126) }
    func pressEscape() { press(53) }
    func pressStop() { press(47, .command, chars: ".") }
    func pressRetry() { press(15, .command, chars: "r") }
    func pressNewChat() { press(45, .command, chars: "n") }

    @discardableResult
    func attach(_ data: Data? = nil) -> ImageRef {
        panel.composer.addImages(from: [data ?? Bench.png()])
        return panel.composer.images.last!
    }

    // What the user sees

    var box: String { panel.composer.text }
    var boxImages: [String] { panel.composer.images.map(\.id) }
    var editing: UUID? { (panel.debugState()["editingTurn"] as? String).flatMap(UUID.init) }
    var turns: [Turn] { session.conversation.turns }

    func settle(_ timeout: TimeInterval = 8, file: StaticString = #filePath, line: UInt = #line) async {
        let end = Date().addingTimeInterval(timeout)
        while session.isBusy && Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(session.isBusy, "the answer finished", file: file, line: line)
    }

    /// Waits until the stand-in has been sent `count` requests in all.
    func sent(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        let end = Date().addingTimeInterval(8)
        while StandIn.requests.count < count && Date() < end { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(StandIn.requests.count, count, "requests sent", file: file, line: line)
    }

    /// Asks a question the ordinary way and waits for its answer.
    func ask(_ text: String, answer: String, _ p: Provider = .openai, file: StaticString = #filePath, line: UInt = #line) async {
        StandIn.queue(events: Answer.events(answer, p))
        type(text)
        pressReturn()
        await settle(file: file, line: line)
    }

    /// What a new launch would find on disk, read by a store of its own.
    func cold() -> Store {
        store.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        store.flush()
        return Store(root: dir)
    }

    /// Asks the page (the real one, loaded in this process) once it has taken in everything sent to it so far.
    func page(_ js: String) async -> Any? {
        let end = Date().addingTimeInterval(10)
        while !panel.transcript.isReady && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
        return await withCheckedContinuation { done in panel.transcript.evaluate(js) { done.resume(returning: $0 as Any?) } }
    }

    /// What the window says could not be saved ("" when nothing).
    func saveNote() async -> String {
        await drain()
        return await page("document.getElementById('save-note') ? document.getElementById('save-note').textContent : ''") as? String ?? "?"
    }

    /// Lets queued writes finish and their results reach the window (which hears of them on the main thread's
    /// next turns, so this gives way to it).
    func drain() async {
        store.flush()
        try? await Task.sleep(nanoseconds: 60_000_000)
    }

    func lock(_ name: String) { try? FileManager.default.setAttributes([.immutable: true], ofItemAtPath: dir.appendingPathComponent(name).path) }
    func unlock(_ name: String) { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: dir.appendingPathComponent(name).path) }

    /// Waits for the page to have loaded. Until then what it is told is kept and, once it is there, it is given
    /// the conversation as saved, without the remarks that belong to a moment; a test that reads those waits first.
    func ready() async {
        let end = Date().addingTimeInterval(10)
        while !panel.transcript.isReady && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    /// What the page has drawn: for each question its answer's text and the note under it ("" when there is none).
    func drawn() async -> [(answer: String, note: String)] {
        try? await Task.sleep(nanoseconds: 80_000_000)
        let js = "JSON.stringify(Array.from(document.querySelectorAll('.turn')).map(e => [e.querySelector('.md').innerText, e.querySelector('.error').hidden ? '' : e.querySelector('.error').textContent]))"
        guard let s = await page(js) as? String, let rows = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [[String]] else { return [] }
        return rows.map { ($0[0], $0[1]) }
    }

    /// The questions the page marks as being edited.
    func markedOnPage() async -> [String] {
        let ids = await page("Array.from(document.querySelectorAll('.turn.editing')).map(e => e.dataset.id).join(',')") as? String ?? "?"
        return ids.isEmpty ? [] : ids.components(separatedBy: ",")
    }

    /// A real picture, different for every `seed`, that the app accepts as an attachment.
    nonisolated static func png(_ seed: UInt8 = 7, side: Int = 24) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: side * 4, bitsPerPixel: 32)!
        let px = rep.bitmapData!
        for i in 0..<(side * side) {
            px[i * 4] = UInt8(truncatingIfNeeded: i &* 31 &+ Int(seed))
            px[i * 4 + 1] = seed
            px[i * 4 + 2] = UInt8(truncatingIfNeeded: i &* 7)
            px[i * 4 + 3] = 255
        }
        return rep.representation(using: .png, properties: [:])!
    }
}

/// Every picture a request carries, as the bytes the service would receive, whichever service it is for.
func attachedImages(_ body: [String: Any]) -> [Data] {
    var out: [Data] = []
    func walk(_ v: Any) {
        if let d = v as? [String: Any] {
            if let url = d["image_url"] as? String, let comma = url.firstIndex(of: ",") {
                out.append(Data(base64Encoded: String(url[url.index(after: comma)...])) ?? Data())
            }
            if let src = d["source"] as? [String: Any], let b = src["data"] as? String { out.append(Data(base64Encoded: b) ?? Data()) }
            if let inline = d["inlineData"] as? [String: Any], let b = inline["data"] as? String { out.append(Data(base64Encoded: b) ?? Data()) }
            for (_, x) in d { walk(x) }
        } else if let a = v as? [Any] {
            for x in a { walk(x) }
        }
    }
    walk(body)
    return out
}

/// The questions a request carries, oldest first, whichever service it is for.
func questions(_ body: [String: Any]) -> [String] {
    var out: [String] = []
    for item in body["input"] as? [[String: Any]] ?? [] where item["role"] as? String == "user" {
        out.append((item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined())
    }
    for m in body["messages"] as? [[String: Any]] ?? [] where m["role"] as? String == "user" {
        out.append((m["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined())
    }
    for m in body["contents"] as? [[String: Any]] ?? [] where m["role"] as? String == "user" {
        out.append((m["parts"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.first ?? "")
    }
    return out
}

// MARK: - C1: an edit sent again while the first one is still waiting

@MainActor
final class EditAgainTests: XCTestCase {
    private var b: Bench!

    override func setUp() async throws { b = Bench() }
    override func tearDown() async throws { b.close() }

    /// One finished question and answer, then an edit of it that the service is still thinking about.
    private func firstEditWaiting(image: Bool = false, _ p: Provider = .openai) async -> (turn: UUID, picture: ImageRef?) {
        await b.ask("Where to go in winter?", answer: "Original answer", p)
        let turn = b.turns[0].id
        b.pressUp()
        XCTAssertEqual(b.box, "Where to go in winter?")
        XCTAssertEqual(b.editing, turn)
        var picture: ImageRef?
        if image { picture = b.attach() }
        b.type("First revision: skiing")
        StandIn.hold()
        b.pressReturn()
        await b.sent(2)
        XCTAssertTrue(b.session.isStreaming)
        XCTAssertEqual(b.box, "")
        return (turn, picture)
    }

    /// The second version is answered: the first is gone for good. The box is empty, nothing is being edited, and
    /// the next question is a second one.
    func testSecondEditAnsweredLeavesNothingOfTheFirst() async throws {
        for p in Provider.allCases {
            b.close()
            b = Bench()
            if p != .openai { b.panel.toggleProvider(); if p == .gemini { b.panel.toggleProvider() } }
            let (turn, _) = await firstEditWaiting(p)
            b.pressUp()
            XCTAssertEqual(b.box, "First revision: skiing", "\(p): ↑ edits the question as it stands")
            b.type("Second revision: the seaside")
            StandIn.queue(events: Answer.events("Answer about the seaside", p))
            b.pressReturn()
            await b.settle()

            XCTAssertEqual(b.box, "", "\(p): nothing comes back into the box")
            XCTAssertEqual(b.boxImages, [])
            XCTAssertNil(b.editing, "\(p): nothing is being edited")
            let marked = await b.markedOnPage()
            XCTAssertEqual(marked, [], "\(p): and the page marks nothing as being edited")
            XCTAssertEqual(b.turns.map(\.userText), ["Second revision: the seaside"])
            XCTAssertEqual(b.turns.map(\.answer), ["Answer about the seaside"])
            XCTAssertEqual(b.turns[0].id, turn)
            XCTAssertNil(b.session.conversation.returnedEdit)
            XCTAssertEqual(b.store.state.draft, Draft())

            // An ordinary follow-up is a second question; the first version is in no request.
            await b.ask("And in summer?", answer: "Summer answer", p)
            XCTAssertEqual(b.turns.map(\.userText), ["Second revision: the seaside", "And in summer?"], "\(p)")
            XCTAssertEqual(questions(StandIn.requests.last!), ["Second revision: the seaside", "And in summer?"], "\(p)")

            let disk = b.cold()
            let saved = disk.conversation(b.session.conversation.id)
            XCTAssertEqual(saved?.turns.map(\.userText), ["Second revision: the seaside", "And in summer?"], "\(p) on disk")
            XCTAssertNil(saved?.returnedEdit)
            XCTAssertEqual(disk.state.draft, Draft(), "\(p): no draft on disk")
            XCTAssertEqual(disk.index.first?.title, "Second revision: the seaside")
        }
    }

    /// The first version had a picture and the second none: the picture is in no later request, to any service.
    func testAPictureTakenOffStaysOff() async throws {
        let (_, picture) = await firstEditWaiting(image: true)
        let bytes = try XCTUnwrap(b.store.imageData(picture!))
        XCTAssertEqual(attachedImages(StandIn.requests[1]), [bytes], "the first version went out with its picture")

        b.pressUp()
        XCTAssertEqual(b.boxImages, [picture!.id])
        b.panel.composer.removeImage(picture!)
        b.type("Second revision, words only")
        StandIn.queue(events: Answer.events("Answer in words", .openai))
        b.pressReturn()
        await b.settle()
        XCTAssertEqual(attachedImages(StandIn.requests[2]), [], "the second version went out without it")
        XCTAssertEqual(b.boxImages, [], "and it is not back in the box")
        XCTAssertEqual(b.box, "")

        // A follow-up, typed straight away and sent to another service.
        b.type("And what about the food?")
        b.panel.toggleProvider()
        XCTAssertEqual(b.panel.provider, .claude)
        StandIn.queue(events: Answer.events("Claude on food", .claude))
        b.pressReturn()
        await b.settle()
        let last = StandIn.requests.last!
        XCTAssertEqual(attachedImages(last), [], "no picture in the request to Claude")
        XCTAssertEqual(questions(last), ["Second revision, words only", "And what about the food?"])
        XCTAssertEqual(b.turns.count, 2, "the follow-up is a question of its own")
        XCTAssertEqual(b.turns[0].images.map(\.id), [])
        XCTAssertEqual(b.cold().conversation(b.session.conversation.id)?.turns.count, 2)
    }

    /// The second version fails too: the question and answer from before either edit are back, and only the newest
    /// version returns to the box. Return sends that one again.
    func testSecondEditFailingReturnsOnlyTheNewest() async {
        let (turn, _) = await firstEditWaiting()
        b.pressUp()
        b.type("Second revision: the seaside")
        StandIn.queue(events: [["type": "response.completed", "response": ["status": "completed", "output": []]]])
        b.pressReturn()
        await b.settle()

        XCTAssertEqual(b.turns.map(\.userText), ["Where to go in winter?"], "the earlier question is back")
        XCTAssertEqual(b.turns.map(\.answer), ["Original answer"])
        XCTAssertEqual(b.session.conversation.title, "Where to go in winter?")
        XCTAssertEqual(b.box, "Second revision: the seaside", "the newest version, not the first")
        XCTAssertEqual(b.editing, turn)
        let marked = await b.markedOnPage()
        XCTAssertEqual(marked, [turn.uuidString], "the page and the box agree on what is being edited")
        let disk = b.cold()
        XCTAssertEqual(disk.conversation(b.session.conversation.id)?.turns.map(\.userText), ["Where to go in winter?"])
        XCTAssertEqual(disk.state.draft.text, "Second revision: the seaside")
        XCTAssertFalse(String(decoding: (try? Data(contentsOf: b.dir.appendingPathComponent("state.json"))) ?? Data(), as: UTF8.self).contains("First revision"))

        StandIn.queue(events: Answer.events("Answer about the seaside", .openai))
        b.pressReturn()
        await b.settle()
        XCTAssertEqual(b.turns.map(\.userText), ["Second revision: the seaside"])
        XCTAssertEqual(questions(StandIn.requests.last!), ["Second revision: the seaside"])
        XCTAssertEqual(b.box, "")
        XCTAssertNil(b.editing)
    }

    /// ⌘. while the second version waits: the earlier question and answer are back and the second version returns.
    func testStoppingTheSecondEditReturnsIt() async {
        let (turn, _) = await firstEditWaiting()
        b.pressUp()
        b.type("Second revision: the seaside")
        StandIn.hold()
        b.pressReturn()
        await b.sent(3)
        b.pressStop()
        await b.settle()
        XCTAssertEqual(b.turns.map(\.userText), ["Where to go in winter?"])
        XCTAssertEqual(b.turns.map(\.answer), ["Original answer"])
        XCTAssertEqual(b.box, "Second revision: the seaside")
        XCTAssertEqual(b.editing, turn)
        // ⌘R sends the version in the box, as Return would.
        StandIn.queue(events: Answer.events("Answer about the seaside", .openai))
        b.pressRetry()
        await b.settle()
        XCTAssertEqual(b.turns.map(\.userText), ["Second revision: the seaside"])
        XCTAssertEqual(b.turns.map(\.answer), ["Answer about the seaside"])
    }

    /// Quit while the second version waits, and start again: the earlier question and answer are on disk, the second
    /// version is back to send, and the first is nowhere.
    func testQuitWhileTheSecondEditWaits() async throws {
        let (turn, _) = await firstEditWaiting()
        b.pressUp()
        b.type("Second revision: the seaside")
        StandIn.hold()
        b.pressReturn()
        await b.sent(3)
        let id = b.session.conversation.id
        b.restart()

        XCTAssertEqual(b.session.conversation.id, id)
        XCTAssertEqual(b.turns.map(\.userText), ["Where to go in winter?"])
        XCTAssertEqual(b.turns.map(\.answer), ["Original answer"])
        XCTAssertEqual(b.box, "Second revision: the seaside")
        XCTAssertEqual(b.editing, turn)
        for name in ["state.json", "Conversations/\(id.uuidString).json"] {
            let text = try String(contentsOf: b.dir.appendingPathComponent(name), encoding: .utf8)
            XCTAssertFalse(text.contains("First revision"), "\(name) holds nothing of the first version")
        }
    }

    /// Another chat is started while the second version waits. Answered there, it is saved as the question; failed
    /// there, it waits with its conversation and comes back when that is shown again.
    func testSwitchingAwayWhileTheSecondEditWaits() async {
        for fails in [false, true] {
            b.close()
            b = Bench()
            let (turn, _) = await firstEditWaiting()
            b.pressUp()
            b.type("Second revision: the seaside")
            let reply: [Any] = fails ? [["type": "response.completed", "response": ["status": "completed", "output": []]]]
                                     : Answer.events("Answer about the seaside", .openai)
            StandIn.queue(events: reply, delay: 0.3)
            b.pressReturn()
            await b.sent(3)
            let id = b.session.conversation.id
            b.pressNewChat()
            XCTAssertEqual(b.box, "")
            XCTAssertNil(b.editing)
            await b.settle()
            XCTAssertEqual(b.box, "", "nothing arrives in the new chat's box")
            let saved = b.cold().conversation(id)
            if fails {
                XCTAssertEqual(saved?.turns.map(\.userText), ["Where to go in winter?"])
                XCTAssertEqual(saved?.returnedEdit?.text, "Second revision: the seaside")
                XCTAssertTrue(b.session.open(id))
                XCTAssertEqual(b.box, "Second revision: the seaside")
                XCTAssertEqual(b.editing, turn)
            } else {
                XCTAssertEqual(saved?.turns.map(\.userText), ["Second revision: the seaside"])
                XCTAssertNil(saved?.returnedEdit)
                XCTAssertTrue(b.session.open(id))
                XCTAssertEqual(b.box, "")
                XCTAssertNil(b.editing)
            }
        }
    }

    /// One edit that fails still gives back the earlier question, answer and title, and returns to the box; Return
    /// and ⌘R both send it again.
    func testASingleFailedEditStillComesBack() async {
        for retry in [false, true] {
            b.close()
            b = Bench()
            await b.ask("Where to go in winter?", answer: "Original answer")
            let turn = b.turns[0].id
            b.pressUp()
            b.type("Edited: skiing")
            StandIn.queue(events: [["type": "response.completed", "response": ["status": "completed", "output": []]]])
            b.pressReturn()
            await b.settle()
            XCTAssertEqual(b.turns.map(\.userText), ["Where to go in winter?"])
            XCTAssertEqual(b.session.conversation.title, "Where to go in winter?")
            XCTAssertEqual(b.box, "Edited: skiing")
            XCTAssertEqual(b.editing, turn)
            StandIn.queue(events: Answer.events("Skiing answer", .openai))
            if retry { b.pressRetry() } else { b.pressReturn() }
            await b.settle()
            XCTAssertEqual(b.turns.map(\.userText), ["Edited: skiing"], retry ? "⌘R" : "Return")
            XCTAssertEqual(b.session.conversation.title, "Edited: skiing")
        }
    }

    /// The first version had begun to answer when the second replaced it. If the second fails, what comes back is
    /// the whole question and answer from before either edit, not the first version's fragment.
    func testAHalfWrittenFirstEditIsNotWhatComesBack() async {
        await b.ask("Where to go in winter?", answer: "Original answer")
        b.pressUp()
        b.type("First revision: skiing")
        let item: [String: Any] = ["type": "message", "id": "m", "role": "assistant", "phase": "final_answer", "content": []]
        StandIn.queue(events: [["type": "response.output_item.added", "output_index": 0, "item": item],
                               ["type": "response.output_text.delta", "item_id": "m", "delta": "Half an answer about ski"]], open: true)
        b.pressReturn()
        let end = Date().addingTimeInterval(5)
        while b.turns[0].answer.isEmpty && Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(b.turns[0].answer, "Half an answer about ski")
        XCTAssertTrue(b.session.isStreaming)

        b.pressUp()
        b.type("Second revision: the seaside")
        StandIn.queue(events: [["type": "response.completed", "response": ["status": "completed", "output": []]]])
        b.pressReturn()
        await b.settle()
        XCTAssertEqual(b.turns.map(\.userText), ["Where to go in winter?"])
        XCTAssertEqual(b.turns.map(\.answer), ["Original answer"])
        XCTAssertEqual(b.turns[0].status, .completed)
        XCTAssertEqual(b.box, "Second revision: the seaside")
        let saved = b.cold().conversation(b.session.conversation.id)
        XCTAssertEqual(saved?.turns.map(\.answer), ["Original answer"], "on disk too")
    }

    /// A follow-up is being written while the second version waits. Answered: the follow-up stays as written and is
    /// then a second question. Failed: the follow-up still goes out as a second question, and the version that could
    /// not be answered is neither lost nor left where nothing shows it.
    func testAFollowUpWrittenWhileTheSecondEditWaits() async throws {
        for fails in [false, true] {
            b.close()
            b = Bench()
            let (_, _) = await firstEditWaiting()
            b.pressUp()
            let picture = b.attach(Bench.png(9))
            b.type("Second revision, with a map")
            let reply: [Any] = fails ? [["type": "response.completed", "response": ["status": "completed", "output": []]]]
                                     : Answer.events("Answer about the seaside", .openai)
            StandIn.queue(events: reply, delay: 0.25)
            b.pressReturn()
            await b.sent(3)
            b.type("And what does it cost?")
            await b.settle()
            XCTAssertEqual(b.box, "And what does it cost?", "what is being written is left alone")
            XCTAssertEqual(b.boxImages, [])
            XCTAssertNil(b.editing)
            let id = b.session.conversation.id

            StandIn.queue(events: Answer.events("It costs little", .openai))
            b.pressReturn()
            await b.settle()
            XCTAssertEqual(b.turns.count, 2, "the follow-up is a second question")
            XCTAssertEqual(b.turns[1].userText, "And what does it cost?")
            XCTAssertEqual(attachedImages(StandIn.requests.last!).count, fails ? 0 : 1)
            if fails {
                XCTAssertEqual(b.turns[0].userText, "Where to go in winter?")
                // The version that failed can no longer replace its question. It is back in the box as plain text,
                // with its picture, and its conversation no longer holds it.
                XCTAssertEqual(b.box, "Second revision, with a map")
                XCTAssertEqual(b.boxImages, [picture.id])
                XCTAssertNil(b.editing, "not an edit: sending it adds a question")
                XCTAssertNil(b.session.conversation.returnedEdit)
                let disk = b.cold()
                XCTAssertNil(disk.conversation(id)?.returnedEdit, "nothing left on disk that the window can't show")
                XCTAssertEqual(disk.state.draft.text, "Second revision, with a map")
                XCTAssertEqual(disk.state.draft.images.map(\.id), [picture.id])
                XCTAssertNil(disk.state.draft.editingTurn)

                // Deleting it is the way to drop it: its picture is then nobody's, and is cleaned up.
                let file = b.store.imageURL(picture.id)
                try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-180)], ofItemAtPath: file.path)
                b.panel.composer.removeImage(picture)
                b.type("")
                b.restart()     // unused pictures are cleaned up when the app starts (and whenever the window closes)
                _ = b.cold()
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "the dropped picture is gone")
                XCTAssertEqual(b.box, "")
            } else {
                XCTAssertEqual(b.turns[0].userText, "Second revision, with a map")
                XCTAssertEqual(b.box, "")
            }
        }
    }

    /// The first version fails while the second is still being written in the box: the writing is left alone, stays
    /// an edit of the question (which is back as it was), and replaces it when sent.
    func testTheFirstEditFailingUnderAnEditInProgress() async {
        await b.ask("Where to go in winter?", answer: "Original answer")
        let turn = b.turns[0].id
        b.pressUp()
        b.type("First revision: skiing")
        StandIn.queue(events: [["type": "response.completed", "response": ["status": "completed", "output": []]]], delay: 0.25)
        b.pressReturn()
        await b.sent(2)
        b.pressUp()
        b.type("Second revision, still being wri")
        await b.settle()
        XCTAssertEqual(b.turns.map(\.userText), ["Where to go in winter?"])
        XCTAssertEqual(b.box, "Second revision, still being wri")
        XCTAssertEqual(b.editing, turn)
        let marked = await b.markedOnPage()
        XCTAssertEqual(marked, [turn.uuidString], "the question drawn afresh is still marked as being edited")

        b.type("Second revision: the seaside")
        StandIn.queue(events: Answer.events("Answer about the seaside", .openai))
        b.pressReturn()
        await b.settle()
        XCTAssertEqual(b.turns.map(\.userText), ["Second revision: the seaside"])
        XCTAssertNil(b.session.conversation.returnedEdit, "the first version is not kept to come back later")
        XCTAssertEqual(b.box, "")
    }

    /// Quit in the middle of writing the second version, the first still unanswered: the writing is back as an edit
    /// of the question, which is on disk as it was before either edit.
    func testQuitInTheMiddleOfWritingTheSecondEdit() async {
        let (turn, _) = await firstEditWaiting()
        b.pressUp()
        b.type("Second revision, still being wri")
        b.restart()
        XCTAssertEqual(b.turns.map(\.userText), ["Where to go in winter?"])
        XCTAssertEqual(b.turns.map(\.answer), ["Original answer"])
        XCTAssertEqual(b.box, "Second revision, still being wri")
        XCTAssertEqual(b.editing, turn)
        StandIn.queue(events: Answer.events("Answer about the seaside", .openai))
        b.pressReturn()
        await b.settle()
        XCTAssertEqual(b.turns.map(\.userText), ["Second revision, still being wri"])
        XCTAssertNil(b.session.conversation.returnedEdit)
    }

    /// A question still being answered for the first time is edited: answered, the edit is the question; failed, the
    /// question as first asked is back and the edit returns.
    func testEditingAQuestionStillBeingAnswered() async {
        for fails in [false, true] {
            b.close()
            b = Bench()
            await b.ask("Where to go in winter?", answer: "Original answer")
            StandIn.hold()
            b.type("And in sumer?")
            b.pressReturn()
            await b.sent(2)
            b.pressUp()
            XCTAssertEqual(b.box, "And in sumer?")
            b.type("And in summer?")
            let reply: [Any] = fails ? [["type": "response.completed", "response": ["status": "completed", "output": []]]]
                                     : Answer.events("Summer answer", .openai)
            StandIn.queue(events: reply)
            b.pressReturn()
            await b.settle()
            XCTAssertEqual(b.turns.count, 2)
            XCTAssertEqual(b.turns[0].answer, "Original answer")
            if fails {
                XCTAssertEqual(b.turns[1].userText, "And in sumer?")
                XCTAssertEqual(b.box, "And in summer?")
                XCTAssertEqual(b.editing, b.turns[1].id)
            } else {
                XCTAssertEqual(b.turns[1].userText, "And in summer?")
                XCTAssertEqual(b.turns[1].answer, "Summer answer")
                XCTAssertEqual(b.box, "")
                XCTAssertEqual(questions(StandIn.requests.last!), ["Where to go in winter?", "And in summer?"])
            }
        }
    }
}

// MARK: - C1 in the session alone: an attempt that a newer edit replaced reports nothing

@MainActor
final class SupersededEditTests: XCTestCase {
    private var dir: URL!
    private var store: Store!
    private var session: ChatSession!
    private var ui: Recorder!

    override func setUp() async throws {
        StandIn.install()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("AskSuperseded-" + UUID().uuidString)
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
        while session.isBusy && Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(session.isBusy)
    }

    private func sent(_ n: Int) async {
        let end = Date().addingTimeInterval(8)
        while StandIn.requests.count < n && Date() < end { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    func testAReplacedAttemptHandsNothingBackAndIsCancelled() async {
        StandIn.queue(events: Answer.events("Original answer", .openai))
        session.send(text: "Original question", images: [], provider: .openai)
        await settle()
        StandIn.hold()
        session.send(text: "First edit", images: [], provider: .openai, replacingLast: true)
        await sent(2)
        ui.finished = []
        StandIn.queue(events: Answer.events("Second answer", .openai))
        session.send(text: "Second edit", images: [], provider: .openai, replacingLast: true)
        XCTAssertTrue(ui.returned.isEmpty, "nothing is handed back when a newer edit takes over")
        XCTAssertTrue(ui.finished.isEmpty, "and the window is not told the earlier answer is back")
        XCTAssertNil(session.conversation.returnedEdit)
        await settle()
        XCTAssertTrue(ui.returned.isEmpty)
        XCTAssertEqual(ui.finished.map(\.restored), [false])
        XCTAssertEqual(session.conversation.turns.map(\.userText), ["Second edit"])
        XCTAssertEqual(session.conversation.turns.map(\.answer), ["Second answer"])
        XCTAssertEqual(StandIn.cancelled, 1, "the first request was dropped")
        store.flush()
        XCTAssertEqual(Store(root: dir).conversation(session.conversation.id)?.turns.map(\.userText), ["Second edit"])
    }

    /// The title an edited first question was given goes back to the one from before both edits.
    func testTheTitleGoesBackToTheOneBeforeBothEdits() async {
        StandIn.queue(events: Answer.events("Original answer", .openai))
        session.send(text: "Original question", images: [], provider: .openai)
        await settle()
        StandIn.hold()
        session.send(text: "First edit", images: [], provider: .openai, replacingLast: true)
        await sent(2)
        XCTAssertEqual(session.conversation.title, "First edit")
        StandIn.queue(events: [["type": "response.completed", "response": ["status": "completed", "output": []]]])
        session.send(text: "Second edit", images: [], provider: .openai, replacingLast: true)
        XCTAssertEqual(session.conversation.title, "Second edit")
        await settle()
        XCTAssertEqual(session.conversation.title, "Original question")
        XCTAssertEqual(ui.returned.map(\.text), ["Second edit"])
        XCTAssertEqual(session.returnedEdit?.text, "Second edit")
        store.flush()
        let disk = Store(root: dir)
        XCTAssertEqual(disk.index.first?.title, "Original question")
        XCTAssertEqual(disk.conversation(session.conversation.id)?.returnedEdit?.text, "Second edit")
    }

    /// A kept edit whose question is no longer the last one is handed over once, as something stranded, and is then
    /// gone from the conversation and its file.
    func testAStrandedEditIsHandedOverOnce() async {
        StandIn.queue(events: Answer.events("Original answer", .openai))
        session.send(text: "Original question", images: [], provider: .openai)
        await settle()
        StandIn.queue(events: [["type": "response.completed", "response": ["status": "completed", "output": []]]])
        session.send(text: "An edit that fails", images: [], provider: .openai, replacingLast: true)
        await settle()
        XCTAssertEqual(session.returnedEdit?.text, "An edit that fails")
        XCTAssertNil(session.takeStrandedEdit(), "for the last question it is not stranded")
        StandIn.queue(events: Answer.events("Second answer", .openai))
        session.send(text: "A second question", images: [], provider: .openai)
        await settle()
        XCTAssertNil(session.returnedEdit, "no longer an edit of the last question")
        XCTAssertNil(session.takeReturnedEdit())
        XCTAssertEqual(session.conversation.returnedEdit?.text, "An edit that fails", "but not dropped unseen either")
        XCTAssertEqual(session.takeStrandedEdit()?.text, "An edit that fails")
        XCTAssertNil(session.takeStrandedEdit())
        store.flush()
        XCTAssertNil(Store(root: dir).conversation(session.conversation.id)?.returnedEdit)
    }
}

// MARK: - C2: the conversation file is written but the history list or the draft is not

/// Storage with one kind of write made to fail, checked by a store that reads the folder afresh.
final class PartialWriteTests: XCTestCase {
    private var dir: URL!
    private var store: Store!
    private let fm = FileManager.default

    override func setUp() {
        dir = fm.temporaryDirectory.appendingPathComponent("AskPartial-" + UUID().uuidString)
        store = Store(root: dir)
        store.discard = { (try? FileManager.default.removeItem(at: $0)) != nil }
    }

    override func tearDown() {
        unlock()
        store.flush()
        try? fm.removeItem(at: dir)
    }

    /// Only the top folder refuses writes: conversation files can still be written, the list and the draft can't.
    private func lockTop() { try? fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path) }
    private func lockBodies() { try? fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: store.conversationsDir.path) }
    private func unlock() {
        for name in ["index.json", "state.json"] { unblock(name) }
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.appendingPathComponent("Conversations").path)
    }
    /// Only the file `name` can't be replaced (it is locked, as with Finder's Locked box); it stays as it was.
    private func block(_ name: String) {
        XCTAssertNoThrow(try fm.setAttributes([.immutable: true], ofItemAtPath: dir.appendingPathComponent(name).path))
    }
    private func unblock(_ name: String) { try? fm.setAttributes([.immutable: false], ofItemAtPath: dir.appendingPathComponent(name).path) }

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

    private func drain() {
        store.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    private func titles(_ s: Store, matching q: String) -> [String] {
        let done = expectation(description: "search")
        var out: [String] = []
        s.search(q) { out = $0.map(\.title); done.fulfill() }
        wait(for: [done], timeout: 5)
        return out
    }

    /// A question edited while the list can't be written: after a restart the list has the new title, as the
    /// conversation's own file does, and a search for the old one finds nothing.
    func testAListThatMissedARenameIsMadeAgainFromTheFiles() {
        var a = conversation("Where to go in winter?")
        store.save(a)
        store.save(conversation("Another chat"))
        drain()
        lockTop()
        a.title = "I'd rather go to the seaside"
        a.turns[0].userText = "I'd rather go to the seaside"
        a.turns[0].answer = "Then somewhere warm"
        a.updated = Date()
        store.save(a)
        drain()
        XCTAssertTrue(store.listFailed, "the store knows the list was not written")
        XCTAssertTrue(store.failed.isEmpty, "while the conversation itself was")
        unlock()

        let reread = Store(root: dir)
        XCTAssertEqual(reread.conversation(a.id)?.title, "I'd rather go to the seaside", "the file has the new question")
        XCTAssertEqual(reread.index.first { $0.id == a.id }?.title, "I'd rather go to the seaside", "and so has the list")
        XCTAssertEqual(titles(reread, matching: "winter"), [], "the old title is not found any more")
        XCTAssertEqual(titles(reread, matching: "seaside"), ["I'd rather go to the seaside"])
        XCTAssertEqual(reread.index.count, 2)
        // And the list file itself is put right by that launch, for the one after it.
        reread.flush()
        let again = try? JSONDecoder.iso.decode([ConversationSummary].self, from: Data(contentsOf: dir.appendingPathComponent("index.json")))
        XCTAssertEqual(again?.first { $0.id == a.id }?.title, "I'd rather go to the seaside")
    }

    /// The same with only the list's own file refusing to be replaced.
    func testOnlyTheListFailing() {
        var a = conversation("First title")
        store.save(a)
        drain()
        block("index.json")
        a.title = "Second title"
        a.updated = Date()
        store.save(a)
        drain()
        unblock("index.json")
        let reread = Store(root: dir)
        XCTAssertEqual(reread.index.map(\.title), ["Second title"])
    }

    /// The draft on disk still names a picture that the draft in memory dropped, and the new draft could not be
    /// written: the picture stays until a draft that no longer needs it is on disk.
    func testPicturesOfTheDraftStillOnDiskAreKept() {
        let img = oldImage()
        store.state.draft = Draft(text: "with a picture", images: [img])
        store.saveState()
        drain()
        lockTop()
        store.state.draft = Draft(text: "words only")
        store.saveState()
        store.sweepImages(attached: [])
        drain()
        XCTAssertTrue(fm.fileExists(atPath: store.imageURL(img.id).path), "the draft on disk still needs it")
        unlock()
        let reread = Store(root: dir)
        XCTAssertEqual(reread.state.draft.images.map(\.id), [img.id], "what a restart would restore")
        XCTAssertNotNil(reread.imageData(img), "and its picture is there")

        // Control: once the new draft is written, the picture is nobody's and goes.
        store.saveState()
        store.sweepImages(attached: [])
        drain()
        XCTAssertFalse(fm.fileExists(atPath: store.imageURL(img.id).path))
        XCTAssertEqual(Store(root: dir).state.draft.text, "words only")
    }

    /// Only the draft's file failing: the same protection.
    func testOnlyTheDraftFailing() {
        let img = oldImage()
        store.state.draft = Draft(text: "with a picture", images: [img])
        store.saveState()
        drain()
        block("state.json")
        store.state.draft = Draft(text: "words only")
        store.saveState()
        store.save(conversation("Meanwhile a chat is saved"))
        store.sweepImages(attached: [])
        drain()
        XCTAssertTrue(fm.fileExists(atPath: store.imageURL(img.id).path))
        XCTAssertTrue(Store(root: dir).index.contains { $0.title == "Meanwhile a chat is saved" }, "the list is written all the same")
        unblock("state.json")
        XCTAssertEqual(Store(root: dir).state.draft.images.map(\.id), [img.id], "what a restart would restore")
    }

    /// A write that failed a moment ago, and the folder writable again: the very next flush (as on quit) writes the
    /// newest version, without waiting for anything else to run first.
    func testTheFirstFlushAfterAFailedWriteWritesTheNewestVersion() {
        var a = conversation("Before")
        store.save(a)
        store.flush()
        lockBodies()
        a.title = "After"
        a.turns[0].userText = "After"
        store.save(a, sync: true)
        unlock()
        store.flush()
        let reread = Store(root: dir)
        XCTAssertEqual(reread.conversation(a.id)?.title, "After")
        XCTAssertEqual(reread.index.first?.title, "After")
    }
}

extension PartialWriteTests {
    private var root: URL { store.root }
    private func settle() {
        store.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    private func make(_ q: String) -> Conversation {
        var c = PromptBuilder.newConversation()
        var t = Turn(userText: q)
        t.answer = "answer to " + q
        t.status = .completed
        c.title = q
        c.turns = [t]
        return c
    }
    private func setLocked(_ url: URL, _ on: Bool) { try? FileManager.default.setAttributes([.immutable: on], ofItemAtPath: url.path) }

    /// Each of the three kinds of file failing on its own is known for what it is, told to the window, written
    /// again when asked, and forgotten once it is on disk.
    func testEachKindOfFailureIsKnownAndClearsOnceWritten() {
        var told = 0
        store.onSaveProblem = { told += 1 }
        var a = make("A")
        store.save(a)
        store.state.draft = Draft(text: "first draft")
        store.saveState()
        settle()
        XCTAssertTrue(store.problems.isEmpty)
        XCTAssertEqual(told, 0)

        // The conversation's own file.
        let file = store.conversationsDir.appendingPathComponent(a.id.uuidString + ".json")
        setLocked(file, true)
        a.title = "A, renamed"
        store.save(a)
        settle()
        XCTAssertEqual(store.problems, Store.Problems(chats: [a.id], list: false, draft: false))
        XCTAssertEqual(told, 1)
        XCTAssertEqual(Store(root: root).index.map(\.title), ["A"], "on disk it is as it was, and listed so")
        setLocked(file, false)
        store.retryFailed()
        settle()
        XCTAssertTrue(store.problems.isEmpty)
        XCTAssertEqual(told, 2)
        XCTAssertEqual(Store(root: root).index.map(\.title), ["A, renamed"])

        // The history list.
        setLocked(root.appendingPathComponent("index.json"), true)
        store.save(make("B"))
        settle()
        XCTAssertEqual(store.problems, Store.Problems(chats: [], list: true, draft: false))
        XCTAssertEqual(told, 3)
        XCTAssertEqual(store.index.map(\.title).sorted(), ["A, renamed", "B"], "the window lists both all the same")
        setLocked(root.appendingPathComponent("index.json"), false)
        store.retryFailed()
        settle()
        XCTAssertTrue(store.problems.isEmpty)
        XCTAssertEqual(told, 4)
        let list = try? JSONDecoder.iso.decode([ConversationSummary].self, from: Data(contentsOf: root.appendingPathComponent("index.json")))
        XCTAssertEqual(list?.map(\.title).sorted(), ["A, renamed", "B"], "index.json itself has caught up")

        // The draft and what is open.
        setLocked(root.appendingPathComponent("state.json"), true)
        store.state.draft = Draft(text: "second draft")
        store.saveState()
        settle()
        XCTAssertEqual(store.problems, Store.Problems(chats: [], list: false, draft: true))
        XCTAssertEqual(told, 5)
        XCTAssertEqual(Store(root: root).state.draft.text, "first draft")
        setLocked(root.appendingPathComponent("state.json"), false)
        store.retryFailed()
        settle()
        XCTAssertTrue(store.problems.isEmpty)
        XCTAssertEqual(told, 6)
        XCTAssertEqual(Store(root: root).state.draft.text, "second draft")
    }

    /// `flush` answers for what is on disk when it returns.
    func testFlushSaysWhetherEverythingIsOnDisk() {
        store.save(make("A"))
        XCTAssertTrue(store.flush())
        try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        store.state.draft = Draft(text: "typed while the folder refuses")
        store.save(make("B"))
        XCTAssertFalse(store.flush(), "the list and the draft are not on disk")
        XCTAssertTrue(store.failed.isEmpty, "B's own file is")
        XCTAssertTrue(store.listFailed)
        XCTAssertTrue(store.stateFailed)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        XCTAssertTrue(store.flush())
        XCTAssertTrue(store.problems.isEmpty)
        let reread = Store(root: root)
        XCTAssertEqual(reread.index.map(\.title).sorted(), ["A", "B"])
        XCTAssertEqual(reread.state.draft.text, "typed while the folder refuses")
    }

    /// A conversation file that is not the one the list was made from (put back from a backup, say) is listed as
    /// the file has it, whatever index.json says.
    func testAFileReplacedBehindTheListIsListedAsItIs() throws {
        var a = make("Title when listed")
        store.save(a)
        store.save(make("Another"))
        settle()
        a.title = "Title in the file"
        a.turns[0].answer = "Another answer altogether"
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        try e.encode(a).write(to: store.conversationsDir.appendingPathComponent(a.id.uuidString + ".json"))
        let reread = Store(root: root)
        XCTAssertEqual(reread.index.first { $0.id == a.id }?.title, "Title in the file")
        XCTAssertEqual(reread.index.first { $0.id == a.id }?.preview, "Another answer altogether")
        XCTAssertEqual(reread.index.count, 2)
    }

    /// A list written by an earlier version (its lines don't say which file they were made from) is made again.
    func testAListFromAnEarlierVersionIsMadeAgain() throws {
        let a = make("Kept title")
        store.save(a)
        settle()
        let old = "[{\"id\":\"\(a.id.uuidString)\",\"title\":\"Stale title\",\"updated\":\"2026-01-01T00:00:00Z\",\"turns\":1,\"images\":[],\"preview\":\"stale preview\"}]"
        try Data(old.utf8).write(to: root.appendingPathComponent("index.json"))
        let reread = Store(root: root)
        XCTAssertEqual(reread.index.map(\.title), ["Kept title"])
        XCTAssertEqual(reread.index.first?.preview, "answer to Kept title")
        reread.flush()
        let list = try JSONDecoder.iso.decode([ConversationSummary].self, from: Data(contentsOf: root.appendingPathComponent("index.json")))
        XCTAssertEqual(list.map(\.title), ["Kept title"])
        XCTAssertNotNil(list.first?.stamp)
        // Unchanged files are then believed again: nothing is rewritten by the next launch.
        let before = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("index.json").path)[.modificationDate] as? Date
        _ = Store(root: root)
        let after = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("index.json").path)[.modificationDate] as? Date
        XCTAssertEqual(before, after)
    }

    /// While the draft's file is there but can't be read, nobody knows which pictures a restart would want: nothing
    /// is cleaned up until a draft has been written.
    func testNothingIsCleanedUpWhileTheDraftFileIsUnreadable() throws {
        store.flush()
        let ref = store.saveImage(Data("png".utf8), mime: "image/png", width: 1, height: 1)!
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-180)], ofItemAtPath: store.imageURL(ref.id).path)
        try Data("{ not json".utf8).write(to: root.appendingPathComponent("state.json"))
        let second = Store(root: root)
        second.sweepImages(attached: [])
        second.conversation(UUID()).map { _ in }      // waits for the queue
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.imageURL(ref.id).path))
        second.saveState()
        second.sweepImages(attached: [])
        second.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.imageURL(ref.id).path))
    }

    /// Deleting a conversation leaves a picture that the draft on disk still names, though the draft in memory has
    /// let go of it and could not be written.
    func testDeletingAChatKeepsAPictureOfTheDraftOnDisk() throws {
        let ref = store.saveImage(Data("png".utf8), mime: "image/png", width: 1, height: 1)!
        var a = make("With the picture")
        a.turns[0].images = [ref]
        store.save(a)
        store.state.draft = Draft(text: "the same picture again", images: [ref])
        store.saveState()
        settle()
        setLocked(root.appendingPathComponent("state.json"), true)
        store.state.draft = Draft(text: "words only")
        store.saveState()
        XCTAssertTrue(store.trash(a.id))
        settle()
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.imageURL(ref.id).path))
        setLocked(root.appendingPathComponent("state.json"), false)
        XCTAssertEqual(Store(root: root).state.draft.images.map(\.id), [ref.id])
    }
}

extension JSONDecoder {
    static var iso: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}

/// C2 as the user meets it: an edit sent while the top folder can't be written, then a restart.
@MainActor
final class OutdatedDraftTests: XCTestCase {
    private var b: Bench!
    override func setUp() async throws { b = Bench() }
    override func tearDown() async throws { b.close() }

    func testAnOutdatedEditDraftIsNotAnEditAfterARestart() async throws {
        await b.ask("Where to go in winter?", answer: "Original answer")
        let turn = b.turns[0].id
        b.pressUp()
        b.type("Outdated edit: skiing this time")
        // The draft reaches the disk (as it does a moment after typing stops).
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(b.cold().state.draft.text, "Outdated edit: skiing this time")

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: b.dir.path)
        b.type("Sent: I'd rather go to the seaside")
        StandIn.queue(events: Answer.events("Seaside answer", .openai))
        b.pressReturn()
        await b.settle()
        XCTAssertEqual(b.turns.map(\.userText), ["Sent: I'd rather go to the seaside"])
        let note = await b.saveNote()
        XCTAssertEqual(note, "Couldn't save your draft to disk. It will be saved again with your next change.",
                       "the window says that something could not be saved")
        XCTAssertFalse(b.panel.saveForQuit(), "and quitting knows it")

        // Quit in the usual order while the folder still refuses, then the folder is writable again and the app starts.
        b.quit()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: b.dir.path)
        b.launch()

        XCTAssertEqual(b.turns.map(\.userText), ["Sent: I'd rather go to the seaside"])
        XCTAssertEqual(b.store.index.first?.title, "Sent: I'd rather go to the seaside", "the list was made again from the files")
        XCTAssertNil(b.editing, "the old draft is not an edit of the question that replaced it")
        let marked = await b.markedOnPage()
        XCTAssertEqual(marked, [])
        // What was written is not lost: it is in the box as a question being written, and Return asks it as one.
        XCTAssertEqual(b.box, "Outdated edit: skiing this time")
        let draft = b.cold().state.draft
        XCTAssertNil(draft.editingTurn, "and it is saved as that")
        StandIn.queue(events: Answer.events("Another answer", .openai))
        b.pressReturn()
        await b.settle()
        XCTAssertEqual(b.turns.map(\.userText), ["Sent: I'd rather go to the seaside", "Outdated edit: skiing this time"])
        XCTAssertEqual(b.turns.first?.id, turn)
        XCTAssertEqual(b.cold().conversation(b.session.conversation.id)?.turns.first?.userText, "Sent: I'd rather go to the seaside")
        let later = await b.saveNote()
        XCTAssertEqual(later, "", "nothing is said once everything is on disk")
    }

    /// The same question, never edited since: the draft is restored as the edit it is (also one saved by an earlier
    /// version of the app, which did not say which version of the question it edits).
    func testAnEditDraftOfTheQuestionAsItIsComesBackAsAnEdit() async throws {
        await b.ask("Where to go in winter?", answer: "Original answer")
        let turn = b.turns[0].id
        b.pressUp()
        b.type("Still being edited")
        b.restart()
        XCTAssertEqual(b.editing, turn)
        XCTAssertEqual(b.box, "Still being edited")

        // As an earlier version wrote it.
        b.quit()
        let url = b.dir.appendingPathComponent("state.json")
        var state = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        var draft = state["draft"] as! [String: Any]
        XCTAssertNil(draft["editingRevision"], "a question never edited has no version to name")
        draft["editingRevision"] = nil
        state["draft"] = draft
        try JSONSerialization.data(withJSONObject: state).write(to: url)
        b.launch()
        XCTAssertEqual(b.editing, turn)
        StandIn.queue(events: Answer.events("New answer", .openai))
        b.pressReturn()
        await b.settle()
        XCTAssertEqual(b.turns.map(\.userText), ["Still being edited"])
        XCTAssertEqual(b.turns[0].revision, 1, "the question has now been replaced once")
        XCTAssertEqual(b.cold().conversation(b.session.conversation.id)?.turns[0].revision, 1)

        // Edited again, and that edit is in turn a draft across a restart: still an edit, of version 1.
        b.pressUp()
        b.type("Edited a second time")
        b.restart()
        XCTAssertEqual(b.editing, turn)
        XCTAssertEqual(b.cold().state.draft.editingRevision, 1)
    }

    /// An edit being written while the question's earlier edit is still being answered: when that answer arrives the
    /// writing goes on being an edit of the question, across a restart too.
    func testAnEditWrittenWhileTheQuestionIsAnsweredAgainStaysAnEdit() async throws {
        await b.ask("Where to go in winter?", answer: "Original answer")
        let turn = b.turns[0].id
        b.pressUp()
        b.type("First revision: skiing")
        StandIn.queue(events: Answer.events("Answer about skiing", .openai), delay: 1.0)
        b.pressReturn()
        await b.sent(2)
        b.pressUp()
        b.type("Second revision, still being wri")
        try await Task.sleep(nanoseconds: 550_000_000)       // the draft is saved while the first is still waiting
        XCTAssertEqual(b.store.state.draft.editingRevision ?? 0, 0)
        await b.settle()
        XCTAssertEqual(b.turns.map(\.userText), ["First revision: skiing"])
        XCTAssertEqual(b.turns[0].revision, 1)
        XCTAssertEqual(b.editing, turn)
        XCTAssertEqual(b.cold().state.draft.editingRevision, 1, "the draft on disk follows the question")
        b.restart()
        XCTAssertEqual(b.editing, turn)
        XCTAssertEqual(b.box, "Second revision, still being wri")
        let marked = await b.markedOnPage()
        XCTAssertEqual(marked, [turn.uuidString])
    }

    /// The app is killed (no quit) in the middle of writing a second edit while the first still waits. The file has
    /// the question from before both, and the writing is an edit of that.
    func testKilledInTheMiddleOfWritingASecondEdit() async throws {
        await b.ask("Where to go in winter?", answer: "Original answer")
        let turn = b.turns[0].id
        b.pressUp()
        b.type("First revision: skiing")
        StandIn.hold()
        b.pressReturn()
        await b.sent(2)
        b.pressUp()
        b.type("Second revision, still being wri")
        try await Task.sleep(nanoseconds: 600_000_000)
        b.launch()
        XCTAssertEqual(b.turns.map(\.userText), ["Where to go in winter?"])
        XCTAssertEqual(b.turns.map(\.answer), ["Original answer"])
        XCTAssertEqual(b.editing, turn)
        XCTAssertEqual(b.box, "Second revision, still being wri")
    }

    /// A second edit is being written when another chat is opened; it is kept with its conversation. Whether the
    /// first is then answered or fails there, coming back finds the second edit, as an edit.
    func testAnEditKeptAsideOutlivesTheAttemptBeforeIt() async throws {
        for fails in [false, true] {
            b.close()
            b = Bench()
            await b.ask("Where to go in winter?", answer: "Original answer")
            let turn = b.turns[0].id
            let id = b.session.conversation.id
            b.pressUp()
            b.type("First revision: skiing")
            let reply: [Any] = fails ? [["type": "response.completed", "response": ["status": "completed", "output": []]]]
                                     : Answer.events("Answer about skiing", .openai)
            StandIn.queue(events: reply, delay: 0.3)
            b.pressReturn()
            await b.sent(2)
            b.pressUp()
            b.type("Second revision, still being wri")
            b.pressNewChat()
            XCTAssertEqual(b.box, "")
            await b.settle()
            try await Task.sleep(nanoseconds: 100_000_000)
            let kept = b.cold().conversation(id)
            XCTAssertEqual(kept?.returnedEdit?.text, "Second revision, still being wri", "fails: \(fails)")
            XCTAssertEqual(kept?.turns.map(\.userText), [fails ? "Where to go in winter?" : "First revision: skiing"])
            XCTAssertEqual(kept?.returnedEdit?.editingRevision ?? 0, kept?.turns[0].revision ?? 0, "kept as an edit of the question as it is")
            XCTAssertTrue(b.session.open(id))
            XCTAssertEqual(b.editing, turn, "fails: \(fails)")
            XCTAssertEqual(b.box, "Second revision, still being wri")
        }
    }

    /// What the window says for each kind of file that can't be written, and that it stops saying it.
    func testWhatTheWindowSaysCouldNotBeSaved() async throws {
        await b.ask("First chat", answer: "Answer one")
        let first = b.session.conversation.id
        await b.drain()
        var note = await b.saveNote()
        XCTAssertEqual(note, "")

        // This chat's own file.
        b.lock("Conversations/\(first.uuidString).json")
        await b.ask("A follow-up", answer: "Answer two")
        await b.drain()
        note = await b.saveNote()
        XCTAssertEqual(note, "Couldn't save this chat to disk. It will be saved again with your next change.")

        // Seen from another chat.
        b.pressNewChat()
        await b.ask("Second chat", answer: "Answer three")
        await b.drain()
        note = await b.saveNote()
        XCTAssertEqual(note, "Couldn't save another chat to disk. It will be saved again with your next change.")

        // Written again when the window is next opened, without anything else having to change.
        b.unlock("Conversations/\(first.uuidString).json")
        b.store.retryFailed()       // what `show()` does first
        await b.drain()
        note = await b.saveNote()
        XCTAssertEqual(note, "")
        XCTAssertEqual(b.cold().conversation(first)?.turns.count, 2)

        // The history list alone.
        b.lock("index.json")
        await b.ask("One more", answer: "Answer four")
        await b.drain()
        note = await b.saveNote()
        XCTAssertEqual(note, "Couldn't save the history list to disk. It will be saved again with your next change.")
        b.unlock("index.json")
        b.store.retryFailed()
        await b.drain()
        note = await b.saveNote()
        XCTAssertEqual(note, "")
    }
}

// MARK: - C3: the 14 edge cases, through the session, with what is saved read afresh and sent on

@MainActor
final class EdgeCaseTests: XCTestCase {
    private var dir: URL!
    private var store: Store!
    private var session: ChatSession!
    private var ui: Recorder!
    private var cases: [String: StreamCase] = [:]
    private let original = "Saved original answer"
    private let cited = "可查询[开放时间](https://library.example.com/hours)。"
    private let source = Citation(url: "https://library.example.com/hours", title: "市图书馆开放时间")

    override func setUp() async throws {
        StandIn.install()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("AskEdgeCases-" + UUID().uuidString)
        store = Store(root: dir)
        store.discard = { (try? FileManager.default.removeItem(at: $0)) != nil }
        session = ChatSession(store: store, keys: { _ in "test-key-not-real" })
        ui = Recorder()
        session.delegate = ui
        cases = try StreamCase.all("edge-cases")
        XCTAssertEqual(cases.count, 14)
    }

    override func tearDown() async throws {
        store.flush()
        try? FileManager.default.removeItem(at: dir)
        StandIn.reset()
    }

    private func settle() async {
        let end = Date().addingTimeInterval(8)
        while session.isBusy && Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(session.isBusy, "the answer finished")
    }

    /// What a new launch reads from the files.
    private func cold() -> Conversation? {
        store.flush()
        return Store(root: dir).conversation(session.conversation.id)
    }

    /// The case as the question it is meant for: a new one, or the last one answered again.
    private func run(_ id: String, as action: String? = nil) async -> Turn {
        let c = cases[id]!
        session.newConversation(keepCurrent: false)
        if (action ?? c.action) == "regenerate" {
            StandIn.queue(events: Answer.events(original, .openai))
            session.send(text: "Old question", images: [], provider: .openai)
            await settle()
            StandIn.queue(events: c.events)
            session.regenerate(provider: .openai)
        } else {
            StandIn.queue(events: c.events)
            session.send(text: "Test question", images: [], provider: .openai)
        }
        await settle()
        return session.conversation.turns.last!
    }

    /// The app is started again on the same folder and the conversation opened there.
    private func restart() {
        let id = session.conversation.id
        store.flush()
        store = Store(root: dir)
        store.discard = { (try? FileManager.default.removeItem(at: $0)) != nil }
        session = ChatSession(store: store, keys: { _ in "test-key-not-real" })
        ui = Recorder()
        session.delegate = ui
        XCTAssertTrue(session.open(id), "the conversation opens after a restart")
    }

    /// The answers the next request carries, asked after a restart: what goes out is built from the files. A progress
    /// note goes back as the note it is (ChatGPT's own items are returned to it as they came); it is never among
    /// the answers.
    private func replayed() async -> [String] {
        restart()
        StandIn.queue(events: Answer.events("Follow-up answer", .openai))
        session.send(text: "And then?", images: [], provider: .openai)
        await settle()
        var out: [String] = []
        for item in StandIn.requests.last?["input"] as? [[String: Any]] ?? [] where item["role"] as? String == "assistant" {
            guard item["phase"] as? String != "commentary" else { continue }
            out += (item["content"] as? [[String: Any]] ?? []).compactMap { ($0["text"] ?? $0["refusal"]) as? String }
        }
        return out
    }

    /// Memory, the window, the file and the next request all have the same answer, sources and search count.
    private func check(_ id: String, _ t: Turn, answer: String, cites: [Citation], searches: Int,
                       file: StaticString = #filePath, line: UInt = #line) async {
        XCTAssertEqual(t.status, .completed, id, file: file, line: line)
        XCTAssertNil(t.error, id, file: file, line: line)
        XCTAssertEqual(t.answer, answer, "\(id): answer", file: file, line: line)
        XCTAssertEqual(t.citations, cites, "\(id): sources", file: file, line: line)
        XCTAssertEqual(t.searches, searches, "\(id): searches", file: file, line: line)
        XCTAssertEqual(ui.shown[t.id], answer, "\(id): on screen", file: file, line: line)
        XCTAssertEqual(ui.cites[t.id], cites, "\(id): sources on screen", file: file, line: line)
        let disk = cold()?.turns.last
        XCTAssertEqual(disk?.answer, answer, "\(id): in the file", file: file, line: line)
        XCTAssertEqual(disk?.citations, cites, "\(id): sources in the file", file: file, line: line)
        XCTAssertEqual(disk?.searches, searches, "\(id): searches in the file", file: file, line: line)
        XCTAssertEqual(disk?.status, .completed, id, file: file, line: line)
        let next = await replayed()
        XCTAssertEqual(next, [answer], "\(id): what the follow-up carries", file: file, line: line)
    }

    /// All 27 prepared cases (the 13 of the fifth review and these 14), each run as it is meant to be: what is in
    /// memory when the answer ends is what the file has, and what a follow-up asked after a restart carries.
    func testEveryPreparedCaseReadsTheSameFromTheFileAndInTheNextRequest() async throws {
        let all = try StreamCase.all().merging(cases) { a, _ in a }
        XCTAssertEqual(all.count, 27)
        for (id, c) in all.sorted(by: { $0.key < $1.key }) {
            session.newConversation(keepCurrent: false)
            if c.action != "new" {
                StandIn.queue(events: Answer.events(original, c.provider))
                session.send(text: "Old question", images: [], provider: c.provider)
                await settle()
            }
            for _ in 0..<max(1, c.repeatUpTo) { StandIn.queue(events: c.events) }
            if c.provider == .gemini { StandIn.queue(events: c.events) }      // it asks once more after a blank answer
            if !c.then.isEmpty { StandIn.queue(events: c.then) }
            switch c.action {
            case "new": session.send(text: "Test question", images: [], provider: c.provider)
            case "regenerate": session.regenerate(provider: c.provider)
            default: session.send(text: "Test question", images: [], provider: c.provider, replacingLast: true)
            }
            let end = Date().addingTimeInterval(20)
            while session.isBusy && Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertFalse(session.isBusy, id)
            let t = session.conversation.turns.last!
            XCTAssertNotEqual(t.status, .streaming, id)
            XCTAssertEqual(ui.shown[t.id], t.answer, "\(id): on screen as in memory")
            guard let disk = cold()?.turns.last else { XCTFail("\(id): not saved"); continue }
            XCTAssertEqual(disk.userText, t.userText, id)
            XCTAssertEqual(disk.answer, t.answer, "\(id): answer in the file")
            XCTAssertEqual(disk.status, t.status, "\(id): status in the file")
            XCTAssertEqual(disk.citations, t.citations, "\(id): sources in the file")
            XCTAssertEqual(disk.searches, t.searches, "\(id): searches in the file")
            StandIn.reset()
            StandIn.install()
            let next = await replayed()
            XCTAssertEqual(next, ChatSession.blank(t.answer) ? [] : [t.answer], "\(id): what a follow-up after a restart carries")
            XCTAssertEqual(ui.shown[session.conversation.turns[0].id], t.answer, "\(id): shown after the restart")
            StandIn.reset()
            StandIn.install()
        }
    }

    /// The same sentence with the same source, however much of it arrived before the end: one source each time.
    func testASourceNamedOnlyAtTheEndIsKept() async {
        for id in ["full-delta-final-citation", "prefix-delta-final-citation", "full-delta-early-citation"] {
            let t = await run(id)
            await check(id, t, answer: cited, cites: [source], searches: 0)
        }
    }

    /// The answer and its source came only item by item; the finished response lists just the search.
    func testAnAnswerTheFinishedResponseDoesNotList() async {
        for id in ["delta-only-final-search", "done-only-final-search"] {
            let t = await run(id)
            await check(id, t, answer: cited, cites: [source], searches: 1)
        }
    }

    /// A search is counted whether it was seen finishing or only listed at the end.
    func testSearchesAreCountedEitherWay() async {
        for id in ["final-only-search-count", "full-search-count"] {
            let t = await run(id)
            await check(id, t, answer: "搜索后给出结论", cites: [], searches: 1)
        }
    }

    /// Only the "text done" event carried the answer.
    func testTextThatOnlyItsDoneEventCarried() async {
        let t = await run("done-text-no-item")
        await check("done-text-no-item", t, answer: "实际完成的内容", cites: [], searches: 0)
    }

    /// A source that belongs to a progress note, or to text the finished answer no longer has, is not kept.
    func testSourcesTheFinishedAnswerDoesNotHave() async {
        var t = await run("ann-progress")
        await check("ann-progress", t, answer: "答案没有引用", cites: [], searches: 0)
        t = await run("ann-changed")
        await check("ann-changed", t, answer: "另一份答案没有引用", cites: [], searches: 0)
    }

    /// Answering again brings only a progress note, only invisible characters, or only a dividing line: the earlier
    /// answer stays, on screen, in the file and in the next request.
    func testNothingToReadLeavesTheEarlierAnswer() async {
        for id in ["comment-with-missing-added", "comment-with-added", "spaces-between", "format-only"] {
            let t = await run(id)
            XCTAssertEqual(t.answer, original, id)
            XCTAssertEqual(t.status, .completed, id)
            XCTAssertEqual(ui.shown[t.id], original, "\(id): on screen")
            XCTAssertEqual(ui.finished.last?.restored, true, id)
            XCTAssertNotNil(ui.finished.last?.turn.error, "\(id): says why")
            XCTAssertEqual(cold()?.turns.last?.answer, original, "\(id): in the file")
            XCTAssertNil(cold()?.turns.last?.error, "\(id): the note is not saved")
            let next = await replayed()
            XCTAssertEqual(next, [original], "\(id): what the follow-up carries")
        }
    }

    /// The same four as the only answer to a new question: an empty answer, said so, and nothing of it sent on.
    func testNothingToReadIsNoAnswerToANewQuestion() async {
        for id in ["comment-with-missing-added", "comment-with-added", "spaces-between", "format-only"] {
            let t = await run(id, as: "new")
            XCTAssertEqual(t.status, .failed, id)
            XCTAssertEqual(t.error, "ChatGPT returned an empty answer. Press ⌘R to retry.", id)
            XCTAssertTrue(ChatSession.blank(ui.shown[t.id] ?? "?"), "\(id): nothing readable is left on screen")
            XCTAssertEqual(cold()?.turns.last?.status, .failed, id)
            let next = await replayed()
            XCTAssertEqual(next, [], "\(id): nothing of it goes into the next request")
            XCTAssertFalse(userTexts(StandIn.requests.last ?? [:]).contains("Test question"), "\(id): nor does the unanswered question")
        }
    }

    /// A progress note whose start was not announced shows while nobody knows what it is, and goes the moment it
    /// is known to be one; the answer that follows is all that stays.
    func testAProgressNoteShownByMistakeIsTakenBack() async {
        let note: [String: Any] = ["type": "message", "id": "progress", "role": "assistant", "phase": "commentary", "status": "completed",
                                   "content": [["type": "output_text", "text": "Looking that up", "annotations": []]]]
        let answer: [String: Any] = ["type": "message", "id": "final", "role": "assistant", "phase": "final_answer", "status": "completed",
                                     "content": [["type": "output_text", "text": "The answer itself", "annotations": []]]]
        session.newConversation(keepCurrent: false)
        StandIn.queue(events: [
            ["type": "response.output_text.delta", "item_id": "progress", "output_index": 0, "content_index": 0, "delta": "Looking that up"],
            ["type": "response.output_item.done", "output_index": 0, "item": note],
            ["type": "response.output_item.added", "output_index": 1, "item": ["type": "message", "id": "final", "role": "assistant", "phase": "final_answer", "content": []]],
            ["type": "response.output_text.delta", "item_id": "final", "output_index": 1, "content_index": 0, "delta": "The answer "],
            ["type": "response.output_text.delta", "item_id": "final", "output_index": 1, "content_index": 0, "delta": "itself"],
            ["type": "response.output_item.done", "output_index": 1, "item": answer],
            ["type": "response.completed", "response": ["status": "completed", "output": [note, answer]]],
        ])
        session.send(text: "Test question", images: [], provider: .openai)
        await settle()
        let t = session.conversation.turns.last!
        XCTAssertEqual(t.answer, "The answer itself")
        XCTAssertEqual(ui.shown[t.id], "The answer itself")
        let seen = ui.seen[t.id] ?? []
        XCTAssertFalse(seen.contains { $0.contains("Looking that up") && $0.contains("The answer") }, "the note never stands beside the answer: \(seen)")
        XCTAssertEqual(cold()?.turns.last?.answer, "The answer itself")
        let next = await replayed()
        XCTAssertEqual(next, ["The answer itself"])
    }

    /// Two answer messages, their text arriving in turn: shown as two paragraphs, as before.
    func testTwoAnswerMessagesStayTwoParagraphs() async {
        func item(_ id: String, _ text: String) -> [String: Any] {
            ["type": "message", "id": id, "role": "assistant", "phase": "final_answer", "status": "completed",
             "content": [["type": "output_text", "text": text, "annotations": []]]]
        }
        session.newConversation(keepCurrent: false)
        StandIn.queue(events: [
            ["type": "response.output_item.added", "output_index": 0, "item": ["type": "message", "id": "a", "role": "assistant", "phase": "final_answer", "content": []]],
            ["type": "response.output_text.delta", "item_id": "a", "delta": "First part."],
            ["type": "response.output_item.done", "output_index": 0, "item": item("a", "First part.")],
            ["type": "response.output_item.added", "output_index": 1, "item": ["type": "message", "id": "b", "role": "assistant", "phase": "final_answer", "content": []]],
            ["type": "response.output_text.delta", "item_id": "b", "delta": "Second "],
            ["type": "response.output_text.delta", "item_id": "b", "delta": "part."],
            ["type": "response.output_item.done", "output_index": 1, "item": item("b", "Second part.")],
            ["type": "response.completed", "response": ["status": "completed", "output": [item("a", "First part."), item("b", "Second part.")]]],
        ])
        session.send(text: "Test question", images: [], provider: .openai)
        await settle()
        let t = session.conversation.turns.last!
        XCTAssertEqual(t.answer, "First part.\n\nSecond part.")
        XCTAssertEqual(ui.shown[t.id], "First part.\n\nSecond part.")
        XCTAssertEqual(ui.seen[t.id], ["First part.", "First part.\n\nSecond ", "First part.\n\nSecond part."], "written out piece by piece, never rewritten")
    }

    /// What counts as nothing to read: blank space, characters that draw nothing, dividing lines. Joiners inside a
    /// word or an emoji are part of something that is read.
    func testWhatIsNothingToRead() {
        for s in ["", " \n\t ", "\u{200B}\u{200B}", "\u{FEFF}", " \u{200D}\u{2060} ", "---", "***", "___", " - - - ", "---\n\n***\n", "\u{200B}---"] {
            XCTAssertTrue(ChatSession.blank(s), "blank: \(s.unicodeScalars.map { String($0.value, radix: 16) })")
        }
        for s in ["OK", "-", "*", "--", "- item", "---\ntext", "👨‍👩‍👧", "می‌خواهم", "a\u{200B}b", "1", "…", "?", "`---`", "#️⃣", "——"] {
            XCTAssertFalse(ChatSession.blank(s), "not blank: \(s)")
        }
    }
}

// MARK: - C4: a picture that can't be read is never left out without a word

/// The parts of the last user message of a request, as short words: "image", or the text itself.
func lastUserParts(_ body: [String: Any]) -> [String] {
    func words(_ parts: [[String: Any]]) -> [String] {
        parts.map { p in
            if p["image_url"] != nil || p["source"] != nil || p["inlineData"] != nil { return "image" }
            return p["text"] as? String ?? "?"
        }
    }
    if let input = body["input"] as? [[String: Any]], let m = input.last(where: { $0["role"] as? String == "user" }) {
        return words(m["content"] as? [[String: Any]] ?? [])
    }
    if let messages = body["messages"] as? [[String: Any]], let m = messages.last(where: { $0["role"] as? String == "user" }) {
        return words(m["content"] as? [[String: Any]] ?? [])
    }
    if let contents = body["contents"] as? [[String: Any]], let m = contents.last(where: { $0["role"] as? String == "user" }) {
        return words(m["parts"] as? [[String: Any]] ?? [])
    }
    return []
}

/// The same for the first user message (an earlier question, in a follow-up's request).
func firstUserParts(_ body: [String: Any]) -> [String] {
    func words(_ parts: [[String: Any]]) -> [String] {
        parts.map { p in
            if p["image_url"] != nil || p["source"] != nil || p["inlineData"] != nil { return "image" }
            return p["text"] as? String ?? "?"
        }
    }
    if let input = body["input"] as? [[String: Any]], let m = input.first(where: { $0["role"] as? String == "user" }) {
        return words(m["content"] as? [[String: Any]] ?? [])
    }
    if let messages = body["messages"] as? [[String: Any]], let m = messages.first(where: { $0["role"] as? String == "user" }) {
        return words(m["content"] as? [[String: Any]] ?? [])
    }
    if let contents = body["contents"] as? [[String: Any]], let m = contents.first(where: { $0["role"] as? String == "user" }) {
        return words(m["parts"] as? [[String: Any]] ?? [])
    }
    return []
}

@MainActor
final class MissingImageTests: XCTestCase {
    private var b: Bench!
    override func setUp() async throws { b = Bench() }
    override func tearDown() async throws { b.close() }

    private func lose(_ ref: ImageRef) { try? FileManager.default.removeItem(at: b.store.imageURL(ref.id)) }

    /// Only a picture, and its file is gone: nothing is sent to any of the three, and the box keeps it to be taken
    /// off or attached again.
    func testAPictureAloneThatCannotBeRead() async {
        for p in Provider.allCases {
            b.close()
            b = Bench()
            while b.panel.provider != p { b.press(48) }      // Tab steps through the services
            let picture = b.attach()
            lose(picture)
            b.pressReturn()
            try? await Task.sleep(nanoseconds: 150_000_000)
            XCTAssertEqual(StandIn.requests.count, 0, "\(p): nothing is asked")
            XCTAssertEqual(b.turns.count, 0, "\(p): no question is added")
            XCTAssertEqual(b.boxImages, [picture.id], "\(p): the attachment is still there")
            XCTAssertEqual(b.panel.composer.missingImages, [picture.id], "\(p): and shown as one that can't be read")
            try? await Task.sleep(nanoseconds: 500_000_000)        // the draft is saved a moment after the last change
            XCTAssertEqual(b.cold().state.draft.images.map(\.id), [picture.id], "\(p): also in the saved draft")

            // Taken off, there is nothing to send; attached again, it goes.
            b.panel.composer.removeImage(picture)
            b.pressReturn()
            XCTAssertEqual(b.turns.count, 0)
            let again = b.attach()
            StandIn.queue(events: Answer.events("I see it", p))
            b.pressReturn()
            await b.settle()
            XCTAssertEqual(lastUserParts(StandIn.requests.last ?? [:]).first, "image", "\(p)")
            XCTAssertEqual(attachedImages(StandIn.requests.last ?? [:]).count, 1, "\(p)")
            XCTAssertEqual(b.turns.last?.images.map(\.id), [again.id])
        }
    }

    /// Words and a picture: the words are not sent on their own, and are not lost.
    func testWordsWithAPictureThatCannotBeRead() async {
        let picture = b.attach()
        b.type("What does this chart show?")
        lose(picture)
        b.pressReturn()
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(StandIn.requests.count, 0)
        XCTAssertEqual(b.box, "What does this chart show?")
        XCTAssertEqual(b.boxImages, [picture.id])
        b.panel.composer.removeImage(picture)
        StandIn.queue(events: Answer.events("There is no chart", .openai))
        b.pressReturn()
        await b.settle()
        XCTAssertEqual(lastUserParts(StandIn.requests.last ?? [:]), ["What does this chart show?"])
        XCTAssertEqual(b.box, "")
    }

    /// One of three can't be read: none goes until it is taken off; then exactly the other two go.
    func testOneOfSeveralPicturesMissing() async {
        let first = b.attach(Bench.png(1)), second = b.attach(Bench.png(2)), third = b.attach(Bench.png(3))
        let kept = [first, third].map { b.store.imageData($0)! }
        b.type("Compare these")
        lose(second)
        b.pressReturn()
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(StandIn.requests.count, 0)
        XCTAssertEqual(b.boxImages, [first.id, second.id, third.id])
        XCTAssertEqual(b.panel.composer.missingImages, [second.id])
        b.panel.composer.removeImage(second)
        StandIn.queue(events: Answer.events("Compared", .openai))
        b.pressReturn()
        await b.settle()
        XCTAssertEqual(lastUserParts(StandIn.requests.last ?? [:]), ["image", "image", "Compare these"])
        XCTAssertEqual(attachedImages(StandIn.requests.last ?? [:]), kept)
    }

    /// The picture of an earlier question is gone when a follow-up is asked: the follow-up goes out, the earlier
    /// question says in the picture's place that there was one, and the window says the answer was written without it.
    func testAnEarlierPictureMissing() async throws {
        for p in Provider.allCases {
            b.close()
            b = Bench()
            await b.ready()
            while b.panel.provider != p { b.press(48) }
            let picture = b.attach()
            b.type("What is in this picture?")
            StandIn.queue(events: Answer.events("A pattern of dots", p))
            b.pressReturn()
            await b.settle()
            XCTAssertEqual(firstUserParts(StandIn.requests.last ?? [:]), ["image", "What is in this picture?"], "\(p)")
            lose(picture)

            StandIn.queue(events: Answer.events("They are blue", p))
            b.type("And what colour are they?")
            b.pressReturn()
            await b.settle()
            let body = StandIn.requests.last ?? [:]
            XCTAssertEqual(firstUserParts(body), [PromptBuilder.missingImage, "What is in this picture?"], "\(p): the picture's place is not left empty")
            XCTAssertEqual(lastUserParts(body), ["And what colour are they?"], "\(p)")
            XCTAssertEqual(attachedImages(body).count, 0, "\(p)")
            XCTAssertEqual(b.turns.last?.answer, "They are blue", "\(p)")
            XCTAssertEqual(b.turns.last?.status, .completed, "\(p)")
            let drawn = await b.drawn()
            XCTAssertEqual(drawn.map(\.answer), ["A pattern of dots", "They are blue"], "\(p): drawn")
            XCTAssertEqual(drawn.map(\.note), ["", "An earlier image can't be read, so this answer was written without it."], "\(p): said under the new answer")
            XCTAssertNil(b.cold().conversation(b.session.conversation.id)?.turns.last?.error, "\(p): said once, not saved")
            let marked = await b.page("document.querySelectorAll('.images .missing').length") as? Int
            XCTAssertEqual(marked, 1, "\(p): and the picture is drawn as missing")
        }
    }

    /// ⌘R on a question whose picture is gone: nothing is asked and the earlier answer stays. ↑ brings the question
    /// back with the picture shown as unreadable; taken off, the edit goes.
    func testAnsweringAgainWithoutThePicture() async throws {
        await b.ready()
        let picture = b.attach()
        b.type("What is in this picture?")
        StandIn.queue(events: Answer.events("A pattern of dots", .openai))
        b.pressReturn()
        await b.settle()
        lose(picture)
        b.pressRetry()
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(StandIn.requests.count, 1, "nothing more is asked")
        XCTAssertEqual(b.turns.map(\.answer), ["A pattern of dots"])
        XCTAssertEqual(b.turns[0].status, .completed)
        let drawn = await b.drawn()
        XCTAssertEqual(drawn.map(\.answer), ["A pattern of dots"])
        XCTAssertEqual(drawn.map(\.note), ["Couldn't answer again: An attached image can't be read. Press ↑ to remove it and ask again."])
        XCTAssertEqual(b.cold().conversation(b.session.conversation.id)?.turns[0].answer, "A pattern of dots")

        b.pressUp()
        XCTAssertEqual(b.boxImages, [picture.id])
        XCTAssertEqual(b.panel.composer.missingImages, [picture.id])
        b.pressReturn()
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(StandIn.requests.count, 1)
        XCTAssertEqual(b.box, "What is in this picture?", "the edit is still in the box")
        b.panel.composer.removeImage(picture)
        b.type("What is usually in such pictures?")
        StandIn.queue(events: Answer.events("Dots, mostly", .openai))
        b.pressReturn()
        await b.settle()
        XCTAssertEqual(b.turns.map(\.userText), ["What is usually in such pictures?"])
        XCTAssertEqual(lastUserParts(StandIn.requests.last ?? [:]), ["What is usually in such pictures?"])
    }

    /// Asked straight through the session (no input box to hold it back): the question fails with the reason and no
    /// request is made, for each service.
    func testTheSessionItselfNeverSendsAQuestionWithoutItsPicture() async {
        for p in Provider.allCases {
            let ref = b.store.saveImage(Bench.png(), mime: "image/png", width: 24, height: 24)!
            lose(ref)
            b.session.newConversation(keepCurrent: false)
            let before = StandIn.requests.count
            b.session.send(text: "", images: [ref], provider: p)
            await b.settle()
            XCTAssertEqual(StandIn.requests.count, before, "\(p)")
            XCTAssertEqual(b.turns.last?.status, .failed, "\(p)")
            XCTAssertEqual(b.turns.last?.error, "An attached image can't be read. Press ↑ to remove it and ask again.", "\(p)")
        }
    }

    /// What each service is sent for a question whose picture is gone and that has no words: the marker, never an
    /// empty text or "(no text)".
    func testAMissingPictureIsNamedInEachServicesMessage() {
        let ref = ImageRef(id: "gone.png", mime: "image/png", width: 1, height: 1)
        let gpt = PromptBuilder.userMessage(text: "", images: [ref], store: b.store)
        XCTAssertEqual(gpt["content"]?.array?.map { $0["text"]?.string }, [PromptBuilder.missingImage])
        let claude = PromptBuilder.claudeUserMessage(text: "", images: [ref], store: b.store)
        XCTAssertEqual(claude["content"]?.array?.map { $0["text"]?.string }, [PromptBuilder.missingImage])
        let gemini = PromptBuilder.geminiUserContent(text: "", images: [ref], store: b.store)
        XCTAssertEqual(gemini["parts"]?.array?.map { $0["text"]?.string }, [PromptBuilder.missingImage])
        // An empty file is no picture either.
        let empty = b.store.saveImage(Data([1]), mime: "image/png", width: 1, height: 1)!
        try? Data().write(to: b.store.imageURL(empty.id))
        XCTAssertFalse(b.store.imageReadable(empty))
        XCTAssertEqual(PromptBuilder.userMessage(text: "words", images: [empty], store: b.store)["content"]?.array?.map { $0["text"]?.string },
                       [PromptBuilder.missingImage, "words"])
    }

    /// A draft whose picture is gone at the next launch comes back with the picture shown as unreadable, not
    /// quietly without it.
    func testADraftsMissingPictureIsShownAsMissing() async {
        let picture = b.attach()
        b.type("About this picture")
        b.quit()
        lose(picture)
        b.launch()
        XCTAssertEqual(b.box, "About this picture")
        XCTAssertEqual(b.boxImages, [picture.id])
        XCTAssertEqual(b.panel.composer.missingImages, [picture.id])
        b.pressReturn()
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(StandIn.requests.count, 0)
    }
}

// MARK: - C5: the line in the history says what the answer says

final class PreviewTests: XCTestCase {
    /// Code is shown as written: its asterisks, underscores, pipes and dollars are not marks.
    func testCodeKeepsItsCharacters() {
        XCTAssertEqual(Store.preview("答案是 `2*3*4 = 24`。示例条件是 `if a || b`。"), "答案是 2*3*4 = 24。示例条件是 if a || b。")
        XCTAssertEqual(Store.preview("输入 `if a || b`，都为假才跳过。"), "输入 if a || b，都为假才跳过。")
        XCTAssertEqual(Store.preview("Set `num=3*4*5` then `x | y` and `a|b`"), "Set num=3*4*5 then x | y and a|b")
        XCTAssertEqual(Store.preview("Use ``a ` b`` and `__init__` and `$HOME$PATH` and `[x](y)`"), "Use a ` b and __init__ and $HOME$PATH and [x](y)")
        XCTAssertEqual(Store.preview("`C:\\dir\\` and `x_y_z` and `**kwargs`"), "C:\\dir\\ and x_y_z and **kwargs")
        XCTAssertEqual(Store.preview("```swift\nlet a = b * c * d\nprint(a | 1)\n```\nDone"), "let a = b * c * d print(a | 1) Done")
        XCTAssertEqual(Store.preview("Run:\n\n~~~\nls | wc -l\n~~~\n\n**then** stop"), "Run: ls | wc -l then stop")
        XCTAssertEqual(Store.preview("```\nnever closed *here* | at all"), "never closed *here* | at all")
        XCTAssertEqual(Store.preview("A lone ` tick and *bold* after"), "A lone ` tick and bold after")
        XCTAssertEqual(Store.preview("Outside code 2*3*4 reads as the page shows it"), "Outside code 234 reads as the page shows it")
    }

    /// A pipe divides cells only in a table.
    func testPipesOutsideTablesStay() {
        XCTAssertEqual(Store.preview("x | y"), "x | y")
        XCTAssertEqual(Store.preview("if a || b"), "if a || b")
        XCTAssertEqual(Store.preview("a|b"), "a|b")
        XCTAssertEqual(Store.preview("if a > 0 && b < 0"), "if a > 0 && b < 0")
        XCTAssertEqual(Store.preview("cat file | grep x\n\nthen done"), "cat file | grep x then done")
        XCTAssertEqual(Store.preview("| a | b |\n|---|:---:|\n| 1 | 2 |"), "a b 1 2")
        XCTAssertEqual(Store.preview("Name | Qty\n--- | ---\nPen | 2\n\nTotal | none"), "Name Qty Pen 2 Total | none")
        XCTAssertEqual(Store.preview("| x \\| y | z |\n|---|---|\n| **1** | `a*b*c` |"), "x | y z 1 a*b*c")
        XCTAssertEqual(Store.preview("Not a table | at all\n---\nnext"), "Not a table | at all next")
        XCTAssertEqual(Store.preview("Three | cells | here\n--- | ---\nso no table"), "Three | cells | here --- | --- so no table")
    }

    func testALinksAddressMayHoldBrackets() {
        XCTAssertEqual(Store.preview("完整说明：[部署文档](https://site.example.com/Page_(abc))。"), "完整说明：部署文档。")
        XCTAssertEqual(Store.preview("这个是（[帮助](https://example.com)）。"), "这个是（帮助）。")
        // Round 7 (D7) changed what these two say. They used to expect "保留这段内容 继续。" and "See and end": every
        // link in half-width brackets was taken for a source and left out, and an ordinary link lost its words.
        // Now a link is a source when the answer cites its address; the brackets in the address still hold.
        XCTAssertEqual(Store.preview("保留这段内容 ([使用说明](https://site.example.com/guide)) 继续。"), "保留这段内容 (使用说明) 继续。")
        XCTAssertEqual(Store.preview("保留这段内容 ([使用说明](https://site.example.com/guide)) 继续。", sources: ["https://site.example.com/guide"]),
                       "保留这段内容 继续。")
        let wiki = "See ([wiki](https://en.example.org/wiki/Swift_(language))) and ![pic](https://x.example/a_(1).png) end"
        XCTAssertEqual(Store.preview(wiki), "See (wiki) and end")
        XCTAssertEqual(Store.preview(wiki, sources: ["https://en.example.org/wiki/Swift_(language)"]), "See and end")
        XCTAssertEqual(Store.preview("[a](https://x.example/p \"with (a) title\") b"), "a b")
        XCTAssertEqual(Store.preview("f(x) = [1](2) and (plain brackets) stay"), "f(x) = 1 and (plain brackets) stay")
    }

    /// A mark written with a backslash is the character itself.
    func testEscapedMarksAreCharacters() {
        XCTAssertEqual(Store.preview("\\*not bold\\* and \\_x\\_ and \\`tick\\` and \\$5 \\| \\# \\~"), "*not bold* and _x_ and `tick` and $5 | # ~")
        XCTAssertEqual(Store.preview("5 \\* 3 \\* 2 = 30"), "5 * 3 * 2 = 30")
    }

    /// Everything the earlier rounds settled still holds.
    func testWhatPassedBeforeStillPasses() {
        XCTAssertEqual(Store.preview("USD $5, $10 / $30"), "USD $5, $10 / $30")
        XCTAssertEqual(Store.preview("单程 $49.99，往返 $79。"), "单程 $49.99，往返 $79。")
        XCTAssertEqual(Store.preview("请设置 MY_PROJ_ID 并检查 v2_backup_path。"), "请设置 MY_PROJ_ID 并检查 v2_backup_path。")
        XCTAssertEqual(Store.preview("3 * 4 = 12 枚。"), "3 * 4 = 12 枚。")
        XCTAssertEqual(Store.preview("我的变量 MY_ID：$$1+2$$"), "我的变量 MY_ID：1+2")
        XCTAssertEqual(Store.preview(#"\(\mathbf{a}\cdot\mathbf{b}\) 等于零。"#), "a·b 等于零。")
        XCTAssertEqual(Store.preview("# Title\n\n- one\n- two\n\n1. three\n> quote\n\n---\n\nend"), "Title one two three quote end")
        XCTAssertEqual(Store.preview("彩虹是阳光在雨滴中**折射、反射再折射**形成的，*斜体*也行。"), "彩虹是阳光在雨滴中折射、反射再折射形成的，斜体也行。")
        XCTAssertEqual(Store.preview(String(repeating: "word ", count: 200)).count, 140)
    }

    /// A list kept by the version before this one is made again from the conversations: the corrected line shows
    /// without the conversation having to be saved again.
    func testLinesWrittenByTheEarlierVersionAreMadeAgain() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("preview-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Store(root: root)
        var c = PromptBuilder.newConversation()
        c.title = "三项连乘如何计算？"
        var t = Turn(userText: c.title, images: [])
        t.answer = "答案是 `2*3*4 = 24`。示例条件是 `if a || b`。"
        t.status = .completed
        c.turns = [t]
        store.save(c)
        store.flush()
        // The list as the earlier version left it: its format number, and the line it made then.
        let file = root.appendingPathComponent("index.json")
        var lines = try JSONDecoder.iso.decode([ConversationSummary].self, from: Data(contentsOf: file))
        XCTAssertEqual(lines.count, 1)
        let stamp = try XCTUnwrap(lines[0].stamp)
        // The number of this version's format comes first (3 when this test was written, 4 since round 7).
        let format = try XCTUnwrap(Int(stamp.prefix { $0 != "." }), "this version's lines say they are its own: \(stamp)")
        XCTAssertGreaterThanOrEqual(format, 3)
        lines[0].stamp = "2" + stamp.drop { $0 != "." }
        lines[0].preview = "答案是 234 = 24。示例条件是 if a b。"
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        try e.encode(lines).write(to: file)

        let next = Store(root: root)
        XCTAssertEqual(next.index.first?.preview, "答案是 2*3*4 = 24。示例条件是 if a || b。")
        next.flush()
        let kept = try JSONDecoder.iso.decode([ConversationSummary].self, from: Data(contentsOf: file))
        XCTAssertEqual(kept.first?.preview, "答案是 2*3*4 = 24。示例条件是 if a || b。")
        XCTAssertEqual(kept.first?.stamp, stamp)
    }
}

@MainActor
final class PreviewOnPageTests: XCTestCase {
    /// What the history shows for an answer is the start of what the page shows for it, read off the page itself.
    func testTheLineReadsLikeTheAnswerOnThePage() async {
        let b = Bench()
        defer { b.close() }
        await b.ready()
        let answers = [
            "答案是 `2*3*4 = 24`。示例条件是 `if a || b`。",
            "Set `num=3*4*5` then `x | y` and `a|b`.",
            "Outside code 2*3*4 = 24 and x | y and if a || b stay as the page has them.",
            "完整说明：[部署文档](https://site.example.com/Page_(abc))。",
            "这个是（[帮助](https://example.com)）。",
            "单程 $49.99，往返 $79。请设置 MY_PROJ_ID 并检查 v2_backup_path。",
            "3 * 4 = 12 枚，**加粗**和*斜体*，\\*不是斜体\\*。",
            "| 名称 | 数量 |\n|---|---:|\n| 笔 | 2 |\n| 本 | `a|b` |\n\n合计 | 没有表格",
            "# 标题\n\n- 第一\n- 第二\n\n1. 第三\n\n> 引用\n\n---\n\n结束",
            "Use ``a ` b`` and `__init__` and __init__ and `$HOME$PATH`.",
            "Run:\n\n```sh\nls | wc -l\necho \"$A*$B\"\n```\n\nthen stop.",
        ]
        var ids: [UUID] = []
        for a in answers {
            b.pressNewChat()
            await b.ask("Question \(ids.count + 1)", answer: a)
            // The answer's text as laid out, without the label and copy control over a code block.
            _ = await b.drawn()
            let text = await b.page("(() => { const heads = [...document.querySelectorAll('.code-head')]; heads.forEach(h => h.style.display = 'none'); const t = [...document.querySelectorAll('.turn .md')].pop().innerText; heads.forEach(h => h.style.display = ''); return t; })()") as? String
            let page = (text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            XCTAssertFalse(page.isEmpty, a)
            XCTAssertEqual(Store.preview(a), String(page.prefix(140)), "the answer was: \(a)")
            ids.append(b.session.conversation.id)
        }
        // And the list a new launch reads from disk has the same lines.
        let cold = b.cold()
        for (id, a) in zip(ids, answers) {
            XCTAssertEqual(cold.index.first { $0.id == id }?.preview, Store.preview(a))
        }
    }
}

// MARK: - C6: the list of sources scrolls on its own and stays clear of the strip along the top

@MainActor
final class SourcesListTests: XCTestCase {
    private var b: Bench!
    private var turn = ""
    override func setUp() async throws {
        b = Bench()
        await b.ready()
        // A long answer ending in one pill of twelve sources, in a window's worth of room (440 × 479).
        let sources = (1...12).map { "[site\($0)](https://site\($0).example/page?utm_source=openai)" }.joined(separator: " ")
        let long = (1...30).map { "Paragraph \($0) of the answer, long enough to fill a line or two of the window." }.joined(separator: "\n\n")
        await b.ask("What do the sources say?", answer: long + "\n\nThe end " + sources)
        turn = b.turns.last?.id.uuidString ?? ""
        _ = await b.drawn()
        let end = Date().addingTimeInterval(5)
        while Date() < end {
            let s = await state()
            if s.marked == -1, s.bottom > 1000, s.y == s.bottom { break }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        // The view's last own move has been heard of by then (the page takes any scrolling that ends at the bottom
        // as "follow again", and a made-up wheel moves nothing).
        try? await Task.sleep(nanoseconds: 300_000_000)
    }
    override func tearDown() async throws { b.close() }

    /// Where the view is, where the page says it is (-1: following the answer) and where the end is.
    private func state() async -> (y: Int, marked: Int, bottom: Int) {
        let s = await b.page("JSON.stringify([Math.round(window.scrollY), Ask.scrollY(), Math.round(document.documentElement.scrollHeight - window.innerHeight)])") as? String ?? "[]"
        let v = (try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [Int]) ?? []
        return v.count == 3 ? (v[0], v[1], v[2]) : (-9, -9, -9)
    }
    private func js(_ code: String) async -> Any? { await b.page("(() => { " + code + " })()") }
    /// The list's place in the window: top, bottom, and whether it has more than it shows.
    private func list() async -> (top: Double, bottom: Double, scrolls: Bool)? {
        guard let s = await js("const s = document.getElementById('sources'); if (!s) return ''; const r = s.getBoundingClientRect(); return JSON.stringify([r.top, r.bottom, s.scrollHeight > s.clientHeight + 1 ? 1 : 0]);") as? String,
              let v = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [Double], v.count == 3 else { return nil }
        return (v[0], v[1], v[2] == 1)
    }
    /// A wheel turned up over the element. Returns what the page says right after it (-1: still following).
    @discardableResult
    private func wheelUp(over selector: String) async -> Int {
        await js("document.querySelector('\(selector)').dispatchEvent(new WheelEvent('wheel', { deltaY: -30, bubbles: true, cancelable: true })); return Ask.scrollY();") as? Int ?? -9
    }
    /// More of the answer arrives; waits for the view to come to rest.
    private func more() async -> (y: Int, marked: Int, bottom: Int) {
        let extra = (1...12).map { "Later paragraph \($0), arriving after the sources were read." }.joined(separator: "\\n\\n")
        _ = await js("Ask.append('\(turn)', '\\n\\n\(extra)'); return 1;")
        var last = await state()
        let end = Date().addingTimeInterval(4)
        while Date() < end {
            try? await Task.sleep(nanoseconds: 120_000_000)
            let s = await state()
            if s == last, s.bottom > 0 { break }
            last = s
        }
        return last
    }

    func testTheSetUpIsTheReviewedOne() async {
        let s = await state()
        XCTAssertEqual(s.marked, -1, "following")
        XCTAssertEqual(s.y, s.bottom)
        let size = await js("return window.innerWidth + 'x' + window.innerHeight;") as? String
        XCTAssertEqual(size, "440x479")
        let urls = await js("return document.querySelector('a.cite').dataset.urls.split(' ').length;") as? Int
        XCTAssertEqual(urls, 12)
        let strip = await js("return window.AskStrip;") as? Int
        XCTAssertEqual(strip, Int(DragStrip.height), "the page has the strip's height from the app")
    }

    /// The reviewed page took any wheel-up anywhere as "let me read the conversation", so reading the sources left
    /// the view behind when more of the answer arrived.
    func testAWheelInsideTheSourcesKeepsFollowing() async {
        _ = await js("document.querySelector('a.cite').click(); return 1;")
        let open = await list()
        XCTAssertEqual(open?.scrolls, true, "twelve sources don't fit: the list scrolls inside")
        // In the middle of the list…
        _ = await js("document.getElementById('sources').scrollTop = 80; return 1;")
        let inside = await wheelUp(over: "#sources a:nth-child(5)")
        XCTAssertEqual(inside, -1, "the list moved, the conversation is still followed")
        // …and at its top, where the wheel has nothing more to move.
        _ = await js("document.getElementById('sources').scrollTop = 0; return 1;")
        let atTop = await wheelUp(over: "#sources a")
        XCTAssertEqual(atTop, -1)
        var s = await state()
        XCTAssertEqual(s.marked, -1)
        XCTAssertEqual(s.y, s.bottom, "the conversation did not move")
        let stillOpen = await list()
        XCTAssertNotNil(stillOpen, "and the list is still open")

        _ = await js("document.body.click(); return 1;")
        let closed = await list()
        XCTAssertNil(closed)
        let before = s.bottom
        s = await more()
        XCTAssertGreaterThan(s.bottom, before + 200)
        XCTAssertEqual(s.y, s.bottom, "the view went on to the new end")
        XCTAssertEqual(s.marked, -1)
    }

    /// Opening and closing the list without a wheel (what already worked).
    func testOpeningTheSourcesAloneKeepsFollowing() async {
        _ = await js("document.querySelector('a.cite').click(); return 1;")
        _ = await js("document.body.click(); return 1;")
        let s = await more()
        XCTAssertEqual(s.y, s.bottom)
        XCTAssertEqual(s.marked, -1)
    }

    /// A wheel-up over the conversation itself still means "let me read": following stops at once.
    func testAWheelOverTheTextStillStopsFollowing() async {
        let before = await state()
        let marked = await wheelUp(over: ".turn .md p")
        XCTAssertEqual(marked, before.y, "not following any more, at once")
        var s = await state()
        XCTAssertEqual(s.marked, s.y)
        let at = s.y
        s = await more()
        XCTAssertEqual(s.y, at, "more of the answer does not move the view")
        XCTAssertGreaterThan(s.bottom, at + 200)
    }

    /// The conversation really moved up while the pointer was over the list (the wheel went on past the list's
    /// end): that is the reader scrolling the conversation, and following stops.
    func testTheConversationMovingUpStopsFollowingWhereverThePointerIs() async {
        _ = await js("document.querySelector('a.cite').click(); return 1;")
        await wheelUp(over: "#sources a")
        _ = await js("window.scrollTo(0, window.scrollY - 60); return 1;")
        try? await Task.sleep(nanoseconds: 150_000_000)
        let s = await state()
        XCTAssertEqual(s.marked, s.y)
        XCTAssertEqual(s.y, s.bottom - 60)
    }

    /// The reviewed list, opening upward, began 12.9 px from the top: its first link lay partly under the 20-point
    /// strip where a press moves the window.
    func testTheListOpeningUpwardStaysBelowTheStrip() async throws {
        _ = await js("document.querySelector('a.cite').click(); return 1;")
        let found = await list()
        let open = try XCTUnwrap(found)
        let pill = await js("return document.querySelector('a.cite').getBoundingClientRect().top;") as? Double ?? 0
        XCTAssertLessThan(open.bottom, pill, "it opened above the pill")
        XCTAssertGreaterThanOrEqual(open.top, Double(DragStrip.height) + 4)
        // The first link, top to bottom, is the page's to click: nowhere on it does the strip take the press.
        let link = await js("const r = document.querySelector('#sources a').getBoundingClientRect(); return JSON.stringify([r.left + 20, r.top, r.bottom]);") as? String ?? "[]"
        let v = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(link.utf8)) as? [Double])
        let host = try XCTUnwrap(b.panel.dragStrip.superview)
        XCTAssertTrue(host === b.panel.transcript.superview)
        XCTAssertEqual(b.panel.transcript.frame.minY, b.panel.dragStrip.frame.minY, "the page and the strip start at the same edge")
        var y = v[1] + 0.5
        while y < v[2] {
            let hit = host.hitTest(host.convert(NSPoint(x: v[0], y: y), to: host.superview))
            XCTAssertFalse(hit is DragStrip, "at \(y) the strip would take the press")
            let under = await js("const e = document.elementFromPoint(\(v[0]), \(y)); return e && e.closest('#sources a') ? 1 : 0;") as? Int
            XCTAssertEqual(under, 1, "at \(y) the page has the link")
            y += 3
        }
    }

    /// A pill that has scrolled half under the strip: the list opens downward, below the strip as well.
    func testTheListOpeningDownwardStaysBelowTheStrip() async throws {
        // An answer with its sources in the first paragraph and a long way to scroll after them.
        b.pressNewChat()
        let sources = (1...12).map { "[site\($0)](https://site\($0).example/page?utm_source=openai)" }.joined(separator: " ")
        let long = (1...30).map { "Paragraph \($0) of the answer, long enough to fill a line or two of the window." }.joined(separator: "\n\n")
        await b.ask("And at the start?", answer: "At the start " + sources + "\n\n" + long)
        _ = await b.drawn()
        try? await Task.sleep(nanoseconds: 500_000_000)
        _ = await js("const r = document.querySelector('a.cite').getBoundingClientRect(); window.scrollTo(0, window.scrollY + r.bottom - 10); return 1;")
        try? await Task.sleep(nanoseconds: 150_000_000)
        let bottom = await js("return document.querySelector('a.cite').getBoundingClientRect().bottom;") as? Double ?? -1
        XCTAssertEqual(bottom, 10, accuracy: 1, "the pill is half under the strip")
        _ = await js("document.querySelector('a.cite').click(); return 1;")
        let found = await list()
        let open = try XCTUnwrap(found)
        XCTAssertGreaterThanOrEqual(open.top, Double(DragStrip.height) + 4)
        XCTAssertLessThanOrEqual(open.bottom, 479 - 8 + 0.5)
    }
}

// MARK: - C7: recording and resetting a shortcut are one path, tried with the system before anything is saved

/// Stands in for the system's shortcut registry and for the app's part in it. Nothing is registered anywhere.
@MainActor
final class StandInKeys {
    /// Keys another app holds.
    var taken: Set<String> = []
    /// Attempts, counted from 1, that the system refuses whatever the key.
    var failing: Set<Int> = []
    /// The shortcut that would open the window now.
    private(set) var active: Hotkey?
    /// Every attempt to register, by the key's name, in order.
    private(set) var attempts: [String] = []
    private(set) var suspended = 0

    /// What the app does for the recorder (AppDelegate.activate): a refusal leaves what was active as it was.
    func activate(_ h: Hotkey) -> Bool {
        attempts.append(h.display)
        if taken.contains(h.display) || failing.contains(attempts.count) { return false }
        active = h
        return true
    }
    /// What the app does when recording starts: the shortcut in use is let go, so its keys can be recorded.
    func suspend() {
        suspended += 1
        active = nil
    }
    func forget() { attempts = [] }
}

@MainActor
final class HotkeyCommitTests: XCTestCase {
    private var saved: Hotkey!
    private var keys: StandInKeys!
    private var r: HotkeyRecorder!
    private var changes = 0
    private let f19 = Hotkey(keyCode: 0x50, modifiers: 0, doubleTap: false, key: "F19")
    private let f20 = Hotkey(keyCode: 0x5A, modifiers: 0, doubleTap: false, key: "F20")
    private let f16 = Hotkey(keyCode: 0x6A, modifiers: 0, doubleTap: false, key: "F16")

    /// Shortcuts the conflict check has an error for (in the app: the system's own shortcuts, read from this Mac).
    private var flagged: Set<String> = []

    override func setUp() async throws {
        saved = Settings.hotkey
        keys = StandInKeys()
        r = HotkeyRecorder()
        r.refusalShown = 0.15
        r.conflicts = { [weak self] h in
            self?.flagged.contains(h.display) == true ? [HotkeyConflict(level: .error, message: "Flagged.")] : []
        }
        r.onChange = { [weak self] in self?.changes += 1 }
        wire()
        // F19 is the shortcut in use, and it works.
        Settings.hotkey = f19
        r.activeFailed = !keys.activate(f19)
        keys.forget()
        changes = 0
    }
    override func tearDown() async throws {
        r?.stop()
        Settings.hotkey = saved
    }

    private func wire() {
        r.register = { [keys] in keys!.activate($0) }
        r.suspend = { [keys] in keys!.suspend() }
    }

    private var shown: String {
        guard let caps = r.state()["caps"] as? [String: Any] else { return "" }
        return (caps["mods"] as? [String] ?? []).joined() + (caps["key"] as? String ?? "")
    }
    private var notes: [String] { (r.state()["notes"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String } }

    /// The reviewed reset wrote F18 straight into the settings; with F18 held by another app the window could no
    /// longer be opened by any key.
    func testAResetTheSystemRefusesKeepsTheShortcutInUse() async {
        keys.taken = ["F18"]
        r.reset()
        XCTAssertEqual(Settings.hotkey, f19, "the saved shortcut is still the one that works")
        XCTAssertEqual(keys.active, f19, "and it still opens the window")
        XCTAssertFalse(r.activeFailed)
        XCTAssertEqual(keys.attempts.first, "F18", "F18 was tried with the system before anything was saved")
        XCTAssertEqual(r.state()["refused"] as? Bool, true)
        XCTAssertEqual(shown, "F18", "the field shows what was refused…")
        XCTAssertEqual(notes, [HotkeyRecorder.takenMessage], "…and why")
        XCTAssertGreaterThan(changes, 0, "the page was told")
        // A moment later the field is back to the shortcut in use, with the way to reset offered again.
        changes = 0
        try? await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(r.state()["refused"] as? Bool, false)
        XCTAssertEqual(shown, "F19")
        XCTAssertEqual(notes, [])
        XCTAssertEqual(r.state()["reset"] as? String, "Reset to F18")
        XCTAssertGreaterThan(changes, 0)
    }

    func testAResetTheSystemTakesIsSavedAndRegisteredOnce() {
        r.reset()
        XCTAssertEqual(Settings.hotkey, .default)
        XCTAssertEqual(keys.active, .default)
        XCTAssertEqual(keys.attempts, ["F18"], "one registration, not one to try and one to apply")
        XCTAssertFalse(r.activeFailed)
        XCTAssertEqual(r.state()["refused"] as? Bool, false)
        XCTAssertTrue(r.state()["reset"] is NSNull)
    }

    /// The reviewed app registered a recorded shortcut twice: once to try it and once more to apply it. Had the
    /// second failed, the new shortcut was saved without working.
    func testARecordedShortcutIsRegisteredOnce() {
        keys.failing = [2]                      // a second registration would be refused
        r.start()
        XCTAssertNil(keys.active, "while recording, the shortcut in use is let go so its keys can be recorded")
        XCTAssertEqual(keys.suspended, 1)
        r.commit(f20)
        XCTAssertFalse(r.recording)
        XCTAssertEqual(keys.attempts, ["F20"])
        XCTAssertEqual(Settings.hotkey, f20)
        XCTAssertEqual(keys.active, f20)
        XCTAssertFalse(r.activeFailed)
        XCTAssertEqual(notes, [])
    }

    func testARecordedShortcutTheSystemRefusesBringsBackTheOneInUse() async {
        keys.taken = ["F20"]
        r.start()
        r.commit(f20)
        XCTAssertFalse(r.recording)
        XCTAssertEqual(Settings.hotkey, f19)
        XCTAssertEqual(keys.active, f19, "let go for the recording, registered again after the refusal")
        XCTAssertEqual(keys.attempts, ["F20", "F19"])
        XCTAssertFalse(r.activeFailed)
        XCTAssertEqual(shown, "F20")
        XCTAssertEqual(notes, [HotkeyRecorder.takenMessage])
        try? await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(shown, "F19")
        XCTAssertEqual(notes, [])
    }

    /// The new one is refused and, meanwhile, the old one can't be had back either: the setting is still the old
    /// one, and the field says it is not working.
    func testWhenTheOneInUseCannotBeHadBackTheFieldSaysSo() async {
        r.start()
        keys.taken = ["F20", "F19"]
        r.commit(f20)
        XCTAssertEqual(Settings.hotkey, f19)
        XCTAssertNil(keys.active)
        XCTAssertTrue(r.activeFailed)
        try? await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(shown, "F19")
        XCTAssertEqual(notes, [HotkeyRecorder.takenMessage])
        // Free again: a reset or a new recording works as usual.
        keys.taken = []
        r.reset()
        XCTAssertEqual(Settings.hotkey, .default)
        XCTAssertEqual(keys.active, .default)
        XCTAssertFalse(r.activeFailed)
    }

    func testCancellingARecordingChangesNothing() {
        r.start()
        XCTAssertTrue(r.recording)
        r.stop()
        XCTAssertFalse(r.recording)
        XCTAssertEqual(Settings.hotkey, f19)
        XCTAssertEqual(keys.active, f19)
        XCTAssertEqual(keys.attempts, ["F19"])
        XCTAssertFalse(r.activeFailed)
        XCTAssertEqual(r.state()["refused"] as? Bool, false)
        // Stopping when nothing is being recorded asks the system for nothing.
        keys.forget()
        r.stop()
        XCTAssertEqual(keys.attempts, [])
    }

    func testRecordingSeveralTimesInARow() {
        r.start(); r.commit(f20)
        XCTAssertEqual(keys.active, f20)
        keys.taken = ["F16"]
        r.start(); r.commit(f16)
        XCTAssertEqual(Settings.hotkey, f20)
        XCTAssertEqual(keys.active, f20)
        r.start(); r.stop()
        XCTAssertEqual(keys.active, f20)
        keys.taken = []
        r.start(); r.commit(f16)
        XCTAssertEqual(Settings.hotkey, f16)
        XCTAssertEqual(keys.active, f16)
        r.start(); r.commit(f16)                 // the same again
        XCTAssertEqual(Settings.hotkey, f16)
        XCTAssertEqual(keys.active, f16)
        XCTAssertEqual(keys.attempts, ["F20", "F16", "F20", "F20", "F16", "F16"])
        XCTAssertEqual(keys.suspended, 5)
        XCTAssertFalse(r.activeFailed)
    }

    func testAResetWhileRecording() {
        r.start()
        r.reset()
        XCTAssertFalse(r.recording)
        XCTAssertEqual(Settings.hotkey, .default)
        XCTAssertEqual(keys.active, .default)
        XCTAssertEqual(keys.attempts, ["F18"])

        // …and one the system refuses, also while recording: the earlier shortcut is back.
        Settings.hotkey = f19
        _ = keys.activate(f19)
        keys.forget()
        keys.taken = ["F18"]
        r.start()
        r.reset()
        XCTAssertFalse(r.recording)
        XCTAssertEqual(Settings.hotkey, f19)
        XCTAssertEqual(keys.active, f19)
        XCTAssertEqual(keys.attempts, ["F18", "F19"])
    }

    func testAResetWithTheDefaultInUseAsksForNothing() {
        r.reset()
        keys.forget()
        r.reset()
        XCTAssertEqual(keys.attempts, [])
        XCTAssertEqual(Settings.hotkey, .default)
    }

    /// A shortcut the system has its own use for is refused before the system is asked, by record and reset alike.
    func testAShortcutWithAnErrorIsNeverTried() {
        flagged = ["F20", "F18"]
        r.start()
        r.commit(f20)
        XCTAssertEqual(Settings.hotkey, f19)
        XCTAssertEqual(keys.attempts, ["F19"], "only the one in use is registered again")
        XCTAssertEqual(keys.active, f19)
        XCTAssertEqual(r.state()["refused"] as? Bool, true)
        XCTAssertEqual(notes, ["Flagged."])

        keys.forget()
        r.reset()
        XCTAssertEqual(Settings.hotkey, f19)
        XCTAssertEqual(keys.attempts, [], "nothing was let go, nothing is asked for")
        XCTAssertEqual(keys.active, f19)
        XCTAssertEqual(shown, "F18")
        XCTAssertEqual(notes, ["Flagged."])
    }
}

/// The app's own bookkeeping around the system's registry, with the registry stood in for.
final class CarbonHotkeyTests: XCTestCase {
    private final class Token {}
    private var log: [String] = []
    private var refuse: Set<String> = []
    private var held: [ObjectIdentifier: String] = [:]

    private func make() -> CarbonHotkey {
        CarbonHotkey(system: CarbonHotkey.System(
            register: { [unowned self] hotkey, id in
                if self.refuse.contains(hotkey.display) || self.held.values.contains(hotkey.display) {
                    self.log.append("refused \(hotkey.display)")
                    return nil
                }
                let t = Token()
                self.held[ObjectIdentifier(t)] = hotkey.display
                self.log.append("registered \(hotkey.display) #\(id)")
                return t
            },
            unregister: { [unowned self] token in
                self.log.append("released \(self.held[ObjectIdentifier(token)] ?? "?")")
                self.held[ObjectIdentifier(token)] = nil
            }))
    }
    private let f18 = Hotkey.default
    private let f19 = Hotkey(keyCode: 0x50, modifiers: 0, doubleTap: false, key: "F19")

    func testANewShortcutIsRegisteredBeforeTheOldOneIsLetGo() {
        let c = make()
        XCTAssertTrue(c.register(f19))
        XCTAssertTrue(c.register(f18))
        XCTAssertEqual(log, ["registered F19 #1", "registered F18 #2", "released F19"])
        XCTAssertEqual(Array(held.values), ["F18"])
    }

    /// The reviewed code let the old shortcut go first: a refusal of the new one left none.
    func testARefusedShortcutLeavesTheOldOneRegistered() {
        let c = make()
        XCTAssertTrue(c.register(f19))
        refuse = ["F18"]
        XCTAssertFalse(c.register(f18))
        XCTAssertEqual(log, ["registered F19 #1", "refused F18"])
        XCTAssertEqual(Array(held.values), ["F19"], "F19 still opens the window")
        refuse = []
        XCTAssertTrue(c.register(f18))
        XCTAssertEqual(Array(held.values), ["F18"])
    }

    /// The system refuses a second registration of the same keys, even to the app that holds them.
    func testTheShortcutInUseIsNotRegisteredAgain() {
        let c = make()
        XCTAssertTrue(c.register(f19))
        XCTAssertTrue(c.register(f19))
        XCTAssertEqual(log, ["registered F19 #1"])
        c.unregister()
        XCTAssertEqual(log, ["registered F19 #1", "released F19"])
        XCTAssertTrue(held.isEmpty)
        c.unregister()
        XCTAssertEqual(log.count, 2)
        XCTAssertTrue(c.register(f19))
        XCTAssertEqual(log.last, "registered F19 #2")
    }
}

/// C7 on the settings page itself: what the recorder decides is what the field shows.
@MainActor
final class HotkeyOnPageTests: XCTestCase {
    private let f19 = Hotkey(keyCode: 0x50, modifiers: 0, doubleTap: false, key: "F19")

    func testARefusedResetIsShownOnThePageAndTakenBack() async {
        let saved = Settings.hotkey
        defer { Settings.hotkey = saved }
        let b = Bench()
        defer { b.close() }
        await b.ready()
        let keys = StandInKeys()
        let r = b.panel.recorder
        r.conflicts = { _ in [] }
        r.refusalShown = 0.4
        r.register = { keys.activate($0) }
        r.suspend = { keys.suspend() }
        Settings.hotkey = f19
        _ = keys.activate(f19)
        keys.taken = ["F18"]
        b.panel.showSettings()

        /// The field's keys, whether it is marked as refused, the notes under it, and whether reset is offered.
        func field() async -> [String] {
            let s = await b.page("""
                JSON.stringify([[...document.querySelectorAll('#hk-field .hk-cap')].map(c => c.textContent).join(''),
                  document.getElementById('hk-field').classList.contains('bad') ? 'bad' : 'ok',
                  [...document.querySelectorAll('#hk-notes .hk-note')].map(n => n.textContent).join('|'),
                  document.getElementById('hk-reset').hidden ? 'no reset' : document.getElementById('hk-reset').title])
                """) as? String ?? "[]"
            return (try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String]) ?? []
        }
        var shown = await field()
        XCTAssertEqual(shown, ["F19", "ok", "", "Reset to F18"])

        _ = await b.page("document.getElementById('hk-reset').click()")
        try? await Task.sleep(nanoseconds: 100_000_000)
        shown = await field()
        XCTAssertEqual(shown, ["F18", "bad", HotkeyRecorder.takenMessage, "no reset"])
        XCTAssertEqual(Settings.hotkey, f19)
        XCTAssertEqual(keys.active, f19)

        try? await Task.sleep(nanoseconds: 600_000_000)
        shown = await field()
        XCTAssertEqual(shown, ["F19", "ok", "", "Reset to F18"], "back to the shortcut in use")

        // The other app lets F18 go: the same button now changes the shortcut, and the page follows.
        keys.taken = []
        _ = await b.page("document.getElementById('hk-reset').click()")
        try? await Task.sleep(nanoseconds: 100_000_000)
        shown = await field()
        XCTAssertEqual(shown, ["F18", "ok", "", "no reset"])
        XCTAssertEqual(Settings.hotkey, .default)
        XCTAssertEqual(keys.active, .default)
        XCTAssertEqual(keys.attempts, ["F19", "F18", "F18"])
    }
}

// MARK: - C9: the history says how much it shows, what is empty, what failed and what is not saved

@MainActor
final class HistoryListTests: XCTestCase {
    private var b: Bench!
    override func setUp() async throws {
        b = Bench()
        await b.ready()
    }
    override func tearDown() async throws { b.close() }

    /// Chats written straight into the storage folder, the oldest first: "Sample 1" … "Sample n". The newest one's
    /// answer has a word of its own.
    @discardableResult
    private func fill(_ n: Int) async -> [UUID] {
        var ids: [UUID] = []
        let start = Date().addingTimeInterval(-Double(n + 1) * 60)
        for i in 1...n {
            var c = PromptBuilder.newConversation()
            var t = Turn(userText: "Sample \(i)")
            t.answer = "Answer \(i)" + (i == n ? " with the rare word quokka" : "")
            t.status = .completed
            c.title = "Sample \(i)"
            c.turns = [t]
            c.updated = start.addingTimeInterval(Double(i) * 60)
            b.store.save(c, sync: true)
            ids.append(c.id)
        }
        await b.drain()
        return ids
    }

    private struct Shown: Equatable {
        var rows = 0
        var more = ""           // the line under the rows when there are more than are listed
        var empty = ""          // the line in the middle of a list with nothing in it
        var selected = ""       // the selected row's title
        var last = ""           // the last row's title
        var y = 0
    }
    private func list() async -> Shown {
        let js = """
            JSON.stringify((() => { const q = (s) => document.querySelector('#history ' + s), t = (e) => e ? e.textContent : '';
              const rows = document.querySelectorAll('#history .h-row');
              return [String(rows.length), t(q('.h-more')), t(q('.h-empty')), t(q('.h-row.sel .h-title')),
                      rows.length ? t(rows[rows.length - 1].querySelector('.h-title')) : '', String(Math.round(window.scrollY))]; })())
            """
        guard let s = await b.page(js) as? String, let v = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String], v.count == 6 else { return Shown() }
        return Shown(rows: Int(v[0]) ?? -1, more: v[1], empty: v[2], selected: v[3], last: v[4], y: Int(v[5]) ?? -1)
    }
    /// Waits for the list to be as asked (a search answers a moment later).
    private func list(until ok: (Shown) -> Bool) async -> Shown {
        var s = await list()
        let end = Date().addingTimeInterval(5)
        while !ok(s), Date() < end {
            try? await Task.sleep(nanoseconds: 40_000_000)
            s = await list()
        }
        return s
    }
    /// What each row says besides its title and date: [title, the line under it, whether it is marked as not saved].
    private func rows() async -> [[String]] {
        let js = """
            JSON.stringify([...document.querySelectorAll('#history .h-row')].map(r => [r.querySelector('.h-title').textContent,
              r.querySelector('.h-problem') ? r.querySelector('.h-problem').textContent : '',
              r.querySelector('.h-unsaved') ? r.querySelector('.h-unsaved').getAttribute('aria-label') : '']))
            """
        guard let s = await b.page(js) as? String else { return [] }
        return (try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [[String]]) ?? []
    }
    private var mode: String { b.panel.debugState()["mode"] as? String ?? "" }
    private func pressDown() { b.press(125) }
    private func pressDelete() { b.press(51, .command) }
    private func file(_ id: UUID) -> URL { b.dir.appendingPathComponent("Conversations/\(id.uuidString).json") }

    /// The reviewed list stopped at 300 rows without a word: 305 chats matched and five could only be reached by
    /// guessing a word they alone had.
    func testMoreThanThreeHundredChatsSayHowManyAndComeOnDemand() async {
        await fill(305)
        b.panel.showHistory()
        var s = await list { $0.rows > 0 }
        XCTAssertEqual(s.rows, 300, "the first rows come at once, as before")
        XCTAssertEqual(s.more, "300 of 305")
        XCTAssertEqual(s.selected, "Sample 305")
        XCTAssertEqual(s.last, "Sample 6")

        // Scrolled to the end: the rest come, where the reader is, with the selection as it was.
        _ = await b.page("window.scrollTo(0, document.documentElement.scrollHeight)")
        s = await list { $0.rows > 300 }
        XCTAssertEqual(s.rows, 305)
        XCTAssertEqual(s.more, "", "everything is listed: nothing more to say")
        XCTAssertEqual(s.last, "Sample 1")
        XCTAssertEqual(s.selected, "Sample 305")
        XCTAssertGreaterThan(s.y, 5000, "the list stayed where it was scrolled to")

        // A search with as many hits says so too; one with a single hit does not.
        b.type("Sample")
        s = await list { $0.more != "" && $0.y == 0 }
        XCTAssertEqual(s.rows, 300, "a new search starts with the first rows again")
        XCTAssertEqual(s.more, "300 of 305")
        b.type("quokka")
        s = await list { $0.rows == 1 }
        XCTAssertEqual(s, Shown(rows: 1, more: "", empty: "", selected: "Sample 305", last: "Sample 305", y: 0))
    }

    /// A long history comes 300 rows at a time, each time the end is neared, and a click on the line does the same.
    func testRowsComeInBatches() async {
        await fill(650)
        b.panel.showHistory()
        var s = await list { $0.rows > 0 }
        XCTAssertEqual(s.more, "300 of 650")
        _ = await b.page("document.querySelector('#history .h-more').click()")
        s = await list { $0.rows > 300 }
        XCTAssertEqual(s.rows, 600)
        XCTAssertEqual(s.more, "600 of 650")
        XCTAssertEqual(s.y, 0, "a click on the line leaves the list where it is")
        XCTAssertEqual(s.last, "Sample 51")
        _ = await b.page("window.scrollTo(0, document.documentElement.scrollHeight)")
        s = await list { $0.rows > 600 }
        XCTAssertEqual(s.rows, 650)
        XCTAssertEqual(s.more, "")
        XCTAssertEqual(s.last, "Sample 1")
        // Every chat is listed once, and each day has one heading.
        let once = await b.page("new Set([...document.querySelectorAll('#history .h-row')].map(r => r.dataset.id)).size") as? Int
        XCTAssertEqual(once, 650)
        let headings = await b.page("JSON.stringify([...document.querySelectorAll('#history .h-group')].map(g => g.textContent))") as? String ?? "[]"
        let names = (try? JSONSerialization.jsonObject(with: Data(headings.utf8)) as? [String]) ?? []
        XCTAssertEqual(names.count, Set(names).count, "no heading twice: \(names)")
        XCTAssertFalse(names.isEmpty)
        // Scrolling further asks for nothing more.
        _ = await b.page("window.scrollTo(0, 0)")
        _ = await b.page("window.scrollTo(0, document.documentElement.scrollHeight)")
        try? await Task.sleep(nanoseconds: 150_000_000)
        s = await list()
        XCTAssertEqual(s.rows, 650)
    }

    /// The keys reach the rows beyond the first 300 as well: Down on the last row listed brings the next ones.
    func testTheDownKeyGoesOnPastTheRowsListed() async {
        let ids = await fill(302)
        b.panel.showHistory()
        var s = await list { $0.rows > 0 }
        XCTAssertEqual(s.more, "300 of 302")
        for _ in 0..<299 { pressDown() }
        s = await list { $0.selected == "Sample 3" }
        XCTAssertEqual(s.selected, "Sample 3", "the last row listed")
        XCTAssertEqual(s.rows, 300)
        pressDown()
        s = await list { $0.rows > 300 }
        XCTAssertEqual(s.rows, 302)
        XCTAssertEqual(s.selected, "Sample 2")
        XCTAssertEqual(s.more, "")
        pressDown(); pressDown(); pressDown()
        s = await list { $0.selected == "Sample 1" }
        XCTAssertEqual(s.selected, "Sample 1", "and stops at the very last one")
        b.pressReturn()
        XCTAssertEqual(mode, "chat")
        XCTAssertEqual(b.session.conversation.id, ids[0], "Return opens the row that is selected")
    }

    /// Deleting a row far down keeps the list as long as it had become, and where it was.
    func testDeletingBeyondTheFirstRowsKeepsThemListed() async {
        await fill(305)
        b.panel.showHistory()
        _ = await list { $0.rows > 0 }
        for _ in 0..<302 { pressDown() }
        var s = await list { $0.selected == "Sample 3" }
        XCTAssertEqual(s.rows, 305)
        let y = s.y
        XCTAssertGreaterThan(y, 5000)
        pressDelete()
        s = await list { $0.rows == 304 }
        XCTAssertEqual(s.rows, 304, "not back to 300 rows")
        XCTAssertEqual(s.selected, "Sample 2")
        XCTAssertEqual(s.more, "")
        XCTAssertEqual(Double(s.y), Double(y), accuracy: 60)
    }

    /// The reviewed page was blank on a new installation; "No matches" was only for a search.
    func testAnEmptyHistorySaysSo() async {
        b.panel.showHistory()
        var s = await list { $0.empty != "" }
        XCTAssertEqual(s, Shown(rows: 0, more: "", empty: "No chats yet", selected: "", last: "", y: 0))
        b.type("anything")
        s = await list { $0.empty == "No matches" }
        XCTAssertEqual(s.empty, "No matches")
        b.type("")
        s = await list { $0.empty == "No chats yet" }
        XCTAssertEqual(s.empty, "No chats yet")

        // With chats there, neither line shows; a search with no hit still says "No matches".
        b.panel.showChat()
        await fill(2)
        b.panel.showHistory()
        s = await list { $0.rows > 0 }
        XCTAssertEqual(s.empty, "")
        b.type("zebra")
        s = await list { $0.rows == 0 }
        XCTAssertEqual(s.empty, "No matches")
    }

    /// The reviewed app only beeped when a chat's file could not be read.
    func testAChatThatCannotBeOpenedSaysSoOnItsRow() async throws {
        let ids = await fill(3)
        b.panel.showHistory()
        _ = await list { $0.rows == 3 }
        // The newest chat's file goes away behind the app's back, and the one after it too.
        let aside = b.dir.appendingPathComponent("aside")
        try FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true)
        for id in [ids[2], ids[1]] { try FileManager.default.moveItem(at: file(id), to: aside.appendingPathComponent(id.uuidString)) }

        b.pressReturn()
        XCTAssertEqual(mode, "history", "still in the history")
        XCTAssertNotEqual(b.session.conversation.id, ids[2])
        var r = await rows()
        XCTAssertEqual(r.map { $0[1] }, ["Couldn't open this chat. Try again", "", ""])
        XCTAssertEqual(r.map { $0[0] }, ["Sample 3", "Sample 2", "Sample 1"], "every row is still there")

        // The same on another row: the note is where the last failure was.
        pressDown()
        b.pressReturn()
        r = await rows()
        XCTAssertEqual(r.map { $0[1] }, ["", "Couldn't open this chat. Try again", ""])

        // "Try again" with the file still away says so again; with the file back it opens the chat.
        _ = await b.page("document.querySelector('#history .h-retry').click()")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(mode, "history")
        r = await rows()
        XCTAssertEqual(r.map { $0[1] }, ["", "Couldn't open this chat. Try again", ""])
        try FileManager.default.moveItem(at: aside.appendingPathComponent(ids[1].uuidString), to: file(ids[1]))
        _ = await b.page("document.querySelector('#history .h-retry').click()")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(mode, "chat")
        XCTAssertEqual(b.session.conversation.id, ids[1])

        // Back in the history the list is drawn afresh, without the old note.
        b.panel.showHistory()
        _ = await list { $0.rows == 3 }
        r = await rows()
        XCTAssertEqual(r.map { $0[1] }, ["", "", ""])
    }

    /// …and when one could not be moved to the Trash.
    func testAChatThatCannotBeDeletedSaysSoOnItsRow() async throws {
        let ids = await fill(3)
        b.panel.showHistory()
        _ = await list { $0.rows == 3 }
        b.store.discard = { _ in false }
        pressDelete()
        var s = await list { _ in true }
        try await Task.sleep(nanoseconds: 150_000_000)
        var r = await rows()
        XCTAssertEqual(r.map { $0[1] }, ["Couldn't move this chat to the Trash. Try again", "", ""])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file(ids[2]).path))
        XCTAssertEqual(mode, "history")

        // "Try again" deletes, not opens; once the Trash takes the file the row goes.
        _ = await b.page("document.querySelector('#history .h-retry').click()")
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(mode, "history", "a retry of a delete does not open the chat")
        r = await rows()
        XCTAssertEqual(r.map { $0[1] }, ["Couldn't move this chat to the Trash. Try again", "", ""])
        b.store.discard = { (try? FileManager.default.removeItem(at: $0)) != nil }
        _ = await b.page("document.querySelector('#history .h-retry').click()")
        s = await list { $0.rows == 2 }
        XCTAssertEqual(s.rows, 2)
        XCTAssertEqual(s.selected, "Sample 2")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(ids[2]).path))
        r = await rows()
        XCTAssertEqual(r.map { $0[1] }, ["", ""])

        // The same from the keyboard: ⌘⌫ again is the retry.
        b.store.discard = { _ in false }
        pressDelete()
        try await Task.sleep(nanoseconds: 150_000_000)
        r = await rows()
        XCTAssertEqual(r.map { $0[1] }, ["Couldn't move this chat to the Trash. Try again", ""])
        b.store.discard = { (try? FileManager.default.removeItem(at: $0)) != nil }
        pressDelete()
        s = await list { $0.rows == 1 }
        XCTAssertEqual(s.rows, 1)
        XCTAssertEqual(s.selected, "Sample 1")
    }

    /// The reviewed history looked the same whether or not a chat's last version had reached the disk.
    func testChatsNotSavedYetAreMarkedInTheHistory() async throws {
        await b.ask("First chat", answer: "Answer one")
        let first = b.session.conversation.id
        await b.drain()
        b.lock("Conversations/\(first.uuidString).json")
        await b.ask("A follow-up", answer: "Answer two")
        await b.drain()
        XCTAssertEqual(b.store.problems.chats, [first])
        b.pressNewChat()
        await b.ask("Second chat", answer: "Answer three")
        await b.drain()

        b.panel.showHistory()
        _ = await list { $0.rows == 2 }
        var r = await rows()
        XCTAssertEqual(r.map { [$0[0], $0[2]] }, [["Second chat", ""], ["First chat", "Not saved yet"]])

        // Written at last (as when the window is next opened): the mark goes while the list is on screen.
        b.unlock("Conversations/\(first.uuidString).json")
        b.store.retryFailed()
        await b.drain()
        r = await rows()
        XCTAssertEqual(r.map { [$0[0], $0[2]] }, [["Second chat", ""], ["First chat", ""]])
        XCTAssertEqual(b.cold().conversation(first)?.turns.count, 2)

        // …and comes while it is on screen, for a chat whose answer finishes in the background and can't be written.
        b.lock("Conversations/\(first.uuidString).json")
        var c = try XCTUnwrap(b.store.conversation(first))
        c.turns[1].answer += " (changed)"
        b.store.save(c)
        await b.drain()
        r = await rows()
        XCTAssertEqual(r.map { [$0[0], $0[2]] }, [["Second chat", ""], ["First chat", "Not saved yet"]])
    }
}
