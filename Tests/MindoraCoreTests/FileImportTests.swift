import Foundation
import Testing
@testable import MindoraCore

/// Settings → Import: the file parsers on hand-written fixtures, and the importer on a fixture vault.
@Suite struct FileImportTests {
    let modified = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Markdown and text

    @Test func markdownTakesTitleDateNotesAndTranscript() throws {
        let text = """
            ---
            date: 2026-11-02 15:30
            attendees: [Priya Sharma, Alex Chen]
            ---
            # Budget review

            Agenda: infra budget
            - check the numbers

            ## Transcript

            [00:05] Priya Sharma: The infra budget is approved.
            [00:12] Me: Great, I'll send the plan.
            [01:02:03] Alex Chen: One more thing.
            """
        let meeting = MeetingFileParser.markdown(text, fileName: "notes.md", modified: modified, source: "markdown")
        #expect(meeting.title == "Budget review")
        #expect(meeting.attendees == ["Priya Sharma", "Alex Chen"])
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute], from: meeting.start)
        #expect(parts.year == 2026 && parts.month == 11 && parts.day == 2 && parts.hour == 15 && parts.minute == 30)
        #expect(meeting.lines.map(\.text) == ["The infra budget is approved.", "Great, I'll send the plan.", "One more thing."])
        #expect(meeting.lines.map(\.start) == [5, 12, 3723])
        #expect(meeting.lines[0].end == 12)
        #expect(meeting.lines.map(\.speaker) == [.them, .me, .them] && meeting.lines[0].name == "Priya Sharma" && meeting.lines[1].name == nil)
        #expect(meeting.myNotes == "Agenda: infra budget\n- check the numbers")
        #expect(meeting.source == "markdown" && meeting.sourceID == MeetingFileParser.contentID(text))
    }

    @Test func untimedNameBlocksNeedSeveralLinesAndSpeakers() {
        let dialogue = """
            Kickoff notes.

            **Dana:** Shall we start?
            **Me:** Yes, go ahead.

            Dana: First item is hiring.
            """
        let meeting = MeetingFileParser.markdown(dialogue, fileName: "2026-10-01 Kickoff.md", modified: modified, source: "markdown")
        #expect(meeting.title == "2026-10-01 Kickoff")
        #expect(Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: meeting.start) == DateComponents(year: 2026, month: 10, day: 1))
        #expect(meeting.lines.map(\.displayName) == ["Dana", "Me", "Dana"])
        #expect(meeting.lines.map(\.start) == [0, 2, 4])
        #expect(meeting.myNotes == "Kickoff notes.")

        // Labels and lone lines stay notes.
        let notes = "Date: Monday\nOwner: Priya\nNext steps: ship it\nPriya: said hi"
        let plain = MeetingFileParser.markdown(notes, fileName: "plain.txt", modified: modified, source: "markdown")
        #expect(plain.lines.isEmpty && plain.myNotes == notes && plain.start == modified && plain.title == "plain")
    }

    @Test func otterTextParagraphsBecomeLines() {
        let text = "Speaker 1  0:03\nHello everyone.\nThanks for joining.\n\nRavi Kumar  1:15\nHappy to be here.\n"
        let meeting = MeetingFileParser.markdown(text, fileName: "otter.txt", modified: modified, source: "markdown")
        #expect(meeting.lines.map(\.text) == ["Hello everyone. Thanks for joining.", "Happy to be here."])
        #expect(meeting.lines.map(\.start) == [3, 75] && meeting.lines[1].name == "Ravi Kumar")
        #expect(meeting.myNotes == nil)
    }

    // MARK: Subtitles

    @Test func vttCuesWithVoicesAndMerging() throws {
        let vtt = """
            WEBVTT

            NOTE made by Teams

            1
            00:00:01.000 --> 00:00:03.500
            <v Priya Sharma>Good morning.</v>

            2
            00:00:03.900 --> 00:00:05.000
            <v Priya Sharma>Let's begin.</v>

            3
            00:00:06.000 --> 00:00:08.000 align:start
            <v.loud Alex Chen>Ready &amp; waiting.</v>
            """
        let meeting = try #require(MeetingFileParser.subtitles(vtt, fileName: "Teams standup 2026-11-03.vtt", modified: modified))
        #expect(meeting.lines.map(\.text) == ["Good morning. Let's begin.", "Ready & waiting."])
        #expect(meeting.lines.map(\.start) == [1, 6] && meeting.lines[0].end == 5)
        #expect(meeting.attendees == ["Priya Sharma", "Alex Chen"] && meeting.app == "teams" && meeting.source == "subtitles")
    }

    @Test func srtAndZoomNames() throws {
        let srt = "1\r\n00:00:00,500 --> 00:00:02,000\r\nDana: Hi there.\r\n\r\n2\r\n00:00:10,000 --> 00:00:12,250\r\nSam: Hello.\r\nHow are you?\r\n"
        let meeting = try #require(MeetingFileParser.subtitles(srt, fileName: "GMT20261102-153000_Recording.transcript.srt", modified: modified))
        #expect(meeting.lines.map(\.displayName) == ["Dana", "Sam"])
        #expect(meeting.lines.map(\.text) == ["Hi there.", "Hello. How are you?"] && meeting.lines[1].end == 12.25)
        #expect(meeting.app == "zoom" && meeting.start == Date(timeIntervalSince1970: 1_793_633_400))
        #expect(MeetingFileParser.subtitles("WEBVTT\n\nnothing here", fileName: "x.vtt", modified: modified) == nil)
    }

    // MARK: Granola

    static let granolaState = #"""
        {"documents":{
          "d1":{"id":"d1","title":"Design review","created_at":"2026-11-02T15:01:00.000Z","notes_markdown":"- mockups ok",
                "google_calendar_event":{"start":{"dateTime":"2026-11-02T15:00:00Z"},"end":{"dateTime":"2026-11-02T15:30:00Z"},
                  "attendees":[{"email":"me@example.com","self":true},{"email":"dana@example.com","displayName":"Dana"}]},
                "last_viewed_panel":{"content":{"type":"doc","content":[
                  {"type":"heading","attrs":{"level":3},"content":[{"type":"text","text":"Decisions"}]},
                  {"type":"bulletList","content":[{"type":"listItem","content":[{"type":"paragraph","content":[{"type":"text","text":"Ship v2"}]}]}]}]}}},
          "d2":{"id":"d2","title":"Gone","created_at":"2026-11-01T10:00:00Z","deleted_at":"2026-11-05T10:00:00Z","notes_markdown":"x"},
          "d3":{"id":"d3","title":"Empty","created_at":"2026-11-01T10:00:00Z"},
          "d4":{"id":"d4","created_at":"2026-11-04T09:00:00Z","notes":{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"Plain notes"}]}]},
                "people":{"attendees":[{"name":"Ravi"}, 7]}, "weird": null}
        },
        "transcripts":{"d1":[
          {"text":"Shall we start?","source":"microphone","start_timestamp":"2026-11-02T15:00:05.000Z","end_timestamp":"2026-11-02T15:00:07.000Z"},
          {"text":"Yes.","source":"system","start_timestamp":"2026-11-02T15:00:08Z","end_timestamp":"2026-11-02T15:00:09Z"},
          {"text":"","source":"system"}, "junk"]},
        "documentPanels":{"d4":{"p1":{"created_at":"2026-11-04T10:00:00Z","original_content":"<h2>Summary</h2><ul><li>Hired &amp; done</li></ul>"}}}}
        """#

    @Test func granolaCacheWithStateInsideAString() throws {
        let wrapped = try JSONEncoder().encode(["cache": #"{"state":"# + Self.granolaState + "}"])
        let meetings = try MeetingFileParser.granola(wrapped)
        #expect(meetings.map(\.sourceID) == ["d1", "d4"])
        let design = meetings[0]
        #expect(design.title == "Design review" && design.attendees == ["Dana"] && design.myNotes == "- mockups ok")
        #expect(design.start == ISO8601DateFormatter().date(from: "2026-11-02T15:00:00Z") && design.end == ISO8601DateFormatter().date(from: "2026-11-02T15:30:00Z"))
        #expect(design.summary == "### Decisions\n\n- Ship v2")
        #expect(design.lines.map(\.speaker) == [.me, .them] && design.lines.map(\.start) == [5, 8])
        let other = meetings[1]
        #expect(other.title == "Granola meeting" && other.myNotes == "Plain notes" && other.attendees == ["Ravi"])
        #expect(other.summary == "## Summary\n- Hired & done")
        #expect(throws: (any Error).self) { try MeetingFileParser.granola(Data("not json".utf8)) }
        #expect(throws: (any Error).self) { try MeetingFileParser.granola(Data(#"{"cache":{"state":{}}}"#.utf8)) }
    }

    // MARK: Importer

    @Test func importsFolderOnceAndMarksTheSource() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-import-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appending(path: "sub"), withIntermediateDirectories: true)
        try "# Standup\n\n[00:01] Dana: Done yesterday.\n[00:04] Me: Same.".write(to: folder.appending(path: "standup.md"), atomically: true, encoding: .utf8)
        try "Just a thought.".write(to: folder.appending(path: "sub/idea.txt"), atomically: true, encoding: .utf8)
        try "   ".write(to: folder.appending(path: "blank.md"), atomically: true, encoding: .utf8)
        try "ignored".write(to: folder.appending(path: "photo.png"), atomically: true, encoding: .utf8)
        try "hidden".write(to: folder.appending(path: ".secret.md"), atomically: true, encoding: .utf8)

        #expect(FileImporter.files(in: [folder], kind: .markdown).map(\.lastPathComponent) == ["blank.md", "standup.md", "idea.txt"])
        let importer = FileImporter(service: fixture.service)
        let progress = ProgressLog()
        let report = await importer.run([folder], kind: .markdown) { done, total in progress.add(done, total) }
        #expect(report.found == 2 && report.imported.count == 2 && report.skipped == 0 && report.failed.isEmpty)
        #expect(report.summary == "Imported 2 meetings")
        #expect(progress.last == [2, 2])
        let ids = try await fixture.service.store.importedIDs(source: "markdown")
        #expect(ids.count == 2)
        let standup = try #require(try await fixture.service.store.meeting(id: report.imported[0]))
        #expect(standup.title == "Standup" && standup.source == "markdown")
        #expect(try await fixture.service.store.segments(of: standup.id).map(\.displayName) == ["Dana", "Me"])
        let note = try String(contentsOfFile: try #require(standup.notePath), encoding: .utf8)
        #expect(note.contains("source: markdown"))

        let again = await importer.run([folder, folder.appending(path: "standup.md")], kind: .markdown)
        #expect(again.imported.isEmpty && again.skipped == 2 && again.summary == "Imported 0 meetings, skipped 2 already here")
    }

    @Test func granolaImportTakesCacheAndMarkdownExports() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-granola-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let cache = folder.appending(path: "cache-v3.json")
        try JSONEncoder().encode(["cache": #"{"state":"# + Self.granolaState + "}"]).write(to: cache)
        let export = folder.appending(path: "Weekly sync.md")
        try "# Weekly sync\n\nShipped the beta.\n\n## Transcript\n\nMe: Hello.\nThem: Hi.".write(to: export, atomically: true, encoding: .utf8)
        // A settings file beside the cache isn't read at all; a broken cache is reported.
        try "{".write(to: folder.appending(path: "storage.json"), atomically: true, encoding: .utf8)
        let broken = FileManager.default.temporaryDirectory.appending(path: "mindora-granola-broken-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: broken) }
        try "{".write(to: broken, atomically: true, encoding: .utf8)

        let report = await FileImporter(service: fixture.service).run([folder, broken], kind: .granola)
        #expect(report.imported.count == 3 && report.failed.keys.sorted() == [broken.lastPathComponent])
        let design = try #require(try await fixture.service.store.meeting(source: "granola", sourceID: "d1"))
        #expect(design.status == .summarized && design.source == "granola")
        let ids = try await fixture.service.store.importedIDs(source: "granola")
        #expect(ids.contains("d4") && ids.contains { $0.hasPrefix("sha-") })
        let again = await FileImporter(service: fixture.service).run([cache, export], kind: .granola)
        #expect(again.imported.isEmpty && again.skipped == 3)
    }
}

/// Progress calls, as the importer reports them.
private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [[Int]] = []
    func add(_ done: Int, _ total: Int) { lock.withLock { calls.append([done, total]) } }
    var last: [Int]? { lock.withLock { calls.last } }
}
