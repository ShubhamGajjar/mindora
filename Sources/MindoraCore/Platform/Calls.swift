import Foundation

/// The bundle IDs of processes using a microphone right now, Mindora itself left out.
/// On macOS: Core Audio's per-process input state (`MicrophoneUsers` in MindoraPlatform).
public protocol MicrophoneUsersProvider: Sendable {
    /// Whether any input device is running at all. Cheap, so call detection asks it first and
    /// lists the microphone's users only while something records (Q1).
    func anyInputRunning() -> Bool
    func bundleIDsUsingMicrophone() -> Set<String>
}

extension MicrophoneUsersProvider {
    public func anyInputRunning() -> Bool { true }
}

/// Calendar events, for meeting titles and attendees. On macOS: EventKit.
public protocol CalendarProvider: Sendable {
    /// Events overlapping `start…end`; empty without calendar access.
    func events(from start: Date, to end: Date) async -> [CalendarEvent]
    /// Open reminders due in `start…end`, plus overdue ones when `overdue` is true; empty without access.
    func reminders(from start: Date, to end: Date, overdue: Bool) async -> [ReminderItem]
    /// Ticks a reminder off, or back on. False if it couldn't be saved.
    func setReminder(_ id: ReminderItem.ID, completed: Bool) async -> Bool
    /// Whether Mindora may read reminders: nil while macOS hasn't asked yet.
    var remindersAllowed: Bool? { get }
    /// Asks macOS for access to reminders; true if granted.
    func requestReminders() async -> Bool
    /// Every calendar or reminder list on this Mac (N3), for the Notch section's checkboxes.
    func calendars(_ kind: CalendarInfo.Kind) async -> [CalendarInfo]
    /// Events overlapping `start…end`, all-day ones too when asked (N3: the hub's day list shows
    /// birthdays and holidays; call detection doesn't want them).
    func events(from start: Date, to end: Date, includeAllDay: Bool) async -> [CalendarEvent]
}

extension CalendarProvider {
    public func calendars(_ kind: CalendarInfo.Kind) async -> [CalendarInfo] { [] }
    public func events(from start: Date, to end: Date, includeAllDay: Bool) async -> [CalendarEvent] {
        await events(from: start, to: end)
    }
    public func reminders(from start: Date, to end: Date, overdue: Bool) async -> [ReminderItem] { [] }
    public func setReminder(_ id: ReminderItem.ID, completed: Bool) async -> Bool { false }
    public var remindersAllowed: Bool? { false }
    public func requestReminders() async -> Bool { false }
}

/// A reminder from the Reminders app: its title, when it's due (a day, or a time), and its list.
public struct ReminderItem: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var due: Date?
    /// Due on a day with no time set.
    public var isAllDay: Bool
    public var list: String?
    public var isCompleted: Bool
    /// Its list's identifier (N3), for hiding a list in the hub.
    public var listID: String? = nil

    public init(id: String, title: String, due: Date?, isAllDay: Bool = false, list: String? = nil, isCompleted: Bool = false) {
        self.id = id
        self.title = title
        self.due = due
        self.isAllDay = isAllDay
        self.list = list
        self.isCompleted = isCompleted
    }

    /// Due before the start of `day` and still open.
    public func isOverdue(on day: Date, calendar: Calendar = .current) -> Bool {
        guard let due, !isCompleted else { return false }
        return due < calendar.startOfDay(for: day)
    }
}
