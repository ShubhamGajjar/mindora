import Foundation

/// A calendar or reminder list on this Mac (N3): what the Notch section's checkboxes show.
public struct CalendarInfo: Sendable, Equatable, Identifiable, Hashable {
    public enum Kind: String, Sendable { case events, reminders }

    public var id: String
    public var title: String
    /// The account it belongs to: "iCloud", "Google", "Subscribed Calendars", "Other".
    public var account: String
    /// "#RRGGBB", when the calendar has a colour.
    public var color: String?
    public var kind: Kind

    public init(id: String, title: String, account: String, color: String? = nil, kind: Kind) {
        self.id = id
        self.title = title
        self.account = account
        self.color = color
        self.kind = kind
    }
}

/// What the notch hub shows of the calendar (N3): nothing from a calendar or reminder list you
/// unticked. Items with no known calendar always show. Only the hub uses this: call detection and
/// meeting names read every calendar.
public enum CalendarFilter {
    public static func visible(_ events: [CalendarEvent], hidden: Set<String>) -> [CalendarEvent] {
        guard !hidden.isEmpty else { return events }
        return events.filter { event in event.calendarID.map { !hidden.contains($0) } ?? true }
    }

    public static func visible(_ reminders: [ReminderItem], hidden: Set<String>) -> [ReminderItem] {
        guard !hidden.isEmpty else { return reminders }
        return reminders.filter { reminder in reminder.listID.map { !hidden.contains($0) } ?? true }
    }

    /// Calendars grouped by account, in a steady order: accounts by name, calendars by title.
    public static func grouped(_ calendars: [CalendarInfo]) -> [(account: String, calendars: [CalendarInfo])] {
        Dictionary(grouping: calendars, by: \.account)
            .map { (account: $0.key, calendars: $0.value.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }) }
            .sorted { $0.account.localizedStandardCompare($1.account) == .orderedAscending }
    }
}
