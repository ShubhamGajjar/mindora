import Foundation

// M4.7: schedules and automations. Each is a note in the vault's `Mindora/Schedules/` (PLAN.md §10:
// "8:30 daily brief into today's note", "file new invoices from Downloads", "Friday meeting
// digest"): when it runs in the front matter, the task in the body.
//
//   ---
//   type: schedule
//   when: weekdays at 08:30        (or: every friday at 16:00 · every 30 minutes · 30 8 * * 1-5 ·
//                                   after a meeting · new files, with watch: ~/Downloads)
//   agent: researcher               (optional)
//   output: daily note              (daily note · notify · none)
//   enabled: true
//   ---
//   Brief me on today: my meetings, open reminders, and what's new in my notes.

public struct Schedule: Sendable, Equatable {
    public enum Trigger: Sendable, Equatable {
        /// Every so many minutes (at least 15).
        case every(minutes: Int)
        /// At a time on some weekdays (1 = Sunday … 7 = Saturday, as `Calendar` counts).
        case at(hour: Int, minute: Int, weekdays: Set<Int>)
        /// A cron line: minutes, hours, days of the month, months, weekdays (0 or 7 = Sunday).
        case cron(minutes: Set<Int>, hours: Set<Int>, days: Set<Int>?, months: Set<Int>, weekdays: Set<Int>?)
        /// A minute after a meeting stops.
        case afterMeeting
        /// When files appear in a folder (matching `pattern`).
        case newFiles(folder: String, pattern: String?)
    }

    public enum Output: String, Sendable, Equatable {
        /// A section in Mindora's daily note.
        case dailyNote = "daily note"
        /// A notice in the notch.
        case notify
        case none
    }

    /// The note's name.
    public var name: String
    public var trigger: Trigger
    public var task: String
    public var agent: String?
    public var output: Output
    public var enabled: Bool
    /// Vault-relative.
    public var path: String

    /// A schedule from its note; nil when it isn't one, or its `when` can't be read (`problem` says why).
    public static func parse(name: String, path: String, text: String) -> (schedule: Schedule?, problem: String?) {
        guard let front = FrontMatter.read(text), front.text("type") == "schedule" else { return (nil, nil) }
        let task = AgentMemory.body(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else { return (nil, "\(name) has no task under its front matter") }
        let trigger: Trigger
        if let folder = front.text("watch"), !folder.isEmpty {
            trigger = .newFiles(folder: folder, pattern: front.text("pattern").flatMap { $0.isEmpty ? nil : $0 })
        } else if let when = front.text("when"), let parsed = Self.trigger(when) {
            trigger = parsed
        } else {
            return (nil, "\(name)'s when (\(front.text("when") ?? "missing")) isn't one Mindora reads, such as \"weekdays at 08:30\"")
        }
        let output = front.text("output").flatMap { Output(rawValue: $0.lowercased()) } ?? .dailyNote
        let enabled = front.text("enabled").map { $0.lowercased() != "false" } ?? true
        return (Schedule(name: name, trigger: trigger, task: task, agent: front.text("agent").flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }, output: output, enabled: enabled, path: path), nil)
    }

    static let dayNames: [String: Int] = [
        "sunday": 1, "sun": 1, "monday": 2, "mon": 2, "tuesday": 3, "tue": 3, "tues": 3, "wednesday": 4, "wed": 4, "thursday": 5, "thu": 5, "thurs": 5,
        "friday": 6, "fri": 6, "saturday": 7, "sat": 7,
    ]

    /// `when` as a trigger: "every day at 08:30", "daily at 8:30", "weekdays at 9", "weekends at
    /// 10:00", "every monday and thursday at 7:30", "every hour", "every 30 minutes", "after a
    /// meeting", or a five-field cron line.
    public static func trigger(_ when: String) -> Trigger? {
        let text = when.lowercased().trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("after") && text.contains("meeting") { return .afterMeeting }
        let fields = text.split(separator: " ").map(String.init)
        if fields.count == 5, fields.allSatisfy({ $0.allSatisfy { "0123456789*,-/".contains($0) } }) { return cron(fields) }
        if text == "hourly" || text == "every hour" { return .every(minutes: 60) }
        if let match = text.firstMatch(of: /^every (\d+) (minute|minutes|min|hour|hours)$/) {
            // At most a few weeks: a huge count would overflow below (review fix).
            guard let count = Int(match.1), (1...50_000).contains(count) else { return nil }
            let minutes = match.2.hasPrefix("hour") ? count * 60 : count
            return .every(minutes: max(minutes, 15))
        }
        guard let at = text.firstMatch(of: /^(.*?)\s*at (\d{1,2})(?::(\d{2}))?\s*(am|pm)?$/) else { return nil }
        let minute = at.3.map { Int($0) ?? -1 } ?? 0
        guard var hour = Int(at.2), (0...59).contains(minute) else { return nil }
        if let half = at.4 {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (half == "pm" ? 12 : 0)
        }
        guard (0...23).contains(hour) else { return nil }
        let days = String(at.1).replacingOccurrences(of: "every", with: "").trimmingCharacters(in: .whitespaces)
        let weekdays: Set<Int>
        switch days {
        case "", "day", "daily", "each day": weekdays = Set(1...7)
        case "weekday", "weekdays": weekdays = [2, 3, 4, 5, 6]
        case "weekend", "weekends": weekdays = [1, 7]
        default:
            let names = days.replacingOccurrences(of: ",", with: " ").replacingOccurrences(of: " and ", with: " ").split(separator: " ")
            let picked = names.map { name -> Int? in
                let word = String(name)
                return dayNames[word] ?? dayNames[word.hasSuffix("s") ? String(word.dropLast()) : word]
            }
            guard !picked.isEmpty, picked.allSatisfy({ $0 != nil }) else { return nil }
            weekdays = Set(picked.compactMap { $0 })
        }
        return .at(hour: hour, minute: minute, weekdays: weekdays)
    }

    static func cron(_ fields: [String]) -> Trigger? {
        func values(_ field: String, _ range: ClosedRange<Int>) -> Set<Int>? {
            var result = Set<Int>()
            for part in field.split(separator: ",") {
                let pieces = part.split(separator: "/")
                let step = pieces.count == 2 ? Int(pieces[1]) ?? 0 : 1
                guard step > 0 else { return nil }
                var bounds = range
                if pieces[0] != "*" {
                    let ends = pieces[0].split(separator: "-").compactMap { Int($0) }
                    guard (1...2).contains(ends.count), let low = ends.first, let high = ends.last, low <= high, range.contains(low), range.contains(high) else {
                        return nil
                    }
                    bounds = low...(pieces.count == 2 && ends.count == 1 ? range.upperBound : high)
                }
                result.formUnion(stride(from: bounds.lowerBound, through: bounds.upperBound, by: step))
            }
            return result.isEmpty ? nil : result
        }
        guard let minutes = values(fields[0], 0...59), let hours = values(fields[1], 0...23), let months = values(fields[3], 1...12) else { return nil }
        let days = fields[2] == "*" ? nil : values(fields[2], 1...31)
        let weekdays = fields[4] == "*" ? nil : values(fields[4], 0...7).map { Set($0.map { $0 % 7 + 1 }) }
        if fields[2] != "*", days == nil { return nil }
        if fields[4] != "*", weekdays == nil { return nil }
        return .cron(minutes: minutes, hours: hours, days: days, months: months, weekdays: weekdays)
    }

    /// The first time after `date` the trigger fires; nil for event triggers (meetings, files).
    public func next(after date: Date, calendar: Calendar = .current) -> Date? {
        switch trigger {
        case .every(let minutes):
            return date.addingTimeInterval(Double(minutes) * 60)
        case .at(let hour, let minute, let weekdays):
            for offset in 0...8 {
                guard let day = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: date)),
                    weekdays.contains(calendar.component(.weekday, from: day)),
                    let time = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day), time > date
                else { continue }
                return time
            }
            return nil
        case .cron(let minutes, let hours, let days, let months, let weekdays):
            for offset in 0...400 {
                guard let day = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: date)) else { continue }
                let parts = calendar.dateComponents([.day, .month, .weekday], from: day)
                guard months.contains(parts.month ?? 0) else { continue }
                // Cron's rule: with both a day of the month and a weekday, either may match.
                let dayMatch = days.map { $0.contains(parts.day ?? 0) }
                let weekdayMatch = weekdays.map { $0.contains(parts.weekday ?? 0) }
                let matches = switch (dayMatch, weekdayMatch) {
                case (nil, nil): true
                case (let d?, nil): d
                case (nil, let w?): w
                case (let d?, let w?): d || w
                }
                guard matches else { continue }
                for hour in hours.sorted() {
                    for minute in minutes.sorted() {
                        if let time = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day), time > date { return time }
                    }
                }
            }
            return nil
        case .afterMeeting, .newFiles:
            return nil
        }
    }

    /// Runs at times (not on events).
    public var isTimed: Bool {
        switch trigger {
        case .every, .at, .cron: true
        case .afterMeeting, .newFiles: false
        }
    }

    /// "weekdays at 08:30", for lists.
    public var whenText: String {
        switch trigger {
        case .every(let minutes): minutes % 60 == 0 ? "every \(minutes / 60 == 1 ? "hour" : "\(minutes / 60) hours")" : "every \(minutes) minutes"
        case .at(let hour, let minute, let weekdays):
            (weekdays.count == 7 ? "every day" : weekdays == [2, 3, 4, 5, 6] ? "weekdays" : weekdays == [1, 7] ? "weekends"
                : weekdays.sorted().compactMap { day in Self.dayNames.first { $0.value == day && $0.key.count > 3 }?.key }.joined(separator: ", "))
                + String(format: " at %02d:%02d", hour, minute)
        case .cron: "on a cron schedule"
        case .afterMeeting: "after a meeting"
        case .newFiles(let folder, let pattern): "new files in \(folder)" + (pattern.map { " (\($0))" } ?? "")
        }
    }
}
