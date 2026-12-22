import Foundation
import Synchronization
import Testing
@testable import MindoraCore

/// Yogurt's MCP, as a fake: scripted replies per tool, every call recorded.
final class FakeYogurt: MCPToolCalling {
    let replies: [String: @Sendable ([String: JSONValue]) throws -> String]
    let calls = Mutex<[String]>([])

    init(_ replies: [String: @Sendable ([String: JSONValue]) throws -> String]) { self.replies = replies }

    func call(_ tool: String, _ arguments: [String: JSONValue]) async throws -> String {
        calls.withLock { $0.append(tool) }
        guard let reply = replies[tool] else { throw MCPToolError("no \(tool)") }
        return try reply(arguments)
    }
}

/// A fixture vault and service with two imported meetings, and the MCP methods on a router.
struct MCPFixture {
    let vault: URL
    let service: MeetingService
    let router = JSONRPCRouter()
    let provider: ScriptedChatProvider
    let budgetID: String
    let hiringID: String

    init(replies: [String] = []) async throws {
        vault = FileManager.default.temporaryDirectory.appending(path: "mindora-mcp-\(UUID().uuidString)")
        let store = try Store.inMemory()
        let events = EventBus()
        let config = try ConfigStore(url: vault.appending(path: ".mindora-test/config.json"))
        try await config.update { [path = vault.path] in $0.vault.path = path }
        service = MeetingService(
            store: store, config: config, events: events, jobs: JobQueue(store: store, events: events),
            meetingsFolder: vault.appending(path: ".mindora-test/meetings"),
            makeRecorder: { _, _, _, _, _ in fatalError("not recording") },
            summarizer: { _, _, _ in throw ChatClientError.unreachable("none") })
        budgetID = try await service.importMeeting(ImportedMeeting(
            title: "Budget review", start: Date(timeIntervalSince1970: 1_797_400_000), end: Date(timeIntervalSince1970: 1_797_401_800),
            attendees: ["Priya Sharma"],
            lines: [
                TranscriptSegment(speaker: .them, start: 5, end: 9, text: "The infra budget is approved.", name: "Priya Sharma"),
                TranscriptSegment(speaker: .me, start: 400, end: 404, text: "I'll send the load test plan."),
            ],
            summary: "## Overview\nBudget approved.", myNotes: "- ask about budget", source: "test", sourceID: "b1"))
        hiringID = try await service.importMeeting(ImportedMeeting(
            title: "Hiring sync", start: Date(timeIntervalSince1970: 1_797_500_000),
            lines: [TranscriptSegment(speaker: .them, start: 3, end: 6, text: "Two roles are open.", name: "Alex Chen")],
            summary: "Hiring.", source: "test", sourceID: "h1"))
        provider = ScriptedChatProvider(replies)
        let router = ModelRouter(config: try ConfigStore(url: vault.appending(path: ".mindora-test/models.json"))) { [provider] _ in [provider] }
        let tools = MeetingTools(service: service, router: router, timeZone: TimeZone(identifier: "UTC")!).all()
        await MCPServer.install(on: self.router, version: "test", instructions: MeetingTools.instructions) { tools }
    }

    func cleanUp() { try? FileManager.default.removeItem(at: vault) }

    func allowChanges(_ allowed: Bool = true) async throws {
        try await service.config.update { $0.mcp.allowChanges = allowed }
    }

    /// One request line through the router, decoded.
    func send(_ method: String, _ params: JSONValue = .object([:]), id: Int? = 1) async throws -> [String: JSONValue]? {
        var message: [String: JSONValue] = ["jsonrpc": .string("2.0"), "method": .string(method), "params": params]
        if let id { message["id"] = .number(Double(id)) }
        guard let reply = await router.handle(line: try JSONEncoder().encode(JSONValue.object(message))) else { return nil }
        guard case .object(let object) = try JSONDecoder().decode(JSONValue.self, from: reply) else { return nil }
        return object
    }

    /// A tool's text and whether it was an error.
    func call(_ tool: String, _ arguments: [String: JSONValue] = [:]) async throws -> (text: String, isError: Bool) {
        let reply = try await send("tools/call", .object(["name": .string(tool), "arguments": .object(arguments)]))
        guard case .object(let result)? = reply?["result"], case .array(let content)? = result["content"],
            case .object(let part)? = content.first, case .string(let text)? = part["text"], case .bool(let isError)? = result["isError"]
        else { throw MCPToolError("bad reply: \(String(describing: reply))") }
        return (text, isError)
    }

    func json(_ text: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }
}

extension JSONValue {
    subscript(key: String) -> JSONValue? {
        if case .object(let object) = self { return object[key] }
        return nil
    }
    subscript(index: Int) -> JSONValue? {
        if case .array(let items) = self, items.indices.contains(index) { return items[index] }
        return nil
    }
    var count: Int { if case .array(let items) = self { items.count } else { 0 } }
}

@Suite struct MCPTests {
    // MARK: Protocol

    @Test func initializeNegotiatesTheVersionAndListsTools() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        let hello = try await fixture.send("initialize", .object(["protocolVersion": .string("2025-06-18")]))
        #expect(hello?["result"]?["protocolVersion"] == .string("2025-06-18"))
        #expect(hello?["result"]?["serverInfo"]?["name"] == .string("mindora"))
        let future = try await fixture.send("initialize", .object(["protocolVersion": .string("2099-01-01")]))
        #expect(future?["result"]?["protocolVersion"] == .string(MCPServer.versions[0]))
        #expect(try await fixture.send("notifications/initialized", id: nil) == nil)  // Notifications get no answer.

        let listed = try #require(try await fixture.send("tools/list")?["result"]?["tools"])
        var names: [String] = []
        if case .array(let tools) = listed {
            for tool in tools { if case .string(let name)? = tool["name"] { names.append(name) } }
        }
        // Yogurt's 42 tool names are all there, plus Mindora's own.
        let yogurt = [
            "list_folders", "list_meetings", "get_meeting", "get_transcript", "live_transcript", "search", "ask", "list_people",
            "upcoming_meetings", "calendar_day", "list_trash", "get_settings", "export_meeting", "get_audio", "create_folder",
            "rename_folder", "delete_folder", "add_to_folder", "remove_from_folder", "accept_folder_suggestion", "dismiss_folder_suggestion",
            "rename_meeting", "set_attendees", "link_calendar_event", "unlink_calendar_event", "trash_meeting", "restore_meeting",
            "prepare_meeting", "set_my_notes", "set_summary", "rewrite_summary", "start_recording", "pause_recording", "resume_recording",
            "stop_recording", "set_custom_words", "set_spoken_language", "set_transcription_timing", "set_summary_timing",
            "set_summary_language", "create_meeting", "import_meetings",
        ]
        #expect(Set(yogurt).isSubset(of: Set(names)))
        // The four tools past prompts used take Yogurt's arguments.
        let getTranscript = try #require(try await fixture.send("tools/list")?["result"]?["tools"].flatMap { tools -> JSONValue? in
            if case .array(let items) = tools { return items.first { $0["name"] == .string("get_transcript") } }
            return nil
        })
        #expect(getTranscript["inputSchema"]?["required"] == .array([.string("id")]))
        #expect(getTranscript["inputSchema"]?["properties"]?["format"]?["enum"] == .array([.string("text"), .string("lines")]))
        #expect(getTranscript["annotations"]?["readOnlyHint"] == .bool(true))

        let unknown = try await fixture.send("tools/call", .object(["name": .string("nope")]))
        #expect(unknown?["error"] != nil)
    }

    // MARK: Reading

    @Test func readToolsAnswerInYogurtsShapes() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        let list = try fixture.json(try await fixture.call("list_meetings").text)
        #expect(list.count == 2)
        #expect(list[0]?["id"] == .string(fixture.hiringID))  // Newest first.
        #expect(list[1]?["link"] == .string("mindora://meeting/\(fixture.budgetID)"))
        #expect(list[1]?["attendees"]?[0]?["name"] == .string("Priya Sharma"))
        #expect(list[1]?["end"] != nil && list[1]?["folders"] == .array([]))
        #expect(list[1]?["note"].map { if case .string(let link) = $0 { link.hasPrefix("obsidian://open?path=") } else { false } } == true)

        #expect(try fixture.json(try await fixture.call("list_meetings", ["person": .string("priya")]).text).count == 1)
        #expect(try fixture.json(try await fixture.call("list_meetings", ["query": .string("roles")]).text)[0]?["id"] == .string(fixture.hiringID))
        #expect(try await fixture.call("list_meetings", ["folder": .string("Work")]).isError)

        let meeting = try fixture.json(try await fixture.call("get_meeting", ["id": .string(fixture.budgetID)]).text)
        #expect(meeting["myNotes"] == .string("- ask about budget"))
        #expect(meeting["summary"].map { if case .string(let text) = $0 { text.contains("Budget approved.") } else { false } } == true)
        #expect(meeting["calendar_event"] == .null && meeting["suggested_folder"] == .null)
        #expect(try fixture.json(try await fixture.call("get_meeting", ["id": .string("last")]).text)["id"] == .string(fixture.hiringID))
        #expect(try await fixture.call("get_meeting", ["id": .string("mtg_NOPE")]).isError)

        let text = try await fixture.call("get_transcript", ["id": .string(fixture.budgetID)]).text
        #expect(text == "[00:05] Priya Sharma: The infra budget is approved.\n[06:40] Me: I'll send the load test plan.")
        let lines = try fixture.json(try await fixture.call("get_transcript", ["id": .string(fixture.budgetID), "format": .string("lines")]).text)
        #expect(lines[0]?["start_ms"] == .number(5_000) && lines[0]?["is_me"] == .bool(false) && lines[1]?["speaker"] == .string("Me"))

        let hits = try fixture.json(try await fixture.call("search", ["query": .string("budget")]).text)
        #expect(hits[0]?["meeting_id"] == .string(fixture.budgetID))
        #expect(hits[0]?["snippet"].map { if case .string(let s) = $0 { s.contains("**budget**") || s.contains("**Budget**") } else { false } } == true)

        let people = try fixture.json(try await fixture.call("list_people").text)
        #expect(people[0]?["name"] == .string("Priya Sharma"))
        #expect(try await fixture.call("list_folders").text == "[]")
        #expect(try fixture.json(try await fixture.call("get_settings").text)["ai_apps_can_make_changes"] == .bool(false))
        #expect(try await fixture.call("live_transcript").text.hasPrefix("Nothing is recording"))
        let export = try await fixture.call("export_meeting", ["id": .string(fixture.budgetID), "side": .string("my_notes")]).text
        #expect(export.hasPrefix("# Budget review") && export.contains("## My notes\n\n- ask about budget") && export.contains("## Transcript"))
        #expect(try await fixture.call("get_audio", ["id": .string(fixture.budgetID)]).isError)  // No audio.
    }

    // MARK: Changing

    @Test func changesNeedPermissionThenWork() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        let id = fixture.budgetID
        let refused = try await fixture.call("rename_meeting", ["id": .string(id), "title": .string("Q3 budget")])
        #expect(refused.isError && refused.text.contains("Let AI apps make changes"))

        try await fixture.allowChanges()
        #expect(try await fixture.call("rename_meeting", ["id": .string(id), "title": .string("Q3 budget")]).isError == false)
        let meeting = try #require(try await fixture.service.store.meeting(id: id))
        #expect(meeting.title == "Q3 budget" && meeting.customTitle)
        var note = try String(contentsOfFile: try #require(meeting.notePath), encoding: .utf8)
        #expect(note.contains("title: Q3 budget"))

        _ = try await fixture.call("set_my_notes", ["id": .string(id), "markdown": .string("- follow up with Priya"), "mode": .string("append")])
        note = try String(contentsOfFile: meeting.notePath!, encoding: .utf8)
        #expect(note.contains("## My notes\n\n- ask about budget\n- follow up with Priya\n"))

        _ = try await fixture.call("set_summary", ["id": .string(id), "markdown": .string("## Summary\nMine now.")])
        note = try String(contentsOfFile: meeting.notePath!, encoding: .utf8)
        #expect(note.contains("%% mindora:begin summary %%\n## Summary\nMine now."))  // No hash: it's yours.

        #expect(try await fixture.call("add_to_folder", ["id": .string(id), "folder": .string("Work")]).text.contains("no folder"))
        #expect(try await fixture.call("set_spoken_language", ["language": .string("multi")]).isError == false)
        #expect(await fixture.service.config.config.meetings.language == "auto")
        #expect(try await fixture.call("set_transcription_timing", ["timing": .string("manual")]).isError)
        #expect(try fixture.json(try await fixture.call("set_custom_words", ["words": .array([.string("Mindora"), .string(" ")])]).text)
            == .object(["custom_words": .array([.string("Mindora")])]))
    }

    @Test func trashHidesRestoresAndPurges() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        try await fixture.allowChanges()
        let id = fixture.budgetID
        let path = try #require(try await fixture.service.store.meeting(id: id)?.notePath)
        #expect(try await fixture.call("trash_meeting", ["id": .string(id)]).isError == false)
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(FileManager.default.fileExists(atPath: fixture.vault.appending(path: ".trash").path))
        #expect(try fixture.json(try await fixture.call("list_meetings").text).count == 1)
        #expect(try fixture.json(try await fixture.call("search", ["query": .string("budget")]).text).count == 0)
        #expect(try fixture.json(try await fixture.call("list_trash").text)[0]?["id"] == .string(id))
        #expect(try await fixture.call("get_meeting", ["id": .string(id)]).isError)

        #expect(try await fixture.call("restore_meeting", ["id": .string(id)]).isError == false)
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(try fixture.json(try await fixture.call("list_meetings").text).count == 2)

        try await fixture.service.trash(id, at: Date(timeIntervalSinceNow: -31 * 86_400))
        #expect(try await fixture.service.purgeTrash() == 1)
        #expect(try await fixture.service.store.meeting(id: id) == nil)
        #expect(try await fixture.service.purgeTrash() == 0)
    }

    @Test func importingFromAnMCPClient() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        #expect(try await fixture.call("create_meeting", ["title": .string("Granola call"), "started_at": .string("2026-12-01T10:00:00Z")]).isError)
        try await fixture.allowChanges()
        let created = try fixture.json(try await fixture.call("create_meeting", [
            "title": .string("Granola call"), "started_at": .string("2026-12-01T10:00:00Z"), "source": .string("granola"),
            "transcript": .string("[00:01] Me: Hello\n[00:04] Dana: Hi there"), "summary": .string("We said hello."),
        ]).text)
        guard case .string(let id)? = created["id"] else { Issue.record("no id"); return }
        let lines = try await fixture.service.store.segments(of: id)
        #expect(lines.map(\.displayName) == ["Me", "Dana"])
        let note = try String(contentsOfFile: try #require(try await fixture.service.store.meeting(id: id)?.notePath), encoding: .utf8)
        #expect(note.contains("source: granola") && note.contains("## Summary\nWe said hello."))
        #expect(!note.contains("## Decisions"))  // Kept as written.
        let bad = try fixture.json(try await fixture.call("import_meetings", ["meetings": .array([.object(["title": .string("x")])])]).text)
        #expect(bad[0]?["error"] != nil)
    }

    // MARK: Q&A

    @Test func askAnswersWithNumberedSources() async throws {
        let fixture = try await MCPFixture(replies: ["The infra budget was approved [2]."])
        defer { fixture.cleanUp() }
        let sources = try await MeetingAsk.sources(for: "Was the infra budget approved?", store: fixture.service.store)
        #expect(sources.first?.meetingID == fixture.budgetID)
        #expect(sources.map(\.number) == Array(1...sources.count))
        #expect(MeetingAsk.keywords("What did Priya say about the budget?") == ["priya", "budget"])
        #expect(MeetingAsk.cited(in: "a [1], b [2, 3] and [x]") == [1, 2, 3])

        let answer = try await fixture.call("ask", ["question": .string("Was the infra budget approved?")]).text
        #expect(answer.hasPrefix("The infra budget was approved [2]."))
        #expect(answer.contains("Sources:\n[2] Budget review"))
        #expect(answer.contains("mindora://meeting/\(fixture.budgetID)?t=5"))
        #expect(!answer.contains("[1] "))  // Only cited sources are listed.
        #expect(fixture.provider.seen.first?.contains("[1] Budget review") == true)

        let none = try await fixture.call("ask", ["question": .string("zebras?")]).text
        #expect(none == MeetingAsk.noMatch)
        #expect(fixture.provider.seen.count == 1)  // No model call without sources.
    }

    @Test func windowsMergeWhenTheyOverlap() {
        #expect(MeetingAsk.windows(around: [100, 130, 400], padding: 60) == [40...190, 340...460])
    }

    // MARK: Yogurt import

    @Test func importsYogurtMeetingsOnce() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        let yogurt = FakeYogurt([
            "list_meetings": { arguments in
                arguments["before"] == nil ? """
                    [{"id":"y2","title":"Design review","start":"2026-11-02T15:00:00.000Z","end":"2026-11-02T15:30:00.000Z","attendees":[{"name":"Dana","email":"dana@example.com"}]},
                     {"id":"y1","title":"Kickoff","start":"2026-11-01T15:00:00.000Z","attendees":[]}]
                    """ : "[]"
            },
            "get_meeting": { arguments in
                arguments["id"] == .string("y2")
                    ? ###"{"myNotes":"- check the mockups","summary":"## Summary\nMockups approved."}"###
                    : #"{"myNotes":"","summary":null}"#
            },
            "get_transcript": { _ in
                #"[{"start_ms":1000,"end_ms":3000,"speaker":"Me","is_me":true,"text":"Shall we start?"},{"start_ms":4000,"end_ms":6000,"speaker":"Dana","is_me":false,"text":"Yes."}]"#
            },
            "get_audio": { arguments in
                guard arguments["id"] == .string("y2") else { throw MCPToolError("no audio") }
                return #"[{"track":"me","path":"/nonexistent/me.m4a"}]"#
            },
        ])
        let importer = YogurtImporter(client: yogurt, service: fixture.service)
        #expect(try await importer.pending().new.count == 2)
        let report = try await importer.run()
        #expect(report.imported.count == 2 && report.failed.isEmpty)
        let design = try #require(try await fixture.service.store.meeting(source: "yogurt", sourceID: "y2"))
        #expect(design.title == "Design review" && design.attendees == ["Dana"] && design.status == .summarized)
        #expect(try await fixture.service.store.segments(of: design.id).map(\.displayName) == ["Me", "Dana"])
        let note = try String(contentsOfFile: try #require(design.notePath), encoding: .utf8)
        #expect(note.contains("source: yogurt") && note.contains("- check the mockups") && note.contains("Mockups approved."))
        let kickoff = try #require(try await fixture.service.store.meeting(source: "yogurt", sourceID: "y1"))
        #expect(kickoff.status == .transcribed)  // No summary: Mindora writes one.
        // In the background lane (Q4), behind new meetings' work.
        #expect(try await fixture.service.store.jobs(state: .queued).contains { $0.kind == MeetingService.summarizeImportedJob })

        let again = try await importer.run()
        #expect(again.imported.isEmpty && again.alreadyImported == 2)
        #expect(YogurtImporter.audioFiles(#"[{"track":"me","path":"/mic/audio.m4a"},{"track":"them","path":"/system/audio.m4a"}]"#).map(\.track) == [.me, .them])
        #expect(YogurtImporter.audioFiles(#"{"files":["/a/them.m4a"],"note":"x"}"#).map(\.track) == [.them])
    }

    /// Q2: Yogurt quitting mid-batch stops the import; the rest wait for the next run.
    @Test func importStopsWhenYogurtGoesAway() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        let yogurt = FakeYogurt([
            "list_meetings": { arguments in
                arguments["before"] == nil ? """
                    [{"id":"y3","title":"Three","start":"2026-11-03T15:00:00.000Z","attendees":[]},
                     {"id":"y2","title":"Two","start":"2026-11-02T15:00:00.000Z","attendees":[]},
                     {"id":"y1","title":"One","start":"2026-11-01T15:00:00.000Z","attendees":[]}]
                    """ : "[]"
            },
            "get_meeting": { _ in throw MCPConnectionClosed("Yogurt is closed") },
        ])
        let report = try await YogurtImporter(client: yogurt, service: fixture.service).run()
        #expect(report.imported.isEmpty)
        // One closure is tried past (a meeting can make the MCP exit); a second in a row stops.
        #expect(report.failed.count == 2)
        #expect(report.remaining == 1)
        #expect(report.stoppedEarly)
        #expect(yogurt.calls.withLock { $0.filter { $0 == "get_meeting" }.count } == 2)
    }

    // MARK: Review fixes

    @Test func badNumbersAndTimesAreRefusedNotCrashing() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        for bad: JSONValue in [.string("nan"), .string("inf"), .number(1e300)] {
            #expect(try await fixture.call("list_meetings", ["limit": bad]).isError)
        }
        #expect(try await fixture.call("list_meetings", ["before": .string("2026-12-01 10:00")]).isError)
        let page = try fixture.json(try await fixture.call("list_meetings", ["query": .string("budget"), "before": .string("2099-01-01T00:00:00Z")]).text)
        #expect(page.count == 1)
        try await fixture.allowChanges()
        let huge = try await fixture.call("create_meeting", [
            "title": .string("x"), "started_at": .string("2026-12-01T10:00:00Z"),
            "transcript_lines": .array([.object(["text": .string("hi"), "start_ms": .number(1e300)])]),
        ])
        #expect(huge.isError)
    }

    @Test func untimedTranscriptsImportAndUnreadableOnesAreRefused() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        try await fixture.allowChanges()
        let made = try fixture.json(try await fixture.call("create_meeting", [
            "title": .string("Otter"), "started_at": .string("2026-12-01T10:00:00Z"),
            "transcript": .string("Asha: hello there\nand a second line\nBen: hi"),
        ]).text)
        guard case .string(let id)? = made["id"] else { Issue.record("no id"); return }
        let lines = try await fixture.service.store.segments(of: id)
        #expect(lines.map(\.text) == ["hello there and a second line", "hi"])
        #expect(try await fixture.call("create_meeting", [
            "title": .string("y"), "started_at": .string("2026-12-01T10:00:00Z"), "transcript": .string("no speakers at all here"),
        ]).isError)
    }

    @Test func setSummaryAlsoUpdatesWhatAskReads() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        try await fixture.allowChanges()
        _ = try await fixture.call("set_summary", ["id": .string(fixture.budgetID), "markdown": .string("The budget was cut.")])
        #expect(try await fixture.service.store.meeting(id: fixture.budgetID)?.summary?.summary == "The budget was cut.")
    }

    @Test func askReadsChosenMeetingsWithoutMatchingWords() async throws {
        let fixture = try await MCPFixture(replies: ["Two roles are open [1]."])
        defer { fixture.cleanUp() }
        let sources = try await MeetingAsk.sources(for: "What did they say?", store: fixture.service.store, in: [fixture.hiringID])
        #expect(!sources.isEmpty && sources.allSatisfy { $0.meetingID == fixture.hiringID })
        let answer = try await fixture.call("ask", ["question": .string("What did they say?"), "meeting_ids": .array([.string("last")])]).text
        #expect(answer.hasPrefix("Two roles are open [1]."))
    }

    @Test func aSummaryFinishingAfterTheTrashDoesntBringItBack() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        try await fixture.service.trash(fixture.budgetID)
        try await fixture.service.runSummary(.init(id: fixture.budgetID))
        #expect(try await fixture.service.store.meeting(id: fixture.budgetID)?.trashedAt != nil)
    }

    @Test func aFailedImportLeavesNothingBehind() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        let missing = URL(fileURLWithPath: "/nonexistent/x.m4a")
        let folder = fixture.vault.appending(path: "audio-src")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "audio.m4a")
        try Data("x".utf8).write(to: file)
        // Two sources with the same file name land as me.m4a and them.m4a.
        let other = fixture.vault.appending(path: "audio-src2")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("y".utf8).write(to: other.appending(path: "audio.m4a"))
        let id = try await fixture.service.importMeeting(ImportedMeeting(
            title: "With audio", start: Date(timeIntervalSince1970: 1_797_600_000), source: "test", sourceID: "a1",
            audio: [ImportedAudio(track: .me, url: file), ImportedAudio(track: .them, url: other.appending(path: "audio.m4a")), ImportedAudio(track: .them, url: missing)]))
        let audio = try fixture.json(try await fixture.call("get_audio", ["id": .string(id)]).text)
        #expect(audio.count == 2 && audio[0]?["track"] == .string("me") && audio[1]?["track"] == .string("them"))
    }

    // MARK: The recording in the note

    @Test func theMixedRecordingPlaysAtTheTopOfTheTranscript() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-rec-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let store = try Store.inMemory()
        let events = EventBus()
        let config = try ConfigStore(url: vault.appending(path: ".mindora-test/config.json"))
        try await config.update { [path = vault.path] in $0.vault.path = path }
        let mixes = Mutex(0)
        let service = MeetingService(
            store: store, config: config, events: events, jobs: JobQueue(store: store, events: events),
            meetingsFolder: vault.appending(path: ".mindora-test/meetings"),
            makeRecorder: { _, _, _, _, _ in fatalError("not recording") },
            summarizer: { _, _, _ in throw ChatClientError.unreachable("none") },
            mixAudio: { _, output in
                mixes.withLock { $0 += 1 }
                try Data("mixed".utf8).write(to: output)
            })
        await service.registerJobs()
        let source = vault.appending(path: "src.m4a")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: source)
        let id = try await service.importMeeting(ImportedMeeting(
            title: "With audio", start: Date(timeIntervalSince1970: 1_797_600_000),
            lines: [TranscriptSegment(speaker: .me, start: 1, end: 2, text: "Hello")], summary: "Hi.", source: "test",
            audio: [ImportedAudio(track: .me, url: source)]))
        // The import queued the mix; running it puts the file in the vault and the player in the note.
        while await service.jobs.runDueJobs() > 0 {}
        let embed = "Mindora/Meetings/_assets/\(id)/recording.m4a"
        #expect(FileManager.default.fileExists(atPath: vault.appending(path: embed).path))
        let note = try String(contentsOfFile: try #require(try await store.meeting(id: id)?.notePath), encoding: .utf8)
        #expect(note.contains("## Transcript\n![[\(embed)]]\n\n```"))
        // A note you deleted in Obsidian doesn't come back from the backfill.
        let notePath = try #require(try await store.meeting(id: id)?.notePath)
        try FileManager.default.removeItem(atPath: notePath)
        try await service.runEmbedRecording(meetingID: id)
        #expect(!FileManager.default.fileExists(atPath: notePath))
        // Already mixed: nothing more to queue, and a second run doesn't mix again.
        #expect(try await service.queueMissingRecordings() == 0)
        try await service.runEmbedRecording(meetingID: id)
        #expect(mixes.withLock { $0 } == 1)
    }

    // MARK: My notes

    @Test func settingMyNotes() {
        let note = "---\nid: x\n---\n\n## My notes\n\n- one\n\n%% mindora:begin summary abc %%\n## Summary\n%% mindora:end summary %%\n"
        #expect(MyNotes.setting("- two", in: note, append: false).contains("## My notes\n\n- two\n\n%% mindora:begin"))
        #expect(MyNotes.setting("- two", in: note, append: true).contains("## My notes\n\n- one\n- two\n\n%% mindora:begin"))
        #expect(MyNotes.setting("- new", in: "---\nid: x\n---\nbody", append: false) == "---\nid: x\n---\n\n## My notes\n\n- new\n\nbody")
    }
}
