@preconcurrency import Contacts
import EventKit
import Foundation
import MindoraCore

/// Reminders and Calendar through EventKit (the store Mindora already shares), and Contacts
/// (M4.2b). Each asks macOS for access the first time it's needed.
public struct MacPersonalData: AgentPersonalData {
    public init() {}

    struct Failure: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    // MARK: Access

    @concurrent static func remindersAccess() async throws {
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess: return
        case .notDetermined:
            if (try? await EKEventStore().requestFullAccessToReminders()) == true { return }
        default: break
        }
        throw Failure("Mindora isn't allowed to use Reminders: turn it on in System Settings → Privacy & Security → Reminders")
    }

    @concurrent static func calendarAccess() async throws {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: return
        case .notDetermined:
            if (try? await EKEventStore().requestFullAccessToEvents()) == true { return }
        default: break
        }
        throw Failure("Mindora isn't allowed to use your calendars: turn it on in System Settings → Privacy & Security → Calendars")
    }

    @concurrent static func contactsAccess() async throws {
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized, .limited: return
        case .notDetermined:
            if (try? await CNContactStore().requestAccess(for: .contacts)) == true { return }
        default: break
        }
        throw Failure("Mindora isn't allowed to use Contacts: turn it on in System Settings → Privacy & Security → Contacts")
    }

    // MARK: Reminders

    @concurrent public func reminders(list: String?) async throws -> [ReminderItem] {
        try await Self.remindersAccess()
        // A list that isn't there is an error, never every list or none (review fix).
        let lists: [EKCalendar]? = try SharedEventStore.with { store in
            guard let list, !list.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            let all = store.calendars(for: .reminder)
            let match = all.filter { $0.title.localizedCaseInsensitiveCompare(list) == .orderedSame }
            guard !match.isEmpty else { throw Failure("there's no list called \(list); there are: \(all.map(\.title).joined(separator: ", "))") }
            return match
        }
        return await withCheckedContinuation { continuation in
            SharedEventStore.with { store in
                let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: lists)
                _ = store.fetchReminders(matching: predicate) { found in
                    let calendar = Calendar.current
                    let items = (found ?? []).map { reminder in
                        let due = reminder.dueDateComponents.flatMap { calendar.date(from: $0) }
                        return ReminderItem(
                            id: reminder.calendarItemIdentifier, title: reminder.title ?? "Reminder", due: due,
                            isAllDay: reminder.dueDateComponents?.hour == nil, list: reminder.calendar?.title, isCompleted: reminder.isCompleted)
                    }
                    continuation.resume(returning: items.sorted { ($0.due ?? .distantFuture) < ($1.due ?? .distantFuture) })
                }
            }
        }
    }

    @concurrent public func addReminder(title: String, due: DateComponents?, list: String?, notes: String?) async throws -> String {
        try await Self.remindersAccess()
        return try SharedEventStore.with { store in
            let reminder = EKReminder(eventStore: store)
            reminder.title = title
            reminder.notes = notes
            reminder.calendar = try Self.calendar(named: list, of: .reminder, in: store) ?? store.defaultCalendarForNewReminders()
            guard reminder.calendar != nil else { throw Failure("there's no Reminders list to add to") }
            if var due {
                due.calendar = Calendar.current
                reminder.dueDateComponents = due
                if due.hour != nil, let date = Calendar.current.date(from: due) { reminder.addAlarm(EKAlarm(absoluteDate: date)) }
            }
            try store.save(reminder, commit: true)
            return reminder.calendarItemIdentifier
        }
    }

    @concurrent public func setReminderDone(id: String, done: Bool) async throws {
        try await Self.remindersAccess()
        try SharedEventStore.with { store in
            guard let reminder = store.calendarItem(withIdentifier: id) as? EKReminder else { throw Failure("there's no reminder with that id") }
            reminder.isCompleted = done
            try store.save(reminder, commit: true)
        }
    }

    @concurrent public func removeReminder(id: String) async throws {
        try await Self.remindersAccess()
        try SharedEventStore.with { store in
            guard let reminder = store.calendarItem(withIdentifier: id) as? EKReminder else { throw Failure("the reminder is already gone") }
            try store.remove(reminder, commit: true)
        }
    }

    // MARK: Calendar

    @concurrent public func events(from start: Date, to end: Date) async throws -> [AgentCalendarEvent] {
        try await Self.calendarAccess()
        return SharedEventStore.with { store in
            store.events(matching: store.predicateForEvents(withStart: start, end: end, calendars: nil)).map { event in
                AgentCalendarEvent(
                    id: event.calendarItemIdentifier, title: event.title ?? "Event", start: event.startDate, end: event.endDate, allDay: event.isAllDay,
                    calendar: event.calendar?.title, location: event.location.flatMap { $0.isEmpty ? nil : $0 })
            }.sorted { $0.start < $1.start }
        }
    }

    @concurrent public func addEvent(
        title: String, start: Date, end: Date, allDay: Bool, calendar: String?, location: String?, notes: String?
    ) async throws -> String {
        try await Self.calendarAccess()
        return try SharedEventStore.with { store in
            let event = EKEvent(eventStore: store)
            event.title = title
            event.startDate = start
            event.endDate = end
            event.isAllDay = allDay
            event.location = location
            event.notes = notes
            event.calendar = try Self.calendar(named: calendar, of: .event, in: store) ?? store.defaultCalendarForNewEvents
            guard event.calendar != nil else { throw Failure("there's no calendar to add to") }
            try store.save(event, span: .thisEvent, commit: true)
            return event.calendarItemIdentifier
        }
    }

    @concurrent public func removeEvent(id: String) async throws {
        try await Self.calendarAccess()
        try SharedEventStore.with { store in
            guard let event = store.calendarItem(withIdentifier: id) as? EKEvent else { throw Failure("the event is already gone") }
            try store.remove(event, span: .thisEvent, commit: true)
        }
    }

    /// A writable calendar or list by name; nil for no name; throws for a name that isn't there.
    static func calendar(named name: String?, of type: EKEntityType, in store: EKEventStore) throws -> EKCalendar? {
        guard let name, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let all = store.calendars(for: type).filter(\.allowsContentModifications)
        if let match = all.first(where: { $0.title.localizedCaseInsensitiveCompare(name) == .orderedSame }) { return match }
        throw Failure("there's no \(type == .event ? "calendar" : "list") called \(name); there are: \(all.map(\.title).joined(separator: ", "))")
    }

    // MARK: Contacts

    @concurrent public func contacts(matching query: String, limit: Int) async throws -> [AgentContact] {
        try await Self.contactsAccess()
        let keys: [any CNKeyDescriptor] = [
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName), CNContactOrganizationNameKey as NSString, CNContactPhoneNumbersKey as NSString,
            CNContactEmailAddressesKey as NSString,
        ]
        let found = try CNContactStore().unifiedContacts(matching: CNContact.predicateForContacts(matchingName: query), keysToFetch: keys)
        return found.prefix(limit).map { contact in
            let name = CNContactFormatter.string(from: contact, style: .fullName) ?? contact.organizationName
            return AgentContact(
                name: name, phones: contact.phoneNumbers.map { phone in
                    let label = phone.label.map { CNLabeledValue<CNPhoneNumber>.localizedString(forLabel: $0) }
                    return phone.value.stringValue + (label.map { " (\($0))" } ?? "")
                },
                emails: contact.emailAddresses.map { $0.value as String }, organization: contact.organizationName.isEmpty ? nil : contact.organizationName)
        }
    }
}
