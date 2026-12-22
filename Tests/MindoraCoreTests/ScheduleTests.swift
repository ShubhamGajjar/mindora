import Foundation
import Synchronization
import Testing
@testable import MindoraCore

// M4.7: schedules: reading `when`, the next time, and the scheduler (due runs, catch-up, meetings,
// new files, outputs).

@Suite struct ScheduleParsingTests {
    let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text + "Z")! }

    @Test func whenReadsTheUsualWays() {
        #expect(Schedule.trigger("every day at 08:30") == .at(hour: 8, minute: 30, weekdays: Set(1...7)))
        #expect(Schedule.trigger("daily at 8:30") == .at(hour: 8, minute: 30, weekdays: Set(1...7)))
        #expect(Schedule.trigger("weekdays at 9") == .at(hour: 9, minute: 0, weekdays: [2, 3, 4, 5, 6]))
        #expect(Schedule.trigger("every Friday at 4pm") == .at(hour: 16, minute: 0, weekdays: [6]))
        #expect(Schedule.trigger("mondays and thursdays at 7:30") == .at(hour: 7, minute: 30, weekdays: [2, 5]))
        #expect(Schedule.trigger("every mon, wed, fri at 12:00am") == .at(hour: 0, minute: 0, weekdays: [2, 4, 6]))
        #expect(Schedule.trigger("every 5 minutes") == .every(minutes: 15))
        #expect(Schedule.trigger("every 2 hours") == .every(minutes: 120))
        #expect(Schedule.trigger("hourly") == .every(minutes: 60))
        #expect(Schedule.trigger("after a meeting") == .afterMeeting)
        #expect(Schedule.trigger("30 8 * * 1-5") == .cron(minutes: [30], hours: [8], days: nil, months: Set(1...12), weekdays: [2, 3, 4, 5, 6]))
        // A count that would overflow is refused, not a crash (review fix).
        for bad in ["sometimes", "every blursday at 9", "at 25:00", "99 8 * * *", "at 13pm", "every 999999999999999999 hours", "every 0 minutes"] {
            #expect(Schedule.trigger(bad) == nil, "\(bad)")
        }
    }

    @Test func nextTimes() throws {
        let weekdays = Schedule(name: "s", trigger: .at(hour: 8, minute: 30, weekdays: [2, 3, 4, 5, 6]), task: "t", output: .none, enabled: true, path: "")
        // Friday 2026-12-18 09:00 → Monday 08:30.
        #expect(weekdays.next(after: date("2026-12-18T09:00:00"), calendar: utc) == date("2026-12-21T08:30:00"))
        #expect(weekdays.next(after: date("2026-12-18T08:00:00"), calendar: utc) == date("2026-12-18T08:30:00"))
        let cron = Schedule(name: "c", trigger: try #require(Schedule.trigger("0 */6 1 * *")), task: "t", output: .none, enabled: true, path: "")
        #expect(cron.next(after: date("2026-12-18T09:00:00"), calendar: utc) == date("2027-01-01T00:00:00"))
        let every = Schedule(name: "e", trigger: .every(minutes: 30), task: "t", output: .none, enabled: true, path: "")
        #expect(every.next(after: date("2026-12-18T09:00:00"), calendar: utc) == date("2026-12-18T09:30:00"))
        #expect(weekdays.whenText == "weekdays at 08:30")
    }

    @Test func notesAreSchedules() {
        let note = "---\ntype: schedule\nwhen: weekdays at 08:30\nagent: researcher\noutput: notify\n---\nBrief me on today.\n"
        let parsed = Schedule.parse(name: "Daily brief", path: "Mindora/Schedules/Daily brief.md", text: note)
        #expect(parsed.schedule?.trigger == .at(hour: 8, minute: 30, weekdays: [2, 3, 4, 5, 6]))
        #expect(parsed.schedule?.agent == "researcher" && parsed.schedule?.output == .notify && parsed.schedule?.task == "Brief me on today.")
        let watch = Schedule.parse(name: "Invoices", path: "", text: "---\ntype: schedule\nwatch: ~/Downloads\npattern: \"*.pdf\"\n---\nFile invoices.\n")
        #expect(watch.schedule?.trigger == .newFiles(folder: "~/Downloads", pattern: "*.pdf"))
        #expect(Schedule.parse(name: "x", path: "", text: "---\ntype: schedule\nwhen: whenever\n---\nTask").problem?.contains("whenever") == true)
        #expect(Schedule.parse(name: "x", path: "", text: "---\ntype: note\n---\nTask").schedule == nil)
        #expect(Schedule.parse(name: "off", path: "", text: "---\ntype: schedule\nwhen: hourly\nenabled: false\n---\nTask").schedule?.enabled == false)
        // `agent:` left blank is the conductor, not an agent called "" (review fix).
        let blank = Schedule.parse(name: "b", path: "", text: "---\ntype: schedule\nwhen: hourly\nagent:\n---\nTask")
        #expect(blank.schedule != nil && blank.schedule?.agent == nil)
    }
}

@Suite struct SchedulerTests {
    final class State: Sendable {
        let now = Mutex(ISO8601DateFormatter().date(from: "2026-12-18T08:00:00Z")!)
        let runs = Mutex<[(task: String, agent: String?, mayWrite: Bool)]>([])
        let notices = Mutex<[(String, String)]>([])
    }

    final class Rig: Sendable {
        let root = FileManager.default.temporaryDirectory.appending(path: "mindora-sched-\(UUID().uuidString)")
        let state = State()
        let store: Store
        let scheduler: Scheduler
        var vault: URL { root.appending(path: "vault") }
        var home: URL { root.appending(path: "home") }

        init(mayWrite: Bool = false) throws {
            store = try Store.inMemory()
            let (vaultRoot, home) = (root.appending(path: "vault"), root.appending(path: "home"))
            try FileManager.default.createDirectory(at: vaultRoot.appending(path: "Mindora/Schedules"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: home.appending(path: "Downloads"), withIntermediateDirectories: true)
            let state = state
            scheduler = Scheduler(
                vault: { Vault(root: vaultRoot) }, store: store, writer: VaultWriter(),
                run: { task, agent, write in
                    state.runs.withLock { $0.append((task, agent, write)) }
                    return (true, "The answer.")
                },
                notify: { title, detail in state.notices.withLock { $0.append((title, detail)) } }, paths: { AgentPaths(home: home) },
                mayWrite: { mayWrite }, clock: { state.now.withLock { $0 } }, timeZone: TimeZone(identifier: "UTC")!)
        }

        func write(_ name: String, _ text: String) throws {
            try text.write(to: vault.appending(path: "Mindora/Schedules/\(name).md"), atomically: true, encoding: .utf8)
        }

        func advance(to text: String) { state.now.withLock { $0 = ISO8601DateFormatter().date(from: text + "Z")! } }

        /// Waits for the queue to run.
        func settle() async throws { try await Task.sleep(for: .milliseconds(100)) }

        deinit { try? FileManager.default.removeItem(at: root) }
    }

    @Test func aTimedScheduleRunsWhenDueOnceAndWritesTodaysNote() async throws {
        let rig = try Rig()
        try rig.write("Daily brief", "---\ntype: schedule\nwhen: every day at 08:30\nagent: researcher\n---\nBrief me.\n")
        await rig.scheduler.tick()  // First seen: waits for its time.
        rig.advance(to: "2026-12-18T08:29:00")
        await rig.scheduler.tick()
        try await rig.settle()
        #expect(rig.state.runs.withLock { $0.isEmpty })
        rig.advance(to: "2026-12-18T08:31:00")
        await rig.scheduler.tick()
        await rig.scheduler.tick()
        try await rig.settle()
        let run = try #require(rig.state.runs.withLock { $0.first })
        #expect(rig.state.runs.withLock { $0.count } == 1)
        #expect(run.agent == "researcher" && run.task.contains("scheduled task \"Daily brief\"") && run.task.hasSuffix("Brief me."))
        let note = try String(contentsOf: rig.vault.appending(path: "Mindora/Daily/2026/2026-12-18.md"), encoding: .utf8)
        #expect(note.contains("## Daily brief (08:31)\n\nThe answer."))
        #expect(rig.state.notices.withLock { $0.first?.0 } == "Daily brief")
        let status = await rig.scheduler.status()
        #expect(status.first?.outcome == "done" && status.first?.when == "every day at 08:30")
    }

    @Test func aRunMissedLongAgoIsSkippedAndARecentOneCaughtUp() async throws {
        let rig = try Rig()
        try rig.write("Brief", "---\ntype: schedule\nwhen: every day at 08:30\noutput: none\n---\nBrief me.\n")
        await rig.scheduler.tick()
        // The Mac slept through 08:30 and woke at 16:00: more than 6 hours late, skipped.
        rig.advance(to: "2026-12-18T16:00:00")
        await rig.scheduler.tick()
        try await rig.settle()
        #expect(rig.state.runs.withLock { $0.isEmpty })
        #expect(await rig.scheduler.status().first?.outcome?.hasPrefix("skipped") == true)
        // Woke at 10:00 the next day: caught up.
        rig.advance(to: "2026-12-19T10:00:00")
        await rig.scheduler.tick()
        try await rig.settle()
        #expect(rig.state.runs.withLock { $0.count } == 1)
    }

    @Test func afterAMeetingAndNewFiles() async throws {
        let rig = try Rig(mayWrite: true)
        try rig.write("Follow-up", "---\ntype: schedule\nwhen: after a meeting\noutput: notify\n---\nWrite the follow-ups.\n")
        try rig.write("Invoices", "---\ntype: schedule\nwatch: ~/Downloads\npattern: \"*.pdf\"\noutput: none\n---\nFile the invoices.\n")
        await rig.scheduler.meetingStopped("mtg_1")
        try await rig.settle()
        #expect(rig.state.runs.withLock { $0.first?.task.contains("mtg_1") } == true)
        #expect(rig.state.runs.withLock { $0.first?.mayWrite } == true)
        // Files there when it's first seen are only noted.
        try Data("old".utf8).write(to: rig.home.appending(path: "Downloads/old.pdf"))
        await rig.scheduler.filesChanged()
        try await rig.settle()
        #expect(rig.state.runs.withLock { $0.count } == 1)
        try Data("new".utf8).write(to: rig.home.appending(path: "Downloads/Invoice 42.PDF"))
        try Data("x".utf8).write(to: rig.home.appending(path: "Downloads/notes.txt"))
        await rig.scheduler.filesChanged()
        try await rig.settle()
        let invoices = try #require(rig.state.runs.withLock { $0.last })
        #expect(rig.state.runs.withLock { $0.count } == 2)
        #expect(invoices.task.contains("~/Downloads/Invoice 42.PDF") && !invoices.task.contains("old.pdf") && !invoices.task.contains("notes.txt"))
        await rig.scheduler.filesChanged()
        try await rig.settle()
        #expect(rig.state.runs.withLock { $0.count } == 2)
        // Two watchers' calls at once see a new file once between them (review fix).
        try Data("n".utf8).write(to: rig.home.appending(path: "Downloads/Invoice 43.pdf"))
        async let first: Void = rig.scheduler.filesChanged()
        async let second: Void = rig.scheduler.filesChanged()
        _ = await (first, second)
        try await rig.settle()
        #expect(rig.state.runs.withLock { $0.count } == 3)
        #expect(await rig.scheduler.watchedFolders() == [rig.home.appending(path: "Downloads").path])
    }

    @Test func manyNewFilesGoInBatchesAndAMovedWatchStartsAfresh() async throws {
        let rig = try Rig()
        try rig.write("Invoices", "---\ntype: schedule\nwatch: ~/Downloads\noutput: none\n---\nFile them.\n")
        await rig.scheduler.filesChanged()  // Noted: nothing there yet.
        for index in 0..<25 { try Data("x".utf8).write(to: rig.home.appending(path: "Downloads/file \(index).txt")) }
        await rig.scheduler.filesChanged()
        try await rig.settle()
        #expect(rig.state.runs.withLock { $0.count } == 1)
        #expect(rig.state.runs.withLock { $0.last?.task.components(separatedBy: "\n- ").count } == 21)  // 20 files.
        // The other five come up next time (review fix: they were marked seen and lost).
        await rig.scheduler.filesChanged()
        try await rig.settle()
        #expect(rig.state.runs.withLock { $0.count } == 2)
        #expect(rig.state.runs.withLock { $0.last?.task.components(separatedBy: "\n- ").count } == 6)
        // Watching another folder: what's already there is only noted (review fix).
        try FileManager.default.createDirectory(at: rig.home.appending(path: "Documents"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: rig.home.appending(path: "Documents/old.txt"))
        try rig.write("Invoices", "---\ntype: schedule\nwatch: ~/Documents\noutput: none\n---\nFile them.\n")
        await rig.scheduler.filesChanged()
        try await rig.settle()
        #expect(rig.state.runs.withLock { $0.count } == 2)
    }

    @Test func runNowAndProblems() async throws {
        let rig = try Rig()
        try rig.write("Digest", "---\ntype: schedule\nwhen: every friday at 16:00\noutput: none\n---\nDigest the week.\n")
        try rig.write("Broken", "---\ntype: schedule\nwhen: whenever\n---\nX\n")
        #expect(try await rig.scheduler.runNow("digest") == "The answer.")
        await #expect(throws: AgentToolError.self) { try await rig.scheduler.runNow("nope") }
        #expect(await rig.scheduler.schedules().problems.first?.contains("Broken") == true)
    }
}
