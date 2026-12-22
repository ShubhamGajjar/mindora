import Foundation
import MindoraCore
import Testing

@Suite("Meeting library: store, search and the transcript timeline")
struct MeetingLibraryTests {
    static let now = Date(timeIntervalSince1970: 1_797_500_000)  // A fixed Thursday in December 2026.

    static func store(records: [MeetingDetail]? = nil) -> SampleMeetingStore {
        SampleMeetingStore(records: records, lineInterval: .seconds(3_600), clock: { now })
    }

    // MARK: Store

    @Test func listsEverySampleMeetingNewestFirst() async throws {
        let meetings = try await Self.store().meetings(matching: MeetingQuery())
        #expect(meetings.count == SampleMeetings.records(now: Self.now).count)
        #expect(meetings.first?.title == "Weekly sync")
        #expect(zip(meetings, meetings.dropFirst()).allSatisfy { $0.start >= $1.start })
    }

    @Test func weeklySyncHasRealisticContent() async throws {
        let meeting = try #require(try await Self.store().meeting(id: SampleMeetings.weeklySyncID))
        #expect(Set(meeting.overview.participants.map(\.name)) == ["Priya Sharma", "Arjun Mehta", "You"])
        #expect(meeting.transcript.contains { $0.text.contains("Review ko Thursday pe shift karte hain.") })
        #expect(meeting.transcript.contains { $0.text.unicodeScalars.contains { (0x0900...0x097F).contains($0.value) } })
        #expect(meeting.overview.slideCount == meeting.slides.count)
        #expect(meeting.transcript.allSatisfy { meeting.participant($0.speakerID) != nil })
    }

    @Test func unknownMeetingIsNil() async throws {
        #expect(try await Self.store().meeting(id: "nope") == nil)
    }

    @Test func emptyStoreListsNothing() async throws {
        #expect(try await Self.store(records: []).meetings(matching: MeetingQuery()).isEmpty)
    }

    @Test func togglesActionItems() async throws {
        let store = Self.store()
        try await store.setActionItem("ws-a1", done: true, inMeeting: SampleMeetings.weeklySyncID)
        var item = try #require(try await store.meeting(id: SampleMeetings.weeklySyncID)?.actionItems.first { $0.id == "ws-a1" })
        #expect(item.isDone)
        try await store.setActionItem("ws-a1", done: false, inMeeting: SampleMeetings.weeklySyncID)
        item = try #require(try await store.meeting(id: SampleMeetings.weeklySyncID)?.actionItems.first { $0.id == "ws-a1" })
        #expect(!item.isDone)
        await #expect(throws: SampleMeetingStoreError.self) {
            try await store.setActionItem("missing", done: true, inMeeting: SampleMeetings.weeklySyncID)
        }
    }

    @Test func recordingPlaysTheScriptAndBecomesAMeeting() async throws {
        let store = Self.store()
        var events = store.events().makeAsyncIterator()
        #expect(await events.next() == .live(nil))

        try await store.startRecording()
        guard case .live(let started?) = await events.next() else { Issue.record("no live meeting"); return }
        #expect(started.transcript.isEmpty)

        #expect(store.advanceLiveScript())
        #expect(store.advanceLiveScript())
        guard case .live(_?) = await events.next(), case .live(let heard?) = await events.next() else {
            Issue.record("no updates"); return
        }
        #expect(heard.transcript.count == 2)
        #expect(heard.slides.count == 1)  // The second cue shares a screen.

        let overview = try #require(try await store.stopRecording())
        #expect(await events.next() == .live(nil))
        #expect(await events.next() == .libraryChanged)
        let first = try await store.meetings(matching: MeetingQuery()).first
        #expect(first?.id == overview.id)
        #expect(try await store.meeting(id: overview.id)?.transcript.count == 2)
        #expect(try await store.stopRecording() == nil)
        #expect(!store.advanceLiveScript())
    }

    @Test func startingTwiceKeepsOneRecording() async throws {
        let store = Self.store()
        try await store.startRecording()
        store.advanceLiveScript()
        try await store.startRecording()
        let stopped = try #require(try await store.stopRecording())
        #expect(try await store.meeting(id: stopped.id)?.transcript.count == 1)
    }

    // MARK: Search and filtering

    @Test func searchMatchesTitleParticipantsAndTranscript() async throws {
        let store = Self.store()
        #expect(try await store.meetings(matching: MeetingQuery(text: "weekly")).map(\.title) == ["Weekly sync"])
        #expect(try await store.meetings(matching: MeetingQuery(text: "fischer")).map(\.title) == ["Vendor call: on-prem inference"])
        // Only in the transcript, and in Hinglish.
        #expect(try await store.meetings(matching: MeetingQuery(text: "shift karte")).map(\.title) == ["Weekly sync"])
        #expect(try await store.meetings(matching: MeetingQuery(text: "no such words")).isEmpty)
    }

    @Test func searchIsCaseAndDiacriticInsensitiveAndNeedsEveryWord() {
        let meeting = SampleMeetings.weeklySync(now: Self.now).overview
        #expect(MeetingQuery(text: "WEEKLY Sýnc").matches(meeting))
        #expect(MeetingQuery(text: "priya arjun").matches(meeting))
        #expect(!MeetingQuery(text: "priya daniel").matches(meeting))
        #expect(MeetingQuery(text: "   ").matches(meeting))
    }

    @Test func filtersByApp() async throws {
        let store = Self.store()
        let zoom = try await store.meetings(matching: MeetingQuery(app: .zoom))
        #expect(!zoom.isEmpty && zoom.allSatisfy { $0.app == .zoom })
        let teamsWithArjun = try await store.meetings(matching: MeetingQuery(text: "arjun", app: .teams))
        #expect(teamsWithArjun.map(\.title) == ["Weekly sync", "1:1 with Priya", "Sprint planning"])  // Priya mentions Arjun in their 1:1.
    }

    @Test func sorts() async throws {
        let store = Self.store()
        let oldest = try await store.meetings(matching: MeetingQuery(sort: .oldest))
        #expect(oldest.first?.title == "Sprint planning")
        let longest = try await store.meetings(matching: MeetingQuery(sort: .longest))
        #expect(longest.first?.title == "Q1 roadmap review")
        let titles = try await store.meetings(matching: MeetingQuery(sort: .title)).map(\.title)
        #expect(titles.first == "1:1 with Priya")
        #expect(titles == titles.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
    }

    @Test func mapsStoredAppNames() {
        #expect(MeetingApp(storedName: "teams") == .teams)
        #expect(MeetingApp(storedName: "google-meet") == .meet)
        #expect(MeetingApp(storedName: "Zoom") == .zoom)
        #expect(MeetingApp(storedName: "facetime") == nil)
    }

    // MARK: Slides in the transcript

    static let lines = [
        TranscriptLine(id: "1", speakerID: "a", start: 5, text: "one"),
        TranscriptLine(id: "2", speakerID: "b", start: 60, text: "two"),
        TranscriptLine(id: "3", speakerID: "a", start: 120, text: "three"),
    ]

    static func slide(_ id: String, at time: TimeInterval) -> CapturedSlide {
        CapturedSlide(id: id, number: 1, shownAt: time, title: id, caption: id)
    }

    @Test func slideMapsToTheLineBeingSpoken() {
        #expect(TranscriptTimeline.line(for: Self.slide("s", at: 90), in: Self.lines)?.id == "2")
        #expect(TranscriptTimeline.line(for: Self.slide("s", at: 60), in: Self.lines)?.id == "2")
        #expect(TranscriptTimeline.line(for: Self.slide("s", at: 500), in: Self.lines)?.id == "3")
        // Before anyone spoke: the first line.
        #expect(TranscriptTimeline.line(for: Self.slide("s", at: 1), in: Self.lines)?.id == "1")
        #expect(TranscriptTimeline.line(for: Self.slide("s", at: 1), in: []) == nil)
        // Order of the input doesn't matter.
        #expect(TranscriptTimeline.line(for: Self.slide("s", at: 90), in: Self.lines.reversed())?.id == "2")
    }

    @Test func slidesSitInlineAtTheirMoment() {
        let entries = TranscriptTimeline.entries(lines: Self.lines, slides: [Self.slide("late", at: 200), Self.slide("tie", at: 60)])
        #expect(entries.map(\.id) == ["line-1", "slide-tie", "line-2", "line-3", "slide-late"])
        #expect(TranscriptEntry.id(for: Self.slide("tie", at: 60)) == "slide-tie")
    }

    @Test func slideOnScreenAtAMoment() {
        let slides = [Self.slide("b", at: 100), Self.slide("a", at: 10)]
        #expect(TranscriptTimeline.slide(at: 5, in: slides) == nil)
        #expect(TranscriptTimeline.slide(at: 50, in: slides)?.id == "a")
        #expect(TranscriptTimeline.slide(at: 100, in: slides)?.id == "b")
    }

    @Test func everySampleSlideFindsALine() {
        for record in SampleMeetings.records(now: Self.now) {
            for slide in record.slides {
                let line = TranscriptTimeline.line(for: slide, in: record.transcript)
                #expect(line != nil)
                #expect(line.map { $0.start <= slide.shownAt || $0.id == record.transcript.first?.id } == true)
            }
        }
    }
}
