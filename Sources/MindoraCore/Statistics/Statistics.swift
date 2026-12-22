import Foundation

extension Calendar {
    /// The calendar stored days are counted in: Gregorian, in your time zone, whatever calendar
    /// the Mac shows (B4 review: a Japanese calendar's years restart with each era, so day keys
    /// made from its components sorted and parsed wrongly).
    public static var statsDays: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }
}

/// Today › Statistics' one range (B4): it drives every number on the tab.
public enum StatsRange: String, CaseIterable, Sendable, Identifiable {
    case today, week, fortnight, month, all

    public var id: Self { self }

    public var title: String {
        switch self {
        case .today: "Today"
        case .week: "7 days"
        case .fortnight: "14 days"
        case .month: "30 days"
        case .all: "All"
        }
    }

    /// How many days back, today included; nil for all of them.
    public var days: Int? {
        switch self {
        case .today: 1
        case .week: 7
        case .fortnight: 14
        case .month: 30
        case .all: nil
        }
    }

    /// The first moment counted; nil for all time.
    public func start(now: Date, calendar: Calendar = .statsDays) -> Date? {
        guard let days else { return nil }
        return calendar.date(byAdding: .day, value: -(days - 1), to: calendar.startOfDay(for: now))
    }
}

/// The features Statistics counts, each with its own Reset (B4).
public enum StatsFeature: String, CaseIterable, Sendable, Identifiable, Codable {
    case autocomplete, dictation, meetings, assistant, models

    public var id: Self { self }

    public var title: String {
        switch self {
        case .autocomplete: "Autocomplete"
        case .dictation: "Dictation"
        case .meetings: "Meetings"
        case .assistant: "Assistant"
        case .models: "Models"
        }
    }

    /// The counters' prefix in `stat_counter`.
    public var counterPrefix: String {
        switch self {
        case .autocomplete: "autocomplete"
        case .dictation: "dictation."
        case .meetings: "meetings."
        case .assistant: "assistant."
        case .models: "models."
        }
    }
}

/// Everything Today › Statistics shows for one range, worked out from counts and records only
/// (B4, BTodayStats, BStatsDetail): never a word of text.
public struct StatisticsReport: Sendable, Equatable {
    /// One day's minutes saved, for the stacked chart.
    public struct Day: Sendable, Equatable, Identifiable {
        public var date: Date
        public var autocompleteMinutes: Double
        public var dictationMinutes: Double
        public var id: Date { date }
        public var totalMinutes: Double { autocompleteMinutes + dictationMinutes }
    }

    public struct Count: Sendable, Equatable, Identifiable {
        public var name: String
        public var count: Int
        public var id: String { name }
    }

    /// A job's median speed on this Mac.
    public struct Speed: Sendable, Equatable, Identifiable {
        public var job: String
        public var model: String
        public var medianMs: Int
        public var local: Bool
        public var id: String { job + model }
    }

    /// Words a minute you'd type by hand: the estimate's yardstick.
    public static let typingWordsPerMinute = 40.0

    public var range: StatsRange
    public var days: [Day] = []

    // Autocomplete
    public var taken = 0
    public var shown = 0
    public var characters = 0
    /// Suggestions taken per app (bundle ID), most first.
    public var takenByApp: [Count] = []

    // Dictation
    public var words = 0
    public var sessions = 0
    public var speechSeconds = 0.0
    public var wordsByLanguage: [Count] = []

    // Meetings
    public var meetings = 0
    public var recorded: TimeInterval = 0
    public var questions = 0

    // Assistant
    public var runs = 0
    public var actions = 0
    public var undone = 0
    public var approvals = 0
    public var alwaysAllow = 0

    // Models
    public var localCalls = 0
    public var cloudCalls = 0
    public var speeds: [Speed] = []

    public init(range: StatsRange) {
        self.range = range
    }

    /// The time saved, as an estimate: suggestions' characters and dictated words at 40 words a
    /// minute, less the time spent speaking.
    public var minutesSaved: Double { days.reduce(0) { $0 + $1.totalMinutes } }

    /// Taken out of shown, 0…1; nil before anything was shown.
    public var acceptRate: Double? { shown > 0 ? Double(taken) / Double(shown) : nil }

    public var wordsPerMinute: Int? { speechSeconds >= 1 ? Int((Double(words) / (speechSeconds / 60)).rounded()) : nil }

    /// Local calls out of all, 0…1; nil before any call.
    public var localShare: Double? {
        let all = localCalls + cloudCalls
        return all > 0 ? Double(localCalls) / Double(all) : nil
    }

    static let cloudProviders: Set<String> = ["anthropic", "openAI", "gemini", "openRouter", "groq", "mistral"]

    /// The report for `range` from what the store holds. `resets` is when each feature's counts
    /// were last reset; nothing before it counts.
    public static func build(
        range: StatsRange, now: Date, calendar: Calendar = .statsDays, autocomplete: [AutocompleteStatsRow], counters: [StatCounter],
        meetings: [MeetingTally], actions: [ActionTally], calls: [ModelCallTally], resets: [StatsFeature: Date] = [:],
        cloudCustomServers: Set<String> = []
    ) -> StatisticsReport {
        var report = StatisticsReport(range: range)
        let start = range.start(now: now, calendar: calendar)
        func dayString(_ date: Date) -> String { AutocompleteStatsDelta.day(of: date, calendar: calendar) }
        func counts(_ feature: StatsFeature, day: String) -> Bool {
            if let start, day < dayString(start) { return false }
            if let reset = resets[feature], day < dayString(reset) { return false }
            return day <= dayString(now)
        }
        func counts(_ feature: StatsFeature, date: Date) -> Bool {
            if let start, date < start { return false }
            if let reset = resets[feature], date < reset { return false }
            return date <= now
        }

        // The days on the chart: the range's, or for All, from the first day anything was counted.
        var autocompleteMinutes: [String: Double] = [:]
        var dictationWords: [String: Int] = [:]
        var dictationSpeech: [String: Int] = [:]

        var byApp: [String: Int] = [:]
        for row in autocomplete where counts(.autocomplete, day: row.day) {
            let taken = row.taken > 0 ? row.taken : row.accepted
            report.taken += taken
            report.shown += row.shown
            report.characters += row.characters
            byApp[row.bundleID, default: 0] += taken
            autocompleteMinutes[row.day, default: 0] += Double(row.characters) / 5 / typingWordsPerMinute
        }
        report.takenByApp = byApp.filter { $0.value > 0 }.map { Count(name: $0.key, count: $0.value) }.sorted { ($0.count, $1.name) > ($1.count, $0.name) }

        var byLanguage: [String: Int] = [:]
        var questions = 0, runs = 0, approvals = 0, always = 0
        for counter in counters {
            switch counter.name {
            case StatName.dictationWords where counts(.dictation, day: counter.day):
                report.words += counter.count
                dictationWords[counter.day, default: 0] += counter.count
            case StatName.dictationSessions where counts(.dictation, day: counter.day):
                report.sessions += counter.count
            case StatName.dictationSpeechMs where counts(.dictation, day: counter.day):
                report.speechSeconds += Double(counter.count) / 1_000
                dictationSpeech[counter.day, default: 0] += counter.count
            case let name where name.hasPrefix(StatName.dictationWords + ".") && counts(.dictation, day: counter.day):
                byLanguage[String(name.dropFirst(StatName.dictationWords.count + 1)), default: 0] += counter.count
            case StatName.meetingQuestions where counts(.meetings, day: counter.day):
                questions += counter.count
            case StatName.assistantRuns where counts(.assistant, day: counter.day):
                runs += counter.count
            case StatName.assistantApprovals where counts(.assistant, day: counter.day):
                approvals += counter.count
            case StatName.assistantAlwaysAllow where counts(.assistant, day: counter.day):
                always += counter.count
            default: break
            }
        }
        report.wordsByLanguage = byLanguage.map { Count(name: $0.key, count: $0.value) }.sorted { ($0.count, $1.name) > ($1.count, $0.name) }
        report.questions = questions
        report.runs = runs
        report.approvals = approvals
        report.alwaysAllow = always

        for meeting in meetings where counts(.meetings, date: meeting.start) {
            report.meetings += 1
            report.recorded += meeting.duration
        }
        for action in actions where counts(.assistant, date: action.at) {
            if action.outcome == "ran" || action.outcome == "undone" { report.actions += 1 }
            if action.outcome == "undone" { report.undone += 1 }
        }
        var durations: [String: (model: String, local: Bool, values: [Int])] = [:]
        for call in calls where counts(.models, date: call.at) {
            let local = !cloudProviders.contains(call.provider) && !cloudCustomServers.contains(call.provider)
            if local { report.localCalls += 1 } else { report.cloudCalls += 1 }
            guard call.ok, call.purpose != ChatPurpose.test.rawValue else { continue }
            let key = call.purpose + "|" + call.model
            durations[key, default: (call.model, local, [])].values.append(call.durationMs)
        }
        report.speeds = durations.map { key, value in
            let sorted = value.values.sorted()
            let purpose = String(key.split(separator: "|").first ?? "")
            return Speed(job: jobName(purpose), model: value.model, medianMs: sorted[sorted.count / 2], local: value.local)
        }
        .sorted { ($0.medianMs, $0.job) < ($1.medianMs, $1.job) }

        // The chart's days.
        let firstDay: Date
        if let start {
            firstDay = start
        } else {
            let earliest = (autocomplete.map(\.day) + counters.map(\.day)).min()
            firstDay = earliest.flatMap { Self.date(of: $0, calendar: calendar) } ?? calendar.startOfDay(for: now)
        }
        var day = calendar.startOfDay(for: firstDay)
        let last = calendar.startOfDay(for: now)
        var guardCount = 0
        while day <= last, guardCount < 3_660 {
            let key = dayString(day)
            let spoken = Double(dictationSpeech[key] ?? 0) / 60_000
            let typing = Double(dictationWords[key] ?? 0) / typingWordsPerMinute
            report.days.append(Day(date: day, autocompleteMinutes: autocompleteMinutes[key] ?? 0, dictationMinutes: max(0, typing - spoken)))
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
            guardCount += 1
        }
        return report
    }

    /// "2026-12-20" as a date at the start of that local day.
    static func date(of day: String, calendar: Calendar) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// The job a model call did, as Models names it.
    static func jobName(_ purpose: String) -> String {
        switch purpose {
        case ChatPurpose.summary.rawValue: "Summary section"
        case ChatPurpose.dictation.rawValue: "Dictation cleanup"
        case ChatPurpose.transcript.rawValue: "Transcript cleanup"
        case ChatPurpose.chat.rawValue: "Assistant"
        default: purpose.capitalized
        }
    }

    /// One row a day: the date and every count, for Export CSV… (no text, ever).
    public func csv(calendar: Calendar = .statsDays) -> String {
        var lines = ["date,autocomplete_minutes_saved,dictation_minutes_saved"]
        for day in days {
            let date = AutocompleteStatsDelta.day(of: day.date, calendar: calendar)
            lines.append("\(date),\(Self.format(day.autocompleteMinutes)),\(Self.format(day.dictationMinutes))")
        }
        lines.append("")
        lines.append("total,value")
        let totals: [(String, String)] = [
            ("autocomplete_taken", "\(taken)"), ("autocomplete_shown", "\(shown)"), ("autocomplete_characters", "\(characters)"),
            ("dictation_words", "\(words)"), ("dictation_sessions", "\(sessions)"), ("dictation_speech_seconds", Self.format(speechSeconds)),
            ("meetings", "\(meetings)"), ("meeting_minutes", Self.format(recorded / 60)), ("meeting_questions", "\(questions)"),
            ("assistant_runs", "\(runs)"), ("assistant_actions", "\(actions)"), ("assistant_undone", "\(undone)"),
            ("assistant_approvals", "\(approvals)"), ("assistant_always_allow", "\(alwaysAllow)"),
            ("model_calls_local", "\(localCalls)"), ("model_calls_cloud", "\(cloudCalls)"), ("minutes_saved_estimate", Self.format(minutesSaved)),
        ]
        lines += totals.map { "\($0.0),\($0.1)" }
        return lines.joined(separator: "\n") + "\n"
    }

    static func format(_ value: Double) -> String {
        String(format: "%.1f", value)
    }
}
