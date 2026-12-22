import Foundation
import Synchronization
import Testing

@testable import MindoraCore

// MQ2: contextual biasing. A short word list per meeting and per dictation, most specific first,
// never common words. Made-up names only.

@Suite struct ContextualVocabularyTests {
    @Test func aMeetingsListPutsItsPeopleFirstAndStopsAtFifty() {
        let terms = ContextualVocabulary.meeting(
            attendees: ["Priya Sharma", "Ravi Kumar"], roster: ["Ravi Kumar", "Ananya Iyer"], aliases: ["PS"], templateWords: ["Argo"],
            seriesTerms: [SeriesTerm(term: "OKRs", count: 3), SeriesTerm(term: "Kubernetes", count: 1)], slideTerms: ["Q3 roadmap"],
            customWords: ["Mindora", "Zephyr: zefir, zeffer", "Northwind"], title: "Northwind sync")
        #expect(terms.map(\.text) == ["Priya Sharma", "Ravi Kumar", "Ananya Iyer", "PS", "Argo", "OKRs", "Q3 roadmap", "Northwind", "Zephyr"])
        #expect(terms.first?.source == .attendee && terms.last?.source == .custom)
        // A term the series saw once isn't in yet; "Mindora" and the like are known words.
        #expect(!terms.contains { $0.text == "Kubernetes" || $0.text == "Mindora" })
        // Custom words keep their "word: aliases" form for the recognizer.
        #expect(ContextualVocabulary.recognizerLines(terms, customWords: ["Zephyr: zefir, zeffer"]).last == "Zephyr: zefir, zeffer")
        let many = ContextualVocabulary.meeting(customWords: (1...200).map { "Term\($0)x" })
        #expect(many.count == ContextualVocabulary.meetingLimit)
    }

    @Test func aDictationsListComesFromTheWindowAndTheClipboard() {
        let terms = ContextualVocabulary.dictation(
            windowTitle: "Chat | Priya Sharma | Microsoft Teams", clipboard: "Could you ask Ananya Iyer <ananya@example.com> about it?",
            dictionary: [DictionaryEntry(heard: "get hub", write: "GitHub")], customWords: ["Zephyr: zefir"])
        #expect(terms.map(\.text) == ["Priya Sharma", "Ananya Iyer", "GitHub", "Zephyr: zefir"])
        #expect(terms.map(\.source) == [.screen, .clipboard, .dictionary, .custom])
        // A lone capital starting a sentence isn't a name; a title's part is.
        #expect(ContextualVocabulary.names(inText: "Could you send it?").isEmpty)
        #expect(ContextualVocabulary.names(inTitle: "Priya (DM) - Acme - Slack") == ["Priya", "Acme"])
        let long = ContextualVocabulary.dictation(windowTitle: nil, clipboard: nil, dictionary: [], customWords: (1...60).map { "Word\($0)q" })
        #expect(long.count == ContextualVocabulary.dictationLimit)
    }

    @Test func slidesAndSeriesGiveTheirTerms() {
        let slide = ContextualVocabulary.slideTerms(title: "Argo migration", text: "Move the OKRs dashboard to GPT-4 by Q3. Owner: Priya")
        #expect(slide.first == "Argo migration")
        #expect(slide.contains("OKRs") && slide.contains("GPT-4") && slide.contains("Q3") && slide.contains("Priya"))
        #expect(!slide.contains("Move") && !slide.contains("the"))
        let first = ContextualVocabulary.learned([], from: [TranscriptSegment(speaker: .them, start: 0, end: 4, text: "the Argo cluster and Argo again")])
        #expect(first == [SeriesTerm(term: "Argo", count: 1)])
        let second = ContextualVocabulary.learned(first, from: [TranscriptSegment(speaker: .them, start: 0, end: 4, text: "Argo is live, ping Ravi")])
        #expect(second.contains(SeriesTerm(term: "Argo", count: 2)) && second.contains(SeriesTerm(term: "Ravi", count: 1)))
    }

    @Test func dictationsThresholdsAreStrictAndMeetingsKeepTheDefaults() {
        #expect(VocabularyThresholds.dictation == VocabularyThresholds(cbw: 0, minSimilarity: 0.7))
        #expect(VocabularyThresholds.meeting.cbw == nil && VocabularyThresholds.meeting.minSimilarity == nil)
    }

    @Test func theLiveListGrowsWithSlidesAndEndsWithTheMeeting() {
        let live = LiveMeetingTerms()
        #expect(live.current() == nil)
        live.begin(meetingID: "m1", terms: ["Priya Sharma", "Zephyr: zefir"])
        let started = try! #require(live.current())
        #expect(live.add(["Argo", "zephyr", "Priya Sharma"], to: "m1"))
        #expect(live.current()?.terms == ["Priya Sharma", "Zephyr: zefir", "Argo"])
        #expect(live.current()!.version > started.version)
        #expect(!live.add(["Argo"], to: "m1"))
        #expect(!live.add(["Other"], to: "m2"))
        live.end(meetingID: "m1")
        #expect(live.current() == nil)
    }
}

@Suite struct MeetingVocabularyServiceTests {
    @Test func aRecordingStartsWithItsOwnListAndItsTemplatesLanguage() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-mq2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let templates = vault.appending(path: "Mindora/Templates/Meeting")
        try FileManager.default.createDirectory(at: templates, withIntermediateDirectories: true)
        try "---\nname: Hindi standup\nseries: Daily standup\nlanguage: hi\nwords: [Argo]\n---\nStandup.".write(
            to: templates.appending(path: "Hindi standup.md"), atomically: true, encoding: .utf8)
        let people = vault.appending(path: "Mindora/People")
        try FileManager.default.createDirectory(at: people, withIntermediateDirectories: true)
        try "---\naliases: [PS]\n---\n# Priya Sharma\n".write(to: people.appending(path: "Priya Sharma.md"), atomically: true, encoding: .utf8)
        let store = try Store.inMemory()
        let events = EventBus()
        let configStore = try ConfigStore(url: vault.appending(path: ".mindora-test/config.json"))
        try await configStore.update { [path = vault.path] in
            $0.vault.path = path
            $0.meetings.customWords = ["Zephyr: zefir"]
        }
        let service = MeetingService(
            store: store, config: configStore, events: events, jobs: JobQueue(store: store, events: events),
            meetingsFolder: vault.appending(path: ".mindora-test/meetings"), makeRecorder: { _, _, _, _, _ in fatalError() },
            summarizer: { _, _, _ in fatalError() })
        // Its own live list, so other tests' recordings can't touch it.
        let live = LiveMeetingTerms()
        await service.useQuality(MeetingQualityHooks(liveTerms: live))
        var config = await configStore.config
        var event = CalendarEvent(id: "evt-1", title: "Daily standup", start: Date(), end: Date().addingTimeInterval(900), attendees: ["Priya Sharma"])
        event.recurring = true
        let prepared = await service.prepareRecording(event: event, config: &config)
        #expect(config.meetings.language == "hi")
        // The list boosts through the live terms only; your custom words (which recase) stay yours.
        #expect(prepared.terms == ["Priya Sharma", "PS", "Argo", "Zephyr: zefir"])
        #expect(config.meetings.customWords == ["Zephyr: zefir"])
        #expect(prepared.seriesKey == "cal:evt-1")
        // Live: the list, then a slide's terms, then gone with the meeting.
        try await store.save(StoredMeeting(id: "mtg_live", app: "teams", start: Date(), folder: vault.path))
        await service.beganRecording("mtg_live", prepared: prepared, start: Date())
        #expect(live.current()?.terms == prepared.terms)
        #expect(try await store.meetingQuality("mtg_live")?.seriesKey == "cal:evt-1")
        _ = try await store.saveSlide(StoredSlide(meetingId: "mtg_live", number: 1, start: 10, hash: 1, text: "Kafka rollout plan", title: "Kafka", file: "/dev/null"))
        await events.publish(.slideCaptured(meetingID: "mtg_live", number: 1))
        var grew = false
        for _ in 0..<100 where !grew {
            grew = live.current()?.terms.contains("Kafka") == true
            if !grew { try await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(grew)
        await service.endedRecording("mtg_live")
        #expect(live.current() == nil)
        // A start hook landing after the stop doesn't make it live again.
        await service.beganRecording("mtg_live", prepared: prepared, start: Date())
        #expect(live.current() == nil)
        // With contextual words off, the custom words stay as they are.
        var plain = await configStore.config
        plain.quality.contextualWords = false
        _ = await service.prepareRecording(event: event, config: &plain)
        #expect(plain.meetings.customWords == ["Zephyr: zefir"])
    }

    @Test func theSummaryGetsTheMeetingsNamesAndTerms() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-mq2b-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let captured = CapturedInputs()
        let store = try Store.inMemory()
        let events = EventBus()
        let config = try ConfigStore(url: vault.appending(path: ".mindora-test/config.json"))
        try await config.update { $0.meetings.customWords = ["Zephyr"] }
        let service = MeetingService(
            store: store, config: config, events: events, jobs: JobQueue(store: store, events: events),
            meetingsFolder: vault.appending(path: ".mindora-test/meetings"), makeRecorder: { _, _, _, _, _ in fatalError() },
            summarizer: { input, _, _ in
                captured.inputs.withLock { $0.append(input) }
                return (MeetingSummary(title: "T", summary: "S", decisions: [], actionItems: []), "fake")
            })
        try await store.save(StoredMeeting(
            id: "mtg_g", app: "teams", start: Date(), duration: 60, status: .transcribed, folder: vault.appending(path: "m").path,
            attendees: ["Priya Sharma"]))
        try await store.replaceSegments(of: "mtg_g", with: [TranscriptSegment(speaker: .them, start: 1, end: 3, text: "Hi", name: "Ravi Kumar")])
        try await service.runSummary(MeetingService.SummaryRequest(id: "mtg_g"))
        #expect(captured.last?.glossary == ["Priya Sharma", "Ravi Kumar", "Zephyr"])
        #expect(MeetingSummarizer.prompt(try #require(captured.last))[1].content.contains("Names and terms in this meeting"))
    }
}
