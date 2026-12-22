import Foundation
import Synchronization
import Testing
@testable import MindoraCore

// R2: readings in order, one request per state, the spell check alongside, the text after the
// caret completed, Tab never taken for nothing, and an anchored window (docs/specs/R2.md).

/// Counts spell-checker questions.
final class CountingSpelling: SpellChecking {
    let asked = Mutex(0)
    let misspelled: Set<String>
    init(misspelled: Set<String> = []) { self.misspelled = misspelled }
    func looksMisspelled(_ word: String, partial: Bool) async -> Bool {
        asked.withLock { $0 += 1 }
        return misspelled.contains(word.lowercased())
    }
}

@Suite(.serialized) struct AutocompletePipelineTests {
    @Test func anOlderReadingDeliveredLateIsDropped() async throws {
        let h = try ACHarness()
        await h.start()
        h.reader.set { $0.readAt = 1_000 }
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        // A reading started earlier (before the last letters) arrives after the newer one.
        h.reader.set {
            $0.readAt = 500
            $0.before = "Thanks f"
        }
        h.pulses.press(.scroll)
        #expect(await acEventually { await h.controller.trace.contains { $0.kind == "stale" } })
        // It never became the base: the lag model doesn't think "or" went missing.
        #expect(await !h.controller.trace.contains { $0.kind == "behind" })
        await h.controller.stop()
    }

    @Test func theSameQuestionIsntAskedTwiceWhileItsBeingAsked() async throws {
        let engine = FakeSuggestionEngine()
        await engine.setDelay(.milliseconds(900))
        let h = try ACHarness(engine: engine)
        await h.start()
        h.reader.set { $0.readAt = 1 }
        h.type("Thanks for")
        #expect(await acEventually { await !h.engine.suggestions.isEmpty })
        // The same text again, read anew while the first request is out (the watcher reports a
        // reading only when something in it changed: here the caret's rectangle, a little).
        h.reader.set {
            $0.readAt = 2
            $0.caret?.x += 1
        }
        h.pulses.press(.text)
        #expect(await acEventually { await h.controller.trace.contains { $0.kind == "skip" && $0.word == "asking" } })
        #expect(await h.waitForSuggestion())
        #expect(await h.engine.suggestions.count == 1)
        await h.controller.stop()
    }

    @Test func anAnsweredQuestionIsShownAgainWithoutTheModel() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        let asked = await h.engine.suggestions.count
        // A click hides it; typing resumes on the same text (read anew).
        h.pulses.press(.click)
        #expect(await acEventually { !h.presenter.isVisible })
        h.reader.set {
            $0.readAt += 1
            $0.caret?.x += 1
        }
        h.pulses.press(.text)
        #expect(await acEventually { await h.controller.trace.contains { $0.kind == "skip" && $0.word == "answered" } })
        #expect(await acEventually { h.presenter.isVisible })
        #expect(await h.engine.suggestions.count == asked)
        await h.controller.stop()
    }

    @Test func lettersBeforeAStaleCaretComeOffTheTextAfterIt() async throws {
        let h = try ACHarness()
        await h.start()
        h.reader.set { $0.fieldLength = 9 }
        h.type("Thanks fo")
        #expect(await h.waitForSuggestion())
        // "r" is typed; the app updated its text (one longer) but not its caret: "r" reads as after it.
        h.reader.set {
            $0.before = "Thanks fo"
            $0.after = "r"
            $0.fieldLength = 10
            $0.readAt += 1
        }
        h.pulses.press(.text, characters: "r")
        #expect(await acEventually { await h.engine.calls.last?.before == "Thanks for" })
        #expect(await h.waitForSuggestion())
        await h.controller.stop()
    }

    /// Review fix: an app that hasn't drawn the key at all shows the real text after the caret, even
    /// when it begins with the letter typed: it stays, and the caret is inside text.
    @Test func realTextAfterTheCaretStaysWhenTheAppHasntDrawnTheKey() async throws {
        let h = try ACHarness()
        await h.start()
        h.reader.set {
            $0.after = "rbit"
            $0.fieldLength = 13
        }
        h.type("Thanks fo")
        try await Task.sleep(for: .milliseconds(150))
        h.reader.set { $0.readAt += 1 }
        h.pulses.press(.text, characters: "r")
        #expect(await acEventually { await h.controller.trace.contains { $0.kind == "behind" } })
        try await Task.sleep(for: .milliseconds(200))
        // Inside text ("rbit" still follows the caret): nothing is suggested for "Thanks for".
        #expect(await !h.engine.suggestions.contains { $0.before == "Thanks for" })
        await h.controller.stop()
    }

    @Test func aTabThatWentToTheAppHidesTheSuggestion() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks")
        #expect(await h.waitForSuggestion())
        // A Tab the consuming tap didn't take (it reaches the listen-only tap only then).
        h.pulses.press(.tab)
        #expect(await acEventually { !h.presenter.isVisible })
        await h.controller.stop()
    }

    @Test func aTabIsReplayedWhenNothingCouldBeTyped() async throws {
        let h = try ACHarness(inserter: ACInserter(refuses: [.accessibility, .keystrokes]))
        await h.start()
        h.type("Thanks")
        #expect(await h.waitForSuggestion())
        h.tap.send(.acceptWord)
        #expect(await acEventually { !h.tap.replays.withLock { $0 }.isEmpty })
        await h.controller.stop()
    }

    @Test func aChordJustAfterTheTabStillBlocksTheReplay() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks")
        #expect(await h.waitForSuggestion())
        h.reader.set { $0.before = "Thanks x" }
        h.reader.delay.withLock { $0 = .milliseconds(60) }
        h.tap.send(.acceptWord)
        try await Task.sleep(for: .milliseconds(20))
        // ⌘V within 0.15 s of the Tab: ignored for hiding, but it still counts as a key since.
        h.pulses.press(.shortcut)
        // Q2: the accept stops as soon as it sees the key ("overtaken"): no replay, no insert.
        #expect(await acEventually { await h.controller.trace.contains { $0.kind == "accept" && $0.word == "overtaken" } })
        #expect(h.tap.replays.withLock { $0 }.isEmpty)
        #expect(h.inserter.texts.isEmpty)
        await h.controller.stop()
    }

    @Test func spellingVerdictsAreAskedOncePerWord() async throws {
        let spelling = CountingSpelling()
        let h = try ACHarness(spellingSpy: spelling)
        #expect(await h.controller.misspelled("meeting", partial: false) == false)
        #expect(await h.controller.misspelled("meeting", partial: false) == false)
        #expect(spelling.asked.withLock { $0 } == 1)
        // Partial and whole are separate questions.
        _ = await h.controller.misspelled("meeting", partial: true)
        #expect(spelling.asked.withLock { $0 } == 2)
    }

    @Test func aSuggestionTypedOutDisarmsRatherThanTakingTab() async throws {
        let h = try ACHarness(engine: FakeSuggestionEngine(suggest: { _ in " now" }))
        await h.start()
        h.type("Thanks")
        #expect(await h.waitForSuggestion())
        #expect(h.tap.isArmed)
        // All of it typed ahead: nothing is left for Tab to insert, so Tab goes to the app.
        for character in [" ", "n", "o", "w"] { h.tap.send(.typed(character)) }
        #expect(await acEventually { !h.tap.isArmed })
        await h.controller.stop()
    }

    @Test func aTabThatFoundNothingToTakeGoesToTheAppIfNothingCameSince() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks")
        #expect(await h.waitForSuggestion())
        // The field changed under the suggestion, without a key Mindora saw.
        h.reader.set { $0.before = "Thanks x" }
        h.tap.send(.acceptWord)
        #expect(await acEventually { !h.tap.replays.withLock { $0 }.isEmpty })
        #expect(h.inserter.texts.isEmpty)
        await h.controller.stop()
    }

    @Test func aTabIsNotReplayedAfterALaterKey() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks")
        #expect(await h.waitForSuggestion())
        h.reader.set { $0.before = "Thanks x" }
        // The re-read takes a while; a key lands meanwhile, so a replayed Tab would come after it.
        h.reader.delay.withLock { $0 = .milliseconds(150) }
        h.tap.send(.acceptWord)
        try await Task.sleep(for: .milliseconds(40))
        h.pulses.press(.text, characters: "y")
        // Q2: the key went to the app first, so nothing is inserted after it ("he llo").
        #expect(await acEventually { await h.controller.trace.contains { $0.kind == "accept" && $0.word == "overtaken" } })
        #expect(h.tap.replays.withLock { $0 }.isEmpty)
        #expect(h.inserter.texts.isEmpty)
        await h.controller.stop()
    }

    /// Q2: Tab, then a space typed while the field is read again: the space stays, the accepted
    /// word isn't typed after it.
    @Test func aKeyDuringTheAcceptsReadingWinsOverTheAccept() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks")
        #expect(await h.waitForSuggestion())
        h.reader.delay.withLock { $0 = .milliseconds(150) }
        h.tap.send(.acceptWord)
        try await Task.sleep(for: .milliseconds(40))
        h.pulses.press(.text, characters: " ")
        #expect(await acEventually { await h.controller.trace.contains { $0.kind == "accept" && $0.word == "overtaken" } })
        #expect(h.inserter.texts.isEmpty)
        await h.controller.stop()
    }

    @Test func theReplyTraceCarriesTheEnginesReuse() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        let reply = try #require(await h.controller.trace.last { $0.kind == "reply" })
        #expect(reply.numbers["reused"] != nil && reply.numbers["decoded"] != nil && reply.numbers["prompt"] != nil)
    }
}

@Suite struct AnchoredWindowTests {
    @Test func theAnchorSitsOnAGridAndMovesAChunkAtATime() {
        #expect(TextWindow.anchor(caret: 1_200, before: 1_500, chunk: 1_000) == 0)
        #expect(TextWindow.anchor(caret: 2_600, before: 1_500, chunk: 1_000) == 1_000)
        #expect(TextWindow.anchor(caret: 3_499, before: 1_500, chunk: 1_000) == 1_000)
        #expect(TextWindow.anchor(caret: 3_500, before: 1_500, chunk: 1_000) == 2_000)
    }

    @Test func typingAtTheCaretKeepsTheWindowsStart() {
        // 5,000 characters of lines, then typing at the end.
        let lines = (0..<100).map { "Line number \($0) has some words in it, more or less." }.joined(separator: "\n")
        var starts: Set<String> = []
        for typed in ["", "N", "No", "Now ", "Now we", "Now we type more and more words"] {
            let text = lines + "\n" + typed
            let caret = text.utf16.count
            let anchor = TextWindow.anchor(caret: caret, before: 1_500, chunk: 1_000)
            let stretch = String(decoding: Array(text.utf16)[anchor...], as: UTF16.self)
            let window = TextWindow.make(text: stretch, offset: anchor, caret: caret, before: 2_500, after: 300, fieldLength: caret, anchored: true)
            starts.insert(String(window.before.prefix(40)))
            // It starts with a whole line.
            #expect(window.before.hasPrefix("Line number "))
            #expect(window.before.hasSuffix(typed))
        }
        #expect(starts.count == 1)
    }
}
