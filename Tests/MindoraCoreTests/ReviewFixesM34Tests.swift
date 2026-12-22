import Foundation
import Testing
@testable import MindoraCore

// The M3.4 personalization review's fixes.

@Suite(.serialized) struct ReviewFixesM34Tests {
    /// 1: retention never runs with the default settings before the real ones are in.
    @Test func retentionWaitsForTheRealSettings() async throws {
        let store = try Store.inMemory()
        let clock = Clock()
        let history = TypingHistory(store: store, crypto: FakeHistoryCrypto(), now: { clock.now })
        await history.record("kept for years", bundleID: "a", appName: nil, field: "f", accepted: false)
        clock.advance(days: 120)
        let h = try ACHarness(settings: { $0.personalization.retentionDays = 3_650 }, history: history)
        // Before start: no settings applied yet, so nothing is pruned.
        await h.controller.pruneHistory()
        #expect(try await history.entries(for: "a").count == 1)
        await h.start()
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await history.entries(for: "a").count == 1)
        await h.controller.stop()
    }

    /// 2: updates replace the entry's words; no fragments, nothing counted twice.
    @Test func countsFollowTheStoredTextNotFragments() async throws {
        let history = TypingHistory(store: try Store.inMemory(), crypto: FakeHistoryCrypto())
        await history.record("see you tomor", bundleID: "a", appName: nil, field: "f", accepted: false)
        await history.record("see you tomorrow", bundleID: "a", appName: nil, field: "f", accepted: false)
        let counts = await history.wordCounts
        #expect(counts.unigrams["tomor"] == nil)
        #expect(counts.unigrams["row"] == nil)
        #expect(counts.unigrams["tomorrow"] == 1)
        #expect(counts.unigrams["see"] == 1)
        // A long field whose window slides: still counted once.
        let long = String(repeating: "alpha beta ", count: 300)
        await history.record(long, bundleID: "a", appName: nil, field: "g", accepted: false)
        await history.record(String((long + "gamma").suffix(RecordingRules.maxCharacters)), bundleID: "a", appName: nil, field: "g", accepted: false)
        let after = await history.wordCounts
        #expect(after.unigrams["gamma"] == 1)
        #expect((after.unigrams["alpha"] ?? 0) <= 300)
    }

    /// 3: a field's writes run in order: racing recordings make one row, and the visit closes.
    @Test func racingRecordingsMakeOneEntryAndTheVisitCloses() async throws {
        let history = TypingHistory(store: try Store.inMemory(), crypto: FakeHistoryCrypto())
        async let a: Void = history.record("Hello", bundleID: "app", appName: nil, field: "f", accepted: false)
        async let b: Void = history.record("Hello there", bundleID: "app", appName: nil, field: "f", accepted: false)
        async let c: Void = history.record("Hello there!", bundleID: "app", appName: nil, field: "f", accepted: false)
        _ = await (a, b, c)
        await history.endVisit("f")
        #expect(try await history.entries(for: "app").count == 1)
        await history.record("Next visit", bundleID: "app", appName: nil, field: "f", accepted: false)
        #expect(try await history.entries(for: "app").count == 2)
    }

    /// 4: taking a suggestion doesn't feed the word counts by itself (recording off here).
    @Test func acceptingDoesntLearnWithoutRecording() async throws {
        let history = TypingHistory(store: try Store.inMemory(), crypto: FakeHistoryCrypto())
        let h = try ACHarness(history: history)
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        h.tap.send(.acceptWord)
        #expect(await acEventually { h.inserter.texts.count == 1 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(await history.wordCounts.isEmpty)
        await h.controller.stop()
    }

    /// 5: a rebuild runs off the actor; recordings made meanwhile survive it, once.
    @Test func recordingsDuringARebuildSurviveIt() async throws {
        let history = TypingHistory(store: try Store.inMemory(), crypto: FakeHistoryCrypto())
        let vault = Array(repeating: String(repeating: "lorem ipsum dolor ", count: 200), count: 50)
        async let rebuild: Void = history.rebuildCounts(vault: vault)
        async let record: Void = history.record("unique words here", bundleID: "a", appName: nil, field: "f", accepted: false)
        _ = await (rebuild, record)
        let counts = await history.wordCounts
        #expect(counts.unigrams["unique"] == 1)
        #expect(counts.unigrams["lorem"] == 10_000)
    }

    /// 6: one splitter for words on both sides.
    @Test func hyphenatedWordsAreOneWord() {
        var counts = WordCounts()
        counts.add("the follow-up call. the follow-up call")
        #expect(counts.continuations(after: "follow-up", limit: 1).first?.word == "call")
        #expect(WordCounts.lastWord("send the follow-up") == "follow-up")
        #expect(WordCounts.lastWord("Done.") == nil)
    }

    @Test func subtractNeverGoesNegative() {
        var counts = WordCounts()
        counts.add("a b")
        counts.subtract("a b c")
        counts.subtract("a")
        #expect(counts.isEmpty)
        #expect(counts.bigrams.isEmpty)
    }
}
