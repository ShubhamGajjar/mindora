import Foundation
import Testing
@testable import MindoraCore

/// The real library: database rows, notes and slide files turned into what the meeting screens show.
@Suite struct StoredMeetingLibraryTests {
    let start = Date(timeIntervalSince1970: 1_797_400_000)
    let utc = TimeZone(identifier: "UTC")!

    // MARK: Mapping

    @Test func overviewListsAttendeesSpeakersAndYou() {
        var meeting = StoredMeeting(
            id: "mtg_1", app: "teams", title: "Weekly sync", start: start, duration: 1_800, status: .summarized, folder: "/tmp/x",
            attendees: ["Priya Sharma", "Arjun Mehta"])
        meeting.source = "yogurt"
        let overview = MeetingLibraryMapping.overview(meeting, speakers: ["priya sharma", "Speaker 2", "Meera Iyer"], slideCount: 3)
        #expect(overview.title == "Weekly sync")
        #expect(overview.app == .teams && overview.appName == "Teams")
        #expect(overview.participants.map(\.name) == ["Priya Sharma", "Arjun Mehta", "Meera Iyer", "You"])
        #expect(overview.participants.last?.isMe == true)
        #expect(overview.slideCount == 3 && overview.duration == 1_800)
        #expect(overview.sourceDescription == "Imported from Yogurt")
    }

    @Test func appsAndTitlesFallBackSensibly() {
        #expect(MeetingApp.resolve("browser") == .meet)
        #expect(MeetingApp.resolve("google-meet") == .meet)
        #expect(MeetingApp.resolve("facetime") == .other)
        #expect(MeetingLibraryMapping.appName("browser") == "Meet")
        #expect(MeetingLibraryMapping.appName("facetime") == "FaceTime")
        #expect(MeetingLibraryMapping.appName("import") == "Imported")

        var meeting = StoredMeeting(id: "mtg_2", app: "zoom", start: start, folder: "/tmp/x")
        #expect(MeetingLibraryMapping.title(meeting) == "Zoom call")
        meeting.summary = MeetingSummary(title: "Hiring sync", summary: "", decisions: [], actionItems: [])
        #expect(MeetingLibraryMapping.title(meeting) == "Hiring sync")
        meeting.title = "My title"
        #expect(MeetingLibraryMapping.title(meeting) == "My title")
    }

    @Test func transcriptNamesYouThePeopleAndThem() {
        let segments = [
            TranscriptSegment(speaker: .me, start: 1, end: 3, text: "Shall we start?"),
            TranscriptSegment(speaker: .them, start: 4, end: 7, text: "Review ko Thursday pe shift karte hain.", name: "Priya Sharma"),
            TranscriptSegment(speaker: .them, start: 8, end: 9, text: "Agreed.", name: "Speaker 2"),
            TranscriptSegment(speaker: .them, start: 10, end: 11, text: "Okay."),
            TranscriptSegment(speaker: .them, start: 12, end: 13, text: "still talk", isPartial: true),
        ]
        let lines = MeetingLibraryMapping.transcript(segments, meetingID: "m")
        #expect(lines.count == 4)  // The live caption isn't a line.
        #expect(lines.map(\.speakerID) == ["me", "person:priya sharma", "person:speaker 2", "them"])
        let meeting = StoredMeeting(id: "m", app: "teams", start: start, folder: "/tmp/x")
        let detail = MeetingLibraryMapping.detail(meeting, segments: segments, slides: [])
        // Every line has a name to show, and Me is You.
        #expect(lines.allSatisfy { detail.participant($0.speakerID) != nil })
        #expect(detail.participant("me")?.name == "You")
        #expect(detail.participant("person:speaker 2")?.name == "Speaker 2")
        #expect(detail.participant("them")?.name == "Them")
        // But placeholders aren't listed as people in the library.
        #expect(!detail.overview.participants.isEmpty)
        #expect(MeetingLibraryMapping.overview(meeting, speakers: ["Speaker 2"], slideCount: 0).participants.map(\.name) == ["You"])
    }

    @Test func slidesPreferTheVaultCopyAndSkipRepeats() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-slides-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let assets = folder.appending(path: "assets")
        let own = folder.appending(path: "meeting/slides")
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        for name in ["slide-1.png", "slide-2.png"] { try Data([1]).write(to: own.appending(path: name)) }
        try Data([1]).write(to: assets.appending(path: "slide-1.png"))
        let stored = [
            StoredSlide(id: 1, meetingId: "m", number: 1, start: 30, hash: 1, text: "Roadmap\nThree milestones", title: "Roadmap", file: own.appending(path: "slide-1.png").path),
            StoredSlide(id: 2, meetingId: "m", number: 2, start: 90, hash: 2, text: "", file: own.appending(path: "slide-2.png").path),
            StoredSlide(id: 3, meetingId: "m", number: 1, start: 150, hash: 1, file: own.appending(path: "slide-1.png").path, repeats: 1),
        ]
        let summary = MeetingSummary(
            title: "", summary: "", decisions: [], actionItems: [], slides: [SlideSummary(number: 2, bullets: ["Budget is approved"])])
        let slides = MeetingLibraryMapping.slides(stored, summary: summary, assets: assets)
        #expect(slides.map(\.number) == [1, 2])
        #expect(slides[0].imageURL?.path == assets.appending(path: "slide-1.png").path)
        #expect(slides[1].imageURL?.path == own.appending(path: "slide-2.png").path)
        #expect(slides[0].title == "Roadmap" && slides[0].caption == "Three milestones")
        #expect(slides[1].title == "Slide 2" && slides[1].caption == "Budget is approved")
        #expect(slides[0].shownAt == 30)
    }

    @Test func summaryActionItemsSectionsAndNotes() throws {
        let summary = MeetingSummary(
            title: "Sync", summary: "We agreed the plan.", decisions: ["Ship Friday"],
            actionItems: [ActionItem(owner: "Arjun", task: "Write release notes [05:12]", due: "2026-12-19", done: true), "Me: book the room"],
            notes: [ExpandedNote(line: "- ask about budget", bullets: ["Approved [00:05]"])],
            sections: [SummarySection(title: "Risks", lines: ["Load tests"])])
        var meeting = StoredMeeting(id: "m", app: "meet", start: start, folder: "/tmp/x", summary: summary)
        let detail = MeetingLibraryMapping.detail(meeting, segments: [], slides: [], timeZone: utc)
        #expect(detail.summaryState == .ready)
        #expect(detail.summary == "We agreed the plan." && detail.decisions == ["Ship Friday"])
        #expect(detail.actionItems.map(\.id) == ["0", "1"])
        #expect(detail.actionItems[0].owner == "Arjun" && detail.actionItems[0].isDone)
        #expect(detail.actionItems[0].due == Date(timeIntervalSince1970: 1_797_638_400))  // 2026-12-19 00:00 UTC
        #expect(detail.actionItems[1].owner == "Me" && !detail.actionItems[1].isDone)
        #expect(detail.sections == [MeetingSummarySection(title: "Risks", lines: ["Load tests"])])
        #expect(detail.notes == [MeetingNoteLine(line: "ask about budget", details: ["Approved [00:05]"])])

        meeting.summary = MeetingSummary(title: "", summary: "## Overview\nFrom Yogurt.", decisions: [], actionItems: [], unformatted: true)
        #expect(MeetingLibraryMapping.detail(meeting, segments: [], slides: []).summaryState == .markdown)
        meeting.summary = nil
        let pending = MeetingLibraryMapping.detail(
            meeting, segments: [], slides: [], note: (URL(fileURLWithPath: "/v/n.md"), "## My notes\n- check budget\n%% mindora:begin summary %%"))
        #expect(pending.summaryState == .pending)
        #expect(pending.notes.map(\.line) == ["check budget"])  // Read from the note while there's no summary.
        #expect(pending.noteURL?.path == "/v/n.md" && pending.shareableMarkdown.hasPrefix("## My notes"))
    }

    @Test func liveMeetingHasCaptionAndPeople() {
        let live = MeetingLibraryMapping.live(
            id: "mtg_live", title: "Teams call", app: "teams", startedAt: start, isPaused: true,
            segments: [
                TranscriptSegment(speaker: .them, start: 2, end: 4, text: "Hello", name: "Priya Sharma"),
                TranscriptSegment(speaker: .me, start: 5, end: 6, text: "Hi Pri", isPartial: true),
            ], attendees: ["Arjun Mehta"])
        #expect(live.transcript.map(\.text) == ["Hello"])
        #expect(live.caption?.text == "Hi Pri" && live.caption?.speakerID == "me")
        #expect(live.participants.map(\.name) == ["Arjun Mehta", "Priya Sharma", "You"])
        #expect(live.isPaused && live.appName == "Teams")
    }

    @Test func actionItemDecodesLenientlyAndEncodesDoneOnlyWhenTicked() throws {
        let old = try JSONDecoder().decode(ActionItem.self, from: Data(#"{"owner":"Priya","task":"Send it"}"#.utf8))
        #expect(old == ActionItem(owner: "Priya", task: "Send it"))
        #expect(!old.done)
        let odd = try JSONDecoder().decode(ActionItem.self, from: Data(#"{"task":"Send it","done":"yes"}"#.utf8))
        #expect(!odd.done)
        #expect(!String(decoding: try JSONEncoder().encode(old), as: UTF8.self).contains("done"))
        var ticked = old
        ticked.done = true
        let again = try JSONDecoder().decode(ActionItem.self, from: try JSONEncoder().encode(ticked))
        #expect(again.done)
        // Summaries from before M1.6 (string items) still decode.
        let legacy = try JSONDecoder().decode(
            MeetingSummary.self, from: Data(#"{"title":"t","summary":"s","decisions":[],"actionItems":["Priya: send it"]}"#.utf8))
        #expect(legacy.actionItems == [ActionItem(owner: "Priya", task: "send it")])
    }

    @Test func noteRendersTickedItems() {
        let note = MeetingNote(
            id: "m", app: "teams", start: start, duration: 60, transcript: [],
            summary: MeetingSummary(title: "t", summary: "s", decisions: [], actionItems: [ActionItem(owner: "A", task: "x", done: true), "B: y"]),
            timeZone: utc)
        #expect(note.summaryBody.contains("- [x] A: x"))
        #expect(note.summaryBody.contains("- [ ] B: y"))
    }

    // MARK: Over the database and a vault

    @Test func libraryListsSearchesAndLeavesOutTrashAndRecordings() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        let library = StoredMeetingLibrary(service: fixture.service)
        let store = fixture.service.store

        var all = try await library.meetings(matching: MeetingQuery())
        #expect(all.map(\.title) == ["Hiring sync", "Budget review"])
        let budget = try #require(all.first { $0.id == fixture.budgetID })
        #expect(budget.participants.map(\.name) == ["Priya Sharma", "You"])
        #expect(budget.source == "test" && budget.app == .other && budget.appName == "Imported")

        // Transcript text finds a meeting through the full-text index; title and people as well.
        #expect(try await library.meetings(matching: MeetingQuery(text: "load test")).map(\.id) == [fixture.budgetID])
        #expect(try await library.meetings(matching: MeetingQuery(text: "alex")).map(\.id) == [fixture.hiringID])
        #expect(try await library.meetings(matching: MeetingQuery(text: "load test", app: .teams)).isEmpty)
        #expect(try await library.meetings(matching: MeetingQuery(sort: .oldest)).map(\.id) == [fixture.budgetID, fixture.hiringID])

        try await store.save(StoredMeeting(id: "mtg_REC", app: "teams", start: Date(), status: .recording, folder: fixture.vault.path))
        try await fixture.service.trash(fixture.hiringID)
        all = try await library.meetings(matching: MeetingQuery())
        #expect(all.map(\.id) == [fixture.budgetID])
        #expect(try await library.meeting(id: fixture.hiringID) == nil)
    }

    @Test func aRowSaysSummarizingWhileItsSummaryIsQueued() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        let library = StoredMeetingLibrary(service: fixture.service)
        #expect(try await library.meetings(matching: MeetingQuery()).allSatisfy { !$0.summarizing })
        // Held back an hour so it waits in the queue rather than running here (D6).
        _ = try await fixture.service.jobs.enqueue(MeetingService.summarizeJob, payload: fixture.budgetID, after: 3_600)
        let rows = try await library.meetings(matching: MeetingQuery())
        #expect(rows.first { $0.id == fixture.budgetID }?.summarizing == true)
        #expect(rows.first { $0.id == fixture.hiringID }?.summarizing == false)
    }

    @Test func detailReadsTheNoteAndTranscript() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        let library = StoredMeetingLibrary(service: fixture.service)
        let detail = try #require(try await library.meeting(id: fixture.budgetID))
        #expect(detail.summaryState == .markdown && detail.summary.contains("Budget approved"))
        #expect(detail.transcript.map(\.text) == ["The infra budget is approved.", "I'll send the load test plan."])
        #expect(detail.transcript.map { detail.participant($0.speakerID)?.name } == ["Priya Sharma", "You"])
        let noteURL = try #require(detail.noteURL)
        #expect(noteURL.path.hasPrefix(fixture.vault.path))
        #expect(detail.notePath?.hasPrefix("Mindora/Meetings/") == true)
        #expect(detail.noteMarkdown?.contains("ask about budget") == true)
        #expect(detail.notes.map(\.line) == ["ask about budget"])
    }

    @Test func tickingAnActionItemPersistsAndRerendersTheNote() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        let service = fixture.service
        var meeting = try #require(try await service.store.meeting(id: fixture.budgetID))
        meeting.summary = MeetingSummary(
            title: "Budget review", summary: "Budget approved.", decisions: [],
            actionItems: [ActionItem(owner: "Priya", task: "Send the numbers", due: "2026-12-19"), "Me: book the room"])
        try await service.store.save(meeting)
        try await service.rerender(fixture.budgetID)
        let library = StoredMeetingLibrary(service: service)

        try await library.setActionItem("1", done: true, inMeeting: fixture.budgetID)
        let saved = try #require(try await service.store.meeting(id: fixture.budgetID)?.summary)
        #expect(saved.actionItems.map(\.done) == [false, true])
        var note = try await Self.note(fixture)
        #expect(note.contains("- [x] Me: book the room"))
        #expect(note.contains("- [ ] Priya: Send the numbers 📅 2026-12-19"))
        #expect(try await library.meeting(id: fixture.budgetID)?.actionItems.map(\.isDone) == [false, true])

        try await library.setActionItem("1", done: false, inMeeting: fixture.budgetID)
        note = try await Self.note(fixture)
        #expect(note.contains("- [ ] Me: book the room"))

        await #expect(throws: (any Error).self) { try await library.setActionItem("7", done: true, inMeeting: fixture.budgetID) }
        await #expect(throws: (any Error).self) { try await library.setActionItem("x", done: true, inMeeting: fixture.budgetID) }
    }

    static func note(_ fixture: MCPFixture) async throws -> String {
        let meeting = try #require(try await fixture.service.store.meeting(id: fixture.budgetID))
        return try #require(await fixture.service.noteText(of: meeting)).text
    }

    @Test func changesFireWhenMeetingsChange() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        let library = StoredMeetingLibrary(service: fixture.service)
        let changes = library.changes()
        try await fixture.service.renameMeeting(fixture.budgetID, to: "Budget, renamed")
        let fired = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in changes { return true }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        #expect(fired)
    }

    @Test func changesFireWhenASpeakerIsRenamedOrMerged() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        let store = fixture.service.store
        let line = try #require(try await store.storedSegments(of: fixture.budgetID).first { $0.speaker == .them })
        try await store.saveSpeakers(
            of: fixture.budgetID,
            voices: [
                MeetingSpeaker(meetingId: fixture.budgetID, label: "S1", name: "Speaker 1"),
                MeetingSpeaker(meetingId: fixture.budgetID, label: "S2", name: "Speaker 2"),
            ],
            lines: [line.id!: ("S2", "Speaker 2")])
        let library = StoredMeetingLibrary(service: fixture.service)
        // Straight to the store: no note re-render, so only the speaker tables change.
        let renamed = library.changes()
        try await store.renameSpeaker("S2", of: fixture.budgetID, to: try await store.person(named: "Rahul Mehta"))
        #expect(await Self.fires(renamed))
        let merged = library.changes()
        try await store.mergeSpeaker("S1", into: "S2", of: fixture.budgetID)
        #expect(await Self.fires(merged))
    }

    static func fires(_ changes: AsyncStream<Void>) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in changes { return true }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    @Test func askAnswersFromThisMeetingWithSources() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        let provider = ScriptedChatProvider(["The budget was approved [2]."])
        let router = ModelRouter(config: try ConfigStore(url: fixture.vault.appending(path: ".mindora-test/ask.json"))) { _ in [provider] }
        let library = StoredMeetingLibrary(service: fixture.service, router: router)
        let answer = try await library.ask("What about the infra budget?", aboutMeeting: fixture.budgetID)
        #expect(answer.text == "The budget was approved [2].")
        #expect(answer.sources.map(\.number) == [2])
        #expect(answer.sources.first?.excerpt.contains("infra budget") == true)
        #expect(provider.seen.first?.contains("Hiring") == false)  // Only this meeting was read.

        await #expect(throws: MeetingStoreError.self) {
            try await StoredMeetingLibrary(service: fixture.service).ask("Anything?", aboutMeeting: fixture.budgetID)
        }
    }
}

/// D6 review: rewrites and imported meetings count as summarizing too.
@Suite struct PendingSummaryTests {
    @Test func templatedAndImportedSummariesCount() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        let rewrite = MeetingService.SummaryRequest(id: fixture.budgetID, template: "Interview").payload
        _ = try await fixture.service.jobs.enqueue(MeetingService.summarizeJob, payload: rewrite, after: 3_600)
        _ = try await fixture.service.jobs.enqueue(MeetingService.summarizeImportedJob, payload: fixture.hiringID, after: 3_600)
        #expect(await fixture.service.pendingSummaryIDs() == [fixture.budgetID, fixture.hiringID])
    }
}
