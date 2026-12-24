import XCTest
import AppKit
import WebKit
@testable import Ask

// The seventh review (D1–D10). Each part reproduces its finding as a user meets it, on the bench of the sixth
// round: the real window logic, session, storage and page in a folder of their own, with the stand-in services.

extension Bench {
    /// Waits until something is so (a key that asks the page first takes a moment to act).
    @discardableResult
    func until(_ timeout: TimeInterval = 3, _ so: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while !so() && Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
        return so()
    }

    /// Esc, and what it does: the page is asked first whether it has something of its own to close.
    func escape() async {
        await ready()
        pressEscape()
        try? await Task.sleep(nanoseconds: 150_000_000)
    }

    func pressTab(back: Bool = false) { press(48, back ? .shift : [], chars: "\t") }
    func pressHistory() { press(16, .command, chars: "y") }
    func pressUndo() { press(6, .command, chars: "z") }
    func pressRedo() { press(6, [.command, .shift], chars: "z") }
    func pressTrash() { press(51, .command, chars: "\u{7f}") }

    /// Chooses a service the way Tab does, from wherever the switch stands.
    func choose(_ p: Provider) {
        var steps = 0
        while panel.provider != p && steps < 3 { panel.toggleProvider(); steps += 1 }
    }

    /// The reply of a service that ends normally without a word, as each sends it.
    static func nothing(_ p: Provider) -> [Any] { Answer.events("", p) }
}

// MARK: - D1: the first edit ends under a second one, which is then given up

@MainActor
final class GivenUpEditTests: XCTestCase {
    private var b: Bench!

    override func setUp() async throws { b = Bench() }
    override func tearDown() async throws { b.close() }

    /// How the first version ends while the second is in the box.
    private enum Ending: CaseIterable { case empty, stopped }

    /// One finished question and answer. ↑, a picture is attached and the first version sent; while it waits, ↑
    /// again, the picture is taken off and a second version written but not sent. Then the first ends with nothing
    /// to show: an empty answer, or ⌘. before any of it arrived.
    private func firstEditEndsUnderASecond(_ ending: Ending, _ p: Provider) async throws -> (turn: UUID, picture: ImageRef, bytes: Data) {
        b.choose(p)
        await b.ask("Where to go in winter?", answer: "Original answer", p)
        let turn = b.turns[0].id
        b.pressUp()
        let picture = b.attach()
        let bytes = try XCTUnwrap(b.store.imageData(picture))
        b.type("First revision: skiing, as on this map")
        switch ending {
        case .empty:
            StandIn.queue(events: Bench.nothing(p), delay: 0.3)
            if p == .gemini { StandIn.queue(events: Bench.nothing(p)) }     // it asks once more after a blank answer
        case .stopped:
            StandIn.hold()
        }
        b.pressReturn()
        await b.sent(2)
        XCTAssertEqual(attachedImages(StandIn.requests[1]), [bytes], "\(p): the first version went out with its picture")

        b.pressUp()
        XCTAssertEqual(b.box, "First revision: skiing, as on this map")
        XCTAssertEqual(b.boxImages, [picture.id])
        b.panel.composer.removeImage(picture)
        b.type("Second revision, words only, not se")
        XCTAssertEqual(b.editing, turn)
        if ending == .stopped { b.pressStop() }
        await b.settle()

        XCTAssertEqual(b.turns.map(\.userText), ["Where to go in winter?"], "\(p): the question from before is back")
        XCTAssertEqual(b.turns.map(\.answer), ["Original answer"])
        XCTAssertEqual(b.turns[0].images, [])
        XCTAssertEqual(b.box, "Second revision, words only, not se", "\(p): the writing is left alone")
        XCTAssertEqual(b.boxImages, [])
        XCTAssertEqual(b.editing, turn, "\(p): and is still an edit of the question")
        return (turn, picture, bytes)
    }

    /// Esc gives the second version up. Nothing of either version is kept anywhere.
    private func giveUp(_ label: String) async {
        await b.escape()
        XCTAssertEqual(b.box, "", label)
        XCTAssertEqual(b.boxImages, [], label)
        XCTAssertNil(b.editing, label)
        let marked = await b.markedOnPage()
        XCTAssertEqual(marked, [], "\(label): the page marks nothing as being edited")
        XCTAssertNil(b.session.conversation.returnedEdit, "\(label): the first version is not kept to come back later")
        let disk = b.cold()
        XCTAssertEqual(disk.state.draft, Draft(), "\(label): no draft on disk")
        XCTAssertNil(disk.conversation(b.session.conversation.id)?.returnedEdit, "\(label): nor an edit in the conversation's file")
    }

    /// The review's steps for all three services and both endings: after Esc an ordinary follow-up goes out
    /// without the picture, nothing comes back into the box after it, and a question then sent to the next service
    /// carries no picture either.
    func testAFollowUpBringsNothingOfTheFirstEditBack() async throws {
        for p in Provider.allCases {
            for ending in Ending.allCases {
                b.close()
                b = Bench()
                let label = "\(p), \(ending)"
                _ = try await firstEditEndsUnderASecond(ending, p)
                await giveUp(label)

                await b.ask("And in summer?", answer: "Summer answer", p)
                XCTAssertEqual(attachedImages(StandIn.requests.last!), [], "\(label): the follow-up carries no picture")
                XCTAssertEqual(questions(StandIn.requests.last!), ["Where to go in winter?", "And in summer?"], label)
                XCTAssertEqual(b.turns.count, 2, label)
                XCTAssertEqual(b.box, "", "\(label): the first version does not come back into the box")
                XCTAssertEqual(b.boxImages, [], "\(label): nor its picture")
                XCTAssertNil(b.editing, label)
                XCTAssertNil(b.session.conversation.returnedEdit, label)
                var disk = b.cold()
                XCTAssertEqual(disk.state.draft, Draft(), "\(label): nothing is saved as a draft")

                // The next question is typed, the switch stepped on, and Return pressed.
                b.type("And what about the food?")
                b.pressTab()
                let next = b.panel.provider
                XCTAssertEqual(next, p.next, label)
                StandIn.queue(events: Answer.events("On food", next))
                b.pressReturn()
                await b.settle()
                let last = StandIn.requests.last!
                XCTAssertEqual(attachedImages(last), [], "\(label): no picture in the request to \(next)")
                XCTAssertEqual(questions(last), ["Where to go in winter?", "And in summer?", "And what about the food?"], label)
                XCTAssertEqual(b.turns.count, 3, label)
                XCTAssertEqual(b.turns.flatMap(\.images), [], label)
                disk = b.cold()
                let saved = disk.conversation(b.session.conversation.id)
                XCTAssertEqual(saved?.turns.map(\.userText), ["Where to go in winter?", "And in summer?", "And what about the food?"], label)
                XCTAssertEqual(saved?.turns.flatMap(\.images), [], label)
                XCTAssertNil(saved?.returnedEdit, label)
                XCTAssertEqual(disk.state.draft, Draft(), label)
            }
        }
    }

    /// Quit right after Esc: the next start has an empty box, edits nothing, and ↑ offers the question as it stands.
    func testARestartBringsNothingOfTheFirstEditBack() async throws {
        for ending in Ending.allCases {
            b.close()
            b = Bench()
            let (turn, _, _) = try await firstEditEndsUnderASecond(ending, .openai)
            await giveUp("\(ending)")
            b.restart()
            XCTAssertEqual(b.box, "", "\(ending)")
            XCTAssertEqual(b.boxImages, [], "\(ending)")
            XCTAssertNil(b.editing, "\(ending)")
            XCTAssertNil(b.session.conversation.returnedEdit, "\(ending)")
            XCTAssertEqual(b.turns.map(\.id), [turn])
            b.pressUp()
            XCTAssertEqual(b.box, "Where to go in winter?", "\(ending): ↑ edits the question as it stands")
            XCTAssertEqual(b.boxImages, [], "\(ending)")
        }
    }

    /// Without Esc: the second version is deleted from the box by hand, which ends the edit the same way. ↑ then
    /// offers the question as it stands, not the first version with its picture.
    func testDeletingTheSecondVersionLeavesNothingOfTheFirst() async throws {
        let (turn, _, _) = try await firstEditEndsUnderASecond(.empty, .openai)
        b.type("")
        XCTAssertNil(b.editing)
        XCTAssertNil(b.session.conversation.returnedEdit)
        b.pressUp()
        XCTAssertEqual(b.editing, turn)
        XCTAssertEqual(b.box, "Where to go in winter?")
        XCTAssertEqual(b.boxImages, [])
    }

    /// Quit while the second version is still in the box and the first still unanswered: the second is back as the
    /// edit it was, and the first (with its picture) is kept nowhere, so giving the second up leaves nothing.
    func testQuittingUnderTheSecondVersionKeepsOnlyThatOne() async throws {
        await b.ask("Where to go in winter?", answer: "Original answer")
        let turn = b.turns[0].id
        b.pressUp()
        let picture = b.attach()
        b.type("First revision: skiing, as on this map")
        StandIn.hold()
        b.pressReturn()
        await b.sent(2)
        b.pressUp()
        b.panel.composer.removeImage(picture)
        b.type("Second revision, words only, not se")
        b.restart()
        XCTAssertEqual(b.turns.map(\.userText), ["Where to go in winter?"])
        XCTAssertEqual(b.box, "Second revision, words only, not se")
        XCTAssertEqual(b.boxImages, [])
        XCTAssertEqual(b.editing, turn)
        XCTAssertNil(b.session.conversation.returnedEdit, "the first version is not kept beside the newer one")
        await giveUp("after the restart")
        await b.ask("And in summer?", answer: "Summer answer")
        XCTAssertEqual(attachedImages(StandIn.requests.last!), [])
        XCTAssertEqual(b.box, "")
        XCTAssertEqual(b.boxImages, [])
    }

    // What stays as it was

    /// Given up before the first version has ended: when that one then fails, it comes back as the edit it was sent
    /// as, picture included, as after any single failure.
    func testAnEditGivenUpBeforeTheFirstEndsLeavesTheFirstRecoverable() async throws {
        await b.ask("Where to go in winter?", answer: "Original answer")
        let turn = b.turns[0].id
        b.pressUp()
        let picture = b.attach()
        b.type("First revision: skiing, as on this map")
        StandIn.queue(events: Bench.nothing(.openai), delay: 0.5)
        b.pressReturn()
        await b.sent(2)
        b.pressUp()
        b.panel.composer.removeImage(picture)
        b.type("Second revision, words only, not se")
        await b.escape()
        XCTAssertTrue(b.session.isStreaming, "the first version is still waiting")
        XCTAssertEqual(b.box, "")
        XCTAssertNil(b.editing)
        await b.settle()
        XCTAssertEqual(b.turns.map(\.userText), ["Where to go in winter?"])
        XCTAssertEqual(b.box, "First revision: skiing, as on this map", "the version that was sent comes back")
        XCTAssertEqual(b.boxImages, [picture.id], "with the picture it was sent with")
        XCTAssertEqual(b.editing, turn, "as an edit of the question")
        let marked = await b.markedOnPage()
        XCTAssertEqual(marked, [turn.uuidString])
    }

    /// Something else was being written in the box (not an edit) when the edit failed, and is sent as a question of
    /// its own: the edit that nobody has seen come back is still handed over afterwards, as plain writing.
    func testAFailedEditStillComesBackAfterAnUnrelatedFollowUp() async throws {
        await b.ask("Where to go in winter?", answer: "Original answer")
        b.pressUp()
        let picture = b.attach()
        b.type("First revision: skiing, as on this map")
        StandIn.queue(events: Bench.nothing(.openai), delay: 0.3)
        b.pressReturn()
        await b.sent(2)
        b.type("Something else entirely")
        XCTAssertNil(b.editing, "not an edit: the box was empty and something new is written")
        await b.settle()
        XCTAssertEqual(b.box, "Something else entirely")
        XCTAssertEqual(b.session.returnedEdit?.text, "First revision: skiing, as on this map", "kept until the box is free")
        StandIn.queue(events: Answer.events("Another answer", .openai))
        b.pressReturn()
        await b.settle()
        XCTAssertEqual(attachedImages(StandIn.requests.last!), [], "the other question went out without the picture")
        XCTAssertEqual(b.turns.map(\.userText), ["Where to go in winter?", "Something else entirely"])
        XCTAssertEqual(b.box, "First revision: skiing, as on this map", "the failed edit is not lost")
        XCTAssertEqual(b.boxImages, [picture.id])
        XCTAssertNil(b.editing, "it can't replace its question any more")
        XCTAssertNil(b.session.conversation.returnedEdit, "and is handed over once")
    }
}

// MARK: - D2: undo stays with the writing it was made on

@MainActor
final class UndoAcrossModesTests: XCTestCase {
    private var b: Bench!
    private let draft = "不要加糖，只要热牛奶。"

    override func setUp() async throws {
        b = Bench()
        await b.ready()
    }
    override func tearDown() async throws { b.close() }

    private var view: NSTextView { b.panel.composer.textView }
    private var mode: String { b.panel.debugState()["mode"] as? String ?? "?" }

    /// Typed as a keyboard types it, through the text view's own input, which is what undo records. Each call is a
    /// run of typing of its own: the main thread comes round between two of them, as it does between two keys.
    private func keyIn(_ s: String) async {
        view.insertText(s, replacementRange: view.selectedRange())
        view.breakUndoCoalescing()
        try? await Task.sleep(nanoseconds: 15_000_000)
    }

    /// Typed with an input method: the letters stand in the text as a word being composed, then the characters
    /// chosen take their place.
    private func compose(_ letters: String, into chosen: String) async {
        view.setMarkedText(letters, selectedRange: NSRange(location: (letters as NSString).length, length: 0), replacementRange: view.selectedRange())
        XCTAssertTrue(view.hasMarkedText())
        try? await Task.sleep(nanoseconds: 15_000_000)
        view.insertText(chosen, replacementRange: view.markedRange())
        XCTAssertFalse(view.hasMarkedText())
        view.breakUndoCoalescing()
        try? await Task.sleep(nanoseconds: 15_000_000)
    }

    /// ⌘Z and ⇧⌘Z as the window acts on them: the action goes to whatever has the keyboard, and on up from there.
    private func undo() { _ = b.panel.panel.firstResponder?.tryToPerform(Selector(("undo:")), with: nil) }
    private func redo() { _ = b.panel.panel.firstResponder?.tryToPerform(Selector(("redo:")), with: nil) }

    private func writeDraft() async {
        await keyIn("不要加糖，")
        await keyIn("只要热牛奶。")
        XCTAssertEqual(b.box, draft)
    }

    private enum Exit: CaseIterable { case escape, shortcut, open, click }

    private func leaveSearch(_ exit: Exit) async {
        switch exit {
        case .escape: await b.escape()
        case .shortcut: b.pressHistory()
        case .open: b.pressReturn()
        case .click:
            _ = await b.until { !((self.b.panel.debugState()["historyPending"] as? Bool) ?? false) }
            try? await Task.sleep(nanoseconds: 80_000_000)
            _ = await b.page("document.querySelector('#history .h-row').click()")
        }
        let back = await b.until { self.mode == "chat" }
        XCTAssertTrue(back, "\(exit): back at the chat")
    }

    private func savedDraft() -> String { b.cold().state.draft.text }

    /// The text view is what has the keyboard, and typing into it can be undone a run at a time: the ground the
    /// rest stands on.
    func testTypingInTheBoxCanBeUndoneAndRedone() async {
        XCTAssertTrue(b.panel.panel.firstResponder === view)
        await writeDraft()
        undo()
        XCTAssertEqual(b.box, "不要加糖，")
        redo()
        XCTAssertEqual(b.box, draft)
    }

    /// The review's steps, for each way back from the history, a search shorter and longer, typed directly and
    /// with an input method: the question being written comes back whole, and ⌘Z then takes back the last thing
    /// typed in it, not as many characters from its start as the search had.
    func testUndoAfterASearchTakesBackTheQuestionsOwnTyping() async {
        for exit in Exit.allCases {
            for (query, letters) in [("咖啡", nil), ("热牛奶", nil), ("咖啡", "ka fei")] as [(String, String?)] {
                b.close()
                b = Bench()
                await b.ready()
                await b.ask("咖啡和热牛奶怎么选？", answer: "看口味。")
                b.pressNewChat()
                await writeDraft()
                b.pressHistory()
                XCTAssertEqual(mode, "history")
                XCTAssertEqual(b.box, "", "the search starts empty")
                if let letters { await compose(letters, into: query) } else { await keyIn(query) }
                XCTAssertEqual(b.box, query)
                await leaveSearch(exit)
                let label = "\(exit), \(query)\(letters == nil ? "" : " composed")"
                XCTAssertEqual(b.box, draft, "\(label): the question is back as it was")

                undo()
                XCTAssertEqual(b.box, "不要加糖，", "\(label): ⌘Z takes back the question's last run of typing")
                guard b.box == "不要加糖，" else { continue }
                redo()
                XCTAssertEqual(b.box, draft, "\(label): ⇧⌘Z puts it back")
                redo()
                XCTAssertEqual(b.box, draft, "\(label): and there is nothing of the search to do again")
                undo(); undo()
                XCTAssertEqual(b.box, "", "\(label): undone to the start")
                undo()
                XCTAssertEqual(b.box, "", "\(label): and no further")
                redo(); redo()
                XCTAssertEqual(b.box, draft, label)
                XCTAssertEqual(savedDraft(), draft, "\(label): on disk too")
            }
        }
    }

    /// Undo and redo inside the search act on the search alone. Back at the question, ⇧⌘Z does not put the search
    /// words in front of it.
    func testUndoInTheSearchStaysInTheSearch() async {
        await writeDraft()
        b.pressHistory()
        await keyIn("咖啡")
        undo()
        XCTAssertEqual(b.box, "", "the search is undone")
        undo(); undo(); undo()
        XCTAssertEqual(b.box, "", "and ⌘Z goes no further back, into the question behind it")
        XCTAssertEqual(mode, "history")
        await leaveSearch(.escape)
        XCTAssertEqual(b.box, draft, "the question is untouched")
        redo()
        XCTAssertEqual(b.box, draft, "⇧⌘Z does not bring the search words into the question")
        undo()
        XCTAssertEqual(b.box, "不要加糖，")
        XCTAssertEqual(savedDraft(), draft, "what was saved when the history opened is the whole question")
    }

    /// A second look at the history starts with nothing to undo from the first.
    func testEachSearchStartsWithNothingToUndo() async {
        await writeDraft()
        b.pressHistory()
        await keyIn("咖啡")
        await leaveSearch(.shortcut)
        b.pressHistory()
        XCTAssertEqual(b.box, "")
        undo()
        XCTAssertEqual(b.box, "")
        redo()
        XCTAssertEqual(b.box, "")
        await keyIn("茶")
        undo()
        XCTAssertEqual(b.box, "")
        await leaveSearch(.escape)
        XCTAssertEqual(b.box, draft)
    }

    /// A word still being composed in the search when the list is left (a click on a row, or the window closing):
    /// it is not part of anything, and ⌘Z afterwards takes back the question's own typing.
    func testAWordBeingComposedInTheSearchIsDropped() async {
        for exit in ["row", "close"] {
            b.close()
            b = Bench()
            await b.ready()
            await b.ask("咖啡和热牛奶怎么选？", answer: "看口味。")
            b.pressNewChat()
            await writeDraft()
            b.pressHistory()
            _ = await b.until { !((self.b.panel.debugState()["historyPending"] as? Bool) ?? false) }
            try? await Task.sleep(nanoseconds: 80_000_000)
            view.setMarkedText("ka fei", selectedRange: NSRange(location: 6, length: 0), replacementRange: view.selectedRange())
            XCTAssertTrue(view.hasMarkedText())
            if exit == "row" {
                _ = await b.page("document.querySelector('#history .h-row').click()")
            } else {
                b.panel.showChat()      // what closing the window does first when it is not showing the chat
            }
            let back = await b.until { self.mode == "chat" }
            XCTAssertTrue(back, exit)
            XCTAssertEqual(b.box, draft, "\(exit): the question is back without the unfinished word")
            XCTAssertFalse(view.hasMarkedText(), "\(exit): and nothing is being composed in it")
            undo()
            XCTAssertEqual(b.box, "不要加糖，", exit)
            redo()
            XCTAssertEqual(b.box, draft, exit)
        }
    }

    /// Sending, and an edit begun or given up, put other writing in the box: what was typed before is not undone
    /// into it.
    func testUndoDoesNotReachIntoOtherWriting() async {
        await keyIn("第一个问题")
        StandIn.queue(events: Answer.events("第一个回答", .openai))
        b.pressReturn()
        await b.settle()
        XCTAssertEqual(b.box, "")
        undo()
        XCTAssertEqual(b.box, "", "nothing of the question that was sent comes back half")
        await keyIn("第二个问题写到一半")
        undo()
        XCTAssertEqual(b.box, "")
        undo()
        XCTAssertEqual(b.box, "")
        redo()
        XCTAssertEqual(b.box, "第二个问题写到一半")
        b.type("")
        b.pressUp()
        XCTAssertEqual(b.box, "第一个问题", "↑ edits the last question")
        undo()
        XCTAssertEqual(b.box, "第一个问题", "⌘Z does not cut into the question being edited")
        await keyIn("，改一下")
        await b.escape()
        XCTAssertEqual(b.box, "")
        undo()
        XCTAssertEqual(b.box, "", "nor bring part of a given-up edit back")
    }

    /// The key field is a field of its own: asking for a key and coming back leaves the question and its undo alone.
    func testAskingForAKeyLeavesTheQuestionsUndoAlone() async {
        await writeDraft()
        Keychain.standIn?[.claude] = nil
        b.pressTab()
        XCTAssertEqual(b.panel.debugState()["composerMode"] as? String, "key")
        b.pressTab(back: true)
        XCTAssertEqual(b.panel.debugState()["composerMode"] as? String, "chat")
        XCTAssertEqual(b.box, draft)
        undo()
        XCTAssertEqual(b.box, "不要加糖，")
        redo()
        XCTAssertEqual(b.box, draft)
    }
}

// MARK: - D3: Esc leaves the request for a key before the edit behind it

@MainActor
final class KeyRequestOverAnEditTests: XCTestCase {
    private var b: Bench!

    override func setUp() async throws {
        b = Bench()
        await b.ready()
    }
    override func tearDown() async throws { b.close() }

    private var composerMode: String { b.panel.debugState()["composerMode"] as? String ?? "?" }
    private var kept: (text: String, images: [String]) {
        let k = b.panel.debugState()["keptDraft"] as? [String: Any] ?? [:]
        return (k["text"] as? String ?? "?", k["images"] as? [String] ?? [])
    }

    /// A question and its answer from ChatGPT; ↑, half of it rewritten and a picture added; then Tab to Claude,
    /// which has no key: the bar asks for one.
    private func editBehindAKeyRequest() async -> (turn: UUID, picture: ImageRef) {
        await b.ask("Where to go in winter?", answer: "Original answer")
        let turn = b.turns[0].id
        b.pressUp()
        let picture = b.attach()
        b.type("Where to go in winter, with this m")
        Keychain.standIn?[.claude] = nil
        b.pressTab()
        XCTAssertEqual(b.panel.provider, .claude)
        XCTAssertEqual(composerMode, "key", "the bar asks for Claude's key")
        XCTAssertEqual(b.editing, turn, "the edit waits behind it")
        XCTAssertEqual(kept.text, "Where to go in winter, with this m")
        XCTAssertEqual(kept.images, [picture.id])
        return (turn, picture)
    }

    private func assertEditOnDisk(_ turn: UUID, _ picture: ImageRef, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let disk = b.cold()
        XCTAssertEqual(disk.state.draft.text, "Where to go in winter, with this m", label, file: file, line: line)
        XCTAssertEqual(disk.state.draft.images.map(\.id), [picture.id], label, file: file, line: line)
        XCTAssertEqual(disk.state.draft.editingTurn, turn, label, file: file, line: line)
        XCTAssertEqual(disk.state.draft.conversation, b.session.conversation.id, label, file: file, line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: disk.imageURL(picture.id).path), label, file: file, line: line)
    }

    /// The review's steps. The first Esc leaves the request for a key and goes back to the service that has one,
    /// with the edit as it was: text, picture, the question it edits, on screen and on disk. Only the second Esc
    /// gives the edit up.
    func testTheFirstEscLeavesTheKeyRequestAndKeepsTheEdit() async throws {
        let (turn, picture) = await editBehindAKeyRequest()
        try await Task.sleep(nanoseconds: 500_000_000)      // the pause in typing after which the draft is saved
        assertEditOnDisk(turn, picture, "while the key is asked for")
        b.type("not-a-real-key-half-typ")

        await b.escape()
        XCTAssertEqual(b.panel.provider, .openai, "back at the service that has a key")
        XCTAssertEqual(composerMode, "chat")
        XCTAssertEqual(b.box, "Where to go in winter, with this m", "the edit is back in the box")
        XCTAssertEqual(b.boxImages, [picture.id], "with its picture")
        XCTAssertEqual(b.editing, turn, "still an edit of the question")
        var marked = await b.markedOnPage()
        XCTAssertEqual(marked, [turn.uuidString], "and the page still marks the question as being edited")
        assertEditOnDisk(turn, picture, "after the first Esc")

        // Sent, it replaces the question, picture and all.
        let bytes = try XCTUnwrap(b.store.imageData(picture))
        StandIn.queue(events: Answer.events("Answer with the map", .openai))
        b.pressReturn()
        await b.settle()
        XCTAssertEqual(b.turns.map(\.userText), ["Where to go in winter, with this m"])
        XCTAssertEqual(b.turns[0].id, turn)
        XCTAssertEqual(attachedImages(StandIn.requests.last!), [bytes])

        // The key field starts empty the next time it is asked for.
        b.pressTab()
        XCTAssertEqual(composerMode, "key")
        XCTAssertEqual(b.box, "", "nothing typed for a key before is still in the field")
        await b.escape()
        XCTAssertEqual(composerMode, "chat")
        marked = await b.markedOnPage()
        XCTAssertEqual(marked, [])
    }

    /// The second Esc, on the edit now in view, gives it up as Esc on an edit always does.
    func testTheSecondEscGivesTheEditUp() async {
        let (turn, _) = await editBehindAKeyRequest()
        await b.escape()
        XCTAssertEqual(b.editing, turn)
        await b.escape()
        XCTAssertNil(b.editing)
        XCTAssertEqual(b.box, "")
        XCTAssertEqual(b.boxImages, [])
        XCTAssertEqual(b.cold().state.draft, Draft())
        b.pressUp()
        XCTAssertEqual(b.box, "Where to go in winter?", "↑ then offers the question as it stands")
    }

    /// No service has a key to go back to: Esc does not take the edit away either. It stays kept behind the
    /// request, on disk too, and is back in the box once a key is there.
    func testWithNoServiceToGoBackToTheEditStaysKept() async {
        let (turn, picture) = await editBehindAKeyRequest()
        Keychain.standIn = [:]
        await b.escape()
        XCTAssertEqual(composerMode, "key", "there is nowhere to go back to")
        XCTAssertEqual(b.editing, turn, "the edit is not given up unseen")
        XCTAssertEqual(kept.text, "Where to go in winter, with this m")
        XCTAssertEqual(kept.images, [picture.id])
        // (The window, which this bench never shows, saves the draft as it closes; here the pause in typing does.)
        try? await Task.sleep(nanoseconds: 500_000_000)
        assertEditOnDisk(turn, picture, "with no key anywhere")

        // A restart finds the same; with a key the edit is in the box again.
        b.restart()
        XCTAssertEqual(composerMode, "key")
        XCTAssertEqual(b.editing, turn)
        Keychain.standIn = [.openai: Bench.key, .claude: Bench.key, .gemini: Bench.key]
        b.pressTab(back: true)
        b.pressTab()
        XCTAssertEqual(composerMode, "chat")
        XCTAssertEqual(b.box, "Where to go in winter, with this m")
        XCTAssertEqual(b.boxImages, [picture.id])
        XCTAssertEqual(b.editing, turn)
    }

    // What stays as it was

    /// ⇧Tab back to the service with a key keeps the edit, as before.
    func testSteppingBackKeepsTheEdit() async {
        let (turn, picture) = await editBehindAKeyRequest()
        b.pressTab(back: true)
        XCTAssertEqual(b.panel.provider, .openai)
        XCTAssertEqual(b.box, "Where to go in winter, with this m")
        XCTAssertEqual(b.boxImages, [picture.id])
        XCTAssertEqual(b.editing, turn)
    }

    /// A question being written (not an edit) behind a request for a key: Esc goes back to it, as before.
    func testAQuestionBeingWrittenComesBackFromBehindAKeyRequest() async {
        b.type("Half a question")
        let picture = b.attach()
        Keychain.standIn?[.claude] = nil
        b.pressTab()
        XCTAssertEqual(composerMode, "key")
        await b.escape()
        XCTAssertEqual(b.panel.provider, .openai)
        XCTAssertEqual(b.box, "Half a question")
        XCTAssertEqual(b.boxImages, [picture.id])
        XCTAssertNil(b.editing)
    }

    /// Esc on an edit in view, with no request for a key in the way, gives it up at once, as before.
    func testEscOnAnEditInViewGivesItUp() async {
        await b.ask("Where to go in winter?", answer: "Original answer")
        b.pressUp()
        b.type("Changed")
        await b.escape()
        XCTAssertNil(b.editing)
        XCTAssertEqual(b.box, "")
    }
}

// MARK: - D4: the history follows a chat that changes while it is listed

@MainActor
final class HistoryFollowsChangesTests: XCTestCase {
    private var b: Bench!

    override func setUp() async throws {
        b = Bench()
        await b.ready()
    }
    override func tearDown() async throws { b.close() }

    private var mode: String { b.panel.debugState()["mode"] as? String ?? "?" }
    private var generation: Int { b.panel.debugState()["historyGen"] as? Int ?? -1 }

    /// What the page lists: each row's title and second line, which row is drawn as selected (-1: none), the line
    /// of an empty list, and how far the list is scrolled.
    private struct Listed: Equatable {
        var titles: [String] = []
        var previews: [String] = []
        var selected = -1
        var empty = ""
        var problem = ""
        var y = 0
    }
    private func listed() async -> Listed {
        let js = """
            JSON.stringify((() => { const rows = [...document.querySelectorAll('#history .h-row')];
              const e = document.querySelector('#history .h-empty'), p = document.querySelector('#history .h-problem');
              return { titles: rows.map(r => r.querySelector('.h-title').textContent),
                       previews: rows.map(r => r.querySelector('.h-preview') ? r.querySelector('.h-preview').textContent : ''),
                       selected: rows.findIndex(r => r.classList.contains('sel')), empty: e ? e.textContent : '',
                       problem: p ? p.textContent : '', y: Math.round(window.scrollY) }; })())
            """
        guard let s = await b.page(js) as? String, let v = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] else { return Listed() }
        return Listed(titles: v["titles"] as? [String] ?? [], previews: v["previews"] as? [String] ?? [], selected: v["selected"] as? Int ?? -9,
                      empty: v["empty"] as? String ?? "", problem: v["problem"] as? String ?? "", y: v["y"] as? Int ?? -1)
    }
    /// Waits for the list to be as asked (a search answers a moment later).
    private func listed(_ timeout: TimeInterval = 4, until ok: (Listed) -> Bool) async -> Listed {
        var l = await listed()
        let end = Date().addingTimeInterval(timeout)
        while !ok(l), Date() < end {
            try? await Task.sleep(nanoseconds: 40_000_000)
            l = await listed()
        }
        return l
    }
    private func pause(_ seconds: TimeInterval = 0.3) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    /// A chat of one question, "讨论旅行"; ↑, the question becomes "夏天去海边" and is sent; its answer takes a while.
    private func editBeingAnswered(delay: TimeInterval = 0.8) async -> UUID {
        await b.ask("讨论旅行", answer: "可以先定预算，再选目的地。")
        let id = b.session.conversation.id
        b.pressUp()
        b.type("夏天去海边")
        StandIn.queue(events: Answer.events("记得带防晒霜和泳衣。", .openai), delay: delay)
        b.pressReturn()
        await b.sent(StandIn.requests.count)
        XCTAssertTrue(b.session.isStreaming)
        return id
    }

    /// The review's steps. The old title is searched for while the edit is being answered; when the answer ends the
    /// chat is no longer one that search finds, and the list says so. ⌘⌫ and Return then have nothing to act on:
    /// the chat, with its new content, stays.
    func testARowThatNoLongerMatchesLeavesTheList() async {
        let id = await editBeingAnswered()
        b.pressHistory()
        b.type("讨论旅行")
        var l = await listed { $0.titles == ["讨论旅行"] }
        XCTAssertEqual(l.titles, ["讨论旅行"], "while the edit is being answered, the chat is listed as it is on disk")
        XCTAssertEqual(l.previews, ["可以先定预算，再选目的地。"])
        XCTAssertEqual(l.selected, 0)

        await b.settle()
        l = await listed { $0.titles.isEmpty }
        XCTAssertEqual(l.titles, [], "the search no longer finds the chat, and the list no longer shows it")
        XCTAssertEqual(l.empty, "No matches")
        XCTAssertEqual(b.box, "讨论旅行", "the search itself is as typed")

        b.pressTrash()
        await pause()
        b.pressReturn()
        await pause()
        XCTAssertEqual(mode, "history", "Return opens nothing")
        let disk = b.cold()
        XCTAssertEqual(disk.conversation(id)?.turns.map(\.userText), ["夏天去海边"], "⌘⌫ removed nothing: the chat is there as it now is")
        XCTAssertEqual(disk.conversation(id)?.turns.map(\.answer), ["记得带防晒霜和泳衣。"])
        XCTAssertEqual(disk.index.map(\.title), ["夏天去海边"])
    }

    /// The other way round: words of the answer that is on its way find nothing yet; when the answer ends the chat
    /// is listed, first and selected, without the search being typed again.
    func testAChatTheSearchNowFindsEntersTheList() async {
        let id = await editBeingAnswered()
        b.pressNewChat()
        b.pressHistory()
        b.type("防晒霜")
        var l = await listed { $0.empty == "No matches" }
        XCTAssertEqual(l.empty, "No matches")
        XCTAssertEqual(l.titles, [])

        _ = await b.until(6) { !self.b.session.isBusy }
        l = await listed { $0.titles == ["夏天去海边"] }
        XCTAssertEqual(l.titles, ["夏天去海边"], "found once it is there")
        XCTAssertEqual(l.previews, ["记得带防晒霜和泳衣。"])
        XCTAssertEqual(l.selected, 0, "the first hit of a list that had none is selected, as after typing")
        XCTAssertEqual(l.empty, "")
        b.pressReturn()
        let opened = await b.until { self.mode == "chat" }
        XCTAssertTrue(opened)
        XCTAssertEqual(b.session.conversation.id, id)
    }

    /// The row selected leaves the list and others stay: none of them is selected in its place, so ⌘⌫ and Return
    /// do not land on a neighbour. Chosen again, a row is acted on as usual.
    func testTheSelectionDoesNotMoveOntoANeighbour() async {
        await b.ask("旅行清单", answer: "护照、充电器。")
        let neighbour = b.session.conversation.id
        b.pressNewChat()
        let id = await editBeingAnswered()
        b.pressHistory()
        b.type("旅行")
        var l = await listed { $0.titles.count == 2 }
        XCTAssertEqual(l.titles, ["讨论旅行", "旅行清单"])
        XCTAssertEqual(l.selected, 0)

        await b.settle()
        l = await listed { $0.titles == ["旅行清单"] }
        XCTAssertEqual(l.titles, ["旅行清单"])
        XCTAssertEqual(l.selected, -1, "no row is selected in place of the one that left")
        b.pressTrash()
        await pause()
        XCTAssertNotNil(b.cold().conversation(neighbour), "⌘⌫ does not remove the neighbour")
        b.pressReturn()
        await pause()
        XCTAssertEqual(mode, "history", "and Return does not open it")

        b.press(125)        // ↓ chooses the first row
        l = await listed { $0.selected == 0 }
        XCTAssertEqual(l.selected, 0)
        b.pressTrash()
        l = await listed { $0.titles.isEmpty }
        XCTAssertEqual(l.titles, [])
        let disk = b.cold()
        XCTAssertNil(disk.conversation(neighbour), "chosen, it is removed as usual")
        XCTAssertEqual(disk.conversation(id)?.turns.map(\.userText), ["夏天去海边"])
    }

    /// Another row is selected when a chat changes: the selection stays on the same chat, the changed row shows its
    /// new second line, and ⌘⌫ removes the chat that was selected.
    func testTheSelectedChatStaysSelectedWhenAnotherChanges() async {
        await b.ask("第一个话题", answer: "回答一")
        let first = b.session.conversation.id
        b.pressNewChat()
        await b.ask("第二个话题", answer: "回答二")
        let second = b.session.conversation.id
        StandIn.queue(events: Answer.events("重新写的回答二", .openai), delay: 0.8)
        b.pressRetry()
        await b.sent(3)
        b.pressHistory()
        var l = await listed { $0.titles.count == 2 }
        XCTAssertEqual(l.titles, ["第二个话题", "第一个话题"])
        XCTAssertEqual(l.previews, ["回答二", "回答一"])
        b.press(125)
        l = await listed { $0.selected == 1 }
        XCTAssertEqual(l.selected, 1)

        await b.settle()
        l = await listed { $0.previews.first == "重新写的回答二" }
        XCTAssertEqual(l.previews, ["重新写的回答二", "回答一"], "the row of the chat that changed says what it now holds")
        XCTAssertEqual(l.selected, 1, "the selection is where it was, on the same chat")
        b.pressTrash()
        l = await listed { $0.titles.count == 1 }
        XCTAssertEqual(l.titles, ["第二个话题"])
        let disk = b.cold()
        XCTAssertNil(disk.conversation(first))
        XCTAssertEqual(disk.conversation(second)?.turns.map(\.answer), ["重新写的回答二"])
    }

    /// The selected row itself changes under the selection: it stays selected, shows what the chat now holds, and
    /// a ⌘⌫ that comes in the same moment, aimed at what the row said before, is refused once. After that the row
    /// is removed as usual.
    func testARowThatChangedAMomentAgoIsNotRemovedByAPressAlreadyOnItsWay() async {
        await b.ask("第二个话题", answer: "回答二")
        let id = b.session.conversation.id
        StandIn.queue(events: Answer.events("重新写的回答二", .openai), delay: 0.8)
        b.pressRetry()
        await b.sent(2)
        b.pressHistory()
        var l = await listed { $0.titles.count == 1 }
        XCTAssertEqual(l.previews, ["回答二"])
        XCTAssertEqual(l.selected, 0)

        await b.settle()
        l = await listed { $0.previews == ["重新写的回答二"] }
        XCTAssertEqual(l.previews, ["重新写的回答二"])
        XCTAssertEqual(l.selected, 0)
        let beeps = Bench.beeps
        b.pressTrash()
        await pause()
        XCTAssertNotNil(b.cold().conversation(id), "the press that was aimed at the row as it was removes nothing")
        XCTAssertEqual(Bench.beeps, beeps + 1, "and says so")
        await pause(0.8)
        b.pressTrash()
        l = await listed { $0.titles.isEmpty }
        XCTAssertNil(b.cold().conversation(id), "once the row has been there to read, ⌘⌫ removes it")
    }

    /// A chat answered behind another one (⌘N while it is written): its row follows too.
    func testAChatAnsweredInTheBackgroundIsFollowed() async {
        await b.ask("旧话题", answer: "旧回答")
        b.pressNewChat()
        StandIn.queue(events: Answer.events("记得带防晒霜和泳衣。", .openai), delay: 0.8)
        b.type("海边攻略")
        b.pressReturn()
        await b.sent(2)
        let id = b.session.conversation.id
        b.pressNewChat()
        XCTAssertNotEqual(b.session.conversation.id, id, "the chat being answered is no longer the one on screen")
        b.pressHistory()
        var l = await listed { $0.titles.count == 2 }
        XCTAssertEqual(l.titles, ["海边攻略", "旧话题"])
        XCTAssertEqual(l.previews, ["", "旧回答"], "nothing of the answer yet")

        _ = await b.until(6) { !self.b.session.isBusy }
        l = await listed { $0.previews.first == "记得带防晒霜和泳衣。" }
        XCTAssertEqual(l.previews, ["记得带防晒霜和泳衣。", "旧回答"])
        XCTAssertEqual(l.selected, 0)

        // And a search for its words finds it without being typed again.
        b.pressHistory()
        b.pressNewChat()
        StandIn.queue(events: Answer.events("山里早晚凉，带件外套。", .openai), delay: 0.8)
        b.type("进山攻略")
        b.pressReturn()
        await b.sent(3)
        b.pressNewChat()
        b.pressHistory()
        b.type("外套")
        l = await listed { $0.empty == "No matches" }
        XCTAssertEqual(l.empty, "No matches")
        _ = await b.until(6) { !self.b.session.isBusy }
        l = await listed { $0.titles == ["进山攻略"] }
        XCTAssertEqual(l.titles, ["进山攻略"])
    }

    /// A click and a "Try again" that left the list as it was before the change are not acted on after it.
    func testAClickOrRetryFromTheListAsItWasIsDropped() async {
        let id = await editBeingAnswered()
        b.pressHistory()
        var l = await listed { $0.titles == ["讨论旅行"] }
        XCTAssertEqual(l.titles, ["讨论旅行"])
        let before = generation
        await b.settle()
        l = await listed { $0.titles == ["夏天去海边"] }
        XCTAssertEqual(l.titles, ["夏天去海边"], "the list shows the chat as it now is")
        XCTAssertNotEqual(generation, before, "and is a list of its own")

        b.panel.transcript.onMessage?("historyRetry", ["id": id.uuidString, "gen": before, "action": "trash"])
        b.panel.transcript.onMessage?("historyOpen", ["id": id.uuidString, "gen": before])
        await pause()
        XCTAssertEqual(mode, "history", "the click from the earlier list opens nothing")
        XCTAssertEqual(b.cold().conversation(id)?.turns.map(\.userText), ["夏天去海边"], "and the retry removes nothing")
    }

    /// A row that says it could not be moved to the Trash: when its chat changes, the remark (and its "Try again")
    /// goes, since it was about the chat as it was; when another chat changes, it stays.
    func testARemarkOnARowIsForTheChatAsItWas() async {
        await b.ask("别的话题", answer: "别的回答")
        let other = b.session.conversation.id
        b.pressNewChat()
        let id = await editBeingAnswered(delay: 1.2)
        b.pressHistory()
        var l = await listed { $0.titles.count == 2 }
        XCTAssertEqual(l.titles, ["讨论旅行", "别的话题"])

        // The second row can't be removed just now.
        b.store.discard = { _ in false }
        b.press(125)
        l = await listed { $0.selected == 1 }
        b.pressTrash()
        l = await listed { !$0.problem.isEmpty }
        XCTAssertEqual(l.problem, "Couldn't move this chat to the Trash. Try again")

        // The first row's chat changes: the remark on the second, which is as it was, stays, and its retry works.
        await b.settle()
        l = await listed { $0.titles.first == "夏天去海边" }
        XCTAssertEqual(l.titles, ["夏天去海边", "别的话题"])
        XCTAssertEqual(l.problem, "Couldn't move this chat to the Trash. Try again", "the remark about an unchanged chat stays")
        XCTAssertEqual(l.selected, 1)
        b.store.discard = { (try? FileManager.default.removeItem(at: $0)) != nil }
        _ = await b.page("document.querySelector('#history .h-retry').click()")
        l = await listed { $0.titles.count == 1 }
        XCTAssertEqual(l.titles, ["夏天去海边"])
        XCTAssertNil(b.cold().conversation(other))
        XCTAssertNotNil(b.cold().conversation(id))
    }

    /// A long list that has been lengthened and scrolled stays as long and where it is when a chat changes.
    func testALongListKeepsItsLengthAndPlace() async {
        let start = Date().addingTimeInterval(-400 * 60)
        for i in 1...320 {
            var c = PromptBuilder.newConversation()
            var t = Turn(userText: "Sample \(i)")
            t.answer = "Answer \(i)"
            t.status = .completed
            c.title = "Sample \(i)"
            c.turns = [t]
            c.updated = start.addingTimeInterval(Double(i) * 60)
            b.store.save(c, sync: true)
        }
        await b.drain()
        StandIn.queue(events: Answer.events("记得带防晒霜和泳衣。", .openai), delay: 1.2)
        b.type("海边攻略")
        b.pressReturn()
        await b.sent(1)
        b.pressHistory()
        var l = await listed { $0.titles.count == 300 }
        XCTAssertEqual(l.titles.count, 300)
        _ = await b.page("document.querySelector('#history .h-more').click()")
        l = await listed { $0.titles.count == 321 }
        XCTAssertEqual(l.titles.count, 321)
        for _ in 0..<5 { b.press(125) }
        _ = await b.page("window.scrollTo(0, 4000)")
        l = await listed { $0.y == 4000 && $0.selected == 5 }
        XCTAssertEqual(l.y, 4000)
        XCTAssertEqual(l.selected, 5)
        let selected = l.titles[5]

        await b.settle()
        l = await listed { $0.previews.first == "记得带防晒霜和泳衣。" }
        XCTAssertEqual(l.previews.first, "记得带防晒霜和泳衣。")
        XCTAssertEqual(l.titles.count, 321, "as many rows as before")
        XCTAssertEqual(l.y, 4000, "scrolled to where it was")
        XCTAssertEqual(l.selected, 5)
        XCTAssertEqual(l.titles[5], selected, "the same chat selected")
    }
}

// MARK: - D5: a state file that could not be read at launch is not written over

/// The folder a launch reads, with its state file made unreadable, changed or damaged between launches. A store of
/// its own stands for each launch; what a later one reads is what is really on disk.
@MainActor
final class UnreadableStateTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUp() async throws {
        root = fm.temporaryDirectory.appendingPathComponent("AskUnread-" + UUID().uuidString)
    }
    override func tearDown() async throws {
        readable(true)
        try? fm.removeItem(at: root)
    }

    private var stateURL: URL { root.appendingPathComponent("state.json") }
    private func launch() -> Store {
        let s = Store(root: root)
        s.discard = { (try? FileManager.default.removeItem(at: $0)) != nil }
        return s
    }
    private func readable(_ on: Bool) {
        try? fm.setAttributes([.posixPermissions: on ? 0o644 : 0o000], ofItemAtPath: stateURL.path)
    }
    /// A clean-up of unused pictures, waited for.
    private func sweep(_ s: Store) {
        s.sweepImages(attached: [])
        _ = s.conversation(UUID())
    }
    private func exists(_ ref: ImageRef) -> Bool { fm.fileExists(atPath: root.appendingPathComponent("Images/" + ref.id).path) }

    /// What the user left: a question half written with a picture attached three minutes ago, Claude chosen, and a
    /// chat open; all of it saved.
    private func leaveADraft() throws -> (draft: Draft, picture: ImageRef, chat: UUID) {
        let first = launch()
        let ref = try XCTUnwrap(first.saveImage(Bench.png(3), mime: "image/png", width: 24, height: 24))
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-180)], ofItemAtPath: first.imageURL(ref.id).path)
        var c = PromptBuilder.newConversation()
        var t = Turn(userText: "Earlier question")
        t.answer = "Earlier answer"
        t.status = .completed
        c.title = "Earlier question"
        c.turns = [t]
        first.save(c, sync: true)
        let draft = Draft(text: "写到一半的问题", images: [ref])
        first.state.draft = draft
        first.state.provider = .claude
        first.state.currentConversation = c.id
        first.state.scrollY = 120
        first.saveState()
        XCTAssertTrue(first.flush())
        return (draft, ref, c.id)
    }

    /// The review's steps. The file can't be read while the store is made, and can again afterwards. Nothing the
    /// app then writes by itself (the window closing, a quit) puts an empty state over it; the pictures stay
    /// through every clean-up; the next launch, and this one, have the draft back.
    func testAFileUnreadableAtLaunchIsReadAgainBeforeAnythingIsWritten() throws {
        let (draft, picture, chat) = try leaveADraft()
        readable(false)
        let second = launch()
        readable(true)
        sweep(second)
        XCTAssertTrue(exists(picture), "the first clean-up keeps the picture")

        XCTAssertTrue(second.flush(), "the window closes, or the app quits")
        sweep(second)
        sweep(second)
        XCTAssertTrue(exists(picture), "later clean-ups keep it too")
        XCTAssertEqual(second.state.draft, draft, "the launch that could not read the draft has it now")
        XCTAssertEqual(second.state.provider, .claude)
        XCTAssertEqual(second.state.currentConversation, chat)

        let third = launch()
        XCTAssertEqual(third.state.draft, draft, "the next launch reads the draft back")
        XCTAssertEqual(third.state.provider, .claude)
        XCTAssertEqual(third.state.currentConversation, chat)
        XCTAssertEqual(third.state.scrollY, 120)
        sweep(third)
        XCTAssertTrue(exists(picture))
    }

    /// The file stays unreadable: nothing is written over it, the store says that not everything is on disk, and
    /// no picture is cleaned up. Readable again later, it is the file it was.
    func testWhileTheFileStaysUnreadableItIsLeftAlone() throws {
        let (draft, picture, _) = try leaveADraft()
        let original = try Data(contentsOf: stateURL)
        readable(false)
        let second = launch()
        second.state.scrollY = 12
        second.saveState()
        XCTAssertFalse(second.flush(), "not everything is on disk, and the store says so")
        sweep(second)
        sweep(second)
        readable(true)
        XCTAssertEqual(try Data(contentsOf: stateURL), original, "the file is as it was")
        XCTAssertTrue(exists(picture))
        XCTAssertEqual(launch().state.draft, draft)
    }

    /// Something was written in the box before the file could be read again: both are kept. The newer writing is
    /// the draft; the one read back waits behind it, pictures and all, and is the draft once the newer one is gone.
    func testADraftReadBackUnderNewerWritingWaitsBehindIt() throws {
        let (draft, picture, _) = try leaveADraft()
        readable(false)
        let second = launch()
        second.state.draft = Draft(text: "新写的问题")
        readable(true)
        second.saveState()
        XCTAssertTrue(second.flush())
        sweep(second)
        sweep(second)
        XCTAssertTrue(exists(picture), "the picture of the draft read back is kept")
        XCTAssertEqual(second.state.draft.text, "新写的问题")

        let third = launch()
        XCTAssertEqual(third.state.draft.text, "新写的问题", "the newer writing is the draft")
        sweep(third)
        XCTAssertTrue(exists(picture))
        // The newer one is sent (or deleted): the next launch has the earlier one back.
        third.state.draft = Draft()
        third.saveState()
        XCTAssertTrue(third.flush())
        sweep(third)
        XCTAssertTrue(exists(picture))
        XCTAssertEqual(launch().state.draft, draft, "then the earlier draft is the draft again")
    }

    /// A service name this version does not know (a file from a later version, say) does not cost the rest of the
    /// file: the draft, its picture and the chat that was open are read.
    func testAnUnknownServiceNameDoesNotCostTheDraft() throws {
        let (draft, picture, chat) = try leaveADraft()
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as? [String: Any])
        obj["provider"] = "a-service-from-later"
        try JSONSerialization.data(withJSONObject: obj).write(to: stateURL)

        let second = launch()
        XCTAssertEqual(second.state.draft, draft)
        XCTAssertEqual(second.state.currentConversation, chat)
        XCTAssertNil(second.state.provider, "the service falls back to the first one")
        XCTAssertTrue(second.flush())
        sweep(second)
        sweep(second)
        XCTAssertTrue(exists(picture))
        XCTAssertEqual(launch().state.draft, draft)
    }

    /// A file that is not JSON any more (cut off, here) can't be read by any launch. It is not written over all the
    /// same: before the first new state is written it is put aside whole, and the pictures it names stay.
    func testADamagedFileIsPutAsideWholeWithItsPictures() throws {
        let (_, picture, _) = try leaveADraft()
        let damaged = Data(#"{"draft":{"text":"写到一半的问题","images":[{"id":"\#(picture.id)","mime":"image/png","wid"#.utf8)
        try damaged.write(to: stateURL)

        let second = launch()
        XCTAssertEqual(second.state.draft, Draft(), "nothing of it can be read")
        sweep(second)
        XCTAssertTrue(exists(picture))
        second.state.draft = Draft(text: "新写的问题")
        second.saveState()
        XCTAssertTrue(second.flush())
        sweep(second)
        sweep(second)
        XCTAssertTrue(exists(picture), "the picture the damaged file names is kept with it")
        let aside = try fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("state.damaged") }
        XCTAssertEqual(aside.count, 1, "the damaged file is put aside: \(aside)")
        if let name = aside.first { XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), damaged, "as it was") }

        let third = launch()
        XCTAssertEqual(third.state.draft.text, "新写的问题")
        sweep(third)
        XCTAssertTrue(exists(picture), "also for later launches")
    }
}

// MARK: - D5: with a new chat the bar is all there is of the window, and it says what is not saved

@MainActor
final class UnsavedOnTheBarTests: XCTestCase {
    private var b: Bench!

    override func setUp() async throws {
        b = Bench()
        await b.ready()
    }
    override func tearDown() async throws { b.close() }

    /// Where the bar's mark is, in the bar; nil while it is not showing.
    private var mark: NSRect? {
        let s = b.panel.composer.debugGeometry()["unsavedMark"] as? String ?? ""
        return s.isEmpty ? nil : NSRectFromString(s)
    }
    private var barOnly: Bool { b.panel.debugState()["full"] as? Bool == false }
    private func savedDraft() -> String { Store(root: b.dir).state.draft.text }

    /// The review's steps: a new chat (the bar alone), and the draft can't be written. The note is in the page, and
    /// none of the page shows. The bar itself says it, in its own margin, and stops saying it once the draft is saved.
    func testWithOnlyTheBarShowingTheBarSaysWhatIsNotSaved() async throws {
        b.type("第一版")
        try await Task.sleep(nanoseconds: 500_000_000)
        await b.drain()
        XCTAssertNil(mark, "saved: nothing to say")
        XCTAssertEqual(savedDraft(), "第一版")

        b.lock("state.json")
        b.type("第二版，写不进磁盘")
        try await Task.sleep(nanoseconds: 500_000_000)
        await b.drain()
        XCTAssertTrue(barOnly, "only the bar shows")
        let note = await b.saveNote()
        XCTAssertTrue(note.contains("your draft"), "the page has the note: \(note)")
        let m = try XCTUnwrap(mark, "the bar says it too")
        let bar = b.panel.composer.bounds
        XCTAssertTrue(bar.contains(m), "inside the bar: \(m) in \(bar)")
        let text = NSRectFromString(b.panel.composer.debugGeometry()["scroll"] as? String ?? "")
        XCTAssertLessThanOrEqual(m.maxX, text.minX, "in the margin, not over the text")
        XCTAssertEqual(m.midY, text.minY + (b.panel.composer.debugGeometry()["lineHeight"] as? CGFloat ?? 0) / 2, accuracy: 1.5, "level with the first line")
        XCTAssertEqual(savedDraft(), "第一版", "the file has the earlier draft")

        // The text keeps its column: nothing moved when the mark came.
        XCTAssertEqual(text.minX, 20)

        b.unlock("state.json")
        b.type("第三版")
        try await Task.sleep(nanoseconds: 500_000_000)
        await b.drain()
        XCTAssertNil(mark, "saved again: the mark is gone")
        XCTAssertEqual(savedDraft(), "第三版")
    }

    /// The mark is there whatever the bar shows: a question under a chat, a search, a request for a key.
    func testTheMarkStaysThroughEveryStateOfTheBar() async throws {
        await b.ask("Earlier question", answer: "Earlier answer")
        b.lock("state.json")
        b.type("写不进磁盘")
        try await Task.sleep(nanoseconds: 500_000_000)
        await b.drain()
        XCTAssertFalse(barOnly)
        XCTAssertNotNil(mark, "under a chat")
        let note = await b.saveNote()
        XCTAssertTrue(note.contains("your draft"), "and the page says what: \(note)")

        b.pressHistory()
        await b.drain()
        XCTAssertNotNil(mark, "in the search")
        b.pressHistory()
        Keychain.standIn?[.claude] = nil
        b.pressTab()
        await b.drain()
        XCTAssertEqual("\(b.panel.composer.mode)", "key")
        XCTAssertNotNil(mark, "behind a request for a key")
        b.pressTab(back: true)
        XCTAssertEqual(b.box, "写不进磁盘")
    }

    /// ⌘S tries again at once, without waiting for the next change.
    func testCommandSTriesAgain() async throws {
        b.store.flush()     // the file is there, to be locked
        b.lock("state.json")
        b.type("写不进磁盘")
        try await Task.sleep(nanoseconds: 500_000_000)
        await b.drain()
        XCTAssertNotNil(mark)
        b.press(1, .command, chars: "s")
        await b.drain()
        XCTAssertNotNil(mark, "still refused: still said")

        b.unlock("state.json")
        b.press(1, .command, chars: "s")
        let saved = await b.until { self.mark == nil }
        XCTAssertTrue(saved, "saved by ⌘S, and the mark is gone")
        XCTAssertEqual(savedDraft(), "写不进磁盘")
        XCTAssertEqual(b.box, "写不进磁盘", "the box is as it was")
    }
}

// MARK: - D5: quit asks before it loses something

@MainActor
final class QuitWithUnsavedWorkTests: XCTestCase {
    private var b: Bench!
    private var asked: [String] = []

    override func setUp() async throws {
        b = Bench()
        asked = []
        b.store.flush()
    }
    override func tearDown() async throws { b.close() }

    private func quit(_ answers: [PanelController.QuitAnswer], before: (() -> Void)? = nil) -> Bool {
        var left = answers
        return b.panel.readyToQuit { what in
            self.asked.append(what)
            before?()
            XCTAssertFalse(left.isEmpty, "asked more often than expected: \(self.asked)")
            return left.isEmpty ? .quit : left.removeFirst()
        }
    }

    /// Everything is on disk: the app goes, and nobody is asked.
    func testQuitGoesAheadWhenEverythingIsSaved() async throws {
        await b.ask("Question", answer: "Answer")
        b.type("写到一半")
        XCTAssertTrue(quit([]))
        XCTAssertEqual(asked, [])
        XCTAssertEqual(Store(root: b.dir).state.draft.text, "写到一半")
    }

    /// The review's case: the draft can't be written, and the quit used to go ahead with the result ignored; the
    /// next launch then had the older draft. Now the user is asked. Staying keeps the app and what is in the box.
    func testQuitAsksWhenTheDraftCannotBeWritten() async throws {
        b.type("较早的草稿")
        XCTAssertTrue(quit([]))
        b.lock("state.json")
        b.type("后来的草稿，写不进磁盘")
        XCTAssertFalse(quit([.stay]), "the app stays")
        XCTAssertEqual(asked, ["your draft"])
        XCTAssertEqual(b.box, "后来的草稿，写不进磁盘")
        XCTAssertTrue(b.panel.composer.unsaved, "and the bar says what the matter is")
        XCTAssertEqual(Store(root: b.dir).state.draft.text, "较早的草稿")

        // The disk allows it again: the next quit saves and goes.
        b.unlock("state.json")
        XCTAssertTrue(quit([]))
        XCTAssertEqual(asked, ["your draft"], "not asked again")
        XCTAssertEqual(Store(root: b.dir).state.draft.text, "后来的草稿，写不进磁盘")
    }

    /// "Try again" after the cause is gone saves, and the app goes.
    func testTryAgainSavesOnceTheDiskAllowsIt() async throws {
        b.lock("state.json")
        b.type("写不进磁盘")
        XCTAssertTrue(quit([.tryAgain], before: { self.b.unlock("state.json") }))
        XCTAssertEqual(asked, ["your draft"])
        XCTAssertEqual(Store(root: b.dir).state.draft.text, "写不进磁盘")
    }

    /// "Try again" while the cause is still there asks again; quitting without it is then the user's own decision.
    func testQuittingWithoutItIsTheUsersDecision() async throws {
        b.type("较早的草稿")
        XCTAssertTrue(quit([]))
        b.lock("state.json")
        b.type("写不进磁盘")
        XCTAssertTrue(quit([.tryAgain, .quit]))
        XCTAssertEqual(asked, ["your draft", "your draft"])
        XCTAssertEqual(Store(root: b.dir).state.draft.text, "较早的草稿", "what the next launch finds")
    }

    /// A chat whose latest version is not in its file is named too.
    func testQuitAsksAboutAChatThatIsNotOnDisk() async throws {
        await b.ask("Question", answer: "First answer")
        await b.drain()
        let name = "Conversations/" + b.session.conversation.id.uuidString + ".json"
        b.lock(name)
        await b.ask("Follow-up", answer: "Second answer")
        XCTAssertFalse(quit([.stay]))
        XCTAssertEqual(asked, ["a chat"])
        b.type("还有一句")
        b.lock("state.json")
        XCTAssertFalse(quit([.stay]))
        XCTAssertEqual(asked, ["a chat", "a chat and your draft"])
        b.unlock(name)
        b.unlock("state.json")
        XCTAssertTrue(quit([]))
        let cold = Store(root: b.dir)
        XCTAssertEqual(cold.conversation(b.session.conversation.id)?.turns.count, 2)
        XCTAssertEqual(cold.state.draft.text, "还有一句")
    }

    /// What nobody would miss is not asked about: where the chat was scrolled to, which service was chosen, the
    /// history list (made again from the chats), a box emptied since the draft was saved.
    func testQuitDoesNotAskAboutWhatNobodyWouldMiss() async throws {
        await b.ask("Question", answer: "Answer")
        b.type("草稿")
        XCTAssertTrue(quit([]))
        b.lock("state.json")
        b.lock("index.json")
        b.store.state.scrollY = 40
        b.choose(.claude)
        XCTAssertTrue(quit([]), "service and scroll position")
        b.type("")
        XCTAssertTrue(quit([]), "an emptied box")
        XCTAssertEqual(asked, [])
    }
}

// MARK: - D5: the window and a state file read after launch

@MainActor
final class StateReadLateTests: XCTestCase {
    private var b: Bench!
    private let fm = FileManager.default

    override func setUp() async throws { b = Bench() }
    override func tearDown() async throws {
        readable(true)
        b.close()
    }

    private var stateURL: URL { b.dir.appendingPathComponent("state.json") }
    private func readable(_ on: Bool) {
        try? fm.setAttributes([.posixPermissions: on ? 0o644 : 0o000], ofItemAtPath: stateURL.path)
    }
    private func exists(_ name: String) -> Bool { fm.fileExists(atPath: b.dir.appendingPathComponent("Images/" + name).path) }
    /// Clean-ups as the window asks for them when it closes, waited for.
    private func sweepTwice() {
        for _ in 0..<2 {
            b.store.sweepImages(attached: Set(b.boxImages))
            _ = b.store.conversation(UUID())
        }
    }
    /// The picture was attached minutes ago, as far as a clean-up can tell.
    private func age(_ name: String) throws {
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-180)], ofItemAtPath: b.dir.appendingPathComponent("Images/" + name).path)
    }

    /// What the user left: a chat with Claude open, and a question half written with a picture. The app is quit,
    /// and the next launch can't read the state file.
    private func leaveAndRelaunchUnread() async throws -> (chat: UUID, picture: String) {
        b.choose(.claude)
        await b.ask("Earlier question", answer: "Earlier answer", .claude)
        let chat = b.session.conversation.id
        b.type("写到一半的问题")
        let picture = b.attach(Bench.png(5)).id
        try age(picture)
        b.quit()
        readable(false)
        b.launch()
        await b.ready()
        return (chat, picture)
    }

    /// The review's steps, at the window: unreadable when the app starts, readable by the time the window is
    /// called. The window comes up as it was left; quit, the next launch and two clean-ups change nothing.
    func testWhatWasLeftIsThereWhenTheWindowComesUp() async throws {
        let (chat, picture) = try await leaveAndRelaunchUnread()
        XCTAssertEqual(b.box, "", "the launch could read nothing")
        XCTAssertEqual(b.panel.provider, .openai)
        XCTAssertTrue(b.turns.isEmpty)
        XCTAssertEqual(b.panel.debugState()["stateUnread"] as? Bool, true)
        sweepTwice()
        XCTAssertTrue(exists(picture))

        readable(true)
        b.panel.beforeShowing()
        XCTAssertEqual(b.box, "写到一半的问题", "the question is back")
        XCTAssertEqual(b.boxImages, [picture], "with its picture")
        XCTAssertEqual(b.panel.provider, .claude, "the service")
        XCTAssertEqual(b.session.conversation.id, chat, "and the chat that was open")
        XCTAssertEqual(b.turns.map(\.answer), ["Earlier answer"])
        XCTAssertEqual(b.panel.debugState()["full"] as? Bool, true, "the card is up for it")
        await b.drain()
        XCTAssertFalse(b.panel.composer.unsaved)
        let shown = await b.drawn()
        XCTAssertEqual(shown.map(\.answer), ["Earlier answer"], "the page shows the chat")

        b.quit()
        sweepTwice()
        b.launch()
        sweepTwice()
        XCTAssertEqual(b.box, "写到一半的问题")
        XCTAssertEqual(b.boxImages, [picture])
        XCTAssertEqual(b.panel.provider, .claude)
        XCTAssertEqual(b.session.conversation.id, chat)
        XCTAssertTrue(exists(picture))
    }

    /// The same when the app is quit before the window was ever called: the quit reads the file rather than
    /// writing an empty state over it, and asks nothing.
    func testAQuitWithNothingDoneLeavesWhatWasLeft() async throws {
        let (chat, picture) = try await leaveAndRelaunchUnread()
        let original = try { () throws -> Data in self.readable(true); defer { self.readable(false) }; return try Data(contentsOf: self.stateURL) }()
        // Still unreadable at quit: nothing is written, nobody is asked (nothing of this launch would be lost).
        XCTAssertTrue(b.panel.readyToQuit { _ in XCTFail("asked"); return .stay })
        sweepTwice()
        readable(true)
        XCTAssertEqual(try Data(contentsOf: stateURL), original, "the file is as it was")
        XCTAssertTrue(exists(picture))
        b.launch()
        XCTAssertEqual(b.box, "写到一半的问题")
        XCTAssertEqual(b.boxImages, [picture])
        XCTAssertEqual(b.session.conversation.id, chat)
    }

    /// Something new is written while the file can't be read: the bar says it is not saved. When the file can be
    /// read, the new writing stays in the box and what was left waits behind it; it comes back, picture and all,
    /// the next time the window is called with the box empty.
    func testNewWritingStaysAndWhatWasLeftComesBackAfterIt() async throws {
        let (_, picture) = try await leaveAndRelaunchUnread()
        b.type("新写的问题")
        try await Task.sleep(nanoseconds: 500_000_000)
        await b.drain()
        XCTAssertTrue(b.panel.composer.unsaved, "it can't be saved over a file that has not been read")
        XCTAssertFalse(b.panel.readyToQuit { what in XCTAssertEqual(what, "your draft"); return .stay }, "and quitting asks")

        readable(true)
        b.panel.beforeShowing()
        XCTAssertEqual(b.box, "新写的问题", "nothing changes under what is being written")
        XCTAssertEqual(b.boxImages, [])
        XCTAssertEqual(b.store.state.held?.map(\.text), ["写到一半的问题"], "what was left waits behind it")
        await b.drain()
        XCTAssertFalse(b.panel.composer.unsaved, "and all of it is saved")
        sweepTwice()
        XCTAssertTrue(exists(picture))
        let cold = Store(root: b.dir)
        XCTAssertEqual(cold.state.draft.text, "新写的问题")
        XCTAssertEqual(cold.state.held?.first?.images.map(\.id), [picture])

        // The new question is sent; the window is closed and called again.
        StandIn.queue(events: Answer.events("Answer to the new one", b.panel.provider))
        b.pressReturn()
        await b.settle()
        XCTAssertEqual(b.box, "", "nothing appears in the box while the window is up")
        try await Task.sleep(nanoseconds: 500_000_000)
        b.panel.beforeShowing()
        XCTAssertEqual(b.box, "写到一半的问题", "what was left is back")
        XCTAssertEqual(b.boxImages, [picture])
        XCTAssertNil(b.store.state.held)
        sweepTwice()
        XCTAssertTrue(exists(picture))
        XCTAssertEqual(b.cold().state.draft.text, "写到一半的问题")
    }

    /// What was left was an edit of the chat's last question: it comes back as that edit, in its chat.
    func testAnEditLeftBehindComesBackAsAnEdit() async throws {
        await b.ask("Earlier question", answer: "Earlier answer")
        let chat = b.session.conversation.id
        let turn = b.turns[0].id
        b.pressUp()
        b.type("Earlier question, reworded")
        b.quit()
        readable(false)
        b.launch()
        await b.ready()
        XCTAssertNil(b.editing)

        readable(true)
        b.panel.beforeShowing()
        XCTAssertEqual(b.session.conversation.id, chat)
        XCTAssertEqual(b.editing, turn, "an edit of the question again")
        XCTAssertEqual(b.box, "Earlier question, reworded")
        let marked = await b.markedOnPage()
        XCTAssertEqual(marked, [turn.uuidString], "and the page marks the question")
        // Sent, it replaces the question rather than adding one.
        StandIn.queue(events: Answer.events("Answer to the reworded one", .openai))
        b.pressReturn()
        await b.settle()
        XCTAssertEqual(b.turns.map(\.userText), ["Earlier question, reworded"])
    }

    /// A chat begun in this launch stays the one in the window; the draft that was left still comes back.
    func testAChatBegunSinceStaysInTheWindow() async throws {
        let (chat, picture) = try await leaveAndRelaunchUnread()
        await b.ask("A new question", answer: "A new answer")
        let begun = b.session.conversation.id
        XCTAssertNotEqual(begun, chat)

        readable(true)
        b.panel.beforeShowing()
        XCTAssertEqual(b.session.conversation.id, begun, "the chat in the window stays")
        XCTAssertEqual(b.panel.provider, .openai, "with the service it was asked with")
        XCTAssertEqual(b.box, "写到一半的问题", "the question that was left is back in the empty box")
        XCTAssertEqual(b.boxImages, [picture])
        let cold = b.cold()
        XCTAssertEqual(cold.state.currentConversation, begun)
        XCTAssertEqual(cold.index.count, 2, "both chats are in the history")
    }
}

// MARK: - D6: a file that is there but is no picture

/// The sixth round's missing-picture cases again, with the file still there and not a picture any more: text in
/// its place (the review's 22 bytes), or a file that begins as a picture and stops.
@MainActor
final class DamagedImageTests: XCTestCase {
    private var b: Bench!
    private var pb: NSPasteboard!
    private let fm = FileManager.default

    override func setUp() async throws {
        b = Bench()
        Bench.beeps = 0
        // A pasteboard of its own: the user's is never read or changed.
        pb = NSPasteboard(name: NSPasteboard.Name("ask-test-" + UUID().uuidString))
        pb.clearContents()
    }
    override func tearDown() async throws {
        pb.releaseGlobally()
        b.close()
    }

    static let notAPicture = Data("this is not a picture.".utf8)

    private enum Damage: CaseIterable { case text, stub }
    private func damage(_ ref: ImageRef, _ kind: Damage = .text) throws {
        let url = b.store.imageURL(ref.id)
        switch kind {
        case .text: try Self.notAPicture.write(to: url)
        case .stub: try Bench.png().prefix(40).write(to: url)
        }
    }

    private func thumbs() -> [ThumbView] {
        var out: [ThumbView] = []
        func walk(_ v: NSView) {
            if let t = v as? ThumbView { out.append(t) }
            v.subviews.forEach(walk)
        }
        walk(b.panel.composer)
        return out
    }
    /// For each thumbnail in the bar, whether it shows as a picture that can't be read.
    private var marked: [Bool] { thumbs().map { $0.accessibilityLabel() == "Image can't be read" } }

    /// The review's steps: words and a picture whose file has become 22 bytes of text. The thumbnail said so, and
    /// the question went out all the same, with those 22 bytes as its picture, to each of the three. Now nothing
    /// is sent and nothing is cleared; with the picture taken off, the words go.
    func testAFileThatIsNoPictureIsNotSentToAnyService() async throws {
        for p in Provider.allCases {
            for kind in Damage.allCases {
                b.close()
                b = Bench()
                Bench.beeps = 0
                b.choose(p)
                let picture = b.attach()
                b.type("What does this chart show?")
                try damage(picture, kind)
                b.pressReturn()
                try await Task.sleep(nanoseconds: 150_000_000)
                XCTAssertEqual(StandIn.requests.count, 0, "\(p) \(kind): nothing is asked")
                XCTAssertEqual(b.turns.count, 0, "\(p) \(kind): no question is added")
                XCTAssertEqual(b.box, "What does this chart show?", "\(p) \(kind): the words stay")
                XCTAssertEqual(b.boxImages, [picture.id], "\(p) \(kind): and the attachment, to be taken off or replaced")
                XCTAssertEqual(b.panel.composer.missingImages, [picture.id], "\(p) \(kind)")
                XCTAssertEqual(marked, [true], "\(p) \(kind): the thumbnail says which")
                XCTAssertEqual(Bench.beeps, 1, "\(p) \(kind): with the sound for what can't be done")
                XCTAssertFalse(b.store.imageReadable(picture), "\(p) \(kind)")
                XCTAssertNil(b.store.imageData(picture), "\(p) \(kind): nothing a request could carry")

                b.panel.composer.removeImage(picture)
                StandIn.queue(events: Answer.events("There is no chart", p))
                b.pressReturn()
                await b.settle()
                XCTAssertEqual(lastUserParts(StandIn.requests.last ?? [:]), ["What does this chart show?"], "\(p) \(kind)")
                XCTAssertEqual(attachedImages(StandIn.requests.last ?? [:]).count, 0, "\(p) \(kind)")
                XCTAssertEqual(b.box, "")
            }
        }
    }

    /// One of three is no picture: none goes until it is taken off; then exactly the other two go.
    func testOneDamagedPictureOfSeveralHoldsTheQuestion() async throws {
        let first = b.attach(Bench.png(1)), second = b.attach(Bench.png(2)), third = b.attach(Bench.png(3))
        let kept = [first, third].map { b.store.imageData($0)! }
        b.type("Compare these")
        try damage(second)
        b.pressReturn()
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(StandIn.requests.count, 0)
        XCTAssertEqual(b.boxImages, [first.id, second.id, third.id])
        XCTAssertEqual(marked, [false, true, false])
        b.panel.composer.removeImage(second)
        StandIn.queue(events: Answer.events("Compared", .openai))
        b.pressReturn()
        await b.settle()
        XCTAssertEqual(lastUserParts(StandIn.requests.last ?? [:]), ["image", "image", "Compare these"])
        XCTAssertEqual(attachedImages(StandIn.requests.last ?? [:]), kept)
    }

    /// The picture of an earlier question is no picture any more when a follow-up is asked: the follow-up goes,
    /// the earlier question says in the picture's place that there was one (its bytes are not sent as a picture),
    /// and the answer is marked as written without it.
    func testAnEarlierPictureThatIsNoPictureAnyMore() async throws {
        for p in Provider.allCases {
            b.close()
            b = Bench()
            await b.ready()
            b.choose(p)
            let picture = b.attach()
            b.type("What is in this picture?")
            StandIn.queue(events: Answer.events("A pattern of dots", p))
            b.pressReturn()
            await b.settle()
            try damage(picture)

            StandIn.queue(events: Answer.events("They are blue", p))
            b.type("And what colour are they?")
            b.pressReturn()
            await b.settle()
            let body = StandIn.requests.last ?? [:]
            XCTAssertEqual(firstUserParts(body), [PromptBuilder.missingImage, "What is in this picture?"], "\(p)")
            XCTAssertEqual(attachedImages(body).count, 0, "\(p): the text in the file is not sent as a picture")
            XCTAssertEqual(b.turns.last?.answer, "They are blue", "\(p)")
            let drawn = await b.drawn()
            XCTAssertEqual(drawn.map(\.note), ["", "An earlier image can't be read, so this answer was written without it."], "\(p)")
            let gone = await b.page("document.querySelectorAll('.images .missing').length") as? Int
            XCTAssertEqual(gone, 1, "\(p): and the picture is drawn as missing")
        }
    }

    /// ⌘R on a question whose picture is no picture any more: nothing is asked and the earlier answer stays.
    func testAnsweringAgainWithADamagedPictureAsksNothing() async throws {
        await b.ready()
        let picture = b.attach()
        b.type("What is in this picture?")
        StandIn.queue(events: Answer.events("A pattern of dots", .openai))
        b.pressReturn()
        await b.settle()
        try damage(picture)
        b.pressRetry()
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(StandIn.requests.count, 1, "nothing more is asked")
        XCTAssertEqual(b.turns.map(\.answer), ["A pattern of dots"])
        let drawn = await b.drawn()
        XCTAssertEqual(drawn.map(\.note), ["Couldn't answer again: An attached image can't be read. Press ↑ to remove it and ask again."])
        b.pressUp()
        XCTAssertEqual(marked, [true], "↑ brings the question back with the picture shown as unreadable")
    }

    /// Asked straight through the session: the question fails with the reason and no request is made.
    func testTheSessionItselfNeverSendsWhatIsNoPicture() async throws {
        for p in Provider.allCases {
            let ref = b.store.saveImage(Bench.png(), mime: "image/png", width: 24, height: 24)!
            try damage(ref)
            b.session.newConversation(keepCurrent: false)
            let before = StandIn.requests.count
            b.session.send(text: "words", images: [ref], provider: p)
            await b.settle()
            XCTAssertEqual(StandIn.requests.count, before, "\(p)")
            XCTAssertEqual(b.turns.last?.status, .failed, "\(p)")
            XCTAssertEqual(b.turns.last?.error, "An attached image can't be read. Press ↑ to remove it and ask again.", "\(p)")
        }
    }

    /// What each service is sent in place of a file that is no picture: the marker, as for a file that is gone.
    func testADamagedPictureIsNamedInEachServicesMessage() throws {
        let ref = b.store.saveImage(Bench.png(), mime: "image/png", width: 24, height: 24)!
        try damage(ref)
        let gpt = PromptBuilder.userMessage(text: "words", images: [ref], store: b.store)
        XCTAssertEqual(gpt["content"]?.array?.map { $0["text"]?.string }, [PromptBuilder.missingImage, "words"])
        let claude = PromptBuilder.claudeUserMessage(text: "words", images: [ref], store: b.store)
        XCTAssertEqual(claude["content"]?.array?.map { $0["text"]?.string }, [PromptBuilder.missingImage, "words"])
        let gemini = PromptBuilder.geminiUserContent(text: "words", images: [ref], store: b.store)
        XCTAssertEqual(gemini["parts"]?.array?.map { $0["text"]?.string }, [PromptBuilder.missingImage, "words"])
    }

    /// A picture goes out as the kind of picture its file holds, whatever was noted when it was attached.
    func testAPictureIsSentAsTheKindItIs() async throws {
        for p in Provider.allCases {
            b.close()
            b = Bench()
            b.choose(p)
            let picture = b.attach()
            XCTAssertEqual(picture.mime, "image/png")
            let rep = try XCTUnwrap(NSBitmapImageRep(data: Bench.png(9)))
            let jpeg = try XCTUnwrap(rep.representation(using: .jpeg, properties: [:]))
            try jpeg.write(to: b.store.imageURL(picture.id))
            b.type("What is this?")
            StandIn.queue(events: Answer.events("A pattern", p))
            b.pressReturn()
            await b.settle()
            let body = try JSONSerialization.data(withJSONObject: StandIn.requests.last ?? [:])
            let text = String(decoding: body, as: UTF8.self)
            XCTAssertTrue(text.contains("image/jpeg") || text.contains("image\\/jpeg"), "\(p): named as the JPEG it is")
            XCTAssertFalse(text.contains("image/png") || text.contains("image\\/png"), "\(p)")
            XCTAssertEqual(attachedImages(StandIn.requests.last ?? [:]), [jpeg], "\(p)")
        }
    }

    /// Where this check ends: a picture cut off inside its data still shows (as much as there is of it) and goes
    /// out as it shows. Whether a service takes it is then the service's answer.
    func testAPictureCutOffInsideItsDataGoesAsItShows() async throws {
        let whole = Bench.png(4, side: 96)
        let picture = b.attach(whole)
        try whole.prefix(whole.count * 2 / 3).write(to: b.store.imageURL(picture.id))
        b.panel.composer.refreshThumbs()
        XCTAssertEqual(marked, [false])
        XCTAssertTrue(b.store.imageReadable(picture))
    }

    // Several at once, some of which can't be read

    private func files(_ datas: [Data]) throws -> [URL] {
        let dir = b.dir.appendingPathComponent("dropped", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return try datas.enumerated().map { i, d in
            let url = dir.appendingPathComponent("picture-\(i + 1).png")
            try d.write(to: url)
            return url
        }
    }

    private enum Way: CaseIterable { case pastedFiles, pastedPictures, dropped }
    private func bring(_ datas: [Data], _ way: Way) throws -> Bool {
        pb.clearContents()
        switch way {
        case .pastedFiles, .dropped:
            XCTAssertTrue(pb.writeObjects(try files(datas).map { $0 as NSURL }))
        case .pastedPictures:
            XCTAssertTrue(pb.writeObjects(datas.map { d in
                let item = NSPasteboardItem()
                item.setData(d, forType: .png)
                return item
            }))
        }
        return way == .dropped ? b.panel.composer.acceptDrop(pb) : b.panel.composer.pasteImages(from: pb)
    }

    /// The review's steps: a good picture, one that can't be read, another good one, pasted or dropped together.
    /// Two thumbnails appeared and nothing said that a third was meant. Now the one that failed keeps its place,
    /// shown as a picture that can't be read, with the sound; the question waits until it is taken off (or the
    /// right file is brought again), and then goes with exactly the other two.
    func testAMixedImportShowsWhichPictureFailed() async throws {
        for way in Way.allCases {
            b.close()
            b = Bench()
            Bench.beeps = 0
            let good1 = Bench.png(1), good2 = Bench.png(2)
            XCTAssertTrue(try bring([good1, Self.notAPicture, good2], way), "\(way)")
            XCTAssertEqual(b.boxImages.count, 3, "\(way): each keeps its place")
            XCTAssertEqual(marked, [false, true, false], "\(way): the middle one is shown as unreadable")
            XCTAssertEqual(Bench.beeps, 1, "\(way): and the sound says something did not work")

            b.type("Compare these")
            b.pressReturn()
            try await Task.sleep(nanoseconds: 150_000_000)
            XCTAssertEqual(StandIn.requests.count, 0, "\(way): the question waits")
            XCTAssertEqual(b.boxImages.count, 3, "\(way)")

            guard b.panel.composer.images.count == 3 else { continue }
            let failed = b.panel.composer.images[1]
            b.panel.composer.removeImage(failed)
            StandIn.queue(events: Answer.events("Compared", .openai))
            b.pressReturn()
            await b.settle()
            XCTAssertEqual(attachedImages(StandIn.requests.last ?? [:]), [good1, good2], "\(way): exactly the two that could be read")
            XCTAssertEqual(lastUserParts(StandIn.requests.last ?? [:]), ["image", "image", "Compare these"], "\(way)")
        }
    }

    /// The one that failed, saved with the draft, is still shown as that after a restart.
    func testAFailedImportStaysWithTheDraft() async throws {
        XCTAssertTrue(try bring([Bench.png(1), Self.notAPicture], .pastedFiles))
        b.type("Compare these")
        b.restart()
        XCTAssertEqual(b.box, "Compare these")
        XCTAssertEqual(marked, [false, true])
    }

    /// Nothing of what was brought can be read: nothing is attached, and the sound says so (as before).
    func testAnImportWithNothingReadableAttachesNothing() async throws {
        for way in Way.allCases {
            Bench.beeps = 0
            _ = try bring([Self.notAPicture, Bench.png().prefix(40)], way)
            XCTAssertEqual(b.boxImages, [], "\(way)")
            XCTAssertEqual(Bench.beeps, 1, "\(way)")
        }
    }

    /// Control: several good ones are attached without a sound.
    func testAnImportOfGoodPicturesIsSilent() async throws {
        for way in Way.allCases {
            b.close()
            b = Bench()
            Bench.beeps = 0
            XCTAssertTrue(try bring([Bench.png(1), Bench.png(2), Bench.png(3)], way), "\(way)")
            XCTAssertEqual(marked, [false, false, false], "\(way)")
            XCTAssertEqual(Bench.beeps, 0, "\(way)")
        }
    }
}

// MARK: - D7: the line in the history keeps what a formula and a link in brackets say

final class PreviewMeaningTests: XCTestCase {
    /// The review's formulas. Inside a formula an asterisk is a product, not emphasis; a numerator, a denominator
    /// or what stands under a root keeps its brackets when it is more than one thing.
    func testAFormulaKeepsItsMeaning() {
        XCTAssertEqual(Store.preview(#"\(2*3*4 = 24\)"#), "2×3×4 = 24")
        XCTAssertEqual(Store.preview(#"\(\frac{1+2}{3+4}=\frac{3}{7}\)"#), "(1+2)/(3+4)=3/7")
        XCTAssertEqual(Store.preview(#"\(\sqrt{9+16}=5\)"#), "√(9+16)=5")
        XCTAssertEqual(Store.preview(#"\(\frac{u+v}{\|u+v\|}\)"#), "(u+v)/‖u+v‖")
    }

    /// The same in the other ways a formula is written: dollars, a display block, several lines.
    func testEveryWayOfWritingAFormula() {
        XCTAssertEqual(Store.preview("乘积是 $n = 2*3*4$，记住。"), "乘积是 n = 2×3×4，记住。")
        XCTAssertEqual(Store.preview("$$\\frac{a}{b+c}$$"), "a/(b+c)")
        XCTAssertEqual(Store.preview("结果：\n\n\\[\n\\frac{1+2}{3+4}\n= \\frac{3}{7}\n\\]\n\n完毕。"), "结果： (1+2)/(3+4) = 3/7 完毕。")
        XCTAssertEqual(Store.preview(#"**重点**是 \(a*b*c\)，而 *斜体* 照旧。"#), "重点是 a*b*c，而 斜体 照旧。")
    }

    /// One thing stays bare; a product under a fraction bar, or under a root, gets its brackets.
    func testBracketsOnlyWhereTheyAreNeeded() {
        XCTAssertEqual(Store.preview(#"\(\frac{3}{7}\) 和 \(\frac{\pi}{2}\) 和 \(\frac{2x}{3}\)"#), "3/7 和 π/2 和 2x/3")
        XCTAssertEqual(Store.preview(#"\(\frac{1}{2\pi}\) 和 \(\frac{dy}{dx}\)"#), "1/(2π) 和 dy/dx")
        XCTAssertEqual(Store.preview(#"\(x = \frac{-b \pm \sqrt{b^2-4ac}}{2a}\)"#), "x = (-b ± √(b^2-4ac))/(2a)")
        XCTAssertEqual(Store.preview(#"\(\frac{\frac{a}{b}}{c}\)"#), "(a/b)/c")
        XCTAssertEqual(Store.preview(#"\(\sqrt{2}\)、\(\sqrt{x}\)、\(\sqrt{2x}\)、\(\sqrt[3]{x+1}\)"#), "√2、√x、√(2x)、∛(x+1)")
        XCTAssertEqual(Store.preview(#"\(\frac{(a+b)}{|c|}\)"#), "(a+b)/|c|")
        XCTAssertEqual(Store.preview(#"\(x^{2} + y^{n+1} + a_{i} + e^{-x}\)"#), "x^2 + y^(n+1) + a_i + e^(-x)")
        XCTAssertEqual(Store.preview(#"\(\left( \frac{a+b}{2} \right)^{2} \leq \frac{a^2+b^2}{2}\)"#), "( (a+b)/2 )^2 ≤ (a^2+b^2)/2")
    }

    /// Written on one line, a fraction, a root or a raised part must not run into what stands next to it.
    func testNothingRunsIntoItsNeighbour() {
        XCTAssertEqual(Store.plainMath(#"\frac{1}{2}mv^2"#), "(1/2)mv^2")
        XCTAssertEqual(Store.plainMath(#"2\frac{1}{2}"#), "2 1/2", "two and a half, not 21/2")
        XCTAssertEqual(Store.plainMath(#"a \div \frac{b}{c}"#), "a ÷ (b/c)")
        XCTAssertEqual(Store.plainMath(#"\frac{a}{b} / \frac{c}{d}"#), "a/b / (c/d)")
        XCTAssertEqual(Store.plainMath(#"\frac{x}{y}^2"#), "(x/y)^2")
        XCTAssertEqual(Store.plainMath(#"\frac{d}{dx}f(x)"#), "(d/dx)f(x)")
        XCTAssertEqual(Store.plainMath(#"\frac{\partial f}{\partial x}"#), "∂f/∂x")
        XCTAssertEqual(Store.plainMath(#"\frac{1}{1+\frac{1}{x}}"#), "1/(1+1/x)")
        XCTAssertEqual(Store.plainMath(#"\sqrt{2}x"#), "√2 x", "not the root of 2x")
        XCTAssertEqual(Store.plainMath(#"\sqrt[n]{x+1}"#), "(x+1)^(1/n)")
        XCTAssertEqual(Store.plainMath(#"e^{x}y + x^{2}y + a_{i}b + H_{2}O"#), "e^x y + x^2y + a_i b + H_2O")
        XCTAssertEqual(Store.plainMath(#"\int_{0}^{\infty} e^{-x} dx"#), "∫_0^∞ e^(-x) dx")
        XCTAssertEqual(Store.plainMath(#"\text{速度} = \frac{\text{路程}}{\text{时间}}"#), "速度 = 路程/时间")
        XCTAssertEqual(Store.plainMath(#"\mathrm{Na}^{+} + 90^\circ + 50\%"#), "Na^+ + 90° + 50%")
        XCTAssertEqual(Store.plainMath(#"(a+b)*(c+d) = f(x)*(g(x))"#), "(a+b)*(c+d) = f(x)*(g(x))", "only between numbers is it surely a product")
    }

    /// What can't be turned into plain text reliably stays as written rather than lose a part.
    func testWhatIsNotUnderstoodStaysAsWritten() {
        XCTAssertEqual(Store.preview(#"\(\begin{cases} 1 & x>0 \\ 0 & x\le 0 \end{cases}\)"#), #"\begin{cases} 1 & x>0 \\ 0 & x≤ 0 \end{cases}"#)
        XCTAssertEqual(Store.preview(#"\(f * g\) 是卷积，\(A^{*}\) 是共轭。"#), "f * g 是卷积，A^* 是共轭。")
        XCTAssertEqual(Store.preview(#"\(\binom{n}{k}\) 与 \(\vec{v} \cdot \hat{n}\)"#), #"\binom{n}{k} 与 \vec{v} · \hat{n}"#)
    }

    /// Outside a formula nothing changes: prices, names, code, and a product written in plain text reads as the
    /// page shows it.
    func testOutsideAFormulaEverythingIsAsBefore() {
        XCTAssertEqual(Store.preview("USD $5, $10 / $30"), "USD $5, $10 / $30")
        XCTAssertEqual(Store.preview("单程 $49.99，往返 $79。"), "单程 $49.99，往返 $79。")
        XCTAssertEqual(Store.preview("答案是 `2*3*4 = 24`，而 `$x*y$` 是代码。"), "答案是 2*3*4 = 24，而 $x*y$ 是代码。")
        XCTAssertEqual(Store.preview("Outside code 2*3*4 reads as the page shows it"), "Outside code 234 reads as the page shows it")
        XCTAssertEqual(Store.preview("3 * 4 * 5 = 60 and $HOME is set, cost $x per unit"), "3 * 4 * 5 = 60 and $HOME is set, cost $x per unit")
        XCTAssertEqual(Store.preview(#"没有结束的 \(2*3 还有 \[ 一个"#), "没有结束的 (2*3 还有 [ 一个")
    }

    /// The review's link: an ordinary link that happens to stand in brackets keeps its words, as on the page.
    func testAnOrdinaryLinkInBracketsKeepsItsWords() {
        XCTAssertEqual(Store.preview("参加讲座 ([开放报名](https://site.example.com/join)) 即可。"), "参加讲座 (开放报名) 即可。")
        XCTAssertEqual(Store.preview("参加讲座（[开放报名](https://site.example.com/join)）即可。"), "参加讲座（开放报名）即可。")
        XCTAssertEqual(Store.preview("详见 ([地图](https://maps.example.com/a_(b)))。"), "详见 (地图)。")
    }
}

extension PreviewMeaningTests {
    /// What the answer cites is a source wherever its link stands, and is left out as the page draws a label
    /// for it: in brackets as ChatGPT writes it, after the sentence as Claude's and Gemini's are set in.
    func testWhatTheAnswerCitesIsLeftOut() {
        let a = "https://news.example.com/a", b = "https://data.example.org/b"
        XCTAssertEqual(Store.preview("涨了 2%。([news.example.com](\(a))) 随后回落。", sources: [a]), "涨了 2%。 随后回落。")
        XCTAssertEqual(Store.preview("It rose 2%. ([news](\(a)), [data](\(b))) Then it fell.", sources: [a, b]), "It rose 2%. Then it fell.")
        XCTAssertEqual(Store.preview("涨了 2%（[news](\(a))）。", sources: [a]), "涨了 2%。")
        XCTAssertEqual(Store.preview("第一句。 [新闻标题](\(a)) [数据](\(b)) 第二句。", sources: [a, b]), "第一句。 第二句。")
        XCTAssertEqual(Store.preview("It rose 2% [News title](\(a)). Then it fell.", sources: [a]), "It rose 2%. Then it fell.")
        // ChatGPT marks its sources in the address; they are sources whether or not the list of them was kept.
        XCTAssertEqual(Store.preview("涨了 2%。([reuters.com](https://www.reuters.com/x?utm_source=openai))"), "涨了 2%。")
        // Next to a source, a link of the answer's own keeps its words, and the brackets stay around both.
        XCTAssertEqual(Store.preview("见 ([news](\(a)), [报名页](https://site.example.com/join))。", sources: [a]), "见 (, 报名页)。")
        // An address the answer doesn't cite is no source, whatever else it cites.
        XCTAssertEqual(Store.preview("参加讲座 ([开放报名](https://site.example.com/join)) 即可。([news](\(a)))", sources: [a]), "参加讲座 (开放报名) 即可。")
    }
}

// MARK: - D7: the list on disk

final class PreviewInTheListTests: XCTestCase {
    private var root: URL!
    override func setUp() { root = FileManager.default.temporaryDirectory.appendingPathComponent("preview7-\(UUID().uuidString)") }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func chat(_ answer: String, cites: [Citation] = []) -> Conversation {
        var c = PromptBuilder.newConversation()
        c.title = "Q " + String(answer.prefix(12))
        var t = Turn(userText: c.title, images: [])
        t.answer = answer
        t.citations = cites
        t.status = .completed
        c.turns = [t]
        return c
    }
    private func lines(_ file: URL) throws -> [ConversationSummary] {
        try JSONDecoder.iso.decode([ConversationSummary].self, from: Data(contentsOf: file))
    }

    /// The line in the list is made with what the conversation's first answer cites.
    func testTheListKnowsWhatTheAnswerCites() {
        let store = Store(root: root)
        let cited = chat("涨了 2%。 [路透社报道](https://news.example.com/a) 参加讲座 ([开放报名](https://site.example.com/join)) 即可。",
                         cites: [Citation(url: "https://news.example.com/a", title: "路透社报道")])
        let plain = chat("涨了 2%。 [路透社报道](https://news.example.com/a) 即可。")
        store.save(cited)
        store.save(plain)
        XCTAssertEqual(store.index.first { $0.id == cited.id }?.preview, "涨了 2%。 参加讲座 (开放报名) 即可。")
        XCTAssertEqual(store.index.first { $0.id == plain.id }?.preview, "涨了 2%。 路透社报道 即可。")
        store.flush()
        let next = Store(root: root)
        XCTAssertEqual(next.index.first { $0.id == cited.id }?.preview, "涨了 2%。 参加讲座 (开放报名) 即可。")
        XCTAssertEqual(next.index.first { $0.id == plain.id }?.preview, "涨了 2%。 路透社报道 即可。")
    }

    /// The review's lines as the version before this one left them on disk. A launch makes them again from the
    /// conversations, writes them, and the launch after that finds them made (and doesn't make them a second time).
    func testLinesOfTheEarlierFormatAreMadeAgainAndStayMade() throws {
        let cases: [(answer: String, was: String, now: String)] = [
            (#"连乘 \(2*3*4 = 24\)。"#, "连乘 234 = 24。", "连乘 2×3×4 = 24。"),
            (#"比值 \(\frac{1+2}{3+4}=\frac{3}{7}\)。"#, "比值 1+2/3+4=3/7。", "比值 (1+2)/(3+4)=3/7。"),
            (#"结果 \(\sqrt{9+16}=5\)。"#, "结果 √9+16=5。", "结果 √(9+16)=5。"),
            (#"取 \(\frac{u+v}{\|u+v\|}\)。"#, "取 u+v/|u+v|。", "取 (u+v)/‖u+v‖。"),
            ("参加讲座 ([开放报名](https://site.example.com/join)) 即可。", "参加讲座 即可。", "参加讲座 (开放报名) 即可。"),
        ]
        let store = Store(root: root)
        var ids: [UUID] = []
        for c in cases {
            let chat = chat(c.answer)
            store.save(chat)
            ids.append(chat.id)
        }
        store.flush()
        let file = root.appendingPathComponent("index.json")
        var kept = try lines(file)
        XCTAssertEqual(kept.count, cases.count)
        var stamps: [UUID: String] = [:]
        for i in kept.indices {
            let stamp = try XCTUnwrap(kept[i].stamp)
            XCTAssertTrue(stamp.hasPrefix("4."), "this version's format: \(stamp)")
            stamps[kept[i].id] = stamp
            let n = try XCTUnwrap(ids.firstIndex(of: kept[i].id))
            XCTAssertEqual(kept[i].preview, cases[n].now)
            kept[i].stamp = "3" + stamp.dropFirst(1)
            kept[i].preview = cases[n].was
        }
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        try e.encode(kept).write(to: file)

        let second = Store(root: root)
        for (id, c) in zip(ids, cases) { XCTAssertEqual(second.index.first { $0.id == id }?.preview, c.now, c.answer) }
        second.flush()
        for line in try lines(file) {
            let n = try XCTUnwrap(ids.firstIndex(of: line.id))
            XCTAssertEqual(line.preview, cases[n].now)
            XCTAssertEqual(line.stamp, stamps[line.id])
        }
        // A third launch reads the list as it stands; the conversations' files are not opened for it.
        let before = try Data(contentsOf: file)
        let third = Store(root: root)
        for (id, c) in zip(ids, cases) { XCTAssertEqual(third.index.first { $0.id == id }?.preview, c.now, c.answer) }
        third.flush()
        XCTAssertEqual(try Data(contentsOf: file), before)
    }
}

// MARK: - D7: the line against the page

@MainActor
final class PreviewMeaningOnPageTests: XCTestCase {
    /// The answer's text as the page lays it out, each formula written as the plain line its source makes and
    /// each source label left out; the line in the list is the start of that. So the two agree on where a formula
    /// begins and ends, on which link is a source, and on everything around them.
    private func pageLine(_ b: Bench) async -> String {
        _ = await b.drawn()
        let js = """
        (() => {
          const md = [...document.querySelectorAll('.turn .md')].pop();
          const was = md.innerHTML;
          const tex = [];
          md.querySelectorAll('.katex').forEach((k) => {
            const a = k.querySelector('annotation');
            tex.push(a ? a.textContent : '?');
            k.textContent = '\\u27E6' + (tex.length - 1) + '\\u27E7';
          });
          md.querySelectorAll('a.cite, .code-head').forEach((e) => { e.style.display = 'none'; });
          const text = md.innerText;
          md.innerHTML = was;
          return JSON.stringify([text, tex]);
        })()
        """
        guard let s = await b.page(js) as? String, let got = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [Any],
              var text = got[0] as? String, let tex = got[1] as? [String] else { return "?" }
        for (i, t) in tex.enumerated() { text = text.replacingOccurrences(of: "\u{27E6}\(i)\u{27E7}", with: Store.plainMath(t)) }
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    func testFormulasAndLinksReadAsOnThePage() async {
        let b = Bench()
        defer { b.close() }
        await b.ready()
        let answers = [
            #"连乘 \(2*3*4 = 24\)。"#,
            #"比值 \(\frac{1+2}{3+4}=\frac{3}{7}\)。"#,
            #"结果 \(\sqrt{9+16}=5\)。"#,
            #"取 \(\frac{u+v}{\|u+v\|}\)。"#,
            "乘积是 $n = 2*3*4$，而 $2*3*4 = 24$ 不是公式，价格 $5 和 $9 也不是。",
            "结果：\n\n\\[\n\\frac{1+2}{3+4}\n= \\frac{3}{7}\n\\]\n\n完毕，**重点**是 $$a*b*c$$ 和 `$x*y$`。",
            #"没有结束的 \(2*3 还有 \[ 一个。"#,
            "这一段有 \\(a*b 没有结束。\n\n下一段的 c*d\\) 不是它的结尾，$$ 也一样。\n\n$$ 另起一段。",
            "单独成段的可以跨行：\n\n$$\na*b\n\n= c*d\n$$\n\n完毕。",
            #"**加粗** \(a*b\) *斜体* \(c*d\) 结束，3 * 4 = 12。"#,
            "参加讲座 ([开放报名](https://site.example.com/join)) 即可。",
            "下周的场地在这里（[地图](https://site.example.com/maps)），详见 ([说明](https://site.example.com/Page_(abc)))。",
            "涨了 2%。([reuters.com](https://www.reuters.com/x?utm_source=openai)) 随后回落，详见 ([公告](https://site.example.com/notice))。",
        ]
        for a in answers {
            b.pressNewChat()
            await b.ask("Question", answer: a)
            let page = await pageLine(b)
            XCTAssertFalse(page.isEmpty, a)
            XCTAssertEqual(Store.preview(a), String(page.prefix(140)), "the answer was: \(a)")
            XCTAssertEqual(b.store.index.first { $0.id == b.session.conversation.id }?.preview, Store.preview(a))
        }
    }

    /// Claude's sources come as notes on the text and are set in after the sentence; the page draws each as a
    /// label, and the line in the list leaves them out, while a link of the answer's own keeps its words.
    func testSourcesTheServiceNamesAreLeftOutAsOnThePage() async {
        let b = Bench()
        defer { b.close() }
        await b.ready()
        b.choose(.claude)
        let events: [Any] = [
            ["type": "message_start", "message": ["model": "test-claude"]],
            ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": "", "citations": []]],
            ["type": "content_block_delta", "index": 0, "delta": ["type": "citations_delta", "citation":
                ["type": "web_search_result_location", "url": "https://news.example.com/a", "title": "路透社报道"]]],
            ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "涨了 2%。"]],
            ["type": "content_block_stop", "index": 0],
            ["type": "content_block_start", "index": 1, "content_block": ["type": "text", "text": ""]],
            ["type": "content_block_delta", "index": 1, "delta": ["type": "text_delta", "text": "参加讲座 ([开放报名](https://site.example.com/join)) 即可。"]],
            ["type": "content_block_stop", "index": 1],
            ["type": "message_delta", "delta": ["stop_reason": "end_turn"]],
            ["type": "message_stop"],
        ]
        StandIn.queue(events: events)
        b.type("Question")
        b.pressReturn()
        await b.settle()
        let turn = b.session.conversation.turns[0]
        XCTAssertEqual(turn.citations, [Citation(url: "https://news.example.com/a", title: "路透社报道")])
        XCTAssertTrue(turn.answer.contains("[路透社报道](https://news.example.com/a)"), turn.answer)
        let page = await pageLine(b)
        XCTAssertEqual(page, "涨了 2%。 参加讲座 (开放报名) 即可。")
        let pills = await b.page("document.querySelectorAll('.turn .md a.cite').length") as? Int
        XCTAssertEqual(pills, 1, "the page draws the source as a label")
        let links = await b.page("[...document.querySelectorAll('.turn .md a:not(.cite)')].map(a => a.textContent).join('|')") as? String
        XCTAssertEqual(links, "开放报名", "and the answer's own link as a link")
        let line = b.store.index.first { $0.id == b.session.conversation.id }?.preview
        XCTAssertEqual(line, page)
        XCTAssertEqual(b.cold().index.first { $0.id == b.session.conversation.id }?.preview, page)
    }
}

// MARK: - D8, D9: the 22 cases of the seventh review, through the session, the file and the next request

@MainActor
final class Round7StreamTests: XCTestCase {
    private var dir: URL!
    private var store: Store!
    private var session: ChatSession!
    private var ui: Recorder!
    private var cases: [String: StreamCase] = [:]
    /// The answer a case that answers again starts from. The review fixed it as this.
    private let original = "OK"

    /// What each case should leave behind. `restored`: the attempt came to nothing that can be read and the
    /// earlier answer is back, with the reason said under it this once. `requests`: how many the case itself took.
    private struct Want {
        var status: TurnStatus = .completed
        var answer: String
        var cites = 0
        var searches = 0
        var requests = 1
        var restored = false
        var error: String?
    }
    private let wants: [String: Want] = [
        "parts-reversed": Want(answer: "第一段。第二段。"),
        "two-ordered-last": Want(answer: "第一段。\n\n第二段。"),
        "done-reversed-empty-final": Want(answer: "第一段。\n\n第二段。"),
        "anonymous-final-only": Want(answer: "修订后的正式结论"),
        "anonymous-final-and-prefix": Want(answer: "修订后的正式结论"),
        "anonymous-delta-note": Want(answer: "OK", restored: true, error: "ChatGPT returned an empty answer"),
        "anonymous-final-note": Want(answer: "OK", restored: true, error: "ChatGPT returned an empty answer"),
        "only-part-done": Want(answer: "修订后的正式结论", searches: 1),
        "named-comment-part": Want(answer: "OK", restored: true, error: "ChatGPT returned an empty answer"),
        "seen-then-unlisted": Want(answer: "修订后的正式结论", searches: 1),
        "partial-with-valid-gap": Want(answer: "第一段。\n\n第二段。"),
        "links-delta-to-final-note": Want(answer: "修订后的正式结论"),
        "emoji-zwj": Want(answer: "👩‍🔬"),
        "only-reference-definition": Want(answer: "OK", restored: true, error: "ChatGPT returned an empty answer"),
        "claude-start-only": Want(answer: "第一段。"),
        "claude-start-plus-delta": Want(answer: "第一段。第二段。"),
        "claude-empty-pauses": Want(status: .failed, answer: "", error: "Claude paused without finishing the answer"),
        "claude-resumes": Want(answer: "第一段。第二段。", requests: 2),
        "gemini-blank-retry-stale": Want(answer: "答复未引用任何资料", requests: 2),
        "gemini-with-valid-text": Want(answer: "修订后的正式结论"),
        "gemini-only-thought": Want(answer: "OK", requests: 2, restored: true, error: "Gemini returned an empty answer"),
        "claude-white-regeneration": Want(answer: "OK", restored: true, error: "Claude returned an empty answer"),
    ]

    override func setUp() async throws {
        StandIn.install()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("AskRound7Cases-" + UUID().uuidString)
        launch()
        cases = try StreamCase.all("round7-cases")
        XCTAssertEqual(cases.count, 22)
        XCTAssertEqual(Set(cases.keys), Set(wants.keys))
    }

    override func tearDown() async throws {
        store.flush()
        try? FileManager.default.removeItem(at: dir)
        StandIn.reset()
    }

    private func launch() {
        store = Store(root: dir)
        store.discard = { (try? FileManager.default.removeItem(at: $0)) != nil }
        session = ChatSession(store: store, keys: { _ in "test-key-not-real" })
        ui = Recorder()
        session.delegate = ui
    }

    private func settle(_ timeout: TimeInterval = 30, _ id: String = "") async {
        let end = Date().addingTimeInterval(timeout)
        while session.isBusy && Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(session.isBusy, "\(id): the answer finished")
    }

    private struct Outcome {
        var turn: Turn
        var requests: Int
        var restored: Bool
        /// What was said under the answer when it ended (saved with it or not).
        var said: String?
    }

    /// Runs a case as it is meant: a new question, or the last one answered again. The service answers with the
    /// case's events as often as it is asked, then with what the case says comes after.
    private func run(_ id: String) async -> Outcome {
        let c = cases[id]!
        StandIn.reset()
        StandIn.install()
        session.newConversation(keepCurrent: false)
        if c.action == "regenerate" {
            StandIn.queue(events: Answer.events(original, c.provider))
            session.send(text: "Old question", images: [], provider: c.provider)
            await settle(30, id)
        }
        let before = StandIn.requests.count
        for _ in 0..<(c.then.isEmpty ? 12 : max(1, c.repeatUpTo)) { StandIn.queue(events: c.events) }
        if !c.then.isEmpty { StandIn.queue(events: c.then) }
        ui.finished = []
        if c.action == "regenerate" { session.regenerate(provider: c.provider) }
        else { session.send(text: "Test question", images: [], provider: c.provider) }
        await settle(40, id)
        let t = session.conversation.turns.last!
        return Outcome(turn: t, requests: StandIn.requests.count - before, restored: ui.finished.last?.restored ?? false,
                       said: ui.finished.last?.turn.error)
    }

    /// The answers the next request carries, asked of ChatGPT after a restart: what goes out is built from the files.
    private func followUp(_ id: String) async -> [String] {
        let conv = session.conversation.id
        store.flush()
        launch()
        XCTAssertTrue(session.open(conv), "\(id): the conversation opens after a restart")
        StandIn.reset()
        StandIn.install()
        StandIn.queue(events: Answer.events("Follow-up answer", .openai))
        session.send(text: "And then?", images: [], provider: .openai)
        await settle(30, id)
        var out: [String] = []
        for item in StandIn.requests.last?["input"] as? [[String: Any]] ?? [] where item["role"] as? String == "assistant" {
            guard item["phase"] as? String != "commentary" else { continue }
            out += (item["content"] as? [[String: Any]] ?? []).compactMap { ($0["text"] ?? $0["refusal"]) as? String }
        }
        return out
    }

    /// One case: what is in memory when it ends, what the window was told, what a new launch reads from the file,
    /// and what a follow-up asked after a restart carries.
    private func check(_ id: String, file: StaticString = #filePath, line: UInt = #line) async {
        guard let want = wants[id] else { return XCTFail("no expectation for \(id)", file: file, line: line) }
        let got = await run(id)
        let t = got.turn
        XCTAssertEqual(t.status, want.status, "\(id): status", file: file, line: line)
        XCTAssertEqual(t.answer, want.answer, "\(id): answer", file: file, line: line)
        XCTAssertEqual(t.citations.count, want.cites, "\(id): sources \(t.citations)", file: file, line: line)
        XCTAssertEqual(got.requests, want.requests, "\(id): requests", file: file, line: line)
        XCTAssertEqual(got.restored, want.restored, "\(id): the earlier answer came back", file: file, line: line)
        if !want.restored { XCTAssertEqual(t.searches, want.searches, "\(id): searches", file: file, line: line) }
        if let e = want.error {
            XCTAssertTrue(got.said?.contains(e) == true, "\(id): said \(got.said ?? "nothing")", file: file, line: line)
        } else {
            XCTAssertNil(got.said, "\(id): nothing is said under the answer", file: file, line: line)
        }
        // An earlier answer that came back is saved as it was: the reason is said once and not kept.
        if want.restored { XCTAssertNil(t.error, "\(id): the file keeps no remark", file: file, line: line) }
        XCTAssertEqual(ui.shown[t.id], t.answer, "\(id): on screen", file: file, line: line)
        XCTAssertEqual(ui.cites[t.id], t.citations, "\(id): sources on screen", file: file, line: line)
        store.flush()
        let disk = Store(root: dir).conversation(session.conversation.id)?.turns.last
        XCTAssertEqual(disk?.answer, t.answer, "\(id): in the file", file: file, line: line)
        XCTAssertEqual(disk?.status, t.status, "\(id): status in the file", file: file, line: line)
        XCTAssertEqual(disk?.citations, t.citations, "\(id): sources in the file", file: file, line: line)
        XCTAssertEqual(disk?.searches, t.searches, "\(id): searches in the file", file: file, line: line)
        let next = await followUp(id)
        // An answer of two messages goes back as the two it came as; read together they are what was shown.
        XCTAssertEqual(next.joined(separator: "\n\n"), ChatSession.blank(t.answer) ? "" : t.answer, "\(id): what the follow-up carries",
                       file: file, line: line)
        XCTAssertEqual(ui.shown[session.conversation.turns[0].id], t.answer, "\(id): shown after the restart", file: file, line: line)
        XCTAssertEqual(ui.cites[session.conversation.turns[0].id], t.citations, "\(id): sources after the restart", file: file, line: line)
    }

    // Each case is a test of its own, so that a report can name it.
    func testPartsReversed() async { await check("parts-reversed") }
    func testTwoOrderedLast() async { await check("two-ordered-last") }
    func testDoneReversedEmptyFinal() async { await check("done-reversed-empty-final") }
    func testAnonymousFinalOnly() async { await check("anonymous-final-only") }
    func testAnonymousFinalAndPrefix() async { await check("anonymous-final-and-prefix") }
    func testAnonymousDeltaNote() async { await check("anonymous-delta-note") }
    func testAnonymousFinalNote() async { await check("anonymous-final-note") }
    func testOnlyPartDone() async { await check("only-part-done") }
    func testNamedCommentPart() async { await check("named-comment-part") }
    func testSeenThenUnlisted() async { await check("seen-then-unlisted") }
    func testPartialWithValidGap() async { await check("partial-with-valid-gap") }
    func testLinksDeltaToFinalNote() async { await check("links-delta-to-final-note") }
    func testEmojiZWJ() async { await check("emoji-zwj") }
    func testOnlyReferenceDefinition() async { await check("only-reference-definition") }
    func testClaudeStartOnly() async { await check("claude-start-only") }
    func testClaudeStartPlusDelta() async { await check("claude-start-plus-delta") }
    func testClaudeEmptyPauses() async { await check("claude-empty-pauses") }
    func testClaudeResumes() async { await check("claude-resumes") }
    func testGeminiBlankRetryStale() async { await check("gemini-blank-retry-stale") }
    func testGeminiWithValidText() async { await check("gemini-with-valid-text") }
    func testGeminiOnlyThought() async { await check("gemini-only-thought") }
    func testClaudeWhiteRegeneration() async { await check("claude-white-regeneration") }
}

// MARK: - D8: which message an event is about, when it doesn't say in full

extension Round7StreamTests {
    private func message(_ id: String?, _ text: String, phase: String = "final_answer", cites: [(String, String)] = []) -> [String: Any] {
        var m: [String: Any] = ["type": "message", "role": "assistant", "phase": phase, "status": "completed",
                                "content": [["type": "output_text", "text": text,
                                             "annotations": cites.map { ["type": "url_citation", "url": $0.0, "title": $0.1] }] as [String: Any]]]
        if let id { m["id"] = id }
        return m
    }
    private func completed(_ output: [[String: Any]] = []) -> [String: Any] {
        ["type": "response.completed", "response": ["status": "completed", "model": "fixture-gpt", "output": output] as [String: Any]]
    }
    private var search: [String: Any] { ["type": "web_search_call", "id": "w1", "status": "completed", "action": ["type": "search", "query": "testing"]] }

    /// Asks a new question, or the last one again, with these replies queued; then as `check` does, the file and
    /// the window must agree with what is in memory.
    private func ask(_ replies: [[Any]], _ p: Provider = .openai, again: Bool = false) async -> Turn {
        StandIn.reset()
        StandIn.install()
        session.newConversation(keepCurrent: false)
        if again {
            StandIn.queue(events: Answer.events(original, p))
            session.send(text: "Old question", images: [], provider: p)
            await settle()
        }
        for r in replies { StandIn.queue(events: r) }
        ui.finished = []
        if again { session.regenerate(provider: p) } else { session.send(text: "Test question", images: [], provider: p) }
        await settle()
        let t = session.conversation.turns.last!
        XCTAssertEqual(ui.shown[t.id], t.answer, "on screen as in memory")
        XCTAssertEqual(ui.cites[t.id], t.citations, "sources on screen as in memory")
        store.flush()
        let disk = Store(root: dir).conversation(session.conversation.id)?.turns.last
        XCTAssertEqual(disk?.answer, t.answer, "in the file as in memory")
        XCTAssertEqual(disk?.citations, t.citations, "sources in the file as in memory")
        XCTAssertEqual(disk?.status, t.status)
        return t
    }

    /// Text that says neither whose it is nor where it stands is tied to the finished message it is the start of.
    /// A progress note that came that way is taken back from the screen and never saved as the answer.
    func testTextWithNoNameAndNoPlaceIsTiedToItsFinishedMessage() async {
        let loose: [String: Any] = ["type": "response.output_text.delta", "delta": "正在准备资料"]
        let done: [String: Any] = ["type": "response.output_item.done", "output_index": 0, "item": message("a", "正在准备资料", phase: "commentary")]
        var t = await ask([[loose, done, completed([search])]], again: true)
        XCTAssertEqual(t.answer, "OK")
        XCTAssertEqual(ui.finished.last?.restored, true)

        t = await ask([[loose, done, completed([search])]])
        XCTAssertEqual(t.status, .failed)
        XCTAssertEqual(t.answer, "")
        XCTAssertEqual(t.error, "ChatGPT returned an empty answer. Press ⌘R to retry.")
        XCTAssertEqual(ui.seen[t.id]?.contains("正在准备资料"), true, "it showed while nothing said what it was")
        XCTAssertEqual(ui.seen[t.id]?.last, "", "and was taken back")

        // The same with an answer: its start is not said twice.
        let start: [String: Any] = ["type": "response.output_text.delta", "delta": "修订"]
        let whole: [String: Any] = ["type": "response.output_item.done", "output_index": 0, "item": message("a", "修订后的正式结论")]
        t = await ask([[start, whole, completed()]])
        XCTAssertEqual(t.status, .completed)
        XCTAssertEqual(t.answer, "修订后的正式结论")

        // And with the finished response as the only one to name it.
        t = await ask([[start, completed([message(nil, "修订后的正式结论")])]])
        XCTAssertEqual(t.answer, "修订后的正式结论")
    }

    /// Without any finished message to tie it to, text that came without a name is what there is of the answer;
    /// its pieces are one message's.
    func testTextWithNoNameStandsWhenNothingElseIsSaid() async {
        let t = await ask([[["type": "response.output_text.delta", "delta": "第一段。"],
                            ["type": "response.output_text.delta", "delta": "还是第一段。"],
                            completed()]])
        XCTAssertEqual(t.status, .completed)
        XCTAssertEqual(t.answer, "第一段。还是第一段。")
    }

    /// Messages that only say where they stand are told apart, kept in the order of their places, and found
    /// again by the finished response's list, which names them by where it lists them.
    func testMessagesKnownOnlyByTheirPlace() async {
        func delta(_ place: Int, _ text: String) -> [String: Any] {
            ["type": "response.output_text.delta", "output_index": place, "content_index": 0, "delta": text]
        }
        var t = await ask([[delta(1, "第二段。"), delta(0, "第一段。"), completed()]])
        XCTAssertEqual(t.answer, "第一段。\n\n第二段。")
        XCTAssertEqual(ui.seen[t.id]?.first, "第二段。", "as it arrived")

        t = await ask([[delta(1, "第二"), delta(0, "第一"), completed([message(nil, "第一段。"), message(nil, "第二段。")])]])
        XCTAssertEqual(t.answer, "第一段。\n\n第二段。")

        // What the list calls a note is one, though the stream never said.
        t = await ask([[delta(0, "正在准备资料"), delta(1, "修订后的正式结论"),
                        completed([message(nil, "正在准备资料", phase: "commentary"), message(nil, "修订后的正式结论")])]])
        XCTAssertEqual(t.answer, "修订后的正式结论")
    }

    /// An id decides before a place does: two ids that claim one place are two messages.
    func testAnIdComesBeforeAPlace() async {
        func delta(_ id: String, _ place: Int, _ text: String) -> [String: Any] {
            ["type": "response.output_text.delta", "item_id": id, "output_index": place, "content_index": 0, "delta": text]
        }
        var t = await ask([[delta("a", 0, "甲。"), delta("b", 0, "乙。"), delta("a", 0, "甲的下文。"), completed()]])
        XCTAssertEqual(t.answer, "甲。甲的下文。\n\n乙。")

        // The list names them by id wherever it lists them.
        t = await ask([[delta("a", 0, "甲"), delta("b", 1, "乙"), completed([message("b", "乙。"), message("a", "甲。")])]])
        XCTAssertEqual(t.answer, "乙。\n\n甲。")
    }

    /// One message heard of under its id by some events and by its place by others is one message once an event
    /// says both; what comes for that place afterwards is still its text.
    func testAnIdAndAPlaceThatTurnOutToBeOneMessage() async {
        let byId: [String: Any] = ["type": "response.output_text.delta", "item_id": "a", "content_index": 0, "delta": "修订"]
        let byPlace: [String: Any] = ["type": "response.output_text.delta", "output_index": 0, "content_index": 1, "delta": "（附注"]
        let both: [String: Any] = ["type": "response.output_text.delta", "item_id": "a", "output_index": 0, "content_index": 0, "delta": "后的正式结论"]
        let more: [String: Any] = ["type": "response.output_text.delta", "output_index": 0, "content_index": 1, "delta": "一条）"]
        var t = await ask([[byId, byPlace, both, more, completed()]])
        XCTAssertEqual(t.answer, "修订后的正式结论（附注一条）")

        // The finished message ties them as well, and has the last word on the text.
        let done: [String: Any] = ["type": "response.output_item.done", "output_index": 0, "item": message("a", "修订后的正式结论")]
        t = await ask([[byId, byPlace, done, completed()]])
        XCTAssertEqual(t.answer, "修订后的正式结论")
    }

    /// Text an announcement of a message already carries is the start of that message.
    func testTextInTheAnnouncementIsTheStart() async {
        var item = message("a", "第一段。")
        item["status"] = "in_progress"
        let t = await ask([[["type": "response.output_item.added", "output_index": 0, "item": item],
                            ["type": "response.output_text.delta", "item_id": "a", "output_index": 0, "content_index": 0, "delta": "第二段。"],
                            completed()]])
        XCTAssertEqual(t.answer, "第一段。第二段。")
    }

    /// A finished part gives its text and the sources it names, also after the pieces that led to it.
    func testAFinishedPartBringsItsTextAndSources() async {
        let url = "https://library.example.com/hours"
        func part(_ text: String) -> [String: Any] {
            ["type": "response.content_part.done", "item_id": "a", "output_index": 0, "content_index": 0,
             "part": ["type": "output_text", "text": text, "annotations": [["type": "url_citation", "url": url, "title": "开放时间"]]] as [String: Any]]
        }
        var t = await ask([[part("可查询[开放时间](\(url))。"), completed([search])]])
        XCTAssertEqual(t.answer, "可查询[开放时间](\(url))。")
        XCTAssertEqual(t.citations, [Citation(url: url, title: "开放时间")])
        XCTAssertEqual(t.searches, 1)

        t = await ask([[["type": "response.output_text.delta", "item_id": "a", "output_index": 0, "content_index": 0, "delta": "可查询"],
                        part("可查询[开放时间](\(url))。"),
                        ["type": "response.output_item.done", "output_index": 0, "item": message("a", "可查询[开放时间](\(url))。", cites: [(url, "开放时间")])],
                        completed([message("a", "可查询[开放时间](\(url))。", cites: [(url, "开放时间")])])]])
        XCTAssertEqual(t.answer, "可查询[开放时间](\(url))。")
        XCTAssertEqual(t.citations, [Citation(url: url, title: "开放时间")])
        // A refusal's finished part is its text as well; a part of another kind is none.
        t = await ask([[["type": "response.content_part.done", "item_id": "a", "output_index": 0, "content_index": 0,
                         "part": ["type": "refusal", "refusal": "不能提供。"]],
                        ["type": "response.content_part.done", "item_id": "r", "output_index": 1, "content_index": 0,
                         "part": ["type": "reasoning_text", "text": "not for the reader"]],
                        completed()]])
        XCTAssertEqual(t.answer, "不能提供。")
    }

    /// The anonymous message the finished response lists is what a follow-up sends back, as it came.
    func testAnAnonymousAnswerGoesBackAsItCame() async {
        let t = await ask([[completed([message(nil, "修订后的正式结论")])]])
        XCTAssertEqual(t.answer, "修订后的正式结论")
        XCTAssertEqual(t.output.count, 1)
        let next = await followUp("anonymous")
        XCTAssertEqual(next, ["修订后的正式结论"])
    }
}

// MARK: - D8: an answer that is only the definition of a link

final class NothingToReadTests: XCTestCase {
    /// The page draws nothing for a line that only says where a link's name leads, so an answer of such lines has
    /// nothing to read. Anything with a word to show is not blank.
    func testLinkDefinitionsAloneAreNothingToRead() {
        for s in ["[阅读]: https://library.example.com/",
                  "[阅读]: https://library.example.com/ \"标题\"",
                  "  [a]: <https://x.example/a>   ",
                  "[a]: /relative/path\n[b]: https://x.example/b 'title'",
                  "\n\n[1]: https://x.example/1\n\n---\n\n[2]: https://x.example/2\n",
                  "[foo bar]:https://x.example"] {
            XCTAssertTrue(ChatSession.blank(s), s)
        }
        for s in ["[阅读]: https://library.example.com/ 多出来的字",
                  "[阅读]:",
                  "[阅读]",
                  "[阅读](https://library.example.com/)",
                  "见 [阅读]: https://library.example.com/",
                  "[阅读]: https://library.example.com/\n正文在这里。",
                  "正文 [阅读]。\n\n[阅读]: https://library.example.com/",
                  "[ ]: https://x.example",
                  "[a]: javascript:alert(1)",
                  "    [a]: https://x.example/indented-code",
                  "`[a]: https://x.example`",
                  "$x$", "\\(x\\)", "`code`", "👩‍🔬", "[x]: y z", "- [a]: https://x.example", "> [a]: https://x.example"] {
            XCTAssertFalse(ChatSession.blank(s), s)
        }
    }

    func testWhatMakesAPauseWorthGoingOnFrom() {
        func j(_ any: Any) -> JSONValue { JSONValue(any: any) }
        XCTAssertFalse(ChatSession.goesOn([]))
        XCTAssertFalse(ChatSession.goesOn([j(["type": "text", "text": ""])]))
        XCTAssertFalse(ChatSession.goesOn([j(["type": "text", "text": " \n\t"]), j(["type": "text", "text": ""])]))
        XCTAssertFalse(ChatSession.goesOn([j(["type": "thinking", "thinking": "", "signature": ""])]))
        XCTAssertTrue(ChatSession.goesOn([j(["type": "text", "text": "第一段。"])]))
        XCTAssertTrue(ChatSession.goesOn([j(["type": "text", "text": ""]), j(["type": "server_tool_use", "id": "s1", "name": "web_search", "input": [:]])]))
        XCTAssertTrue(ChatSession.goesOn([j(["type": "web_search_tool_result", "tool_use_id": "s1", "content": []])]))
        XCTAssertTrue(ChatSession.goesOn([j(["type": "thinking", "thinking": "…", "signature": "sig"])]))
        XCTAssertTrue(ChatSession.goesOn([j(["type": "redacted_thinking", "data": "x"])]))
    }
}

// MARK: - D9: Claude's pauses and first words, Gemini's second try

extension Round7StreamTests {
    private func claude(_ blocks: [[Any]], stop: String) -> [Any] {
        var out: [Any] = [["type": "message_start", "message": ["model": "fixture-claude"]]]
        for b in blocks { out += b }
        return out + [["type": "message_delta", "delta": ["stop_reason": stop]], ["type": "message_stop"]]
    }
    private func text(_ i: Int, start: String = "", _ deltas: String...) -> [Any] {
        [["type": "content_block_start", "index": i, "content_block": ["type": "text", "text": start]]]
            + deltas.map { ["type": "content_block_delta", "index": i, "delta": ["type": "text_delta", "text": $0]] as [String: Any] }
            + [["type": "content_block_stop", "index": i]]
    }
    private func searchStep(_ i: Int) -> [Any] {
        [["type": "content_block_start", "index": i, "content_block": ["type": "server_tool_use", "id": "s\(i)", "name": "web_search", "input": [:]]],
         ["type": "content_block_stop", "index": i]]
    }

    /// A pause after words that can be read goes on; a pause that then brings nothing ends there, and the words
    /// stay, marked as unfinished.
    func testAPauseWithNothingNewEndsWhatWasBegun() async {
        let t = await ask([claude([text(0, "第一段。")], stop: "pause_turn"),
                           claude([text(0)], stop: "pause_turn"),
                           claude([text(0, "不该到这里。")], stop: "end_turn")], .claude)
        XCTAssertEqual(StandIn.requests.count, 2)
        XCTAssertEqual(t.status, .incomplete)
        XCTAssertEqual(t.answer, "第一段。")
        XCTAssertEqual(t.error, "Claude paused without finishing the answer. Press ⌘R to retry.")
    }

    /// A search under way is something to go on from, with or without words, and what it sends back each time is
    /// everything it has so far. Pauses without end are still cut short.
    func testPausesOverASearchGoOnAndAreStillLimited() async {
        var t = await ask([claude([text(0), searchStep(1)], stop: "pause_turn"),
                           claude([searchStep(0)], stop: "pause_turn"),
                           claude([text(0, "找到了。")], stop: "end_turn")], .claude)
        XCTAssertEqual(StandIn.requests.count, 3)
        XCTAssertEqual(t.status, .completed)
        XCTAssertEqual(t.answer, "找到了。")
        let carried = (StandIn.requests.last?["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]]
        XCTAssertEqual(carried?.map { $0["type"] as? String }, ["text", "server_tool_use", "server_tool_use"], "everything so far goes back")

        t = await ask(Array(repeating: claude([searchStep(0)], stop: "pause_turn"), count: 14), .claude)
        XCTAssertEqual(StandIn.requests.count, ChatSession.maxPauses + 1)
        XCTAssertEqual(t.status, .failed)
        XCTAssertEqual(t.error, "Claude paused without finishing the answer. Press ⌘R to retry.")
    }

    /// Words the start of a block carries are shown once, where they belong: before the block's later words,
    /// after a source of the block before, in a new paragraph after a search.
    func testWordsInABlocksStartAreShownOnceAndInPlace() async {
        var t = await ask([claude([text(0, start: "第一段。", "第二段。", "第三段。")], stop: "end_turn")], .claude)
        XCTAssertEqual(t.answer, "第一段。第二段。第三段。")
        XCTAssertEqual(ui.seen[t.id], ["第一段。", "第一段。第二段。", "第一段。第二段。第三段。"])

        let cited: [Any] = [["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": "", "citations": []]],
                            ["type": "content_block_delta", "index": 0, "delta": ["type": "citations_delta", "citation":
                                ["type": "web_search_result_location", "url": "https://news.example.com/a", "title": "新闻"]]],
                            ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "涨了 2%"]],
                            ["type": "content_block_stop", "index": 0]]
        t = await ask([claude([cited, text(1, start: "。随后回落。")], stop: "end_turn")], .claude)
        XCTAssertEqual(t.answer, "涨了 2%。 [新闻](https://news.example.com/a) 随后回落。")
        XCTAssertEqual(t.citations, [Citation(url: "https://news.example.com/a", title: "新闻")])

        t = await ask([claude([text(0, start: "先查一下。"), searchStep(1), text(2, start: "查到了。")], stop: "end_turn")], .claude)
        XCTAssertEqual(t.answer, "先查一下。\n\n查到了。")

        // Across a pause as well: what the first request wrote stays, and the second one's first words follow it.
        t = await ask([claude([text(0, start: "第一段。")], stop: "pause_turn"), claude([text(0, start: "第二段。")], stop: "end_turn")], .claude)
        XCTAssertEqual(StandIn.requests.count, 2)
        XCTAssertEqual(t.answer, "第一段。第二段。")
    }

    private func gemini(_ text: String, sources: [(String, String)] = [], queries: [String] = [], searching: Bool = false) -> [Any] {
        var candidate: [String: Any] = ["index": 0, "finishReason": "STOP",
                                        "content": ["role": "model", "parts": (searching ? [["toolCall": ["name": "google_search"]]] : []) + [["text": text]]] as [String: Any]]
        if !sources.isEmpty || !queries.isEmpty {
            candidate["groundingMetadata"] = ["groundingChunks": sources.map { ["web": ["uri": $0.0, "title": $0.1]] }, "webSearchQueries": queries] as [String: Any]
        }
        return [["candidates": [candidate]]]
    }

    /// Gemini's second try starts from nothing: the sources and searches of a first try that said nothing are
    /// not the answer's. What ends up in memory, in the file and in a follow-up is what a first-time answer leaves.
    func testGeminisSecondTryIsAsGoodAsAFirst() async {
        let url = "https://library.example.com/hours"
        let answer = "可查询[开放时间](\(url))。"
        let direct = await ask([gemini(answer)], .gemini)
        XCTAssertEqual(StandIn.requests.count, 1)
        let after = await ask([gemini("", sources: [(url, "过期来源")], queries: ["x", "y"], searching: true), gemini(answer)], .gemini)
        XCTAssertEqual(StandIn.requests.count, 2)
        XCTAssertEqual(after.answer, direct.answer)
        XCTAssertEqual(after.citations, [])
        XCTAssertEqual(after.searches, 0)
        XCTAssertEqual(after.status, .completed)
        XCTAssertEqual(ui.cites[after.id], [], "none on screen either")
        let next = await followUp("gemini")
        XCTAssertEqual(next, [answer])

        // A second try that does cite keeps its own sources, and only those.
        let own = await ask([gemini(" ", sources: [(url, "过期来源")], queries: ["x"]),
                             gemini("见官网。", sources: [("https://city.example.org/", "市政府")], queries: ["z"])], .gemini)
        XCTAssertEqual(own.citations, [Citation(url: "https://city.example.org/", title: "市政府")])
        XCTAssertEqual(own.searches, 1)
    }

    /// The same for ChatGPT and Claude when the connection drops before a word was shown and the question is
    /// asked once more: a source the lost try had named is not carried over.
    func testALostTrysSourcesAreNotCarriedOver() async {
        let url = "https://library.example.com/hours"
        let lost: [Any] = [["type": "response.output_item.added", "output_index": 0, "item": ["type": "message", "id": "a", "role": "assistant", "phase": "final_answer", "content": []]],
                           ["type": "response.output_text.annotation.added", "item_id": "a", "output_index": 0, "annotation": ["type": "url_citation", "url": url, "title": "过期来源"]]]
        var t = await ask([lost, Answer.events("可查询[开放时间](\(url))。", .openai)])
        XCTAssertEqual(StandIn.requests.count, 2, "asked once more after the connection closed early")
        XCTAssertEqual(t.status, .completed)
        XCTAssertEqual(t.answer, "可查询[开放时间](\(url))。")
        XCTAssertEqual(t.citations, [])

        let lostClaude: [Any] = [["type": "message_start", "message": ["model": "fixture-claude"]],
                                 ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": "", "citations": []]],
                                 ["type": "content_block_delta", "index": 0, "delta": ["type": "citations_delta", "citation":
                                    ["type": "web_search_result_location", "url": url, "title": "过期来源"]]]]
        t = await ask([lostClaude, Answer.events("可查询[开放时间](\(url))。", .claude)], .claude)
        XCTAssertEqual(StandIn.requests.count, 2)
        XCTAssertEqual(t.status, .completed)
        XCTAssertEqual(t.citations, [])
    }
}

// MARK: - D9: the page after a second try

@MainActor
final class SecondTryOnPageTests: XCTestCase {
    /// The review's comparison: the same answer with an ordinary link, given at once and given on the second try
    /// after a first that only named that address as a source. The page shows the link both times, never the
    /// grey label of a source, and the same after a restart.
    func testTheSecondTrysLinkIsALinkOnThePage() async {
        let url = "https://library.example.com/hours"
        let success: [Any] = [["candidates": [["content": ["role": "model", "parts": [["text": "可查询[开放时间](\(url))。"]]], "finishReason": "STOP"]]]]
        let stale: [Any] = [["candidates": [["index": 0, "content": ["role": "model", "parts": [["text": ""]]], "finishReason": "STOP",
                                              "groundingMetadata": ["groundingChunks": [["web": ["uri": url, "title": "过期来源"]]], "webSearchQueries": ["x"]]]]]]
        func page(_ b: Bench) async -> [String] {
            _ = await b.drawn()
            let js = "(() => { const md = [...document.querySelectorAll('.turn .md')].pop(); return [md.innerText.trim(), md.querySelectorAll('a.cite').length, [...md.querySelectorAll('a:not(.cite)')].map(a => a.textContent).join('|')].join('\\u0001'); })()"
            return (await b.page(js) as? String ?? "?").components(separatedBy: "\u{1}")
        }
        var seen: [[String]] = []
        for replies in [[success], [stale, success]] {
            let b = Bench()
            defer { b.close() }
            await b.ready()
            b.choose(.gemini)
            for r in replies { StandIn.queue(events: r) }
            b.type("Question")
            b.pressReturn()
            await b.settle()
            XCTAssertEqual(StandIn.requests.count, replies.count)
            let t = b.session.conversation.turns[0]
            XCTAssertEqual(t.answer, "可查询[开放时间](\(url))。")
            XCTAssertEqual(t.citations, [])
            let now = await page(b)
            XCTAssertEqual(now, ["可查询开放时间。", "0", "开放时间"])
            seen.append(now)
            XCTAssertEqual(b.cold().conversation(b.session.conversation.id)?.turns[0].citations, [])
            b.restart()
            await b.ready()
            let later = await page(b)
            XCTAssertEqual(later, now, "the same after a restart")
        }
        XCTAssertEqual(seen[0], seen[1])
    }

    /// While the second try is still being written the page already has nothing of the first: no label for its
    /// source, no mark of its search.
    func testTheFirstTrysLeftoversAreGoneWhileTheSecondIsWritten() async {
        let url = "https://library.example.com/hours"
        let stale: [Any] = [["candidates": [["index": 0, "content": ["role": "model", "parts": [["toolCall": ["name": "google_search"]], ["text": ""]]], "finishReason": "STOP",
                                              "groundingMetadata": ["groundingChunks": [["web": ["uri": url, "title": "过期来源"]]], "webSearchQueries": ["x"]]]]]]
        let writing: [Any] = [["candidates": [["content": ["role": "model", "parts": [["text": "可查询[开放时间](\(url))。"]]]]]]]
        let b = Bench()
        defer { b.close() }
        await b.ready()
        b.choose(.gemini)
        StandIn.queue(events: stale)
        StandIn.queue(events: writing, open: true)
        b.type("Question")
        b.pressReturn()
        await b.sent(2)
        await b.until { b.session.conversation.turns.first?.answer.isEmpty == false }
        XCTAssertTrue(b.session.isBusy, "still being written")
        _ = await b.drawn()
        try? await Task.sleep(nanoseconds: 300_000_000)
        let js = "(() => { const t = [...document.querySelectorAll('.turn')].pop(); return [t.querySelector('.md').innerText.trim(), t.querySelectorAll('a.cite').length, t.querySelectorAll('.md a:not(.cite)').length].join('\\u0001'); })()"
        let got = (await b.page(js) as? String ?? "?").components(separatedBy: "\u{1}")
        XCTAssertEqual(got, ["可查询开放时间。", "0", "1"])
        XCTAssertEqual(b.session.conversation.turns[0].citations, [])
        b.pressStop()
        await b.settle()
    }
}

@MainActor
final class NothingToReadOnPageTests: XCTestCase {
    /// What is called nothing to read is something the page draws no text for; and what the page does draw is
    /// never called blank. Each text is the saved answer of a conversation of its own, drawn by the page.
    /// (The check is the narrower of the two on purpose: a definition inside a list item or a quote leaves an
    /// empty bullet or bar on the page and is not called blank.)
    func testThePageDrawsNoTextForWhatIsCalledBlank() async {
        let b = Bench()
        defer { b.close() }
        await b.ready()
        let samples = [
            "[阅读]: https://library.example.com/",
            "[阅读]: https://library.example.com/ \"标题\"",
            "  [a]: <https://x.example/a>   ",
            "[a]: /relative/path\n[b]: https://x.example/b 'title'",
            "\n\n[1]: https://x.example/1\n\n---\n\n[2]: https://x.example/2\n",
            "[foo bar]:https://x.example",
            "---", " \n\t", "***\n\n___",
            "[阅读]: https://library.example.com/ 多出来的字",
            "[阅读]:",
            "[阅读]",
            "见 [阅读]: https://library.example.com/",
            "[阅读]: https://library.example.com/\n正文在这里。",
            "正文 [阅读]。\n\n[阅读]: https://library.example.com/",
            "[ ]: https://x.example",
            "[a]: javascript:alert(1)",
            "    [a]: https://x.example/indented-code",
            "`[a]: https://x.example`",
            "- [a]: https://x.example", "> [a]: https://x.example", "[x]: y z",
            "$x$", "`code`", "👩‍🔬", "[开放时间](https://library.example.com/hours)",
        ]
        for s in samples {
            var c = PromptBuilder.newConversation()
            c.title = "Q"
            var t = Turn(userText: "Q", images: [])
            t.answer = s
            t.status = .completed
            c.turns = [t]
            b.store.save(c)
            XCTAssertTrue(b.session.open(c.id))
            _ = await b.drawn()
            // Text, or anything else that is drawn: a formula, code, a picture.
            let js = "(() => { const md = [...document.querySelectorAll('.turn .md')].pop(); return md.innerText.trim().length + md.querySelectorAll('.katex, pre, code, img').length; })()"
            let drawn = (await b.page(js) as? Int) ?? -1
            XCTAssertNotEqual(drawn, -1, s)
            if ChatSession.blank(s) { XCTAssertEqual(drawn, 0, "called blank, yet the page draws something for: \(s)") }
            if drawn > 0 { XCTAssertFalse(ChatSession.blank(s), "the page draws something for: \(s)") }
            // Outside a list item or a quote the two agree exactly.
            if !s.hasPrefix("- "), !s.hasPrefix("> ") {
                XCTAssertEqual(drawn == 0, ChatSession.blank(s), "the page draws \(drawn == 0 ? "nothing" : "something") for: \(s)")
            }
        }
    }
}

// MARK: - The history for those who can't see it

/// The keyboard stays in the search box while the list beside it changes, and the list was drawn for the eye alone:
/// which row is selected was a colour, and nothing said what a search found or where the keys had moved to.
@MainActor
final class HistoryForScreenReadersTests: XCTestCase {
    private var b: Bench!

    override func setUp() async throws {
        b = Bench()
        Bench.said = []
        Bench.saidAtOnce = []
        await b.ready()
    }
    override func tearDown() async throws { b.close() }

    /// Chats written straight into the storage folder, the oldest first: "Sample 1" … "Sample n", a minute apart,
    /// the newest `ago` seconds old.
    @discardableResult
    private func fill(_ n: Int, ago: TimeInterval = 60) async -> [Conversation] {
        var all: [Conversation] = []
        let start = Date().addingTimeInterval(-ago - Double(n) * 60)
        for i in 1...n {
            var c = PromptBuilder.newConversation()
            var t = Turn(userText: "Sample \(i)")
            t.answer = "Answer \(i)"
            t.status = .completed
            c.title = "Sample \(i)"
            c.turns = [t]
            c.updated = start.addingTimeInterval(Double(i) * 60)
            b.store.save(c, sync: true)
            all.append(c)
        }
        await b.drain()
        return all
    }
    private func file(_ id: UUID) -> URL { b.dir.appendingPathComponent("Conversations/\(id.uuidString).json") }
    /// A row as it is read out.
    private func spoken(_ c: Conversation) -> String {
        [c.title, c.turns.first?.answer ?? "", PanelController.shortDate(c.updated)].joined(separator: ", ")
    }

    /// What the page tells a screen reader of the list.
    private struct Told: Equatable {
        /// The list's parts in order: "heading:2:Today", "list:Today:2" (its label and how many rows), "button:…",
        /// "empty:…" for the line of a list with nothing in it; any other part that says nothing of itself is "?".
        var parts: [String] = []
        /// How many rows are not an item of a list, and how many titles are not something to press.
        var loose = -1
        var unpressable = -1
        /// The titles marked as the current one, the titles of the rows drawn as selected.
        var current: [String] = []
        var drawn: [String] = []
        var busy = false
        var rows = 0
        /// Parts of the page that would speak up by themselves when they appear (the app does the saying).
        var speaking = -1
    }
    private func told() async -> Told {
        let js = """
            JSON.stringify((() => { const root = document.getElementById('history'), all = (s) => [...root.querySelectorAll(s)];
              const part = (e) => { const r = e.getAttribute('role');
                if (r === 'heading') return 'heading:' + e.getAttribute('aria-level') + ':' + e.textContent;
                if (r === 'list') return 'list:' + e.getAttribute('aria-label') + ':' + e.children.length;
                if (r === 'button') return 'button:' + e.getAttribute('aria-label');
                if (!r && e.className === 'h-empty') return 'empty:' + e.textContent;
                return '?'; };
              return { parts: [...root.children].map(part),
                loose: all('.h-row').filter(r => r.getAttribute('role') !== 'listitem' || r.parentElement.getAttribute('role') !== 'list').length,
                unpressable: all('.h-title').filter(t => t.getAttribute('role') !== 'button').length,
                current: all('[aria-current]').map(e => e.getAttribute('aria-current') + ':' + e.className + ':' + e.textContent),
                drawn: all('.h-row.sel .h-title').map(e => e.textContent),
                busy: root.getAttribute('aria-busy') === 'true', rows: all('.h-row').length,
                speaking: all('[role=alert], [role=status], [aria-live]').length }; })())
            """
        guard let s = await b.page(js) as? String, let v = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] else { return Told() }
        return Told(parts: v["parts"] as? [String] ?? [], loose: v["loose"] as? Int ?? -1, unpressable: v["unpressable"] as? Int ?? -1,
                    current: v["current"] as? [String] ?? [], drawn: v["drawn"] as? [String] ?? [], busy: v["busy"] as? Bool ?? false,
                    rows: v["rows"] as? Int ?? -1, speaking: v["speaking"] as? Int ?? -1)
    }
    private func told(until ok: (Told) -> Bool) async -> Told {
        var t = await told()
        let end = Date().addingTimeInterval(5)
        while !ok(t), Date() < end {
            try? await Task.sleep(nanoseconds: 40_000_000)
            t = await told()
        }
        return t
    }
    private func said(until ok: ([String]) -> Bool) async -> [String] {
        let end = Date().addingTimeInterval(5)
        while !ok(Bench.said), Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
        return Bench.said
    }
    private var selected: Int { b.panel.debugState()["historySel"] as? Int ?? -9 }
    private var mode: String { b.panel.debugState()["mode"] as? String ?? "?" }
    /// Waits for a row to say that it could not be opened or removed.
    private func retryShown() async {
        let end = Date().addingTimeInterval(5)
        while await b.page("document.querySelectorAll('#history .h-retry').length") as? Int != 1, Date() < end {
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
    }

    /// Each day is a list under a heading, every row an item of one, every title something to press, and the
    /// selected row's title, alone, is marked as the current one, wherever the keys move the selection.
    func testTheListIsAListAndSaysWhichRowIsSelected() async {
        // Two chats of today and one of four days ago.
        await fill(1, ago: 4 * 24 * 3600)
        await fill(2)
        b.pressHistory()
        var t = await told { $0.rows == 3 && $0.current.count == 1 }
        XCTAssertEqual(t.parts, ["heading:2:Today", "list:Today:2", "heading:2:Previous 7 Days", "list:Previous 7 Days:1"])
        XCTAssertEqual(t.loose, 0, "every row is an item of a list")
        XCTAssertEqual(t.unpressable, 0, "every title can be pressed")
        XCTAssertEqual(t.current, ["true:h-title:Sample 2"])
        XCTAssertEqual(t.drawn, ["Sample 2"])

        b.press(125)
        t = await told { $0.drawn == ["Sample 1"] && $0.current.count == 1 }
        XCTAssertEqual(t.current, ["true:h-title:Sample 1"], "the mark moves with the highlight, across the days")
        b.press(125)
        b.press(126)
        b.press(126)
        t = await told { $0.drawn == ["Sample 2"] }
        XCTAssertEqual(t.current, ["true:h-title:Sample 2"])
        XCTAssertEqual(t.drawn, ["Sample 2"])

        // Pressing a title is a click on its row: it opens the chat.
        _ = await b.page("[...document.querySelectorAll('#history .h-title')][1].click()")
        _ = await b.until { self.mode == "chat" }
        XCTAssertEqual(b.session.conversation.title, "Sample 1")
    }

    /// The line that says there are more chats than rows is something to press, and says what pressing it does; a
    /// list a search is about to replace is marked as busy; a list with nothing in it has its line, which the app
    /// says (the page does not say it a second time).
    func testTheLinesUnderAndInsteadOfTheRows() async {
        await fill(320)
        b.pressHistory()
        var t = await told { $0.rows == 300 }
        XCTAssertEqual(t.parts.last, "button:Show more chats: 300 of 320")
        XCTAssertFalse(t.busy)
        _ = await b.page("document.querySelector('#history .h-more').click()")
        t = await told { $0.rows == 320 }
        XCTAssertEqual(t.rows, 320)
        XCTAssertFalse(t.parts.contains { $0.hasPrefix("button:") }, "nothing more to show")
        XCTAssertEqual(t.loose, 0)
        XCTAssertEqual(t.current.count, 1)

        b.store.debugSearchDelay = 0.5
        b.type("zebra")
        t = await told { $0.busy }
        XCTAssertTrue(t.busy, "the list on screen is of the search before")
        XCTAssertEqual(t.rows, 320)
        t = await told { $0.rows == 0 }
        XCTAssertEqual(t.parts, ["empty:No matches"])
        XCTAssertFalse(t.busy)
        XCTAssertEqual(t.current, [])
        XCTAssertEqual(t.speaking, 0)
        XCTAssertEqual(Bench.said.last, "No matches", "said by the app, once")
        XCTAssertEqual(Bench.said.filter { $0 == "No matches" }.count, 1)
        b.store.debugSearchDelay = 0
    }

    /// A press on the line under the rows is answered at once with what it brought, and how far the list now goes
    /// while there is more.
    func testAPressForMoreChatsIsAnswered() async {
        await fill(601)
        b.pressHistory()
        var t = await told { $0.rows == 300 }
        XCTAssertEqual(t.parts.last, "button:Show more chats: 300 of 601")
        Bench.said = []
        Bench.saidAtOnce = []

        _ = await b.page("document.querySelector('#history .h-more').click()")
        t = await told { $0.rows == 600 }
        var s = await said { !$0.isEmpty }
        XCTAssertEqual(s, ["300 more chats, 600 of 601"])
        XCTAssertEqual(Bench.saidAtOnce, s, "the answer to a press is not kept waiting")
        XCTAssertEqual(t.parts.last, "button:Show more chats: 600 of 601")
        XCTAssertEqual(t.current.count, 1, "the selected row is still the selected one")

        _ = await b.page("document.querySelector('#history .h-more').click()")
        t = await told { $0.rows == 601 }
        s = await said { $0.count == 2 }
        XCTAssertEqual(s, ["300 more chats, 600 of 601", "1 more chat"])
        XCTAssertFalse(t.parts.contains { $0.hasPrefix("button:") })
        XCTAssertEqual(t.loose, 0, "the rows that came are items of their lists too")
        XCTAssertEqual(t.speaking, 0)
    }

    /// Rows that come because the keys stepped past the last one listed are not announced: the key says its row.
    func testRowsThatComeWithTheKeysAreNotAnnounced() async {
        let c = await fill(320)
        b.pressHistory()
        _ = await told { $0.rows == 300 }
        for _ in 1...299 { b.press(125) }
        var t = await told { $0.drawn == ["Sample 21"] }
        XCTAssertEqual(t.drawn, ["Sample 21"], "the last row listed (the newest is first)")
        XCTAssertEqual(t.rows, 300)
        Bench.said = []
        Bench.saidAtOnce = []

        b.press(125)
        t = await told { $0.rows == 320 && $0.drawn == ["Sample 20"] }
        XCTAssertEqual(t.rows, 320)
        XCTAssertEqual(t.drawn, ["Sample 20"])
        XCTAssertEqual(t.current, ["true:h-title:Sample 20"])
        let s = await said { !$0.isEmpty }
        XCTAssertEqual(s, [spoken(c[19])], "only the row the key moved to")
    }

    /// What is said while the keyboard stays in the search box: what a list holds when it is new, the row the keys
    /// move to (at once, and again at either end), the row that takes a removed one's place, and an empty list.
    func testWhatIsSaidAsTheKeysAndTheSearchChangeTheList() async {
        let c = await fill(3)
        b.pressHistory()
        var s = await said { $0.count == 1 }
        XCTAssertEqual(s, ["3 chats, Sample 3"])
        XCTAssertEqual(Bench.saidAtOnce, [])

        b.press(125)
        b.press(125)
        b.press(125)
        XCTAssertEqual(Bench.said.suffix(3), [spoken(c[1]), spoken(c[0]), spoken(c[0])], "at the end, the same row again")
        XCTAssertEqual(Bench.saidAtOnce.count, 3, "a key's answer is not kept waiting")
        b.press(126)
        XCTAssertEqual(Bench.said.last, spoken(c[1]))

        // A search: how many it found and which is selected. Typed further with the same result, it is not said again.
        var before = Bench.said.count
        b.type("Sample 2")
        s = await said { $0.count == before + 1 }
        XCTAssertEqual(s.last, "1 chat, Sample 2")
        b.type("Sample 2 ")
        _ = await told { $0.rows == 1 }
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(Bench.said.count, before + 1, "the same words are said once")
        b.type("zebra")
        s = await said { $0.last == "No matches" }
        XCTAssertEqual(s.last, "No matches")
        b.type("")
        s = await said { $0.last == "3 chats, Sample 3" }
        XCTAssertEqual(s.last, "3 chats, Sample 3")

        // ⌘⌫: the row that is selected in the removed one's place; and with the last one gone, that there is none.
        _ = await told { $0.rows == 3 }
        b.pressTrash()
        s = await said { $0.last == self.spoken(c[1]) }
        XCTAssertEqual(s.last, spoken(c[1]))
        _ = await told { $0.rows == 2 }
        b.pressTrash()
        _ = await told { $0.rows == 1 }
        before = Bench.said.count
        b.pressTrash()
        s = await said { $0.count == before + 1 }
        XCTAssertEqual(s.last, "No chats yet")
    }

    /// The list drawn again because a chat changed says something only when that changes what is selected: the
    /// selected row's new words, or that no row is selected any more (its chat is no longer found).
    func testWhatIsSaidWhenAChatChangesUnderTheList() async {
        await b.ask("讨论预算", answer: "先列出固定支出。")
        let other = b.session.conversation
        b.pressNewChat()
        await b.ask("讨论旅行", answer: "可以先定预算，再选目的地。")
        b.pressUp()
        b.type("夏天去海边")
        StandIn.queue(events: Answer.events("记得带防晒霜和泳衣。", .openai), delay: 0.8)
        b.pressReturn()
        await b.sent(3)
        b.pressHistory()
        b.type("讨论")
        var s = await said { $0.last == "2 chats, 讨论旅行" }
        XCTAssertEqual(s.last, "2 chats, 讨论旅行")
        var t = await told { $0.rows == 2 }
        XCTAssertEqual(t.current, ["true:h-title:讨论旅行"])

        // The answer ends: the chat is now "夏天去海边", which the search does not find. The other row stays, not selected.
        await b.settle()
        s = await said { $0.last == "No chat selected" }
        XCTAssertEqual(s.last, "No chat selected")
        t = await told { $0.rows == 1 }
        XCTAssertEqual(t.current, [], "no row is marked when none is selected")
        XCTAssertEqual(t.drawn, [])
        XCTAssertEqual(selected, -1)

        // The keys choose a row again, and it is said.
        b.press(125)
        XCTAssertEqual(Bench.said.last, [other.title, "先列出固定支出。", PanelController.shortDate(b.store.index.first { $0.id == other.id }!.updated)].joined(separator: ", "))
        t = await told { $0.current.count == 1 }
        XCTAssertEqual(t.current, ["true:h-title:讨论预算"])
    }

    /// The selected row is drawn again with other words (its chat was answered behind the list): the new words are said.
    func testASelectedRowThatSaysSomethingElseIsSaidAgain() async {
        await b.ask("讨论旅行", answer: "可以先定预算，再选目的地。")
        b.pressUp()
        b.type("夏天去海边")
        StandIn.queue(events: Answer.events("记得带防晒霜和泳衣。", .openai), delay: 0.8)
        b.pressReturn()
        await b.sent(2)
        b.pressHistory()
        var s = await said { $0.last == "1 chat, 讨论旅行" }
        XCTAssertEqual(s.last, "1 chat, 讨论旅行")
        await b.settle()
        s = await said { ($0.last ?? "").hasPrefix("夏天去海边, 记得带防晒霜和泳衣。") }
        XCTAssertEqual(s.last, "夏天去海边, 记得带防晒霜和泳衣。, " + PanelController.shortDate(b.session.conversation.updated))
        XCTAssertEqual(s.count, 2, "said once")
    }

    /// "Try again" on a row makes that row the selected one, whatever pressed it: Return then means the same row, and
    /// after a removal the selection is the removed row's neighbour, not the neighbour of the row selected before.
    func testTryAgainMakesItsRowTheSelectedOne() async throws {
        let c = await fill(4)
        b.pressHistory()
        _ = await told { $0.rows == 4 }

        // The newest chat can't be opened; the keys then move two rows down.
        let aside = b.dir.appendingPathComponent("aside.json")
        try FileManager.default.moveItem(at: file(c[3].id), to: aside)
        b.pressReturn()
        await retryShown()
        XCTAssertEqual(Bench.said.last, "Couldn't open this chat.", "said, and at once")
        XCTAssertEqual(Bench.saidAtOnce.last, "Couldn't open this chat.")
        b.press(125)
        b.press(125)
        var t = await told { $0.drawn == ["Sample 2"] }
        XCTAssertEqual(selected, 2)
        XCTAssertEqual(t.speaking, 0, "the page leaves the saying to the app: nothing is said twice")

        // Pressed with the file still away: the row says so again, and is the selected one.
        var before = Bench.said.count
        _ = await b.page("document.querySelector('#history .h-retry').click()")
        t = await told { $0.drawn == ["Sample 4"] }
        XCTAssertEqual(t.drawn, ["Sample 4"])
        XCTAssertEqual(t.current, ["true:h-title:Sample 4"])
        XCTAssertEqual(selected, 0)
        XCTAssertEqual(mode, "history")
        XCTAssertEqual(Array(Bench.said[before...]), ["Couldn't open this chat."], "each failure is said")
        // Return is now that row: with the file back it opens that chat.
        try FileManager.default.moveItem(at: aside, to: file(c[3].id))
        b.pressReturn()
        _ = await b.until { self.mode == "chat" }
        XCTAssertEqual(b.session.conversation.id, c[3].id)

        // A row that could not be removed, tried again while a row further down is selected.
        b.pressHistory()
        _ = await told { $0.rows == 4 && $0.drawn == ["Sample 4"] }
        b.store.discard = { _ in false }
        b.pressTrash()
        await retryShown()
        XCTAssertEqual(Bench.said.last, "Couldn't move this chat to the Trash.")
        b.press(125)
        b.press(125)
        t = await told { $0.drawn == ["Sample 2"] }
        XCTAssertEqual(t.drawn, ["Sample 2"])
        before = Bench.said.count
        b.store.discard = { (try? FileManager.default.removeItem(at: $0)) != nil }
        _ = await b.page("document.querySelector('#history .h-retry').click()")
        t = await told { $0.rows == 3 }
        XCTAssertEqual(t.drawn, ["Sample 3"], "the row next to the one that went")
        XCTAssertEqual(t.current, ["true:h-title:Sample 3"])
        XCTAssertEqual(Array(Bench.said[before...]), [spoken(c[2])])
        XCTAssertNil(b.cold().conversation(c[3].id))
        XCTAssertNotNil(b.cold().conversation(c[1].id), "the row selected before is not what was removed")
    }

    /// The input box says what it is for when it is empty: its placeholder is drawn by hand, which a screen reader
    /// would not find.
    func testTheEmptyInputBoxSaysWhatItIsFor() async {
        let box = { (self.b.panel.panel.firstResponder as? NSTextView)?.accessibilityPlaceholderValue() }
        XCTAssertEqual(box(), "Ask anything")
        b.pressHistory()
        XCTAssertEqual(box(), "Search")
        await b.escape()
        XCTAssertEqual(box(), "Ask anything")
    }
}

// MARK: - What a listing remembers of a file

/// Every launch asks each conversation file whether it is still the one its line of the list was made from. The
/// question is asked more cheaply than it was; these hold what must not change with that: the answer.
final class ListingStampTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("AskStamp-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func setTime(_ url: URL, _ sec: Int, _ nsec: Int) {
        var times = [timespec(tv_sec: sec, tv_nsec: nsec), timespec(tv_sec: sec, tv_nsec: nsec)]
        XCTAssertEqual(utimensat(AT_FDCWD, url.path, &times, 0), 0)
    }
    private func chat(_ title: String) -> Conversation {
        var c = PromptBuilder.newConversation()
        var t = Turn(userText: title)
        t.answer = "answer to " + title
        t.status = .completed
        c.title = title
        c.turns = [t]
        return c
    }
    private func indexFile() throws -> (inode: UInt64, lines: [ConversationSummary]) {
        let url = root.appendingPathComponent("index.json")
        let inode = (try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return (inode, try JSONDecoder.iso.decode([ConversationSummary].self, from: Data(contentsOf: url)))
    }

    /// The size and time of a file, as every list so far has written them down (the time through a Date, which
    /// rounds some nanoseconds another way than whole numbers would): lists written before are still believed.
    func testAFileIsRememberedTheWayItAlwaysWas() throws {
        let file = root.appendingPathComponent("f.json")
        try Data("12345".utf8).write(to: file)
        let written: [(Int, Int, String)] = [
            (1_000_000_000, 499, "5.1000000000000001"),
            (1_798_000_000, 0, "5.1798000000000000"),
            (1_798_000_000, 499_999_500, "5.1798000000500000"),
            (1_798_000_001, 999_999_999, "5.1798000002000000"),
            (1_871_723_840, 769_937_381, "5.1871723840769938"),
            (1_766_550_000, 123_456_789, "5.1766550000123457"),
            (1_900_000_000, 1_500, "5.1900000000000002"),
            (978_307_200, 500, "5.978307200000001"),
        ]
        for (sec, nsec, want) in written {
            setTime(file, sec, nsec)
            let stamp = try XCTUnwrap(Store.stamp(file))
            // Before the first dot: which version of the listing made it.
            XCTAssertEqual(String(stamp.drop { $0 != "." }.dropFirst()), want, "\(sec) s \(nsec) ns")
        }
        XCTAssertNil(Store.stamp(root.appendingPathComponent("not there.json")))
        // A link is remembered as the link, not as what it points to (as before).
        let link = root.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "f.json")
        XCTAssertNotEqual(Store.stamp(link), Store.stamp(file))
    }

    /// A launch that finds every file as its line remembers it believes the list: it is not written again.
    func testAListThatStillFitsIsBelieved() throws {
        let store = Store(root: root)
        for t in ["A", "B", "C"] { store.save(chat(t), sync: true) }
        store.flush()
        let before = try indexFile()
        XCTAssertEqual(before.lines.count, 3)
        let again = Store(root: root)
        again.flush()
        XCTAssertEqual(Set(again.index.map(\.title)), ["A", "B", "C"])
        XCTAssertEqual(try indexFile().inode, before.inode, "the list on disk was left as it was")
    }

    /// A file of the same length written at another time is another file: its line is made again from it. So is one
    /// written at the same time to another length. (Same length and same time to the microsecond can't be told apart,
    /// now as before.)
    func testAFileOfTheSameSizeWrittenLaterIsReadAgain() throws {
        let store = Store(root: root)
        var a = chat("AAAA")
        store.save(a, sync: true)
        store.save(chat("Other"), sync: true)
        store.flush()
        let file = root.appendingPathComponent("Conversations/\(a.id.uuidString).json")
        var st = stat()
        XCTAssertEqual(lstat(file.path, &st), 0)
        let size = st.st_size, sec = st.st_mtimespec.tv_sec, nsec = st.st_mtimespec.tv_nsec
        let e = JSONEncoder.iso
        e.outputFormatting = [.withoutEscapingSlashes]

        // The same length, two microseconds later.
        a.title = "BBBB"
        var data = try e.encode(a)
        try data.write(to: file)
        XCTAssertEqual(lstat(file.path, &st), 0)
        try XCTSkipIf(st.st_size != size, "the two files must be of one length for this to say anything")
        setTime(file, sec + (nsec + 2_000) / 1_000_000_000, (nsec + 2_000) % 1_000_000_000)
        var reread = Store(root: root)
        XCTAssertEqual(reread.index.first { $0.id == a.id }?.title, "BBBB")
        reread.flush()

        // Another length, at the very time the list last saw the file.
        XCTAssertEqual(lstat(file.path, &st), 0)
        let seen = st.st_mtimespec
        a.title = "CCCCCC"
        data = try e.encode(a)
        try data.write(to: file)
        setTime(file, seen.tv_sec, seen.tv_nsec)
        reread = Store(root: root)
        XCTAssertEqual(reread.index.first { $0.id == a.id }?.title, "CCCCCC")
        XCTAssertEqual(reread.index.count, 2)
    }
}
