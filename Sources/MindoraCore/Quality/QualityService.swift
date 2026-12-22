import Foundation
import Logging

/// MQ1's background parts, put together: personal replay in the job queue (plugged in and idle
/// only), counting summaries you edit, and the edited-summary scan. Counts only, never text.
public actor QualityService {
    public static let replayJob = "qualityReplay"
    /// A day between replays, and a quarter of an hour between looks while it can't run.
    static let replayEvery: TimeInterval = 24 * 3_600
    static let replayRetry: TimeInterval = 900

    public struct Parts: Sendable {
        public var conditions: @Sendable () async -> ReplayConditions
        /// Whether a meeting records and whether you dictate now.
        public var busy: @Sendable () async -> (recording: Bool, dictating: Bool)
        /// Your typing, opened in memory for a run (nil: no typing history).
        public var typing: (@Sendable () async -> [(bundleID: String, text: String)])?
        /// Autocomplete's suggestion for a text, as it's set up now (nil: none).
        public var suggest: (@Sendable (String) async -> String?)?
        /// The autocomplete model's name, for its counts.
        public var model: @Sendable () async -> String?

        public init(
            conditions: @escaping @Sendable () async -> ReplayConditions, busy: @escaping @Sendable () async -> (recording: Bool, dictating: Bool),
            typing: (@Sendable () async -> [(bundleID: String, text: String)])?, suggest: (@Sendable (String) async -> String?)?,
            model: @escaping @Sendable () async -> String? = { nil }
        ) {
            self.conditions = conditions
            self.busy = busy
            self.typing = typing
            self.suggest = suggest
            self.model = model
        }
    }

    private let store: Store
    private let config: ConfigStore
    private let jobs: JobQueue
    private let events: EventBus
    private let meetings: MeetingService?
    private let stats: StatBatcher
    private let parts: Parts
    private var tasks: [Task<Void, Never>] = []
    private let log = Logger(label: "quality")

    public init(store: Store, config: ConfigStore, jobs: JobQueue, events: EventBus, meetings: MeetingService?, stats: StatBatcher, parts: Parts) {
        self.store = store
        self.config = config
        self.jobs = jobs
        self.events = events
        self.meetings = meetings
        self.stats = stats
        self.parts = parts
    }

    /// Registers the replay job (call before the queue starts), queues the first replay if none
    /// waits, and follows summary edits.
    public func registerJobs() async {
        await jobs.register(Self.replayJob) { [weak self] _ in try await self?.runReplay() }
    }

    public func start() async {
        if (try? await store.jobs(kind: Self.replayJob, state: .queued))?.isEmpty ?? false,
            (try? await store.jobs(kind: Self.replayJob, state: .running))?.isEmpty ?? false
        {
            _ = try? await jobs.enqueue(Self.replayJob, payload: "", after: Self.replayRetry)
        }
        guard let meetings else { return }
        let events = events
        tasks.append(Task.detached(priority: .utility) {
            for await event in await events.subscribe() {
                guard case .noteKeptEdits(let id, let regions) = event, regions.contains("summary") else { continue }
                await meetings.summaryWasEdited(id)
            }
        })
        // Summaries edited while no note was being written: a look soon after launch, then every few hours.
        tasks.append(Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(120))
            while !Task.isCancelled {
                await meetings.scanEditedSummaries()
                try? await Task.sleep(for: .seconds(6 * 3_600))
            }
        })
    }

    public func stop() {
        for task in tasks { task.cancel() }
        tasks = []
    }

    // MARK: Replay

    /// One replay: waits (deferred, no attempt used) until it may run; then your typing through
    /// autocomplete, counted; then the next one a day later.
    func runReplay() async throws {
        let settings = await config.config.quality
        guard settings.replay, settings.measure, let typing = parts.typing, let suggest = parts.suggest else { return await scheduleNext() }
        let busy = await parts.busy()
        if let reason = ReplayGate.blocked(await parts.conditions(), recording: busy.recording, dictating: busy.dictating) {
            // Back in the queue without using an attempt.
            throw JobDeferral(after: Self.replayRetry, reason: reason)
        }
        let cases = AutocompleteReplay.cases(from: await typing())
        guard !cases.isEmpty else { return await scheduleNext() }
        var outcome = AutocompleteReplay.Outcome()
        for item in cases {
            // Stops the moment you come back, or power goes.
            let now = await parts.busy()
            if ReplayGate.blocked(await parts.conditions(), recording: now.recording, dictating: now.dictating) != nil { break }
            let one = await AutocompleteReplay.run([item], suggest: suggest)
            outcome.cases += one.cases
            outcome.firstWord += one.firstWord
            outcome.empty += one.empty
        }
        await scheduleNext()
        guard outcome.cases > 0 else { return }
        var counts = [StatName.replayCases: outcome.cases, StatName.replayFirstWord: outcome.firstWord, StatName.replayEmpty: outcome.empty]
        if let model = await parts.model() {
            counts[StatName.autocomplete(StatName.replayCases, model: model)] = outcome.cases
            counts[StatName.autocomplete(StatName.replayFirstWord, model: model)] = outcome.firstWord
        }
        try? await store.countStats(counts)
        log.notice("Replayed \(outcome.cases) typing cases", metadata: ["firstWord": "\(outcome.firstWord)"])
    }

    /// The next replay, a day on.
    private func scheduleNext() async {
        _ = try? await jobs.enqueue(Self.replayJob, payload: "", after: Self.replayEvery)
    }
}

// MARK: - The report

/// MQ1's numbers for a range, from the counters (Today › Statistics can show them as a Quality
/// card): never text.
public struct QualityReport: Sendable, Equatable {
    public struct Split: Sendable, Equatable {
        public var total = 0
        public var part = 0
        /// `part` out of `total`, or nil with nothing counted.
        public var rate: Double? { Eval.rate(part, of: total) }
    }

    // Dictation
    public var dictationsChecked = 0
    public var dictationsUnread = 0
    /// Words changed out of words typed, overall and by kind of app and language.
    public var postEdit = Split()
    public var postEditByCategory: [AppCategory: Split] = [:]
    public var postEditByLanguage: [String: Split] = [:]
    /// Romanizer fallbacks out of romanized dictations.
    public var romanizer = Split()
    public var respelled = 0

    // Autocomplete
    /// Taken out of shown; kept out of checked.
    public var acceptance = Split()
    public var keeping = Split()
    public var acceptanceByPosition: [SuggestionPosition: Split] = [:]
    public var acceptanceByCategory: [AppCategory: Split] = [:]
    /// Replay's first word right out of cases.
    public var replay = Split()

    // Meetings
    public var summaries = 0
    public var edited = 0
    public var rewrites = 0
    public var renames = 0
    public var ticked = 0
    /// Flagged out of checked points (MQ4).
    public var flags = Split()
    public var restored = 0
    public var corrected = 0
    public var dueDropped = 0
    /// Summaries edited, by how the template was picked (MQ3).
    public var editedByReason: [TemplateReason: Split] = [:]

    public init() {}

    /// The report from counters on `from` and after (nil: all).
    public static func build(_ counters: [StatCounter], from day: String? = nil) -> QualityReport {
        var report = QualityReport()
        var counts: [String: Int] = [:]
        for counter in counters where day.map({ counter.day >= $0 }) ?? true { counts[counter.name, default: 0] += counter.count }
        func value(_ name: String) -> Int { counts[name] ?? 0 }
        func split(_ total: String, _ part: String) -> Split { Split(total: value(total), part: value(part)) }

        report.dictationsChecked = value(StatName.dictationEditChecked)
        report.dictationsUnread = value(StatName.dictationEditUnread)
        report.postEdit = split(StatName.dictationEditWords, StatName.dictationEditChanged)
        for category in AppCategory.allCases {
            let found = split(StatName.dictationEdit(StatName.dictationEditWords, category: category), StatName.dictationEdit(StatName.dictationEditChanged, category: category))
            if found.total > 0 { report.postEditByCategory[category] = found }
        }
        let languagePrefix = StatName.dictationEditWords + ".lang."
        for name in counts.keys where name.hasPrefix(languagePrefix) {
            let language = String(name.dropFirst(languagePrefix.count))
            report.postEditByLanguage[language] = Split(total: value(name), part: value(StatName.dictationEditChanged + ".lang." + language))
        }
        report.romanizer = split(StatName.dictationRomanized, StatName.dictationRomanizeFallback)
        report.respelled = value(StatName.dictationRespelled)

        report.acceptance = split(StatName.autocompleteShown, StatName.autocompleteTaken)
        report.keeping = split(StatName.autocompleteChecked, StatName.autocompleteKept)
        for position in SuggestionPosition.allCases {
            let found = split(StatName.autocomplete(StatName.autocompleteShown, position: position), StatName.autocomplete(StatName.autocompleteTaken, position: position))
            if found.total > 0 { report.acceptanceByPosition[position] = found }
        }
        for category in AppCategory.allCases {
            let found = split(StatName.autocomplete(StatName.autocompleteShown, category: category), StatName.autocomplete(StatName.autocompleteTaken, category: category))
            if found.total > 0 { report.acceptanceByCategory[category] = found }
        }
        report.replay = split(StatName.replayCases, StatName.replayFirstWord)

        report.summaries = value(StatName.meetingSummaries)
        report.edited = value(StatName.meetingEdited)
        report.rewrites = value(StatName.meetingRewrites)
        report.renames = value(StatName.meetingRenames)
        report.ticked = value(StatName.meetingTicked)
        report.flags = split(StatName.meetingChecked, StatName.meetingFlagged)
        report.restored = value(StatName.meetingRestored)
        report.corrected = value(StatName.meetingCorrected)
        report.dueDropped = value(StatName.meetingDueDropped)
        for reason in TemplateReason.allCases {
            let found = split(StatName.meeting(StatName.meetingSummaries, reason: reason), StatName.meeting(StatName.meetingEdited, reason: reason))
            if found.total > 0 { report.editedByReason[reason] = found }
        }
        return report
    }
}
