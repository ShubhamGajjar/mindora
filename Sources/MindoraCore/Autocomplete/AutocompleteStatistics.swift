import Foundation

/// Autocomplete's statistics (M3.10), from the daily per-app counts (`autocomplete_stats`): what's
/// charted, the totals, and an estimate of the time saved. Counts only, never text.
public enum AutocompleteStatistics {
    public enum Measure: String, CaseIterable, Sendable, Identifiable {
        /// Suggestions taken (Tab or the key above it).
        case completions
        case words
        case characters
        public var id: Self { self }

        public var title: String {
            switch self {
            case .completions: "Completions"
            case .words: "Words"
            case .characters: "Characters"
            }
        }

        func value(_ row: AutocompleteStatsRow) -> Int {
            switch self {
            case .completions: row.accepted
            case .words: row.words
            case .characters: row.characters
            }
        }
    }

    public enum Grouping: String, CaseIterable, Sendable, Identifiable {
        case day, week
        public var id: Self { self }
        public var title: String { self == .day ? "Day" : "Week" }
    }

    /// One bar: a day, or a week starting on the calendar's first weekday.
    public struct Bucket: Sendable, Equatable, Identifiable {
        public var start: Date
        public var value: Int
        public var id: Date { start }
    }

    public struct Summary: Sendable, Equatable {
        public var buckets: [Bucket]
        /// Over the range, in the chosen measure.
        public var total: Int
        /// Days with at least one suggestion shown.
        public var activeDays: Int
        /// `total` over the active days (0 with none).
        public var dailyAverage: Double
        /// Characters taken over the range, at an assumed typing speed: `charactersPerMinute`.
        public var minutesSaved: Double
        /// Suggestions taken out of those shown, over the range (nil when none were shown).
        public var acceptance: Double?
        /// Today's counts.
        public var today: Today
        /// The apps with the most suggestions taken, most first (up to five).
        public var topApps: [(bundleID: String, accepted: Int)]

        public static func == (a: Summary, b: Summary) -> Bool {
            a.buckets == b.buckets && a.total == b.total && a.activeDays == b.activeDays && a.dailyAverage == b.dailyAverage
                && a.minutesSaved == b.minutesSaved && a.acceptance == b.acceptance && a.today == b.today
                && a.topApps.map(\.bundleID) == b.topApps.map(\.bundleID) && a.topApps.map(\.accepted) == b.topApps.map(\.accepted)
        }
    }

    public struct Today: Sendable, Equatable {
        public var completions = 0
        public var words = 0
        public var characters = 0
    }

    /// An everyday typing speed (40 words a minute, five characters a word): what a character
    /// taken from a suggestion would have cost to type.
    public static let charactersPerMinute = 200.0

    /// The summary of `rows` over the `days` up to `now`, grouped by `grouping`, in `measure`.
    /// Every day or week in the range gets a bucket, empty ones too, so the chart's axis is even.
    public static func summarize(
        _ rows: [AutocompleteStatsRow], days: Int, grouping: Grouping, measure: Measure, now: Date = Date(), calendar: Calendar = .current
    ) -> Summary {
        let today = calendar.startOfDay(for: now)
        let first = calendar.date(byAdding: .day, value: -(max(days, 1) - 1), to: today) ?? today
        let firstKey = AutocompleteStatsDelta.day(of: first, calendar: calendar)
        let inRange = rows.filter { $0.day >= firstKey && $0.day <= AutocompleteStatsDelta.day(of: today, calendar: calendar) }

        // Per day, then into buckets.
        var perDay: [String: Int] = [:]
        var shownDays = Set<String>()
        for row in inRange {
            perDay[row.day, default: 0] += measure.value(row)
            if row.shown > 0 || row.accepted > 0 { shownDays.insert(row.day) }
        }
        var buckets: [Bucket] = []
        // Each day from the range's first, at its start (review fix: stepping a day at a time from
        // the last one drifted to 01:00 after a midnight clock change, and lost today).
        for offset in 0..<max(days, 1) {
            guard let moved = calendar.date(byAdding: .day, value: offset, to: first) else { break }
            let day = calendar.startOfDay(for: moved)
            let start = grouping == .day ? day : (calendar.dateInterval(of: .weekOfYear, for: day)?.start ?? day)
            let value = perDay[AutocompleteStatsDelta.day(of: day, calendar: calendar)] ?? 0
            if let last = buckets.last, last.start == start {
                buckets[buckets.count - 1].value += value
            } else {
                buckets.append(Bucket(start: start, value: value))
            }
        }

        let total = inRange.reduce(0) { $0 + measure.value($1) }
        // Taken over shown, both once per suggestion; days from before `taken` was counted (accepts
        // but no takes) are left out of both, so the share isn't understated.
        let counted = inRange.filter { !($0.accepted > 0 && $0.taken == 0) }
        let shown = counted.reduce(0) { $0 + $1.shown }
        let taken = counted.reduce(0) { $0 + $1.taken }
        let characters = inRange.reduce(0) { $0 + $1.characters }
        let todayKey = AutocompleteStatsDelta.day(of: today, calendar: calendar)
        var todays = Today()
        for row in inRange where row.day == todayKey {
            todays.completions += row.accepted
            todays.words += row.words
            todays.characters += row.characters
        }
        var byApp: [String: Int] = [:]
        for row in inRange where row.accepted > 0 { byApp[row.bundleID, default: 0] += row.accepted }
        let top = byApp.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(5).map { (bundleID: $0.key, accepted: $0.value) }

        return Summary(
            buckets: buckets, total: total, activeDays: shownDays.count,
            dailyAverage: shownDays.isEmpty ? 0 : Double(total) / Double(shownDays.count),
            minutesSaved: Double(characters) / charactersPerMinute,
            acceptance: shown > 0 ? min(1, Double(taken) / Double(shown)) : nil, today: todays, topApps: top)
    }

    /// "12 min", "1 h 5 min", "under a minute".
    public static func duration(minutes: Double) -> String {
        guard minutes >= 1 else { return "under a minute" }
        let whole = Int(minutes.rounded())
        return whole < 60 ? "\(whole) min" : "\(whole / 60) h" + (whole % 60 > 0 ? " \(whole % 60) min" : "")
    }
}
