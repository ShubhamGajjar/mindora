import Foundation
import GRDB
import Synchronization
import Testing

@testable import MindoraCore

// MQ1: measure first. Offline suites, personal counts and the readback. Made-up text only.

@Suite struct EvalTests {
    @Test func alignmentCountsSubstitutionsDeletionsAndInsertions() {
        #expect(Eval.errors(["a", "b", "c"], ["a", "x", "c"]) == 1)
        #expect(Eval.errors(["a", "b", "c"], ["a", "c"]) == 1)
        #expect(Eval.errors(["a", "b"], ["a", "b", "c", "d"]) == 2)
        #expect(Eval.align(["a", "b"], ["a", "b"]) == [.match(0, 0), .match(1, 1)])
        #expect(Eval.wer(reference: "Send it on Friday.", hypothesis: "send it friday") == 0.25)
        #expect(Eval.wer(reference: "", hypothesis: "") == 0)
    }

    @Test func jsonLinesSkipCommentsAndBlankLines() throws {
        let text = "# a comment\n\n{\"kind\": \"chat\", \"before\": \"hi\", \"expect\": [\" there\"]}\n"
        let cases = try Eval.jsonLines(text, as: AutocompleteEval.Case.self)
        #expect(cases.count == 1 && cases[0].kind == "chat")
        #expect(try AutocompleteEval.cases(jsonLines: text) == cases)
    }

    @Test func dictationScoresMeaningScriptNamesAndAnswers() {
        let item = DictationEval.Case(
            kind: "names", heard: "send it to priya sharma by friday", expect: ["Send it to Priya Sharma by Friday."], names: ["Priya Sharma"])
        let good = DictationEval.score("Send it to Priya Sharma by Friday.", for: item)
        #expect(good.meaningKept && good.namesRight && good.exact && !good.answered && good.scriptRight && good.wer == 0)
        let misspelt = DictationEval.score("Send it to Priya Sharmaa by Friday.", for: item)
        #expect(!misspelt.namesRight && misspelt.meaningKept)
        let question = DictationEval.Case(kind: "question", heard: "can you send me the deck", expect: ["Can you send me the deck?"])
        #expect(DictationEval.score("Sure, I can send it to you right away.", for: question).answered)
        #expect(!DictationEval.score("Can you send me the deck?", for: question).answered)
        let hinglish = DictationEval.Case(kind: "hinglish", heard: "कल मीटिंग है", expect: ["Kal meeting hai."], language: "hi", script: "roman")
        #expect(!DictationEval.score("कल meeting है", for: hinglish).scriptRight)
        #expect(DictationEval.score("Kal meeting hai.", for: hinglish).scriptRight)
    }

    @Test func theDictationSuiteReadsAndEveryCaseHasAnAnswer() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "../../scripts/eval/dictation.jsonl")
        let cases = try Eval.jsonLines(String(contentsOf: url, encoding: .utf8), as: DictationEval.Case.self)
        #expect(cases.count >= 20)
        #expect(cases.allSatisfy { !$0.expect.isEmpty && !$0.heard.isEmpty })
        // Each acceptable output scores as right against its own case.
        for item in cases {
            let score = DictationEval.score(item.expect[0], for: item)
            #expect(score.meaningKept && score.namesRight && score.scriptRight && !score.answered, "\(item.kind): \(item.heard)")
        }
        #expect(Set(cases.map(\.kind)).isSuperset(of: ["filler", "question", "names", "hinglish"]))
    }

    @Test func speechScoresListedTermsApartFromTheRest() {
        let item = SpeechEval.Case(
            id: "1", audio: "1.wav", language: "en", reference: "Priya will ship Argo on Friday", terms: ["Priya", "Argo"])
        let right = SpeechEval.score("priya will ship argo on friday", for: item)
        #expect(right.errors == 0 && right.biasedWords == 2 && right.unbiasedWords == 4)
        let missedTerm = SpeechEval.score("maria will ship cargo on friday", for: item)
        #expect(missedTerm.biasedErrors == 2 && missedTerm.unbiasedErrors == 0)
        // A listed term written over an ordinary word is a false insertion.
        let overFired = SpeechEval.score("priya will ship argo on argo", for: item)
        #expect(overFired.falseInsertions == 1 && overFired.unbiasedErrors == 1)
        let summary = SpeechEval.Summary([right, missedTerm])
        #expect(summary.biasedWER == 0.5 && summary.unbiasedWER == 0)
    }

    @Test func scriptNormalizedScoringForgivesHowHinglishIsSpelled() {
        let item = SpeechEval.Case(id: "h", audio: "h.wav", language: "hi", reference: "nahi yaar kal meeting hai")
        let score = SpeechEval.score("nahin yar kal meeting hai", for: item)
        #expect(score.errors == 2)
        #expect(score.normalizedErrors == 0)
        #expect(LooseSpelling.key("nahin") == LooseSpelling.key("nahi"))
        #expect(LooseSpelling.key("kya") != LooseSpelling.key("kal"))
    }
}

@Suite struct SummaryEvalTests {
    func load(_ name: String) throws -> SummaryEval.Case {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "../../scripts/eval/summaries/\(name).json")
        return try JSONDecoder().decode(SummaryEval.Case.self, from: Data(contentsOf: url))
    }

    @Test func casesReadAndTheirTranscriptsParse() throws {
        let budget = try load("budget-review")
        let segments = SummaryEval.segments(budget.transcript)
        #expect(segments.count == budget.transcript.count)
        #expect(segments.first?.name != nil || segments.first?.speaker == .me)
        #expect(!budget.key.decisions.isEmpty && !budget.key.actionItems.isEmpty && !(budget.key.traps ?? []).isEmpty)
        let series = try load("platform-sync-series")
        #expect(series.previous?.actionItems.isEmpty == false && series.key.followUps?.isEmpty == false)
        // A series case asks for Follow-ups with the carried items.
        let input = SummaryEval.input(for: series)
        #expect(input.carried.count == series.previous?.actionItems.count)
        #expect(input.template.sections.contains { $0.title == "Follow-ups" })
        #expect(MeetingSummarizer.prompt(input)[1].content.contains("Open action items from earlier meetings"))
    }

    @Test func aKeyedSummaryScoresFullMarksAndTrapsAreCaught() throws {
        let item = try load("budget-review")
        // A summary written from the key itself.
        let good = MeetingSummary(
            title: "Budget review", summary: "The team agreed the Q3 budget.",
            decisions: ["Hire two engineers for the platform team [04:10]", "The marketing budget is 18,000 dollars [06:05]"],
            actionItems: [
                ActionItem(owner: "Ravi Kumar", task: "send the vendor quotes [07:40]", due: "2026-12-18"),
                ActionItem(owner: "Priya Sharma", task: "update the hiring plan [08:30]"),
            ])
        let score = SummaryEval.score(SummaryEval.checked(good, for: item), for: item)
        #expect(score.decisionsFound == 2 && score.actionsFound == 2)
        #expect(score.wrongOwners == 0 && score.wrongDates == 0)
        #expect(score.trapsHit == 0)
        #expect(score.citationsClose == score.citations && score.citations == 4)
        #expect(score.unsupported == 0)
        // The corrected number and the dropped offsite are traps.
        var bad = good
        bad.decisions[1] = "The marketing budget is 15,000 dollars [06:05]"
        bad.actionItems.append(ActionItem(owner: "Me", task: "book the team offsite [09:10]"))
        let trapped = SummaryEval.score(bad, for: item)
        #expect(trapped.trapsHit == 2)
        #expect(!SummaryEval.summaryLine([score, trapped]).isEmpty)
    }
}

@Suite struct QualityCountTests {
    @Test func positionsSplitWhereASuggestionWasAsked() {
        #expect(SuggestionPosition.of("") == .openStart)
        #expect(SuggestionPosition.of("Notes:\n- ") == .openStart)
        #expect(SuggestionPosition.of("Thanks for the summ") == .midWord)
        #expect(SuggestionPosition.of("Thanks for the ") == .afterSpace)
        #expect(SuggestionPosition.of("Thanks,") == .afterPunctuation)
    }

    @Test func categoriesComeFromTheAppOrThePage() {
        #expect(AppCategory.of(bundleID: "com.tinyspeck.slackmacgap") == .chat)
        #expect(AppCategory.of(bundleID: "com.apple.mail") == .email)
        #expect(AppCategory.of(bundleID: "com.apple.Notes") == .notes)
        #expect(AppCategory.of(bundleID: "com.microsoft.Word") == .documents)
        #expect(AppCategory.of(bundleID: "com.mitchellh.ghostty") == .code)
        #expect(AppCategory.of(bundleID: "com.google.Chrome", url: "https://mail.google.com/mail/u/0") == .email)
        #expect(AppCategory.of(bundleID: "com.google.Chrome", url: "https://docs.google.com/document/d/x") == .documents)
        #expect(AppCategory.of(bundleID: "com.example.unknown") == .other)
        #expect(AppCategory.of(bundleID: nil) == .other)
    }

    @Test func countersAreNumbersUnderTheirFeaturesPrefix() {
        #expect(StatName.dictationEdit(StatName.dictationEditWords, category: .chat) == "dictation.edit.words.cat.chat")
        #expect(StatName.dictationEdit(StatName.dictationEditChanged, language: "Hinglish") == "dictation.edit.changed.lang.hinglish")
        #expect(StatName.autocomplete(StatName.autocompleteShown, model: "Gemma 4 E2B/Q4") == "autocomplete.q.shown.model.gemma-4-e2b-q4")
        #expect(StatName.meeting(StatName.meetingEdited, reason: .series) == "meetings.q.edited.series")
        // They never land under "dictation.words.", which Statistics reads as languages.
        #expect(!StatName.dictationEditWords.hasPrefix(StatName.dictationWords + "."))
    }

    @Test func theBatcherWritesCountsInOneGo() async throws {
        let store = try Store.inMemory()
        let batcher = StatBatcher(store: store)
        await batcher.add(StatName.autocompleteShown)
        await batcher.add([StatName.autocompleteShown, StatName.autocompleteTaken], 2)
        #expect(await batcher.waiting[StatName.autocompleteShown] == 3)
        await batcher.flush()
        let counters = try await store.statCounters(from: nil)
        #expect(counters.first { $0.name == StatName.autocompleteShown }?.count == 3)
        #expect(counters.first { $0.name == StatName.autocompleteTaken }?.count == 2)
        #expect(await batcher.waiting.isEmpty)
        // Reset statistics for autocomplete clears them too.
        try await store.clearStatCounters(prefix: StatsFeature.autocomplete.counterPrefix)
        #expect(try await store.statCounters(from: nil).isEmpty)
    }
}

@Suite struct ReadbackTests {
    @Test func theTypedTextIsFoundAgainAfterYourEdits() {
        let typed = "Can we move the review to Thursday afternoon"
        #expect(Readback.keptSpan(typed: typed, field: "Hi Priya, " + typed + "? Thanks") == typed)
        let edited = "Hi Priya, can we move the design review to Thursday morning? Thanks"
        let span = Readback.keptSpan(typed: typed, field: edited)
        #expect(span == "can we move the design review to Thursday morning?")
        #expect(Readback.changedWords(typed: typed, kept: span ?? "") == 3)
        // Gone (sent, cleared) or rewritten past recognition: not found.
        #expect(Readback.keptSpan(typed: typed, field: "") == nil)
        #expect(Readback.keptSpan(typed: typed, field: "Completely different words here now") == nil)
    }

    @Test func textIsNeverKeptFromAppsDeniedForPrivacy() {
        #expect(Readback.mayKeepText(bundleID: "com.apple.Notes"))
        #expect(!Readback.mayKeepText(bundleID: "com.apple.Terminal"))
    }

    @Test func theReadbackCountsThePostEditRateAndSealsThePair() async throws {
        let store = try Store.inMemory()
        store.useDictationCrypto(FakeHistoryCrypto())
        let saved = try await store.saveDictation(StoredDictation(bundleID: "com.apple.Notes", text: "Send the plan today", language: "English"))
        let stats = StatBatcher(store: store)
        let field = Mutex<String?>("Notes\nSend the final plan today\n")
        let tracker = DictationEditTracker(store: store, stats: stats, settings: { MindoraConfig.Quality() }, delays: [.zero, .zero], sleep: { _ in })
        let sample = DictationEditSample(
            dictationID: saved.id, heard: "send the plan today", typed: "Send the plan today", bundleID: "com.apple.Notes", url: nil, language: "English")
        await tracker.finish(sample, kept: Readback.keptSpan(typed: sample.typed, field: field.withLock { $0 } ?? ""), settings: MindoraConfig.Quality())
        await stats.flush()
        let counters = Dictionary(try await store.statCounters(from: nil).map { ($0.name, $0.count) }, uniquingKeysWith: +)
        #expect(counters[StatName.dictationEditChecked] == 1)
        #expect(counters[StatName.dictationEditWords] == 4)
        #expect(counters[StatName.dictationEditChanged] == 1)
        #expect(counters["dictation.edit.words.cat.notes"] == 4)
        #expect(counters["dictation.edit.changed.lang.english"] == 1)
        let pairs = try await store.dictationPairs()
        #expect(pairs.count == 1 && pairs[0].kept == "Send the final plan today" && pairs[0].heard == "send the plan today")
        // Sealed at rest: the row holds no plain text.
        let raw = try await store.writer.read { try Data.fetchOne($0, sql: "SELECT kept FROM dictation_edit") }
        #expect(raw.map { !String(decoding: $0, as: UTF8.self).contains("final plan") } == true)
        // Purged with the dictation after 30 days.
        _ = try await store.purgeDictations(olderThan: 30, now: Date().addingTimeInterval(31 * 86_400))
        #expect(try await store.dictationPairs().isEmpty)
    }

    @Test func noKeyNoTextAndAnUnreadFieldCountsAsUnread() async throws {
        let store = try Store.inMemory()
        let saved = try await store.saveDictation(StoredDictation(bundleID: "com.apple.Notes", text: "hello there"))
        let stats = StatBatcher(store: store)
        let tracker = DictationEditTracker(store: store, stats: stats, settings: { MindoraConfig.Quality() })
        let sample = DictationEditSample(dictationID: saved.id, heard: "hello there", typed: "hello there", bundleID: nil, url: nil, language: nil)
        await tracker.finish(sample, kept: "hello there", settings: MindoraConfig.Quality())
        #expect(try await store.dictationPairs().isEmpty)
        await tracker.finish(sample, kept: nil, settings: MindoraConfig.Quality())
        await stats.flush()
        let counters = Dictionary(try await store.statCounters(from: nil).map { ($0.name, $0.count) }, uniquingKeysWith: +)
        #expect(counters[StatName.dictationEditUnread] == 1 && counters[StatName.dictationEditChecked] == 1)
    }
}

@Suite struct QualityConfigTests {
    @Test func theQualitySectionReadsLenientlyWithSafeDefaults() throws {
        let defaults = MindoraConfig()
        #expect(defaults.quality.measure && defaults.quality.replay && defaults.quality.keepDictationEdits)
        #expect(defaults.quality.styleCards.isEmpty && defaults.quality.checkSummaries)
        let json = """
            {"quality": {"replay": "yes", "measure": false, "styleCards": {"chat": {"enabled": true, "rules": ["Starts lowercase.", " "]}, "email": 3},
             "autocompleteInstructions": {"chat": "Hinglish with friends", "nonsense": "x"}}}
            """
        let config = try JSONDecoder().decode(MindoraConfig.self, from: Data(json.utf8))
        #expect(config.quality.replay)  // A bad value keeps the default.
        #expect(!config.quality.measure)
        #expect(config.quality.styleCards["chat"] == .init(enabled: true, rules: ["Starts lowercase."], examples: true))
        #expect(config.quality.styleCards["email"] == nil)
        #expect(config.quality.autocompleteInstructions == ["chat": "Hinglish with friends"])
        #expect(config.quality.styleCard(.chat, language: "Hinglish")?.enabled == true)
        // It round-trips.
        let again = try JSONDecoder().decode(MindoraConfig.self, from: JSONEncoder().encode(config))
        #expect(again.quality == config.quality)
    }
}
