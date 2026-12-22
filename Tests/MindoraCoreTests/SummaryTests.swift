import Foundation
import Synchronization
import Testing
@testable import MindoraCore

/// A local model server that answers with scripted replies and records every prompt.
final class ScriptedChatProvider: ModelProvider {
    let id = ProviderID.ollama
    let name = "Ollama"
    let kind = ProviderKind.local
    private let replies: Mutex<[String]>
    private let prompts = Mutex<[String]>([])

    init(_ replies: [String]) { self.replies = Mutex(replies) }

    var seen: [String] { prompts.withLock { $0 } }

    func models() async throws -> [String] { ["gemma4:26b"] }

    func complete(_ messages: [ChatMessage], model: String, maxTokens: Int) async throws -> ChatReply {
        prompts.withLock { $0.append(messages.map(\.content).joined(separator: "\n")) }
        let text = replies.withLock { $0.isEmpty ? "# Summary\nDone." : $0.removeFirst() }
        return ChatReply(text: text, provider: id, model: model, usage: TokenUsage())
    }
}

@Suite struct SummaryTests {
    /// Wednesday 2026-12-16 10:30 UTC.
    let start = Date(timeIntervalSince1970: 1_797_417_000)
    let utc = TimeZone(identifier: "UTC")!
    let transcript = [
        TranscriptSegment(speaker: .them, start: 5, end: 9, text: "Let's look at the roadmap.", name: "Priya Sharma"),
        TranscriptSegment(speaker: .them, start: 9.5, end: 12, text: "Three milestones this quarter.", name: "Priya Sharma"),
        TranscriptSegment(speaker: .me, start: 70, end: 74, text: "I'll update the runbook by Friday."),
    ]

    func input(notes: [String] = [], slides: [MeetingSummarizer.Slide] = [], template: MeetingTemplate = .general) -> MeetingSummarizer.Input {
        MeetingSummarizer.Input(
            transcript: transcript, app: "teams", start: start, timeZone: utc, title: "Platform weekly sync", slides: slides,
            notes: notes, template: template)
    }

    // MARK: Parsing

    @Test func readsEverySection() throws {
        let standup = try #require(MeetingTemplate.builtIn.first { $0.name == "Standup" })
        let input = input(
            notes: ["- timeline slipping?", "ask about **infra** budget"],
            slides: [
                .init(number: 1, start: 4, title: "Q1 roadmap", text: "Q1 roadmap\nMilestone A"),
                .init(number: 2, start: 40, title: "Budget"),
                .init(number: 3, start: 60, repeats: 1),
            ],
            template: standup)
        let reply = """
            # Title
            Platform sync
            # Summary
            Priya walked through the roadmap (see Slide 1).
            # Your notes
            ## 1
            - Priya said the timeline holds [00:05]
            ## Note 2. ask about infra budget
            - None
            # Per person
            - Priya: roadmap done [00:05]
            # Blockers
            - None
            # Decisions
            - Keep three milestones [00:09]
            # Action items
            - Me: update the runbook (due 2026-12-18) [01:10]
            - Them: book a room [01:30]
            # Slides
            ## Slide 1 · Q1 roadmap
            - Three milestones this quarter [00:09]
            > "Three milestones this quarter." (Priya Sharma, [00:09])
            ## Slide 2
            ## Slide 7
            - A slide that doesn't exist
            # Memories
            - Priya Sharma leads the platform roadmap.
            # Extra thoughts
            - dropped
            """
        let summary = try #require(MeetingSummarizer.parse(reply, input: input))
        #expect(summary.title == "Platform sync")
        #expect(summary.notes == [
            ExpandedNote(line: "- timeline slipping?", bullets: ["Priya said the timeline holds [00:05]"]),
            ExpandedNote(line: "ask about **infra** budget", bullets: []),
        ])
        #expect(summary.sections == [
            SummarySection(title: "Per person", lines: ["Priya: roadmap done [00:05]"]),
            SummarySection(title: "Blockers", lines: []),
        ])
        #expect(summary.decisions == ["Keep three milestones [00:09]"])
        #expect(summary.actionItems == [
            ActionItem(owner: "Me", task: "update the runbook [01:10]", due: "2026-12-18"),
            ActionItem(owner: "Them", task: "book a room [01:30]"),
        ])
        // Slide 2 had nothing; slide 7 was never shown.
        #expect(summary.slides == [
            SlideSummary(number: 1, bullets: ["Three milestones this quarter [00:09]"], quote: "\"Three milestones this quarter.\" (Priya Sharma, [00:09])")
        ])
        #expect(summary.memories == ["Priya Sharma leads the platform roadmap."])
    }

    @Test func aReplyWithoutHeadingsKeepsYourNotes() {
        let summary = MeetingSummarizer.unformatted("We agreed to ship.", input: input(notes: ["ship?"]))
        #expect(summary.summary == "We agreed to ship.")
        #expect(summary.notes == [ExpandedNote(line: "ship?", bullets: [])])
    }

    @Test func modelsUsingLevelTwoSectionHeadingsStillParse() throws {
        let reply = "## Title\nSync\n## Summary\nShort.\n## Your notes\n### 1\n- detail [00:05]\n## Decisions\n- None"
        let summary = try #require(MeetingSummarizer.parse(reply, input: input(notes: ["first"])))
        #expect(summary.notes.first?.bullets == ["detail [00:05]"])
        #expect(summary.decisions.isEmpty)
    }

    @Test func noteSubsectionsMapByLeadingNumberOrByText() throws {
        let notes = ["ask about Q3 budget", "hiring", "- [ ] budget for 2 teams?"]
        let reply = """
            # Summary
            Short.
            # Your notes
            ## hiring
            - two roles open [00:05]
            ## Note 1: ask about Q3 budget
            - approved [00:09]
            ## Something unrelated 3
            - dropped
            ## 3.
            - split across both teams [01:10]
            """
        let summary = try #require(MeetingSummarizer.parse(reply, input: input(notes: notes)))
        #expect(summary.notes.map(\.bullets) == [["approved [00:09]"], ["two roles open [00:05]"], ["split across both teams [01:10]"]])
        #expect(MeetingSummarizer.number(in: "Budget for 2 teams") == nil)
        #expect(MeetingSummarizer.number(in: "Slide 3 · Budget") == 3)
        #expect(MeetingSummarizer.number(in: "12th item") == nil)
    }

    @Test func subheadingsInATemplateSectionBecomeLabels() throws {
        let standup = try #require(MeetingTemplate.builtIn.first { $0.name == "Standup" })
        let reply = "# Summary\nShort.\n# Per person\n## Alex\n- finished the load test [00:05]\n## Priya\n- blocked on infra [00:09]"
        let summary = try #require(MeetingSummarizer.parse(reply, input: input(template: standup)))
        #expect(summary.sections.first?.lines == ["**Alex**", "finished the load test [00:05]", "**Priya**", "blocked on infra [00:09]"])
    }

    // MARK: Action items

    @Test func actionItemsReadOwnersAndDueDates() {
        #expect(ActionItem(text: "Alex Chen: share the plan (due 2026-12-19) [31:05]")
            == ActionItem(owner: "Alex Chen", task: "share the plan [31:05]", due: "2026-12-19"))
        #expect(ActionItem(text: "Rahul: fix it 📅 2026-12-20") == ActionItem(owner: "Rahul", task: "fix it", due: "2026-12-20"))
        #expect(ActionItem(text: "[12:34] follow up") == ActionItem(owner: nil, task: "[12:34] follow up"))
        #expect(ActionItem(text: "Send at 10:30 the deck").owner == nil)  // Digits: not a name.
        #expect(ActionItem(text: "Me: pay (due 2026-02-30)").due == nil)  // Not a real date.
    }

    @Test func summariesStoredBeforeM16StillLoad() throws {
        let old = #"{"title":"Sync","summary":"Short.","decisions":["Ship"],"actionItems":["Me: send notes [01:00]"]}"#
        let summary = try JSONDecoder().decode(MeetingSummary.self, from: Data(old.utf8))
        #expect(summary.actionItems == [ActionItem(owner: "Me", task: "send notes [01:00]")])
        #expect(summary.notes.isEmpty && summary.memories.isEmpty && summary.template == nil)
        let again = try JSONDecoder().decode(MeetingSummary.self, from: JSONEncoder().encode(summary))
        #expect(again == summary)
    }

    // MARK: Rendering

    @Test func theNoteRepeatsYourLinesExactlyAndDatesTasks() {
        var summary = MeetingSummary(
            title: "Sync", summary: "Roadmap reviewed (see Slide 1).", decisions: [],
            actionItems: [ActionItem(owner: "Me", task: "update the runbook [01:10]", due: "2026-12-18")],
            notes: [ExpandedNote(line: "- [ ] ask about **infra** budget", bullets: ["approved on one condition [00:09]"])],
            sections: [SummarySection(title: "Blockers", lines: [])])
        summary.slides = [SlideSummary(number: 1, bullets: ["milestones [00:09]"], quote: "\"Teen milestones.\" (Priya Sharma, [00:09])")]
        let note = MeetingNote(
            id: "mtg_X", app: "teams", start: start, duration: 120, transcript: transcript, summary: summary, timeZone: utc,
            slides: [NoteSlide(number: 1, start: 4, title: "Q1 roadmap", image: "Mindora/Meetings/_assets/mtg_X/slide-01.webp")])
        let body = note.summaryBody
        #expect(body.contains("## Your notes\n- ask about **infra** budget\n\t- approved on one condition ([00:09](mindora://meeting/mtg_X?t=9))"))
        #expect(body.contains("## Blockers\n- None"))
        #expect(body.contains("- [ ] Me: update the runbook ([01:10](mindora://meeting/mtg_X?t=70)) 📅 2026-12-18"))
        let slides = note.slidesBody
        #expect(slides.contains("![[Mindora/Meetings/_assets/mtg_X/slide-01.webp]]\n- milestones ([00:09](mindora://meeting/mtg_X?t=9))"))
        #expect(slides.contains("> \"Teen milestones.\" (Priya Sharma, ([00:09](mindora://meeting/mtg_X?t=9)))"))
    }

    @Test func severalTimesInOneBracketAreEachLinked() {
        let note = MeetingNote(id: "mtg_X", app: "teams", start: start, duration: 60, transcript: [])
        #expect(note.linkTimestamps("risk [10:52, 11:15]")
            == "risk ([10:52](mindora://meeting/mtg_X?t=652), [11:15](mindora://meeting/mtg_X?t=675))")
        #expect(note.linkTimestamps("[10:52, soon]") == "[10:52, soon]")
    }

    // MARK: Your notes in the note

    @Test func myNotesStopAtTheFirstRegionOrHeading() {
        let note = """
            ---
            id: mtg_X
            ---

            ## My notes
            - timeline slipping?
              - [ ] ask about budget
            %% a private comment %%
            %%
            several lines
            of comment
            %%

            ### Budget
            1. infra costs
            -

            %% mindora:begin summary abc %%
            ## Summary
            - not mine
            """
        #expect(MyNotes.lines(in: note) == ["- timeline slipping?", "- [ ] ask about budget", "### Budget", "1. infra costs"])
        // Your own headings stay inside; only a Mindora region ends the section.
        #expect(MyNotes.lines(in: "## My notes\nfirst\n## Later\nsecond\n%% mindora:begin summary x %%") == ["first", "## Later", "second"])
        #expect(MyNotes.lines(in: "no notes heading") == [])
        #expect(MyNotes.stripped("- [x] done thing") == "done thing")
        #expect(MyNotes.stripped("### Budget") == "Budget")
        #expect(MyNotes.stripped("12. twelfth") == "twelfth")
    }

    // MARK: Templates

    @Test func templatesParseFromMarkdown() throws {
        let text = """
            ---
            name: Retro
            match: [retro, retrospective]
            ---
            What went well and what didn't.

            ## Went well
            One line each.

            ## Decisions
            Reserved: dropped.

            ## To improve
            """
        let template = try #require(MeetingTemplate.parse(text))
        #expect(template.name == "Retro")
        #expect(template.match == ["retro", "retrospective"])
        #expect(template.guidance == "What went well and what didn't.")
        #expect(template.sections == [.init(title: "Went well", description: "One line each."), .init(title: "To improve", description: "")])
        #expect(MeetingTemplate.parse("Just guidance.", fallbackName: "Plain")?.name == "Plain")
        #expect(MeetingTemplate.parse("No name anywhere.") == nil)
    }

    @Test func choosingATemplate() throws {
        let mine = try #require(MeetingTemplate.parse("---\nname: Standup\nmatch: [huddle]\n---\nMine.", source: .vault))
        let all = MeetingTemplate.all(vaultTemplates: [mine])
        #expect(all.count == MeetingTemplate.builtIn.count)  // Replaced, not added.
        #expect(all.first { $0.name == "Standup" }?.guidance == "Mine.")
        func pick(_ asked: String? = nil, _ defaultName: String = "auto", _ title: String?) -> String {
            MeetingTemplate.choose(asked: asked, defaultName: defaultName, title: title, among: all).name
        }
        #expect(pick(nil, "auto", "Morning huddle") == "Standup")
        #expect(pick(nil, "auto", "Priya / Me 1:1") == "1:1")
        #expect(pick(nil, "auto", "Acme customer demo") == "Client call")
        #expect(pick(nil, "auto", "Classified project review") == "General")  // "class" is a whole word only.
        #expect(pick(nil, "auto", nil) == "General")
        #expect(pick(nil, "lecture", "Morning huddle") == "Lecture")  // A set default beats the title.
        #expect(pick("interview", "lecture", "Morning huddle") == "Interview")  // Asking beats both.
        #expect(pick("no such", "auto", nil) == "General")
        // Punctuation next to a word, and digits next to a symbol word.
        #expect(pick(nil, "auto", "Huddle: Platform team") == "Standup")
        #expect(pick(nil, "auto", "Interview: Jane Doe") == "Interview")
        #expect(pick(nil, "auto", "Platform review 11:15") == "General")
        #expect(pick(nil, "auto", "Review 2026-11-12") == "General")
        #expect(pick(nil, "auto", "(1:1) Priya") == "1:1")
    }

    @Test func templatesLoadFromTheVaultFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-templates-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "## Agenda\nEach item.".write(to: folder.appending(path: "Board meeting.md"), atomically: true, encoding: .utf8)
        try "ignored".write(to: folder.appending(path: "notes.txt"), atomically: true, encoding: .utf8)
        let loaded = MeetingTemplate.load(from: folder)
        #expect(loaded.map(\.name) == ["Board meeting"])
        #expect(loaded.first?.source == .vault)
        #expect(loaded.first?.sections.map(\.title) == ["Agenda"])
    }

    // MARK: The prompt

    @Test func thePromptCarriesEverythingTheSummaryNeeds() throws {
        let lecture = try #require(MeetingTemplate.builtIn.first { $0.name == "Lecture" })
        let slides: [MeetingSummarizer.Slide] = [
            .init(number: 1, start: 4, title: "Q1 roadmap", text: "Q1 roadmap\nMilestone A"),
            .init(number: 2, start: 60, repeats: 1),
        ]
        let text = MeetingSummarizer.prompt(input(notes: ["- timeline slipping?"], slides: slides, template: lecture))
            .map(\.content).joined(separator: "\n")
        #expect(text.contains("Wednesday, 2026-12-16"))
        #expect(text.contains("titled \"Platform weekly sync\""))
        #expect(text.contains("About this kind of meeting (Lecture)"))
        #expect(text.contains("# Key concepts"))
        #expect(text.contains("1. timeline slipping?"))
        #expect(text.contains("# Your notes"))
        #expect(text.contains("Slide 1 · Q1 roadmap (at 00:04): Q1 roadmap / Milestone A"))
        #expect(text.contains("── Slide 1 · Q1 roadmap ──\n[00:05] Priya Sharma: Let's look at the roadmap. Three milestones this quarter."))
        #expect(text.contains("── Slide 1 (shown again) ──\n[01:10] Me:"))
        #expect(text.contains("# Slides"))
        #expect(text.contains("# Memories"))
        #expect(!text.contains("current summary"))

        // No notes or slides: those sections aren't asked for.
        let plain = MeetingSummarizer.prompt(input()).map(\.content).joined(separator: "\n")
        #expect(!plain.contains("# Your notes") && !plain.contains("# Slides"))
    }

    @Test func aRewriteSendsTheInstructionAndTheCurrentSummary() {
        var input = input()
        input.previous = MeetingSummary(title: "Old title", summary: "Old summary.", decisions: [], actionItems: ["Me: x [00:01]"])
        input.instruction = "make it shorter"
        let text = MeetingSummarizer.prompt(input).map(\.content).joined(separator: "\n")
        #expect(text.contains("Here is the current summary:\n\n# Title\nOld title\n\n# Summary\nOld summary."))
        #expect(text.contains("- Me: x [00:01]"))
        #expect(text.contains("\"make it shorter\""))
        // Blank instructions don't count.
        #expect(MeetingSummarizer.Input(transcript: [], app: "teams", start: start, instruction: "  ").instruction == nil)
    }

    @Test func compactingJoinsOneSpeakersQuickLines() {
        let lines = MeetingSummarizer.compact(transcript + [TranscriptSegment(speaker: .me, start: 80, end: 81, text: "  ")])
        #expect(lines.count == 2)
        #expect(lines[0].text == "Let's look at the roadmap. Three milestones this quarter.")
        #expect(lines[0].end == 12)
    }

    // MARK: Long transcripts

    @Test func aLongTranscriptIsSummarizedInParts() async throws {
        let provider = ScriptedChatProvider(["- part one notes [00:05]", "- part two notes [01:10]", "# Title\nLong\n# Summary\nDone."])
        let url = FileManager.default.temporaryDirectory.appending(path: "mindora-summary-\(UUID().uuidString)/config.json")
        let router = ModelRouter(config: try ConfigStore(url: url)) { _ in [provider] }
        // A limit small enough that the three lines need two parts.
        let (summary, model) = try await MeetingSummarizer.summarize(input(), allowCloud: false, router: router, limit: 90)
        #expect(summary.summary == "Done.")
        #expect(summary.template == "General")
        #expect(model == "gemma4:26b")
        let prompts = provider.seen
        #expect(prompts.count == 3)
        #expect(prompts[0].contains("part 1 of 2") && prompts[0].contains("[00:05] Priya Sharma"))
        #expect(prompts[1].contains("part 2 of 2") && prompts[1].contains("[01:10] Me"))
        #expect(prompts[2].contains("Part 1 of 2:\n- part one notes [00:05]") && prompts[2].contains("Part 2 of 2:\n- part two notes [01:10]"))
        #expect(!prompts[2].contains("[01:10] Me: I'll update"))  // The transcript itself isn't resent.
    }

    @Test func aShortTranscriptIsOneRequest() async throws {
        let provider = ScriptedChatProvider(["# Title\nShort\n# Summary\nDone."])
        let url = FileManager.default.temporaryDirectory.appending(path: "mindora-summary-\(UUID().uuidString)/config.json")
        let router = ModelRouter(config: try ConfigStore(url: url)) { _ in [provider] }
        _ = try await MeetingSummarizer.summarize(input(), allowCloud: false, router: router)
        #expect(provider.seen.count == 1)
    }

    // MARK: Text transcripts

    @Test func readsATextTranscript() {
        let lines = TranscriptSegment.lines(fromText: "[00:00] Me: Hi all\nnoise\n[01:02:03] Priya Sharma: Hello: there\n[00:10] Them: ok")
        #expect(lines.count == 3)
        #expect(lines[0].speaker == .me && lines[0].name == nil && lines[0].end == 3723)
        #expect(lines[1].name == "Priya Sharma" && lines[1].text == "Hello: there" && lines[1].start == 3723)
        #expect(lines[2].speaker == .them && lines[2].name == nil)
    }

    // MARK: The job

    @Test func summaryRequestsRoundTripAndBareIDsStillWork() {
        #expect(MeetingService.SummaryRequest(payload: "mtg_ABC") == .init(id: "mtg_ABC"))
        #expect(MeetingService.SummaryRequest(id: "mtg_ABC").payload == "mtg_ABC")
        let request = MeetingService.SummaryRequest(id: "mtg_ABC", template: "Standup", instruction: "shorter")
        #expect(MeetingService.SummaryRequest(payload: request.payload) == request)
    }

    // MARK: Memories

    @Test func memoriesAreReplacedPerMeeting() async throws {
        let store = try Store.inMemory()
        for id in ["mtg_A", "mtg_B"] {
            try await store.save(StoredMeeting(id: id, app: "teams", start: start, duration: 60, status: .summarized, folder: "/tmp/\(id)"))
        }
        try await store.replaceMemories(["one", "two"], of: "mtg_A", at: start)
        try await store.replaceMemories(["other"], of: "mtg_B", at: start.addingTimeInterval(60))
        try await store.replaceMemories(["three"], of: "mtg_A", at: start.addingTimeInterval(120))
        #expect(try await store.memories(of: "mtg_A").map(\.text) == ["three"])
        #expect(try await store.memories().map(\.text) == ["three", "other"])
        #expect(try await store.memories(of: "mtg_A").first?.status == .proposed)
    }
}
