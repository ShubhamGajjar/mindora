import Foundation
import GRDB

// M4.7: runs the schedules in `Mindora/Schedules/`. Timed ones when they're due (a run missed while
// the Mac slept is caught up if it's less than 6 hours late), "after a meeting" a minute after one
// stops, and "new files" when files appear in the watched folder. One run at a time; each one's
// answer goes to Mindora's daily note or a notch notice. When each last ran is kept in the store,
// so a quit loses nothing.

/// One schedule's last run, as kept.
public struct ScheduleRun: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "schedule_run"
    public var name: String
    public var lastRun: Date
    public var outcome: String
    public var preview: String
}

/// A schedule as `schedules.list` shows it.
public struct ScheduleStatus: Codable, Sendable, Equatable {
    public var name: String
    public var when: String
    public var enabled: Bool
    public var next: Date?
    public var lastRun: Date?
    public var outcome: String?
}

extension Store {
    static func registerScheduleMigration(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v20: schedules") { db in
            try db.create(table: "schedule_run") { t in
                t.primaryKey("name", .text)
                t.column("lastRun", .datetime).notNull()
                t.column("outcome", .text).notNull()
                t.column("preview", .text).notNull()
            }
            try db.create(table: "schedule_file") { t in
                t.column("name", .text).notNull()
                t.column("path", .text).notNull()
                t.primaryKey(["name", "path"])
            }
        }
    }

    public func scheduleRuns() async throws -> [String: ScheduleRun] {
        try await writer.read { db in Dictionary(uniqueKeysWithValues: try ScheduleRun.fetchAll(db).map { ($0.name, $0) }) }
    }

    public func saveScheduleRun(_ run: ScheduleRun) async throws {
        try await writer.write { db in try run.save(db) }
    }

    /// The files a "new files" schedule has seen.
    public func scheduleFiles(_ name: String) async throws -> Set<String> {
        try await writer.read { db in Set(try String.fetchAll(db, sql: "SELECT path FROM schedule_file WHERE name = ?", arguments: [name])) }
    }

    public func addScheduleFiles(_ paths: [String], to name: String) async throws {
        try await writer.write { db in
            for path in paths { try db.execute(sql: "INSERT OR IGNORE INTO schedule_file (name, path) VALUES (?, ?)", arguments: [name, path]) }
        }
    }
}

public actor Scheduler {
    /// Runs a schedule's task: its text, the agent (nil: the conductor), and whether changes you can
    /// undo may run without asking. Returns whether it finished and its answer.
    public typealias Run = @Sendable (_ task: String, _ agent: String?, _ mayWrite: Bool) async -> (ok: Bool, text: String)

    let vault: @Sendable () async -> Vault?
    let store: Store
    let writer: VaultWriter
    let run: Run
    let notify: @Sendable (_ title: String, _ detail: String) async -> Void
    let paths: @Sendable () async -> AgentPaths
    let mayWrite: @Sendable () async -> Bool
    let clock: @Sendable () -> Date
    let timeZone: TimeZone
    private var busy = false
    private var scanning = false
    private var rescan = false
    private var queue: [(schedule: Schedule, extra: String)] = []

    /// How late a missed run may be caught up.
    static let catchUp: TimeInterval = 6 * 3_600

    public init(
        vault: @escaping @Sendable () async -> Vault?, store: Store, writer: VaultWriter, run: @escaping Run,
        notify: @escaping @Sendable (String, String) async -> Void, paths: @escaping @Sendable () async -> AgentPaths,
        mayWrite: @escaping @Sendable () async -> Bool, clock: @escaping @Sendable () -> Date = Date.init, timeZone: TimeZone = .current
    ) {
        self.vault = vault
        self.store = store
        self.writer = writer
        self.run = run
        self.notify = notify
        self.paths = paths
        self.mayWrite = mayWrite
        self.clock = clock
        self.timeZone = timeZone
    }

    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    /// Every schedule note, and why the ones that can't be read can't.
    public func schedules() async -> (list: [Schedule], problems: [String]) {
        guard let vault = await vault(), let folder = vault.url(for: "\(vault.mainFolder)/Schedules") else { return ([], []) }
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .filter { $0.pathExtension == "md" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var list: [Schedule] = []
        var problems: [String] = []
        for file in files.prefix(100) {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let name = file.deletingPathExtension().lastPathComponent
            let parsed = Schedule.parse(name: name, path: "\(vault.mainFolder)/Schedules/\(file.lastPathComponent)", text: text)
            if let schedule = parsed.schedule { list.append(schedule) }
            if let problem = parsed.problem { problems.append(problem) }
        }
        return (list, problems)
    }

    public func status() async -> [ScheduleStatus] {
        let runs = (try? await store.scheduleRuns()) ?? [:]
        return await schedules().list.map { schedule in
            let last = runs[schedule.name]
            return ScheduleStatus(
                name: schedule.name, when: schedule.whenText, enabled: schedule.enabled,
                next: schedule.next(after: last?.lastRun ?? clock(), calendar: calendar), lastRun: last?.lastRun, outcome: last?.outcome)
        }
    }

    /// Timed schedules that are due run (or are skipped when missed by too long). A schedule seen
    /// for the first time waits for its next time.
    public func tick() async {
        let now = clock()
        let runs = (try? await store.scheduleRuns()) ?? [:]
        for schedule in await schedules().list where schedule.enabled && schedule.isTimed {
            await consider(schedule, runs: runs, now: now)
        }
    }

    private func consider(_ schedule: Schedule, runs: [String: ScheduleRun], now: Date) async {
        guard let last = runs[schedule.name] else {
            try? await store.saveScheduleRun(ScheduleRun(name: schedule.name, lastRun: now, outcome: "waiting for its first time", preview: ""))
            return
        }
        guard let due = schedule.next(after: last.lastRun, calendar: calendar), due <= now else { return }
        if now.timeIntervalSince(due) > Self.catchUp, schedule.next(after: now.addingTimeInterval(-60), calendar: calendar).map({ $0 > now }) == true {
            try? await store.saveScheduleRun(ScheduleRun(name: schedule.name, lastRun: now, outcome: "skipped: missed while the Mac was away", preview: ""))
            return
        }
        // Marked first, so a slow run isn't started twice.
        try? await store.saveScheduleRun(ScheduleRun(name: schedule.name, lastRun: now, outcome: "running", preview: ""))
        enqueue(schedule, extra: "")
    }

    /// A meeting stopped: "after a meeting" schedules run with its id.
    public func meetingStopped(_ id: String) async {
        for schedule in await schedules().list where schedule.enabled && schedule.trigger == .afterMeeting {
            enqueue(schedule, extra: "The meeting that just ended has the id \(id) (use the meeting tools to read it).")
        }
    }

    /// The folders "new files" schedules watch.
    public func watchedFolders() async -> Set<String> {
        let policy = await paths()
        var folders = Set<String>()
        for schedule in await schedules().list where schedule.enabled {
            if case .newFiles(let folder, _) = schedule.trigger, let url = try? policy.folder(folder) { folders.insert(url.path) }
        }
        return folders
    }

    /// Files appeared somewhere: each "new files" schedule runs once with the ones it hasn't seen.
    /// A schedule seen for the first time only notes what's there. One pass at a time: a call that
    /// comes during one asks for another after it, so no file is seen as new twice (review fix: the
    /// awaits below let a second watcher's call read the same `seen`).
    public func filesChanged() async {
        guard !scanning else { return rescan = true }
        scanning = true
        defer { scanning = false }
        repeat {
            rescan = false
            await scanFolders()
        } while rescan
    }

    private func scanFolders() async {
        let policy = await paths()
        for schedule in await schedules().list where schedule.enabled {
            guard case .newFiles(let folder, let pattern) = schedule.trigger, let url = try? policy.folder(folder) else { continue }
            let entries = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])) ?? []
            let present = entries.filter { entry in
                (try? entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true && pattern.map { Self.matches(entry.lastPathComponent, $0) } != false
            }.map(\.path)
            // Seen files are kept per schedule, folder and pattern (review fix): a schedule edited
            // to watch somewhere else first notes what's there, as a new one does, instead of
            // taking it all as new. A marker row says the key has been looked at.
            let key = Self.filesKey(schedule.name, folder: url.path, pattern: pattern)
            let seen = Set((try? await store.scheduleFiles(key)) ?? [])
            guard seen.contains(Self.watchingMarker) else {
                try? await store.addScheduleFiles([Self.watchingMarker] + present, to: key)
                try? await store.saveScheduleRun(ScheduleRun(name: schedule.name, lastRun: clock(), outcome: "watching", preview: ""))
                continue
            }
            // At most 20 a run; the rest are left unseen for the next look, a minute later at most
            // (review fix: they used to be marked seen and never handed on).
            let fresh = Array(present.filter { !seen.contains($0) }.sorted().prefix(20))
            guard !fresh.isEmpty else { continue }
            try? await store.addScheduleFiles(fresh, to: key)
            let shown = fresh.map { policy.display(URL(filePath: $0)) }
            enqueue(schedule, extra: "New files:\n" + shown.map { "- \($0)" }.joined(separator: "\n"))
        }
    }

    /// Where a "new files" schedule's seen files are kept.
    static func filesKey(_ name: String, folder: String, pattern: String?) -> String {
        "\(name)\u{1F}\(folder)\u{1F}\(pattern ?? "")"
    }

    /// A row that says a key's folder has been looked at (not a path: paths start with "/").
    static let watchingMarker = "\u{0}watching"

    /// `*.pdf`, `Invoice*`: shell-style, case ignored.
    static func matches(_ name: String, _ pattern: String) -> Bool {
        fnmatch(pattern.lowercased(), name.lowercased(), 0) == 0
    }

    /// Runs a schedule now, whatever its time; its answer.
    public func runNow(_ name: String) async throws -> String {
        guard let schedule = await schedules().list.first(where: { $0.name.lowercased() == name.lowercased() }) else {
            throw AgentToolError("there's no schedule called \(name)")
        }
        return await execute(schedule, extra: "").text
    }

    private func enqueue(_ schedule: Schedule, extra: String) {
        queue.append((schedule, extra))
        guard !busy else { return }
        busy = true
        Task { await drain() }
    }

    private func drain() async {
        while !queue.isEmpty {
            let next = queue.removeFirst()
            _ = await execute(next.schedule, extra: next.extra)
        }
        busy = false
    }

    /// One run: the task, the answer where the schedule says, and the outcome kept.
    @discardableResult
    func execute(_ schedule: Schedule, extra: String) async -> (ok: Bool, text: String) {
        let started = clock()
        let parts = Calendar.dateParts(of: started, in: timeZone)
        var task = "This is the scheduled task \"\(schedule.name)\" (\(schedule.whenText)), running unattended at \(parts.day) \(parts.time.prefix(2)):\(parts.time.suffix(2)). Do it and answer with the result to keep.\n\n\(schedule.task)"
        if !extra.isEmpty { task += "\n\n\(extra)" }
        let result = await run(task, schedule.agent, await mayWrite())
        let answer = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch schedule.output {
        case .dailyNote:
            if let vault = await vault(), vault.problems().isEmpty, !answer.isEmpty {
                let daily = DailyNote(vault: vault, writer: writer, timeZone: timeZone)
                let block = "## \(schedule.name) (\(parts.time.prefix(2)):\(parts.time.suffix(2)))\n\n\(answer)\n"
                _ = try? await daily.append(block, to: daily.mindoraNote(on: started).url, date: started)
            }
            await notify(schedule.name, result.ok ? "In today's note" : "Didn't finish")
        case .notify:
            await notify(schedule.name, String(answer.prefix(120)))
        case .none:
            break
        }
        try? await store.saveScheduleRun(ScheduleRun(
            name: schedule.name, lastRun: started, outcome: result.ok ? "done" : "didn't finish", preview: String(answer.prefix(300))))
        return (result.ok, answer)
    }
}
