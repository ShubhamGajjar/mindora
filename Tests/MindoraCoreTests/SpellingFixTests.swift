import Foundation
import Synchronization
import Testing
@testable import MindoraCore

// M3.3b: fix spelling as you type.

/// A spell checker that knows a few typos and their fixes, and records what it learned.
final class FakeSpelling: SpellChecking {
    let fixes: [String: String]
    let learned = Mutex<[String]>([])

    init(_ fixes: [String: String] = ["recieve": "receive", "teh": "the", "mispelled": "misspelled", "beleive": "believe"]) {
        self.fixes = fixes
    }

    func looksMisspelled(_ word: String, partial: Bool) async -> Bool {
        let lower = word.lowercased()
        if learned.withLock({ $0.contains(lower) }) { return false }
        return fixes[lower] != nil || lower == "zzqx"
    }

    func correction(for word: String, sample: String) async -> String? {
        let lower = word.lowercased()
        if learned.withLock({ $0.contains(lower) }) { return nil }
        return fixes[lower]
    }

    func learn(_ word: String) async { learned.withLock { $0.append(word.lowercased()) } }
}

/// Records each replacement; refuses the methods in `refuses`.
final class FakeReplacer: WordReplacing {
    let calls = Mutex<[(SpellingReplacement, InsertionMethod)]>([])
    let behind = Mutex<[Bool]>([])
    let refuses: Set<InsertionMethod>

    init(refuses: Set<InsertionMethod> = []) { self.refuses = refuses }

    func replace(_ replacement: SpellingReplacement, using method: InsertionMethod, bundleID: String?, fieldIsBehind: Bool) async -> Bool {
        calls.withLock { $0.append((replacement, method)) }
        behind.withLock { $0.append(fieldIsBehind) }
        return !refuses.contains(method)
    }

    var replaced: [SpellingReplacement] { calls.withLock { $0.filter { !refuses.contains($0.1) }.map(\.0) } }
    var methods: [InsertionMethod] { calls.withLock { $0.map(\.1) } }
}

@Suite struct SpellingSpottingTests {
    @Test func theWordAtABoundaryOrWhileTyped() {
        #expect(SpellingFix.candidate(before: "I will recieve ") == SpellingCandidate(word: "recieve", suffix: " ", partial: false))
        #expect(SpellingFix.candidate(before: "I will recieve,") == SpellingCandidate(word: "recieve", suffix: ",", partial: false))
        #expect(SpellingFix.candidate(before: "did you recieve? ") == SpellingCandidate(word: "recieve", suffix: "? ", partial: false))
        #expect(SpellingFix.candidate(before: "I will reciev") == SpellingCandidate(word: "reciev", suffix: "", partial: true))
        // Under 3 letters while typing; 2 is enough once finished.
        #expect(SpellingFix.candidate(before: "so te") == nil)
        #expect(SpellingFix.candidate(before: "so te ")?.word == "te")
        // A line break or a long run of punctuation ends the search.
        #expect(SpellingFix.candidate(before: "recieve\n") == nil)
        #expect(SpellingFix.candidate(before: "recieve!!!!") == nil)
        #expect(SpellingFix.candidate(before: "") == nil)
    }

    @Test func ignoresURLsEmailsHandlesPathsAndCode() {
        for text in [
            "see https://exmaple.com ", "see https://exmaple", "mail jon@exmaple.com ", "ping @jonn ", "tag #recieve ",
            "open ~/Documnts ", "run my_functon ", "call fooBar ", "file reprot.txt ", "see www.exmaple ", "key=valeu ",
            "v2recieve ", "<divv ",
        ] {
            #expect(SpellingFix.candidate(before: text) == nil, "\(text)")
        }
    }

    @Test func ignoresAcronymsAndMixedCase() {
        #expect(SpellingFix.candidate(before: "the NASAA ") == nil)
        #expect(SpellingFix.candidate(before: "my iPhonne ") == nil)
        #expect(SpellingFix.candidate(before: "Recieve ")?.word == "Recieve")
    }

    @Test func customWordsAndTheDictionaryAreKnown() {
        let known = SpellingFix.knownWords(
            customWords: ["Mindora", "Priya Sharma"], dictionary: [DictionaryEntry(heard: "jira", write: "Jiraa")])
        #expect(SpellingFix.isKnown("mindora", known: known))
        #expect(SpellingFix.isKnown("Sharma", known: known))
        #expect(SpellingFix.isKnown("JIRAA", known: known))
        #expect(!SpellingFix.isKnown("recieve", known: known))
    }

    @Test func quotesAroundTheWordStayOutOfIt() {
        let candidate = SpellingFix.candidate(before: "he said 'recieve' ")
        #expect(candidate == SpellingCandidate(word: "recieve", suffix: "' ", partial: false))
        #expect(SpellingFix.candidate(before: "it's teh ")?.word == "teh")
        #expect(SpellingFix.candidate(before: "dont ")?.word == "dont")
    }
}

@Suite struct SpellingCaseTests {
    @Test func keepsTheTypedCapitals() {
        #expect(SpellingFix.matchCase("receive", like: "recieve") == "receive")
        #expect(SpellingFix.matchCase("receive", like: "Recieve") == "Receive")
        #expect(SpellingFix.matchCase("receive", like: "RECIEVE") == "RECEIVE")
        // The checker's proper nouns keep their capitals unless typed in capitals.
        #expect(SpellingFix.matchCase("English", like: "englsh") == "English")
        #expect(SpellingFix.matchCase("McDonald", like: "Mcdonld") == "McDonald")
        #expect(SpellingFix.matchCase("McDonald", like: "MCDONLD") == "MCDONALD")
    }

    @Test func aReplacementNeedsAChange() {
        let candidate = SpellingCandidate(word: "Recieve", suffix: ". ", partial: false)
        #expect(SpellingFix.replacement(for: candidate, correction: "receive") == SpellingReplacement(word: "Recieve", suffix: ". ", fix: "Receive"))
        #expect(SpellingFix.replacement(for: candidate, correction: "Recieve") == nil)
        #expect(SpellingFix.replacement(for: candidate, correction: "  ") == nil)
    }
}

@Suite struct SpellingReplacementPlanTests {
    @Test func rangeMathAndBackspaces() {
        let plan = SpellingReplacement(word: "recieve", suffix: ", ", fix: "receive")
        #expect(plan.unitsBeforeCaret == 9)
        #expect(plan.wordUnits == 7)
        #expect(plan.caretAfterFix == 9)
        #expect(plan.backspaces == 9)
        #expect(plan.retyped == "receive, ")
        // Characters, not UTF-16 units: an accented word counts its letters for Backspace.
        let accented = SpellingReplacement(word: "cafe\u{301}e", suffix: " ", fix: "café")
        #expect(accented.backspaces == 6)
        #expect(accented.unitsBeforeCaret == 7)
        #expect(accented.caretAfterFix == 5)
    }

    @Test func confirmsBeforeReplacing() {
        let plan = SpellingReplacement(word: "recieve", suffix: " ", fix: "receive")
        #expect(plan.stillApplies(before: "I will recieve "))
        #expect(plan.stillApplies(before: "recieve "))
        #expect(!plan.stillApplies(before: "I will recieve t"))
        #expect(!plan.stillApplies(before: "I will recieve"))
        #expect(!plan.stillApplies(before: "I will xrecieve "))
        #expect(!plan.stillApplies(before: "I will receive "))
    }
}

@Suite struct SpellingDismissalTests {
    @Test func perFieldAndBounded() {
        var dismissals = SpellingDismissals()
        dismissals.dismiss("Recieve", in: "a")
        #expect(dismissals.isDismissed("recieve", in: "a"))
        #expect(!dismissals.isDismissed("recieve", in: "b"))
        for index in 0..<SpellingDismissals.maxFields { dismissals.dismiss("x", in: "f\(index)") }
        #expect(!dismissals.isDismissed("recieve", in: "a"))
    }
}

@Suite struct SpellingConfigTests {
    @Test func onByDefaultAndLenient() throws {
        #expect(MindoraConfig.Autocomplete().fixSpelling)
        func decode(_ json: String) throws -> MindoraConfig.Autocomplete {
            try JSONDecoder().decode(MindoraConfig.self, from: Data(json.utf8)).autocomplete
        }
        #expect(try decode(#"{"autocomplete": {"fixSpelling": false}}"#).fixSpelling == false)
        #expect(try decode(#"{"autocomplete": {"fixSpelling": "nope", "typoGuard": false}}"#).fixSpelling)
        #expect(try decode(#"{"autocomplete": {"fixSpelling": "nope", "typoGuard": false}}"#).typoGuard == false)
        #expect(try decode(#"{"autocomplete": {}}"#).fixSpelling)
        var settings = MindoraConfig.Autocomplete()
        settings.fixSpelling = false
        let round = try JSONDecoder().decode(MindoraConfig.Autocomplete.self, from: JSONEncoder().encode(settings))
        #expect(round.fixSpelling == false)
    }

    @Test func statsCountFixes() async throws {
        let store = try Store.inMemory()
        try await store.recordAutocomplete([AutocompleteStatsDelta(day: "2026-12-17", bundleID: "a", fixesOffered: 2, fixesAccepted: 1)])
        try await store.recordAutocomplete([AutocompleteStatsDelta(day: "2026-12-17", bundleID: "a", fixesOffered: 1)])
        let now = Date()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let rows = try await store.autocompleteStats(days: 3650, now: now, calendar: calendar).filter { $0.bundleID == "a" }
        #expect(rows.first?.fixesOffered == 3)
        #expect(rows.first?.fixesAccepted == 1)
    }
}

@Suite(.serialized) struct SpellingControllerTests {
    private func harness(
        replacer: FakeReplacer = FakeReplacer(), spelling: FakeSpelling = FakeSpelling(),
        settings: @escaping (inout MindoraConfig.Autocomplete) -> Void = { _ in }
    ) throws -> ACHarness {
        try ACHarness(settings: settings, spellingSpy: spelling, replacer: replacer)
    }

    @Test func aFixComesBeforeACompletionAndTabSwapsItIn() async throws {
        let replacer = FakeReplacer()
        let h = try harness(replacer: replacer)
        await h.start()
        h.type("I will Recieve ")
        #expect(await acEventually { h.presenter.last?.spelling != nil })
        let shown = try #require(h.presenter.last)
        #expect(shown.spelling == SpellingDisplay(word: "Recieve", fix: "Receive"))
        // No key hints (M3.13: the user knows Tab and Esc).
        #expect(shown.hint == nil)
        #expect(h.tap.isArmed)
        // R2: the model was asked alongside the spell check, but no completion shows while the fix waits.
        #expect(h.presenter.shown.withLock { $0.allSatisfy { $0.spelling != nil } })
        h.tap.send(.acceptWord)
        #expect(await acEventually { replacer.replaced == [SpellingReplacement(word: "Recieve", suffix: " ", fix: "Receive")] })
        #expect(replacer.methods == [.accessibility])
        #expect(h.inserter.texts.isEmpty)
        // The field now reads fixed: normal completion resumes.
        h.reader.set { $0.before = "I will Receive " }
        #expect(await acEventually { await !h.engine.calls.isEmpty })
        await h.controller.flushStats()
        let deltas = h.stats.deltas.withLock { $0 }
        #expect(deltas.reduce(0) { $0 + $1.fixesOffered } == 1)
        #expect(deltas.reduce(0) { $0 + $1.fixesAccepted } == 1)
        await h.controller.stop()
    }

    @Test func keystrokesWhenAccessibilityRefuses() async throws {
        let replacer = FakeReplacer(refuses: [.accessibility])
        let h = try harness(replacer: replacer)
        await h.start()
        h.type("teh ")
        #expect(await acEventually { h.presenter.last?.spelling != nil })
        h.tap.send(.acceptAll)
        #expect(await acEventually { replacer.methods == [.accessibility, .keystrokes] })
        await h.controller.stop()
    }

    @Test func nothingChangesWhenTheTextMovedOn() async throws {
        let replacer = FakeReplacer()
        let h = try harness(replacer: replacer)
        await h.start()
        h.type("teh ")
        #expect(await acEventually { h.presenter.last?.spelling != nil })
        // Typed on before the reading caught up: Tab re-reads and finds the word isn't last.
        h.reader.set { $0.before = "teh cat" }
        h.tap.send(.acceptWord)
        try await Task.sleep(for: .milliseconds(150))
        #expect(replacer.calls.withLock { $0.isEmpty })
        await h.controller.stop()
    }

    @Test func escDismissesAndTheWordIsntOfferedAgainInThatField() async throws {
        let h = try harness()
        await h.start()
        h.type("teh ")
        #expect(await acEventually { h.presenter.last?.spelling != nil })
        h.tap.send(.dismiss)
        #expect(await acEventually { !h.presenter.isVisible })
        let offered = h.presenter.shown.withLock { $0.filter { $0.spelling != nil }.count }
        h.type("teh")
        try await Task.sleep(for: .milliseconds(100))
        h.type("teh ")
        try await Task.sleep(for: .milliseconds(200))
        #expect(h.presenter.shown.withLock { $0.filter { $0.spelling != nil }.count } == offered)
        // Dismissed words don't hold completions back either.
        #expect(await acEventually { await !h.engine.calls.isEmpty })
        // Another field: offered again.
        h.reader.set {
            $0.fieldID = "field-2"
            $0.before = ""
        }
        h.pulses.press(.click)
        try await Task.sleep(for: .milliseconds(50))
        h.type("teh ")
        #expect(await acEventually { h.presenter.shown.withLock { $0.filter { $0.spelling != nil }.count } == offered + 1 })
        await h.controller.stop()
    }

    @Test func typingOnDismissesIt() async throws {
        let h = try harness()
        await h.start()
        h.type("teh ")
        #expect(await acEventually { h.presenter.last?.spelling != nil })
        h.type("teh c")
        #expect(await acEventually { h.presenter.last?.spelling == nil && h.presenter.isVisible || !h.presenter.isVisible })
        h.type("teh c teh ")
        try await Task.sleep(for: .milliseconds(150))
        #expect(h.presenter.shown.withLock { $0.filter { $0.spelling != nil }.count } == 1)
        await h.controller.stop()
    }

    @Test func learnSpellingTeachesTheChecker() async throws {
        let spelling = FakeSpelling()
        let h = try harness(spelling: spelling)
        await h.start()
        h.type("mispelled ")
        #expect(await acEventually { h.presenter.last?.spelling != nil })
        h.presenter.send(.learnSpelling("mispelled"))
        #expect(await acEventually { spelling.learned.withLock { $0 } == ["mispelled"] })
        #expect(await acEventually { !h.presenter.isVisible || h.presenter.last?.spelling == nil })
        await h.controller.stop()
    }

    @Test func customWordsAreNeverFlagged() async throws {
        let h = try harness()
        _ = try await h.config.update { $0.meetings.customWords = ["teh"] }
        await h.start()
        h.type("teh ")
        #expect(await acEventually { await !h.engine.calls.isEmpty })
        #expect(h.presenter.shown.withLock { $0.allSatisfy { $0.spelling == nil } })
        await h.controller.stop()
    }

    /// Review fix: the verdict doesn't wait for the model, or need one.
    @Test func aFixShowsWithoutAModelAndBeforeASlowReply() async throws {
        let engine = FakeSuggestionEngine()
        await engine.setFailLoad(true)
        let h = try ACHarness(engine: engine, spellingSpy: FakeSpelling(), replacer: FakeReplacer())
        await h.start()
        h.type("I will Recieve ")
        #expect(await acEventually { h.presenter.last?.spelling != nil })
        await h.controller.stop()

        let slow = FakeSuggestionEngine()
        await slow.setDelay(.seconds(3))
        let s = try ACHarness(engine: slow, spellingSpy: FakeSpelling(), replacer: FakeReplacer())
        await s.start()
        s.type("I will Recieve ")
        #expect(await acEventually(1.5) { s.presenter.last?.spelling != nil })
        await s.controller.stop()
    }

    @Test func offMeansTheTypoGuardWaitsAsBefore() async throws {
        let h = try harness(settings: { $0.fixSpelling = false })
        await h.start()
        h.type("teh ")
        try await Task.sleep(for: .milliseconds(200))
        // R2: the typo guard's wait wins over the reply asked alongside it: nothing shows.
        #expect(h.presenter.shown.withLock { $0.isEmpty })
        await h.controller.stop()
    }

    @Test func noReplacerNoFixes() async throws {
        let h = try ACHarness(settings: { $0.typoGuard = false }, spellingSpy: FakeSpelling())
        await h.start()
        h.type("teh ")
        #expect(await h.waitForSuggestion())
        #expect(h.presenter.last?.spelling == nil)
        await h.controller.stop()
    }
}
