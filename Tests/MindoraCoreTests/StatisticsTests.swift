import Foundation
import GRDB
import Testing

@testable import MindoraCore

/// B4: Today › Statistics' counts, report and CSV.
struct StatisticsTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)  // 2027-01-15 08:00 UTC

    private func day(_ offset: Int) -> String {
        AutocompleteStatsDelta.day(of: now.addingTimeInterval(Double(offset) * 86_400), calendar: calendar)
    }

    @Test func rangesStartAtTheRightDay() {
        #expect(StatsRange.today.start(now: now, calendar: calendar) == calendar.startOfDay(for: now))
        #expect(StatsRange.week.start(now: now, calendar: calendar) == calendar.startOfDay(for: now).addingTimeInterval(-6 * 86_400))
        #expect(StatsRange.all.start(now: now, calendar: calendar) == nil)
        #expect(StatsRange.allCases.map(\.title) == ["Today", "7 days", "14 days", "30 days", "All"])
    }

    @Test func theReportSumsEachFeature() {
        let autocomplete = [
            AutocompleteStatsRow(day: day(0), bundleID: "com.tinyspeck.slackmacgap", shown: 100, accepted: 40, words: 90, characters: 400, fixesOffered: 0, fixesAccepted: 0, taken: 38),
            AutocompleteStatsRow(day: day(-1), bundleID: "com.apple.mail", shown: 50, accepted: 20, words: 40, characters: 200, fixesOffered: 0, fixesAccepted: 0, taken: 0),
            AutocompleteStatsRow(day: day(-30), bundleID: "com.apple.mail", shown: 999, accepted: 999, words: 1, characters: 1, fixesOffered: 0, fixesAccepted: 0, taken: 999),
        ]
        let counters = [
            StatCounter(day: day(0), name: StatName.dictationWords, count: 400),
            StatCounter(day: day(0), name: StatName.dictationSessions, count: 4),
            StatCounter(day: day(0), name: StatName.dictationSpeechMs, count: 120_000),
            StatCounter(day: day(0), name: StatName.dictationWords(in: "Hinglish"), count: 300),
            StatCounter(day: day(0), name: StatName.dictationWords(in: "English"), count: 100),
            StatCounter(day: day(0), name: StatName.meetingQuestions, count: 3),
            StatCounter(day: day(0), name: StatName.assistantRuns, count: 5),
            StatCounter(day: day(0), name: StatName.assistantApprovals, count: 2),
            StatCounter(day: day(0), name: StatName.assistantAlwaysAllow, count: 1),
        ]
        let meetings = [MeetingTally(start: now.addingTimeInterval(-3_600), duration: 2_700), MeetingTally(start: now.addingTimeInterval(-40 * 86_400), duration: 600)]
        let actions = [ActionTally(at: now, outcome: "ran"), ActionTally(at: now, outcome: "undone"), ActionTally(at: now, outcome: "denied")]
        let calls = [
            ModelCallTally(at: now, provider: "ollama", model: "gemma4:26b", purpose: "summary", durationMs: 1_900, ok: true),
            ModelCallTally(at: now, provider: "ollama", model: "gemma4:26b", purpose: "summary", durationMs: 2_100, ok: true),
            ModelCallTally(at: now, provider: "anthropic", model: "claude-opus-5-5", purpose: "chat", durationMs: 900, ok: true),
        ]
        let report = StatisticsReport.build(
            range: .week, now: now, calendar: calendar, autocomplete: autocomplete, counters: counters, meetings: meetings, actions: actions,
            calls: calls)
        #expect(report.taken == 58, "38 taken, plus 20 accepted from a day before `taken` was counted")
        #expect(report.shown == 150 && report.characters == 600)
        #expect(report.takenByApp.map(\.name) == ["com.tinyspeck.slackmacgap", "com.apple.mail"])
        #expect(report.words == 400 && report.sessions == 4 && report.wordsPerMinute == 200)
        #expect(report.wordsByLanguage.map(\.name) == ["Hinglish", "English"])
        #expect(report.meetings == 1 && report.recorded == 2_700 && report.questions == 3)
        #expect(report.runs == 5 && report.actions == 2 && report.undone == 1 && report.approvals == 2 && report.alwaysAllow == 1)
        #expect(report.localCalls == 2 && report.cloudCalls == 1)
        #expect(report.speeds.first(where: { $0.job == "Summary section" })?.medianMs == 2_100)
        #expect(report.days.count == 7)
    }

    @Test func timeSavedIsSuggestionsAndWordsAtFortyWordsAMinute() {
        let autocomplete = [AutocompleteStatsRow(day: day(0), bundleID: "a", shown: 10, accepted: 10, words: 0, characters: 2_000, fixesOffered: 0, fixesAccepted: 0, taken: 10)]
        let counters = [
            StatCounter(day: day(0), name: StatName.dictationWords, count: 800),
            StatCounter(day: day(0), name: StatName.dictationSpeechMs, count: 300_000),
        ]
        let report = StatisticsReport.build(
            range: .today, now: now, calendar: calendar, autocomplete: autocomplete, counters: counters, meetings: [], actions: [], calls: [])
        // 2,000 characters = 400 words = 10 min; 800 words = 20 min typed, less 5 min spoken = 15.
        #expect(report.days.count == 1)
        #expect(abs(report.days[0].autocompleteMinutes - 10) < 0.001)
        #expect(abs(report.days[0].dictationMinutes - 15) < 0.001)
        #expect(abs(report.minutesSaved - 25) < 0.001)
    }

    @Test func aResetStartsAFeatureAgain() {
        let counters = [
            StatCounter(day: day(-2), name: StatName.dictationWords, count: 500),
            StatCounter(day: day(0), name: StatName.dictationWords, count: 50),
        ]
        let reset = calendar.startOfDay(for: now).addingTimeInterval(-86_400)
        let report = StatisticsReport.build(
            range: .week, now: now, calendar: calendar, autocomplete: [], counters: counters, meetings: [], actions: [], calls: [],
            resets: [.dictation: reset])
        #expect(report.words == 50)
    }

    @Test func theCSVHasCountsAndNoText() {
        let counters = [StatCounter(day: day(0), name: StatName.dictationWords, count: 40)]
        let csv = StatisticsReport.build(
            range: .today, now: now, calendar: calendar, autocomplete: [], counters: counters, meetings: [], actions: [], calls: []
        ).csv(calendar: calendar)
        #expect(csv.hasPrefix("date,autocomplete_minutes_saved,dictation_minutes_saved\n\(day(0)),0.0,1.0\n"))
        #expect(csv.contains("dictation_words,40"))
    }

    @Test func languageGuessForMixedDictation() {
        #expect(LanguageGuess.label(for: "kal ki meeting ko 4 baje move karte hain", configured: "Mixed") == "Hinglish")
        #expect(LanguageGuess.label(for: "Mane Thursday sudhi time joiye che", configured: "Mixed") == "Gujlish")
        #expect(LanguageGuess.label(for: "Thanks, I'll send the deck after the review.", configured: "Automatic") == "English")
        #expect(LanguageGuess.label(for: "कल मिलते हैं", configured: "Automatic") == "Hindi")
        #expect(LanguageGuess.label(for: "anything at all", configured: "Hinglish") == "Hinglish", "a chosen language is taken as said")
        #expect(LanguageGuess.label(for: "I said ko once", configured: "Mixed") == "English", "one borrowed word isn't Hinglish")
    }

    @Test func dictationsAreCountedAsTheyAreSaved() async throws {
        let store = try Store.inMemory()
        store.useDictationCrypto(FakeHistoryCrypto())
        try await store.saveDictation(StoredDictation(created: now, text: "kal ki meeting ko move karte hain", speech: 3, language: "Hinglish"))
        try await store.saveDictation(StoredDictation(created: now.addingTimeInterval(-60), text: "••••••", note: "password field"))
        let counters = try await store.statCounters(from: nil)
        func count(_ name: String) -> Int { counters.filter { $0.name == name }.reduce(0) { $0 + $1.count } }
        #expect(count(StatName.dictationWords) == 7)
        #expect(count(StatName.dictationSessions) == 1, "a password field isn't counted")
        #expect(count(StatName.dictationSpeechMs) == 3_000)
        #expect(count(StatName.dictationWords(in: "Hinglish")) == 7)
        #expect(try await store.recentDictations(limit: 1).first?.language == "Hinglish")
    }

    @Test func countersAddUpAndClear() async throws {
        let store = try Store.inMemory()
        try await store.countStat(StatName.meetingQuestions, at: now, calendar: calendar)
        try await store.countStat(StatName.meetingQuestions, by: 2, at: now, calendar: calendar)
        try await store.countStat(StatName.assistantRuns, at: now, calendar: calendar)
        #expect(try await store.statTotals(StatName.meetingQuestions, from: day(-1)) == [day(0): 3])
        try await store.clearStatCounters(prefix: StatsFeature.meetings.counterPrefix)
        let left = try await store.statCounters(from: nil)
        #expect(left.map(\.name) == [StatName.assistantRuns])
    }

    @Test func earlierDictationsAreCountedOnce() async throws {
        let store = try Store.inMemory()
        let crypto = FakeHistoryCrypto()
        store.useDictationCrypto(crypto)
        // As a build before v22 kept it: sealed text, no language, no counts. The migration noted
        // the last row there was; this test adds its row afterwards, so it moves the mark to it.
        let sealed = try crypto.seal(Data("one two three".utf8))
        try await store.writer.write { db in
            var row = StoredDictation(created: now, text: "", speech: 1, sealed: sealed)
            try row.insert(db)
            try db.execute(sql: "UPDATE stat_meta SET value = (SELECT MAX(id) FROM dictation) WHERE key = 'dictationBackfillMaxID'")
            // Saved after counting began: already counted, so never counted again.
            var newer = StoredDictation(created: now, text: "", speech: 1, sealed: try crypto.seal(Data("four five".utf8)))
            try newer.insert(db)
        }
        #expect(try await store.backfillDictationCounts() == 1)
        #expect(try await store.backfillDictationCounts() == 0, "only once")
        let words = try await store.statCounters(from: nil).filter { $0.name == StatName.dictationWords }.reduce(0) { $0 + $1.count }
        #expect(words == 3)
    }

    @Test func aBackfillThatCantOpenARowWaitsForTheNextLaunch() async throws {
        let store = try Store.inMemory()
        let crypto = FakeHistoryCrypto()
        let sealed = try crypto.seal(Data("one two".utf8))
        try await store.writer.write { db in
            var row = StoredDictation(created: now, text: "", speech: 1, sealed: sealed)
            try row.insert(db)
            try db.execute(sql: "UPDATE stat_meta SET value = (SELECT MAX(id) FROM dictation) WHERE key = 'dictationBackfillMaxID'")
        }
        // No key yet (the Keychain didn't answer): nothing is counted, and it isn't marked done.
        #expect(try await store.backfillDictationCounts() == 0)
        store.useDictationCrypto(crypto)
        #expect(try await store.backfillDictationCounts() == 1, "tried again once the key is there")
    }
}

/// B5: "So far" during a recording.
struct LiveOutcomeTests {
    @Test func likelyDecisionsAndToDosAreCountedFromTheWords() {
        let counts = LiveOutcome.scan([
            "Okay, so we agreed: launch on the fourteenth.",
            "Can you send the deck by Friday?",
            "Main kal tak bhej dunga.",
            "The weather was nice.",
        ])
        #expect(counts == LiveOutcome.Counts(decisions: 1, todos: 2))
    }

    @Test func wholeWordsOnlyAndNotWhenDenied() {
        let counts = LiveOutcome.scan([
            "Can you hear me? Can you see my screen?",
            "We haven't decided yet.",
            "I disagreed, it's still undecided and unsettled.",
            "That's not approved.",
            "The ownership question and the assignment are open.",
        ])
        #expect(counts == LiveOutcome.Counts(decisions: 0, todos: 0))
    }
}
