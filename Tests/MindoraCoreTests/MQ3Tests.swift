import Foundation
import Synchronization
import Testing

@testable import MindoraCore

// MQ3: templates for individuals: per series and per person, picked in a fixed order, with
// follow-ups, and drafts that wait for your tick. Fixture vaults in temporary folders only.

@Suite struct IndividualTemplateTests {
    static let platform = """
        ---
        name: Platform sync
        match: [platform sync]
        series: "Platform sync"
        people: ["[[Priya Sharma]]"]
        when: only
        language: auto
        words: [Argo, Q3 OKRs]
        carry: open
        previous: 1
        ---
        Weekly platform sync. Track the migration and hiring.

        ## Follow-ups
        Each open item from last time: done, still open (why), or dropped.

        ## Migration
        Status by service, with blockers.
        """

    @Test func theNewKeysReadLenientlyAndOldTemplatesWorkUnchanged() throws {
        let template = try #require(MeetingTemplate.parse(Self.platform))
        #expect(template.series == "Platform sync")
        #expect(template.people == ["Priya Sharma"] && template.when == .only)
        #expect(template.language == "auto" && template.words == ["Argo", "Q3 OKRs"])
        #expect(template.carry && template.previous == 1)
        #expect(template.sections.map(\.title) == ["Follow-ups", "Migration"])
        // Bad values keep their defaults.
        let odd = try #require(MeetingTemplate.parse("---\nname: Odd\nwhen: sometimes\nlanguage: klingon\nprevious: lots\ncarry: all\n---\nHi"))
        #expect(odd.when == .only && odd.language == nil && odd.previous == 0 && !odd.carry)
        // The built-ins are as before.
        #expect(MeetingTemplate.builtIn.allSatisfy { $0.series == nil && $0.people.isEmpty && !$0.carry })
        // Old JSON (the templates API) still decodes.
        let json = #"{"name":"Standup","match":["standup"],"guidance":"g","sections":[],"source":"builtIn"}"#
        #expect(try JSONDecoder().decode(MeetingTemplate.self, from: Data(json.utf8)).name == "Standup")
        // A draft's file reads back as the same template.
        let again = try #require(MeetingTemplate.parse(TemplateDrafts.markdown(template), source: .vault))
        #expect(again.series == template.series && again.people == template.people && again.carry && again.previous == 1)
        #expect(again.sections == template.sections && again.guidance == template.guidance)
    }

    @Test func theMostSpecificRuleWins() throws {
        let series = try #require(MeetingTemplate.parse(Self.platform))
        let oneOnOne = try #require(MeetingTemplate.parse("---\nname: Priya 1:1\npeople: [Priya Sharma]\n---\n1:1 with Priya."))
        let client = try #require(MeetingTemplate.parse("---\nname: Acme\npeople: [Bob Lee]\nwhen: present\n---\nAcme."))
        let all = MeetingTemplate.builtIn + [series, oneOnOne, client]
        func pick(_ meeting: TemplatePicker.Meeting, asked: String? = nil, defaultName: String = "auto") -> (String, TemplateReason) {
            let chosen = TemplatePicker.choose(asked: asked, defaultName: defaultName, meeting: meeting, among: all)
            return (chosen.template.name, chosen.reason)
        }
        let meeting = TemplatePicker.Meeting(title: "Platform Sync – 16 Dec", series: "Platform Sync (rescheduled)", binding: nil, people: ["Priya Sharma"])
        #expect(pick(meeting, asked: "Standup") == ("Standup", .asked))
        #expect(pick(TemplatePicker.Meeting(title: "x", series: "Platform sync", binding: "Client call", people: [])) == ("Client call", .binding))
        #expect(pick(meeting) == ("Platform sync", .series))
        #expect(pick(TemplatePicker.Meeting(title: "Catch-up", people: ["priya sharma"])) == ("Priya 1:1", .person))
        #expect(pick(TemplatePicker.Meeting(title: "Roadmap", people: ["Bob Lee", "Ann"])) == ("Acme", .person))
        #expect(pick(TemplatePicker.Meeting(title: "Roadmap", people: ["Ann"]), defaultName: "Lecture") == ("Lecture", .setting))
        #expect(pick(TemplatePicker.Meeting(title: "Daily standup", people: ["Ann"])) == ("Standup", .title))
        #expect(pick(TemplatePicker.Meeting(title: "Chat", people: [])) == ("General", .general))
    }

    @Test func theLocalModelPicksOnlyWithThreeMinutesAndOnlyATypeTemplate() async {
        let transcript = [TranscriptSegment(speaker: .them, start: 0, end: 200, text: "Let's review the candidate's background.")]
        let offered = Mutex<[String]>([])
        let chosen = await TemplatePicker.choose(
            asked: nil, defaultName: "auto", meeting: TemplatePicker.Meeting(title: "Chat"), among: MeetingTemplate.builtIn, transcript: transcript,
            classify: { types in
                offered.withLock { $0 = types.map(\.name) }
                return types.first { $0.name == "Interview" }
            })
        #expect(chosen.template.name == "Interview" && chosen.reason == .classifier)
        // Only type templates are offered, General never.
        #expect(offered.withLock { $0 } == ["1:1", "Standup", "Client call", "Interview", "Lecture"])
        let short = [TranscriptSegment(speaker: .them, start: 0, end: 60, text: "Hi.")]
        let general = await TemplatePicker.choose(
            asked: nil, defaultName: "auto", meeting: TemplatePicker.Meeting(title: "Chat"), among: MeetingTemplate.builtIn, transcript: short,
            classify: { _ in Issue.record("asked with a minute of transcript"); return nil })
        #expect(general.reason == .general)
        #expect(TemplatePicker.template(named: "Interview.", among: MeetingTemplate.builtIn)?.name == "Interview")
        #expect(TemplatePicker.template(named: "\"Client call\"\nbecause…", among: MeetingTemplate.builtIn)?.name == "Client call")
        let request = TemplatePicker.classifierRequest(MeetingTemplate.builtIn, transcript: transcript, title: "Chat")
        #expect(request.privacy == .local && !request.thinking && request.maxTokens <= 32)
    }

    @Test func seriesKeysIgnoreDatesNumbersAndReschedules() {
        #expect(SeriesKey.normalizedTitle("Platform Sync (rescheduled) – 16 Dec #42") == "platform sync")
        #expect(SeriesKey.normalizedTitle("Platform sync 2026-12-16") == "platform sync")
        #expect(SeriesKey.make(eventID: "abc", recurring: true, title: "Anything", attendees: []) == "cal:abc")
        let a = SeriesKey.make(eventID: "x", recurring: false, title: "Platform Sync 9 Dec", attendees: ["Ravi Kumar", "Priya Sharma"])
        let b = SeriesKey.make(eventID: "y", recurring: false, title: "platform sync – Dec 16", attendees: ["priya sharma", "Ravi  Kumar"])
        #expect(a != nil && a == b)
        #expect(SeriesKey.make(eventID: nil, recurring: false, title: nil, attendees: ["A"]) == nil)
    }

    @Test func carriedItemsAndTheirFollowUpsReachThePrompt() {
        var input = MeetingSummarizer.Input(transcript: [], app: "teams", start: Date(), template: MeetingTemplate.general)
        input.carried = [CarriedItem(owner: "Ravi", task: "send the vendor list", meeting: "Tue 9 Dec", time: "12:10")]
        input.glossary = ["Argo", "Priya Sharma"]
        input.noteTaker = "I run the platform team."
        input.aboutPeople = ["Priya Sharma: Prefers numbers."]
        input.earlier = ["Tue 9 Dec: The team reviewed Argo."]
        input.template.sections.insert(MeetingTemplate.followUpsSection, at: 0)
        let prompt = MeetingSummarizer.prompt(input)[1].content
        #expect(prompt.contains("1. Ravi: send the vendor list (from Tue 9 Dec, at 12:10)"))
        #expect(prompt.contains("Names and terms in this meeting (spell them this way; speech recognition may have misheard them): Argo, Priya Sharma."))
        #expect(prompt.contains("About the note-taker (\"Me\"), from their own profile:\nI run the platform team."))
        #expect(prompt.contains("- Priya Sharma: Prefers numbers."))
        #expect(prompt.contains("Earlier meetings in this series"))
        #expect(prompt.contains("# Follow-ups"))
    }

    @Test func peopleNotesGiveTheirSectionAndPrivacy() {
        let note = """
            ---
            id: per_1
            type: person
            aliases: [PS, Priya]
            privacy: local
            ---
            # Priya Sharma

            ## For meeting notes
            Prefers numbers. Track the hiring plan.

            ## Other
            Not this.
            """
        let about = PeopleNotes.forMeetingNotes(note)
        #expect(about.text == "Prefers numbers. Track the hiring plan." && about.local)
        #expect(PeopleNotes.aliases(note) == ["PS", "Priya"])
        #expect(PeopleNotes.forMeetingNotes("# Ravi\n\nNothing.").text == nil)
    }
}

/// What the fake summarizer was given.
final class CapturedInputs: Sendable {
    let inputs = Mutex<[MeetingSummarizer.Input]>([])
    var last: MeetingSummarizer.Input? { inputs.withLock { $0.last } }
}

@Suite struct SeriesServiceTests {
    func makeService(vault: URL, reply: MeetingSummary, captured: CapturedInputs, model: (@Sendable (ChatRequest) async throws -> ChatReply)? = nil)
        async throws -> (MeetingService, Store, ConfigStore, JobQueue)
    {
        let store = try Store.inMemory()
        let events = EventBus()
        let config = try ConfigStore(url: vault.appending(path: ".mindora-test/config.json"))
        try await config.update { [path = vault.path] in $0.vault.path = path }
        let jobs = JobQueue(store: store, events: events)
        let service = MeetingService(
            store: store, config: config, events: events, jobs: jobs, meetingsFolder: vault.appending(path: ".mindora-test/meetings"),
            makeRecorder: { _, _, _, _, _ in fatalError("not recording") },
            summarizer: { input, _, _ in
                captured.inputs.withLock { $0.append(input) }
                return (reply, "fake/model")
            })
        await service.registerJobs()
        await service.useQuality(MeetingQualityHooks(complete: model, profile: { "I lead the platform team." }, stats: StatBatcher(store: store)))
        return (service, store, config, jobs)
    }

    func meeting(_ store: Store, id: String, day: Int, vault: URL, items: [ActionItem] = []) async throws {
        let start = SummaryEval.date(String(format: "2026-12-%02d", day))
        try await store.save(StoredMeeting(
            id: id, app: "teams", title: "Platform sync", start: start, duration: 600, status: items.isEmpty ? .transcribed : .summarized,
            folder: vault.appending(path: ".mindora-test/meetings/\(id)").path,
            summary: items.isEmpty ? nil : MeetingSummary(title: "Platform sync", summary: "Weekly sync.", decisions: [], actionItems: items),
            attendees: ["Priya Sharma", "Ravi Kumar"], eventID: "evt-\(id)"))
        try await store.replaceSegments(of: id, with: [
            TranscriptSegment(speaker: .them, start: 5, end: 9, text: "The Argo staging cluster is up.", name: "Ravi Kumar"),
            TranscriptSegment(speaker: .them, start: 20, end: 25, text: "Argo moves next Tuesday.", name: "Priya Sharma"),
        ])
    }

    @Test func aSeriesTemplateCarriesOpenItemsAndTheNoteSaysWhy() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-mq3-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let templates = vault.appending(path: "Mindora/Templates/Meeting")
        try FileManager.default.createDirectory(at: templates, withIntermediateDirectories: true)
        try IndividualTemplateTests.platform.write(to: templates.appending(path: "Platform sync.md"), atomically: true, encoding: .utf8)
        let people = vault.appending(path: "Mindora/People")
        try FileManager.default.createDirectory(at: people, withIntermediateDirectories: true)
        try "---\naliases: [PS]\n---\n# Priya Sharma\n\n## For meeting notes\nPrefers numbers.\n".write(
            to: people.appending(path: "Priya Sharma.md"), atomically: true, encoding: .utf8)
        let captured = CapturedInputs()
        let reply = MeetingSummary(
            title: "Platform sync", summary: "Weekly sync.", decisions: [], actionItems: [],
            sections: [SummarySection(title: "Follow-ups", lines: ["Ravi: send the vendor list: done [00:05]"])])
        let (service, store, _, _) = try await makeService(vault: vault, reply: reply, captured: captured)
        try await meeting(store, id: "mtg_a", day: 8, vault: vault, items: [
            ActionItem(owner: "Ravi Kumar", task: "send the vendor list [12:10]"), ActionItem(owner: "Me", task: "book a room [13:00]", done: true),
        ])
        try await meeting(store, id: "mtg_b", day: 15, vault: vault)
        // The earlier meeting joins the series first.
        _ = await service.ensureSeries(try #require(try await store.meeting(id: "mtg_a")))
        try await service.runSummary(MeetingService.SummaryRequest(id: "mtg_b"))
        let input = try #require(captured.last)
        #expect(input.template.name == "Platform sync")
        // Only the open item comes along, with its meeting and time.
        #expect(input.carried == [CarriedItem(owner: "Ravi Kumar", task: "send the vendor list", meeting: "Tue 8 Dec", time: "12:10")])
        #expect(input.earlier.count == 1 && input.earlier[0].contains("Weekly sync."))
        #expect(input.aboutPeople == ["Priya Sharma: Prefers numbers."])
        #expect(input.noteTaker == "I lead the platform team.")
        #expect(input.glossary.prefix(3) == ["Priya Sharma", "Ravi Kumar", "PS"])
        #expect(input.glossary.contains("Argo"))
        let quality = try #require(try await store.meetingQuality("mtg_b"))
        #expect(quality.templateReason == TemplateReason.series && quality.template == "Platform sync" && quality.seriesKey != nil)
        let seriesKey = try #require(quality.seriesKey)
        let series = try #require(try await store.series(key: seriesKey))
        #expect(series.count == 2 && series.name == "Platform sync")
        // The note's front matter says which template and why.
        let note = try String(contentsOfFile: try #require(try await store.meeting(id: "mtg_b")?.notePath), encoding: .utf8)
        #expect(note.contains("series: Platform sync") && note.contains("template: Platform sync") && note.contains("template_reason: series"), "\(note.prefix(400))")
        // The series learns this meeting's terms, once per meeting.
        #expect(series.terms.contains { $0.term == "Argo" })
    }

    @Test func choosingATemplateInARewriteTeachesTheSeries() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-mq3b-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let captured = CapturedInputs()
        let reply = MeetingSummary(title: "Platform sync", summary: "Weekly sync.", decisions: [], actionItems: [])
        let (service, store, _, _) = try await makeService(vault: vault, reply: reply, captured: captured)
        try await meeting(store, id: "mtg_a", day: 8, vault: vault)
        try await meeting(store, id: "mtg_b", day: 15, vault: vault)
        try await service.runSummary(MeetingService.SummaryRequest(id: "mtg_a", template: "Standup", instruction: "shorter"))
        try await service.runSummary(MeetingService.SummaryRequest(id: "mtg_b"))
        #expect(captured.last?.template.name == "Standup")
        #expect(try await store.meetingQuality("mtg_b")?.templateReason == TemplateReason.binding)
        // A rewrite that keeps the template keeps how it was picked.
        try await service.runSummary(MeetingService.SummaryRequest(id: "mtg_b", instruction: "add more detail"))
        #expect(try await store.meetingQuality("mtg_b")?.templateReason == TemplateReason.binding)
    }

    @Test func aPeopleNoteMarkedLocalKeepsTheSummaryOnTheMac() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-mq3c-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let people = vault.appending(path: "Mindora/People")
        try FileManager.default.createDirectory(at: people, withIntermediateDirectories: true)
        try "---\nprivacy: local\n---\n# Ravi Kumar\n".write(to: people.appending(path: "Ravi Kumar.md"), atomically: true, encoding: .utf8)
        let captured = CapturedInputs()
        let (service, store, config, _) = try await makeService(
            vault: vault, reply: MeetingSummary(title: "T", summary: "S", decisions: [], actionItems: []), captured: captured)
        try await config.update { $0.meetings.allowCloud = true }
        try await meeting(store, id: "mtg_a", day: 8, vault: vault)
        try await service.runSummary(MeetingService.SummaryRequest(id: "mtg_a"))
        #expect(captured.last?.localOnly == true)
    }

    @Test func aTickedDraftMovesIntoTheTemplatesAndNeverBecomesAFact() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-mq3d-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        try FileManager.default.createDirectory(at: vault.appending(path: "Mindora"), withIntermediateDirectories: true)
        let reply = """
            Weekly platform sync. Lead with numbers.

            ## Follow-ups
            Each open item: done, open or dropped.

            ## Numbers
            Every figure said, with its owner.
            """
        let captured = CapturedInputs()
        let (service, store, _, _) = try await makeService(
            vault: vault, reply: MeetingSummary(title: "T", summary: "S", decisions: [], actionItems: []), captured: captured,
            model: { request in
                #expect(request.privacy == .local)
                return ChatReply(text: reply, provider: .ollama, model: "local")
            })
        try await meeting(store, id: "mtg_a", day: 8, vault: vault)
        try await store.updateMeetingQuality("mtg_a") { $0.edits = "- Old line\n+ Revenue was 12,000" }
        let path = try await service.draftTemplate(meetingID: "mtg_a", scope: .series)
        #expect(path == "Mindora/Templates/Drafts/Platform sync.md")
        let draft = try String(contentsOf: vault.appending(path: path), encoding: .utf8)
        #expect(draft.contains("series: Platform sync") && draft.contains("carry: open") && draft.contains("## Numbers"))
        // Nothing is written into the templates until the line is ticked.
        let templates = vault.appending(path: "Mindora/Templates/Meeting")
        #expect(!FileManager.default.fileExists(atPath: templates.path))
        let reviewURL = vault.appending(path: "Mindora/Memory/Review.md")
        var review = try String(contentsOf: reviewURL, encoding: .utf8)
        let line = try #require(review.components(separatedBy: "\n").first { TemplateDrafts.isDraftLine($0) })
        #expect(line.hasPrefix("- [ ] Template draft: Platform sync, for the series Platform sync"))
        let memory = AgentMemory(vault: { Vault(root: vault) }, writer: VaultWriter())
        #expect(await memory.processReview() == 0)
        #expect(!FileManager.default.fileExists(atPath: templates.path))
        // Ticked: moved through the writer, the draft and its line gone, and no fact made of it.
        review = review.replacingOccurrences(of: "- [ ] Template draft", with: "- [x] Template draft")
        try review.write(to: reviewURL, atomically: true, encoding: .utf8)
        #expect(await memory.processReview() == 0)
        let moved = templates.appending(path: "Platform sync.md")
        #expect(try String(contentsOf: moved, encoding: .utf8) == draft)
        #expect(!FileManager.default.fileExists(atPath: vault.appending(path: path).path))
        #expect(!(try String(contentsOf: reviewURL, encoding: .utf8)).contains("Template draft"))
        #expect(await memory.facts().isEmpty)
        // The new template is picked for the series from now on.
        #expect(MeetingService.templates(Vault(root: vault)).contains { $0.series == "Platform sync" })
    }

    @Test func aTemplateIsProposedAfterTheThirdMeetingWithTwoEdits() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-mq3e-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        try FileManager.default.createDirectory(at: vault.appending(path: "Mindora"), withIntermediateDirectories: true)
        let captured = CapturedInputs()
        let (service, store, _, _) = try await makeService(
            vault: vault, reply: MeetingSummary(title: "T", summary: "S", decisions: [], actionItems: []), captured: captured,
            model: { _ in ChatReply(text: "General", provider: .ollama, model: "local") })
        for (id, day) in [("mtg_a", 1), ("mtg_b", 8), ("mtg_c", 15)] {
            try await meeting(store, id: id, day: day, vault: vault)
            _ = await service.ensureSeries(try #require(try await store.meeting(id: id)))
        }
        let key = try #require(try await store.meetingQuality("mtg_c")?.seriesKey)
        try await store.updateSeries(key: key) { $0.edits = 1 }
        await service.proposeTemplateIfDue("mtg_c")
        #expect(try await store.jobs(kind: MeetingService.draftTemplateJob).isEmpty)
        try await store.updateSeries(key: key) { $0.rewrites = 1 }
        await service.proposeTemplateIfDue("mtg_c")
        await service.proposeTemplateIfDue("mtg_c")
        #expect(try await store.jobs(kind: MeetingService.draftTemplateJob).count == 1)
    }

    @Test func anEditedSummaryIsCountedOnceWithTheLinesYouChanged() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-mq3f-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let captured = CapturedInputs()
        let reply = MeetingSummary(title: "T", summary: "Weekly sync.", decisions: ["Ship Argo [00:20]"], actionItems: [])
        let (service, store, _, _) = try await makeService(vault: vault, reply: reply, captured: captured)
        try await meeting(store, id: "mtg_a", day: 8, vault: vault)
        try await service.runSummary(MeetingService.SummaryRequest(id: "mtg_a"))
        let path = try #require(try await store.meeting(id: "mtg_a")?.notePath)
        #expect(await service.scanEditedSummaries(now: SummaryEval.date("2026-12-09")) == 0)
        var note = try String(contentsOfFile: path, encoding: .utf8)
        note = note.replacingOccurrences(of: "Weekly sync.", with: "Weekly sync, mostly about Argo.")
        try note.write(toFile: path, atomically: true, encoding: .utf8)
        #expect(await service.scanEditedSummaries(now: SummaryEval.date("2026-12-09")) == 1)
        let quality = try #require(try await store.meetingQuality("mtg_a"))
        #expect(quality.summaryEdited && quality.edits == "- Weekly sync.\n+ Weekly sync, mostly about Argo.")
        #expect(await service.scanEditedSummaries(now: SummaryEval.date("2026-12-09")) == 0)
    }
}
