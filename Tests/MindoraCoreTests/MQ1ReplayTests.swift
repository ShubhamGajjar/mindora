import Foundation
import Synchronization
import Testing

@testable import MindoraCore

// MQ1: personal replay (plugged in and idle only), the report, and autocomplete's counts.

@Suite struct ReplayTests {
    @Test func replayRunsOnlyPluggedInIdleAndQuiet() {
        let idle = ReplayConditions(onBattery: false, idleSeconds: 600)
        #expect(ReplayGate.blocked(idle, recording: false, dictating: false) == nil)
        #expect(ReplayGate.blocked(ReplayConditions(onBattery: nil, idleSeconds: 600), recording: false, dictating: false) == nil)
        #expect(ReplayGate.blocked(ReplayConditions(onBattery: true, idleSeconds: 600), recording: false, dictating: false) == "on battery")
        #expect(ReplayGate.blocked(ReplayConditions(onBattery: false, idleSeconds: 30), recording: false, dictating: false) == "you're using the Mac")
        #expect(ReplayGate.blocked(ReplayConditions(onBattery: false, idleSeconds: 600, lowPowerMode: true), recording: false, dictating: false) != nil)
        #expect(ReplayGate.blocked(ReplayConditions(onBattery: false, idleSeconds: 600, hot: true), recording: false, dictating: false) != nil)
        #expect(ReplayGate.blocked(idle, recording: true, dictating: false) == "a meeting is recording")
        #expect(ReplayGate.blocked(idle, recording: false, dictating: true) == "you're dictating")
    }

    @Test func casesAreCutAtWordBoundariesTheSameEveryTime() async {
        let texts: [(bundleID: String, text: String)] = [
            ("com.apple.mail", "Thanks for the update, I will review the draft and send comments tomorrow morning"),
            ("com.apple.mail", "too short"),
        ]
        let cases = AutocompleteReplay.cases(from: texts)
        #expect(cases.count == 1)
        let item = cases[0]
        #expect(item.before.hasSuffix(" ") && !item.next.isEmpty)
        #expect(texts[0].text.hasPrefix(item.before + item.next))
        #expect(AutocompleteReplay.cases(from: texts) == cases)
        // Scored on the first word, as R5's eval does.
        let right = await AutocompleteReplay.run(cases) { _ in item.next + " and more" }
        #expect(right == AutocompleteReplay.Outcome(cases: 1, firstWord: 1, empty: 0))
        let empty = await AutocompleteReplay.run(cases) { _ in nil }
        #expect(empty == AutocompleteReplay.Outcome(cases: 1, firstWord: 0, empty: 1))
    }

    func service(_ store: Store, conditions: ReplayConditions, suggest: @escaping @Sendable (String) async -> String?) throws -> (QualityService, JobQueue) {
        let events = EventBus()
        let jobs = JobQueue(store: store, events: events)
        let config = ConfigStore.memoryOnly(url: FileManager.default.temporaryDirectory.appending(path: "mq1-\(UUID().uuidString).json"))
        let parts = QualityService.Parts(
            conditions: { conditions }, busy: { (false, false) },
            typing: { [("com.apple.mail", "Thanks for the update, I will review the draft and send comments tomorrow morning")] },
            suggest: suggest, model: { "gemma-4-e2b" })
        return (QualityService(store: store, config: config, jobs: jobs, events: events, meetings: nil, stats: StatBatcher(store: store), parts: parts), jobs)
    }

    @Test func theReplayJobWaitsForPowerThenKeepsOnlyCounts() async throws {
        let store = try Store.inMemory()
        let asked = Mutex(0)
        let (blocked, _) = try service(store, conditions: ReplayConditions(onBattery: true, idleSeconds: 900)) { _ in
            asked.withLock { $0 += 1 }
            return nil
        }
        await #expect(throws: JobDeferral.self) { try await blocked.runReplay() }
        #expect(asked.withLock { $0 } == 0)
        let (ready, _) = try service(store, conditions: ReplayConditions(onBattery: false, idleSeconds: 900)) { before in
            asked.withLock { $0 += 1 }
            return "the draft"
        }
        try await ready.runReplay()
        #expect(asked.withLock { $0 } == 1)
        let counters = Dictionary(try await store.statCounters(from: nil).map { ($0.name, $0.count) }, uniquingKeysWith: +)
        #expect(counters[StatName.replayCases] == 1 && counters["autocomplete.replay.cases.model.gemma-4-e2b"] == 1)
        // The next run is queued a day on.
        let next = try await store.jobs(kind: QualityService.replayJob, state: .queued)
        #expect(next.count == 1 && next[0].runAfter > Date().addingTimeInterval(23 * 3_600))
        // Nothing but numbers was stored.
        #expect(counters.keys.allSatisfy { !$0.contains("draft") && !$0.contains("review") })
    }
}

@Suite struct QualityReportTests {
    @Test func theReportTurnsCountsIntoRates() {
        let day = "2026-12-20"
        func counter(_ name: String, _ count: Int) -> StatCounter { StatCounter(day: day, name: name, count: count) }
        let report = QualityReport.build([
            counter(StatName.dictationEditWords, 200), counter(StatName.dictationEditChanged, 20),
            counter(StatName.dictationEdit(StatName.dictationEditWords, category: .chat), 100),
            counter(StatName.dictationEdit(StatName.dictationEditChanged, category: .chat), 5),
            counter(StatName.dictationEdit(StatName.dictationEditWords, language: "Hinglish"), 50),
            counter(StatName.dictationEdit(StatName.dictationEditChanged, language: "Hinglish"), 10),
            counter(StatName.dictationRomanized, 10), counter(StatName.dictationRomanizeFallback, 1),
            counter(StatName.autocompleteShown, 100), counter(StatName.autocompleteTaken, 30), counter(StatName.autocompleteChecked, 20),
            counter(StatName.autocompleteKept, 18), counter(StatName.autocomplete(StatName.autocompleteShown, position: .midWord), 40),
            counter(StatName.autocomplete(StatName.autocompleteTaken, position: .midWord), 20),
            counter(StatName.meetingChecked, 50), counter(StatName.meetingFlagged, 5),
            counter(StatName.meeting(StatName.meetingSummaries, reason: .series), 4), counter(StatName.meeting(StatName.meetingEdited, reason: .series), 1),
            StatCounter(day: "2026-11-01", name: StatName.autocompleteShown, count: 1_000),
        ], from: "2026-12-01")
        #expect(report.postEdit.rate == 0.1)
        #expect(report.postEditByCategory[.chat]?.rate == 0.05)
        #expect(report.postEditByLanguage["hinglish"]?.rate == 0.2)
        #expect(report.romanizer.rate == 0.1)
        #expect(report.acceptance.rate == 0.3 && report.keeping.rate == 0.9)
        #expect(report.acceptanceByPosition[.midWord]?.rate == 0.5)
        #expect(report.flags.rate == 0.1)
        #expect(report.editedByReason[.series]?.rate == 0.25)
        let numbers = report.numbers
        #expect(numbers["dictation.postEditRate"] == 0.1 && numbers["autocomplete.acceptRate.midWord"] == 0.5)
        #expect(QualityReport.build([]).postEdit.rate == nil)
    }
}

@Suite(.serialized) struct AutocompleteQualityTests {
    final class Recorded: AutocompleteQualityRecording {
        let names = Mutex<[String]>([])
        func record(_ names: [String]) async { self.names.withLock { $0 += names } }
    }

    @Test func shownAndTakenAreCountedByPositionKindAndModel() async throws {
        let h = try ACHarness()
        let recorded = Recorded()
        await h.controller.useQuality(recorded)
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        #expect(await acEventually { recorded.names.withLock { $0 }.contains(StatName.autocompleteShown) })
        let shown = recorded.names.withLock { $0 }
        // Asked right after "for": mid-word; TextEdit is a documents app.
        #expect(shown.contains("autocomplete.q.shown.pos.midWord"))
        #expect(shown.contains("autocomplete.q.shown.cat.documents"))
        h.tap.send(.acceptWord)
        #expect(await acEventually { recorded.names.withLock { $0 }.contains(StatName.autocompleteTaken) })
        #expect(recorded.names.withLock { $0 }.contains("autocomplete.q.taken.cat.documents"))
        // Thirty seconds on, the taken words are looked for again in the field.
        h.reader.set { $0.before = "Thanks for the meeting" }
        await h.controller.checkKept()
        await h.controller.stop()
    }

    @Test func aKeptCheckCountsOnlyItsOwnFieldStillHoldingTheWords() async throws {
        let h = try ACHarness()
        let recorded = Recorded()
        await h.controller.useQuality(recorded)
        await h.start()
        h.type("Thanks for the meeting")
        _ = await acEventually { await h.controller.currentFieldText()?.text == "Thanks for the meeting" }
        let field = try #require(await h.controller.currentFieldText())
        await h.controller.addKeptCheck(KeptCheck(field: field.field, chunk: "the meeting", at: field.now - 31, names: [StatName.autocompleteTaken]))
        await h.controller.addKeptCheck(KeptCheck(field: field.field, chunk: "gone words", at: field.now - 31, names: [StatName.autocompleteTaken]))
        await h.controller.addKeptCheck(KeptCheck(field: "elsewhere", chunk: "x", at: field.now - 31, names: [StatName.autocompleteTaken]))
        await h.controller.checkKept()
        #expect(await acEventually { recorded.names.withLock { $0 }.filter { $0 == StatName.autocompleteChecked }.count == 2 })
        #expect(recorded.names.withLock { $0 }.filter { $0 == StatName.autocompleteKept }.count == 1)
        await h.controller.stop()
    }
}

extension AutocompleteController {
    /// For tests: a check as if a suggestion had been taken.
    func addKeptCheck(_ check: KeptCheck) { keptChecks.append(check) }
}
