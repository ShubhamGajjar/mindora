import Foundation
import Synchronization
import Testing

@testable import MindoraCore

// MQ4: grounded summaries. Every point's names, numbers and dates checked against the transcript
// around the moment it cites; what fails is shown apart, never dropped. Made-up meetings only.

/// A made-up meeting on Wednesday 16 December 2026, in UTC.
enum CheckFixture {
    static let utc = TimeZone(identifier: "UTC")!
    static let date = SummaryEval.date("2026-12-16")
    static let transcript = SummaryEval.segments([
        "[00:05] Priya Sharma: Let's start the budget review.",
        "[04:10] Priya Sharma: So we agree, we hire two engineers for the platform team.",
        "[05:30] Ravi Kumar: For marketing I'd say fifteen thousand dollars.",
        "[06:05] Ravi Kumar: Right, 18,000 dollars for marketing then, about 30% more.",
        "[07:40] Ravi Kumar: I'll send the vendor quotes by Friday.",
        "[09:00] Priya Sharma: I'll update the hiring plan.",
        "[10:00] Me: Dedh lakh for the conference, and Ananya joins from Acme.",
        "[12:00] Priya Sharma: Ravi said \"the quotes look reasonable\" earlier.",
        "[13:00] Ravi Kumar: I'll call them kal.",
    ])
    static func context(names: [String] = ["Priya Sharma", "Ravi Kumar"]) -> SummaryCheck.Context {
        SummaryCheck.Context(transcript: transcript, names: names, date: date, timeZone: utc)
    }
}

@Suite struct SummaryCheckTests {
    @Test func numbersMatchHoweverTheyreWritten() {
        let values = SummaryCheck.numbers(in: "15k, $15,000, fifteen thousand, 1.5 million, 30%, 2 lakh, dedh lakh, 1,50,000").map(\.value)
        #expect(values.filter { $0 == 15_000 }.count == 3)
        #expect(values.contains(1_500_000) && values.contains(30) && values.contains(200_000) && values.contains(150_000))
        #expect(values.filter { $0 == 150_000 }.count == 2)
        // Not numbers: Q3, a version, a word that only starts like one.
        #expect(SummaryCheck.numbers(in: "Q3 v2.0 someone").isEmpty)
        #expect(SummaryCheck.close(14_800, 15_000) && !SummaryCheck.close(15_000, 18_000) && !SummaryCheck.close(2, 3))
    }

    @Test func aPointIsCheckedNearTheMomentItCites() {
        let context = CheckFixture.context()
        #expect(SummaryCheck.verdict(for: "The marketing budget is 18,000 dollars [06:05]", context: context).supported)
        #expect(SummaryCheck.verdict(for: "Marketing gets $18k, up 30% [06:05]", context: context).supported)
        #expect(SummaryCheck.verdict(for: "Hire two engineers [04:10]", context: context).supported)
        // Said, but not near the moment cited.
        let far = SummaryCheck.verdict(for: "The marketing budget is 18,000 dollars [00:05]", context: context)
        #expect(far.missing == ["18,000"])
        // Said nowhere.
        #expect(SummaryCheck.verdict(for: "The marketing budget is 25,000 dollars [06:05]", context: context).missing == ["25,000"])
        // Nothing to check: a paraphrase is never flagged.
        let paraphrase = SummaryCheck.verdict(for: "they agreed to spend more on growth [06:05]", context: context)
        #expect(paraphrase.supported && !paraphrase.checked)
        // No time: anywhere in the transcript.
        #expect(SummaryCheck.verdict(for: "The conference gets 1.5 lakh", context: context).supported)
    }

    @Test func namesCountWhenKnownOrSaidNearby() {
        let context = CheckFixture.context()
        #expect(SummaryCheck.verdict(for: "Budget review led by Priya [00:05]", context: context).supported)
        #expect(SummaryCheck.verdict(for: "Joining from Acme next month is Ananya [10:00]", context: context).supported)
        let invented = SummaryCheck.verdict(for: "Budget review led by Marcus Webb [00:05]", context: context)
        #expect(invented.missing == ["Marcus Webb"])
        // An alias or a listed term counts as known.
        #expect(SummaryCheck.verdict(for: "Signed off by Marcus [00:05]", context: CheckFixture.context(names: ["Marcus Webb"])).supported)
        #expect(SummaryCheck.looselySame("Ravee", "Ravi Kumar") && !SummaryCheck.looselySame("Ravi", "Priya Sharma"))
    }

    @Test func daysAndQuotesMustBeSaid() {
        let context = CheckFixture.context()
        #expect(SummaryCheck.verdict(for: "Ravi sends the quotes by Friday [07:40]", context: context).supported)
        #expect(SummaryCheck.verdict(for: "Ravi sends the quotes by Monday [07:40]", context: context).missing == ["Monday"])
        // "kal" on a Wednesday is Thursday.
        #expect(SummaryCheck.verdict(for: "Ravi calls the vendor on Thursday [13:00]", context: context).supported)
        #expect(SummaryCheck.verdict(for: "Ravi called them \"the quotes look reasonable\" [12:00]", context: context).supported)
        #expect(!SummaryCheck.verdict(for: "Ravi said \"the price is far too high\" [12:00]", context: context).supported)
    }

    @Test func dueDatesNeedADatePhraseNearTheirTask() {
        let context = CheckFixture.context()
        #expect(SummaryCheck.dueSupport("2026-12-18", near: "send the vendor quotes [07:40]", context: context) == .supported)
        #expect(SummaryCheck.dueSupport("2026-12-21", near: "send the vendor quotes [07:40]", context: context) == .otherDate)
        #expect(SummaryCheck.dueSupport("2026-12-18", near: "update the hiring plan [09:00]", context: context) == .noDateSaid)
        #expect(SummaryCheck.dueSupport("2026-12-17", near: "call the vendor [13:00]", context: context) == .supported)
    }

    @Test func failingPointsMoveUnderNotFoundAndNothingIsDropped() {
        let summary = MeetingSummary(
            title: "Budget", summary: "Budget review.",
            decisions: ["Hire two engineers [04:10]", "Marketing gets 25,000 dollars [06:05]"],
            actionItems: [
                ActionItem(owner: "Ravi Kumar", task: "send the vendor quotes [07:40]", due: "2026-12-18"),
                ActionItem(owner: "Priya Sharma", task: "update the hiring plan [09:00]", due: "2026-12-18"),
                ActionItem(owner: "Marcus", task: "book the venue [08:30]"),
            ],
            sections: [SummarySection(title: "Risks", lines: ["Vendor costs could rise 40% [07:40]", "Hiring is slow"])])
        let (checked, report) = SummaryCheck.apply(to: summary, context: CheckFixture.context())
        #expect(checked.decisions == ["Hire two engineers [04:10]"])
        #expect(checked.sections[0].lines == ["Hiring is slow"])
        // The due date no one said is taken off; the task stays.
        #expect(checked.actionItems.map(\.task) == ["send the vendor quotes [07:40]", "update the hiring plan [09:00]"])
        #expect(checked.actionItems[1].due == nil && checked.actionItems[0].due == "2026-12-18")
        #expect(report.dueDropped == 1)
        #expect(checked.unverified.map(\.section) == ["Decisions", "Risks", "Action items"])
        #expect(checked.unverified.map(\.missing) == [["25,000"], ["40%"], ["Marcus"]])
        #expect(report.flagged == 3)
        // Every point is still somewhere.
        let before = summary.decisions.count + summary.actionItems.count + summary.sections[0].lines.count
        let after = checked.decisions.count + checked.actionItems.count + checked.sections[0].lines.count + checked.unverified.count
        #expect(before == after)
        // A summary that ignored the format isn't touched.
        var loose = summary
        loose.unformatted = true
        #expect(SummaryCheck.apply(to: loose, context: CheckFixture.context()).summary == loose)
    }

    @Test func theNoteShowsThemApartWithWhatWasMissing() {
        var summary = MeetingSummary(title: "Budget", summary: "Budget review.", decisions: [], actionItems: [])
        summary.unverified = [UnverifiedPoint(section: "Decisions", text: "Marketing gets 25,000 dollars [06:05]", missing: ["25,000"], kind: .decision)]
        let note = MeetingNote(id: "mtg_1", app: "teams", start: CheckFixture.date, duration: 600, transcript: [], summary: summary)
        let body = note.summaryBody
        #expect(body.contains("## Not found in the transcript"))
        #expect(body.contains("Marketing gets 25,000 dollars ([06:05](mindora://meeting/mtg_1?t=365))"))
        #expect(body.contains("not found: 25,000"))
        // Old summaries decode without the list.
        let old = #"{"title":"T","summary":"S","decisions":[],"actionItems":[]}"#
        #expect(try! JSONDecoder().decode(MeetingSummary.self, from: Data(old.utf8)).unverified.isEmpty)
    }

    @Test func theSecondLookPutsBackOrCorrectsAPoint() {
        #expect(SummaryRecheck.verdict("SUPPORTED") == .supported)
        #expect(SummaryRecheck.verdict("Not supported: the transcript says 18,000") == .notSupported)
        #expect(SummaryRecheck.verdict("CORRECTED: Marketing gets 18,000 dollars [06:05]\nbecause…") == .corrected("Marketing gets 18,000 dollars [06:05]"))
        #expect(SummaryRecheck.verdict("I think so") == .unclear)
        var summary = MeetingSummary(title: "", summary: "s", decisions: [], actionItems: [])
        let point = UnverifiedPoint(
            section: "Action items", text: "Ravi Kumar: send quotes [07:40]", missing: ["2026-12-21"], kind: .actionItem,
            action: ActionItem(owner: "Ravi Kumar", task: "send quotes [07:40]", due: "2026-12-21"))
        summary.unverified = [point]
        #expect(SummaryRecheck.restore(point, text: point.text, into: &summary))
        // The date the check couldn't find doesn't come back.
        #expect(summary.actionItems == [ActionItem(owner: "Ravi Kumar", task: "send quotes [07:40]")])
        #expect(summary.unverified.isEmpty)
    }
}

@Suite struct GroundedSummaryServiceTests {
    /// A meeting service with no recorder, summarizing with `reply`; jobs run on demand.
    func makeService(vault: URL, reply: MeetingSummary, model: (@Sendable (ChatRequest) async throws -> ChatReply)? = nil) async throws
        -> (MeetingService, Store, JobQueue)
    {
        let store = try Store.inMemory()
        let events = EventBus()
        let config = try ConfigStore(url: vault.appending(path: ".mindora-test/config.json"))
        try await config.update { [path = vault.path] in $0.vault.path = path }
        let jobs = JobQueue(store: store, events: events)
        let service = MeetingService(
            store: store, config: config, events: events, jobs: jobs, meetingsFolder: vault.appending(path: ".mindora-test/meetings"),
            makeRecorder: { _, _, _, _, _ in fatalError("not recording") }, summarizer: { _, _, _ in (reply, "fake/model") })
        await service.registerJobs()
        await service.useQuality(MeetingQualityHooks(complete: model, stats: StatBatcher(store: store)))
        return (service, store, jobs)
    }

    func saveMeeting(_ store: Store, folder: URL) async throws -> String {
        let id = "mtg_check"
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await store.save(StoredMeeting(
            id: id, app: "teams", title: "Budget review", start: CheckFixture.date, duration: 900, status: .transcribed, folder: folder.path,
            attendees: ["Priya Sharma", "Ravi Kumar"], eventID: "evt-1"))
        try await store.replaceSegments(of: id, with: CheckFixture.transcript)
        return id
    }

    @Test func aSummaryIsCheckedCountedAndTheSecondLookRestoresWhatItCan() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-mq4-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let reply = MeetingSummary(
            title: "Budget", summary: "The budget was agreed.",
            decisions: ["Hire two engineers [04:10]", "Marketing gets 18,000 dollars [00:05]"],
            actionItems: [ActionItem(owner: "Ravi Kumar", task: "send the vendor quotes [07:40]", due: "2026-12-18")])
        let asked = Mutex(0)
        let model: @Sendable (ChatRequest) async throws -> ChatReply = { request in
            // Rule 7's pick (MQ3) asks too: only the second looks are counted here.
            guard request.messages.first?.content.hasPrefix("You check one point") == true else {
                return ChatReply(text: "General", provider: .ollama, model: "local")
            }
            asked.withLock { $0 += 1 }
            return ChatReply(text: "CORRECTED: Marketing gets 18,000 dollars [06:05]", provider: .ollama, model: "local")
        }
        let (service, store, jobs) = try await makeService(vault: vault, reply: reply, model: model)
        let id = try await saveMeeting(store, folder: vault.appending(path: ".mindora-test/meetings/mtg_check"))
        try await service.runSummary(MeetingService.SummaryRequest(id: id))
        let first = try #require(try await store.meeting(id: id)?.summary)
        #expect(first.decisions == ["Hire two engineers [04:10]"])
        #expect(first.unverified.map(\.text) == ["Marketing gets 18,000 dollars [00:05]"])
        let note = try String(contentsOfFile: try #require(try await store.meeting(id: id)?.notePath), encoding: .utf8)
        #expect(note.contains("## Not found in the transcript"))
        #expect(try await store.meetingQuality(id)?.flagged == 1)
        // The second look is queued, and runs.
        #expect(try await store.jobs(kind: MeetingService.summaryCheckJob, state: .queued).count == 1)
        await jobs.runDueJobs()
        let ran = try await store.jobs(kind: MeetingService.summaryCheckJob)
        #expect(ran.first?.state == .done, "\(ran.first?.lastError ?? "none")")
        #expect(asked.withLock { $0 } == 1)
        let second = try #require(try await store.meeting(id: id)?.summary)
        #expect(second.decisions == ["Hire two engineers [04:10]", "Marketing gets 18,000 dollars [06:05]"])
        #expect(second.unverified.isEmpty)
        let rewritten = try String(contentsOfFile: try #require(try await store.meeting(id: id)?.notePath), encoding: .utf8)
        #expect(!rewritten.contains("## Not found in the transcript"))
    }

    @Test func theSecondLookWaitsWhileTheMacIsOnBattery() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-mq4b-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let reply = MeetingSummary(title: "B", summary: "s", decisions: ["Marketing gets 99,000 dollars [06:05]"], actionItems: [])
        let (service, store, _) = try await makeService(vault: vault, reply: reply, model: { _ in ChatReply(text: "SUPPORTED", provider: .ollama, model: "m") })
        await service.useQuality(MeetingQualityHooks(
            complete: { _ in ChatReply(text: "SUPPORTED", provider: .ollama, model: "m") }, stats: nil, onBattery: { true }))
        let id = try await saveMeeting(store, folder: vault.appending(path: ".mindora-test/meetings/mtg_check"))
        try await service.runSummary(MeetingService.SummaryRequest(id: id))
        await #expect(throws: JobDeferral.self) { try await service.runSummaryCheck(meetingID: id) }
    }
}


/// The MQ review's fixes.
struct MQReviewFixTests {
    @Test func separateNumbersStaySeparate() {
        #expect(SummaryCheck.numberWords(in: "between ten and twelve engineers").map(\.value) == [10, 12])
        #expect(SummaryCheck.numberWords(in: "five six people").map(\.value) == [5, 6])
        #expect(SummaryCheck.numberWords(in: "twenty five people").map(\.value) == [25])
        #expect(SummaryCheck.numberWords(in: "two hundred and five").map(\.value) == [205])
    }

    @Test func dayAfterTomorrowIsOnePhrase() {
        let days = SummaryCheck.atoms(in: "Ship it day after tomorrow").compactMap { atom -> Int? in
            if case .relativeDay(let offset, _) = atom { return offset } else { return nil }
        }
        #expect(days == [2])
    }

    @Test func theTimerWritesTheCounts() async throws {
        let store = try Store.inMemory()
        let batcher = StatBatcher(store: store, interval: .milliseconds(50))
        await batcher.add(StatName.autocompleteShown, 2)
        var written = 0
        for _ in 0..<40 where written == 0 {
            try await Task.sleep(for: .milliseconds(25))
            written = try await store.statCounters(from: nil).filter { $0.name == StatName.autocompleteShown }.map(\.count).reduce(0, +)
        }
        #expect(written == 2)
        #expect(await batcher.waiting.isEmpty)
    }

    @Test func draftingTheTemplateIsGated() {
        #expect(JSONRPCRouter.controlMethods.contains("meetings.draftTemplate"))
    }
}
