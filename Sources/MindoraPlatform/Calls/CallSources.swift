import CoreAudio
import CoreGraphics
import EventKit
import Foundation
import MindoraCore
import Synchronization

/// Which processes are using a microphone, from Core Audio's process objects
/// (`kAudioProcessPropertyIsRunningInput`). Needs no permission; Mindora's own use is left out.
public struct MicrophoneUsers: MicrophoneUsersProvider {
    public init() {}

    /// Whether any input device is running at all: one property read per input device (Q1). Call
    /// detection asks this first, so the process list (about 80 calls to the audio daemon) is read
    /// only while something really records. An answer Core Audio can't give counts as running.
    public func anyInputRunning() -> Bool {
        guard let devices = InputDevices.current() else { return true }
        for device in devices {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &running) != noErr || running != 0 { return true }
        }
        return false
    }

    public func bundleIDsUsingMicrophone() -> Set<String> {
        let own = getpid()
        var users = Set<String>()
        for process in (try? AudioHardwareSystem.shared.processes) ?? [] {
            // The running flag first: most processes aren't recording, and each read is a round trip.
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningInput, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(process.id, &address, 0, nil, &size, &running) == noErr, running != 0 else { continue }
            guard let pid = try? process.pid, pid != own else { continue }
            if let bundleID = try? process.bundleID, !bundleID.isEmpty {
                users.insert(bundleID)
            } else if let path = CallAudioTap.executablePath(of: pid) {
                users.insert(path)
            }
        }
        return users
    }
}

/// The microphone's users, shared by call detection and the wake listener (M5.2 review fix). While
/// Mindora's own wake-word microphone keeps an input running, `anyInputRunning` is always true, so
/// the process list (about 80 audio-daemon calls) would be read every second: it's read at most
/// every 3 s then, and a call is noticed up to 3 s later.
public final class SharedMicrophoneUsers: MicrophoneUsersProvider, Sendable {
    public static let shared = SharedMicrophoneUsers()
    private let base = MicrophoneUsers()
    private let state = Mutex<(ownInput: Bool, at: Double, users: Set<String>)>((false, -.infinity, []))
    static let maxAge = 3.0

    public init() {}

    /// Mindora's wake-word microphone opened or closed.
    public func setOwnInput(_ open: Bool) {
        state.withLock { state in
            state.ownInput = open
            if !open { state.at = -.infinity }
        }
    }

    public func anyInputRunning() -> Bool { base.anyInputRunning() }

    public func bundleIDsUsingMicrophone() -> Set<String> {
        let now = ProcessInfo.processInfo.systemUptime
        let cached = state.withLock { $0 }
        if cached.ownInput, now - cached.at < Self.maxAge { return cached.users }
        let users = base.bundleIDsUsingMicrophone()
        state.withLock { state in
            state.at = now
            state.users = users
        }
        return users
    }
}

/// The audio devices that have input streams, read again whenever the device list changes (a
/// listener clears the cache) and at least every 10 s (a headset can gain its microphone without
/// joining or leaving the list), so the idle check costs one read per input device.
private enum InputDevices {
    private struct Cache {
        var devices: [AudioObjectID]
        var at: Double
    }
    /// The cache and a count of device changes: a list read while one happened isn't kept (review fix).
    private static let state = Mutex<(cache: Cache?, changes: Int)>((nil, 0))
    private static let listening = Mutex(false)
    private static let queue = DispatchQueue(label: "dev.mindora.audio-devices")
    private static let maxAge = 10.0

    static func current() -> [AudioObjectID]? {
        startListening()
        let now = ProcessInfo.processInfo.systemUptime
        let (cached, changes) = state.withLock { ($0.cache, $0.changes) }
        if let cached, now - cached.at < maxAge { return cached.devices }
        guard let devices = read() else { return nil }
        state.withLock { state in
            if state.changes == changes { state.cache = Cache(devices: devices, at: now) }
        }
        return devices
    }

    private static func startListening() {
        let first = listening.withLock { started in
            defer { started = true }
            return !started
        }
        guard first else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue) { _, _ in
            state.withLock { state in
                state.cache = nil
                state.changes += 1
            }
        }
    }

    private static func read() -> [AudioObjectID]? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices) == noErr else { return nil }
        return devices.filter { device in
            var streams = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
            var bytes: UInt32 = 0
            return AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &bytes) == noErr && bytes > 0
        }
    }
}

/// One event store for the app (Q1): a new one every minute meant a cold store each time. It's
/// made again when access changes, because a store made before access was granted never sees
/// the calendars. Uses are serialized: EventKit's store isn't documented as thread-safe.
enum SharedEventStore {
    private struct State {
        var store: EKEventStore
        var events: EKAuthorizationStatus
        var reminders: EKAuthorizationStatus
    }
    private static let state = Mutex<State?>(nil)

    /// Runs `body` with the current store, holding the lock.
    static func with<T>(_ body: (EKEventStore) throws -> T) rethrows -> T {
        let events = EKEventStore.authorizationStatus(for: .event)
        let reminders = EKEventStore.authorizationStatus(for: .reminder)
        return try state.withLock { state in
            if let current = state, current.events == events, current.reminders == reminders { return try body(current.store) }
            let store = EKEventStore()
            state = State(store: store, events: events, reminders: reminders)
            return try body(store)
        }
    }
}

/// Calendar events from EventKit, with their call links and attendees. Empty without access.
/// EventKit's calls are synchronous and slow on a cold store, so every one runs off the caller's
/// actor (`@concurrent`): the notch hub calls these from the main actor, and opening it used to
/// stutter while the calendar loaded.
public struct EventKitCalendar: CalendarProvider {
    public init() {}

    @concurrent public func events(from start: Date, to end: Date) async -> [CalendarEvent] {
        await events(from: start, to: end, includeAllDay: false)
    }

    /// All-day events (birthdays, holidays) only when asked: the hub's day list (N3).
    @concurrent public func events(from start: Date, to end: Date, includeAllDay: Bool) async -> [CalendarEvent] {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return [] }
        let found = SharedEventStore.with { store in
            store.events(matching: store.predicateForEvents(withStart: start, end: end, calendars: nil))
        }
        return found.filter { includeAllDay || !$0.isAllDay }.map { event in
            var found = CalendarEvent(
                id: event.calendarItemIdentifier,
                title: event.title ?? "Meeting",
                start: event.startDate,
                end: event.endDate,
                // People only (no rooms, groups or resources), by name: a bare address isn't a speaker name.
                attendees: (event.attendees ?? []).filter { !$0.isCurrentUser && $0.participantType == .person }.compactMap { attendee in
                    attendee.name.flatMap { $0.contains("@") ? nil : $0 }
                },
                link: CalendarEvent.findLink(in: [event.url?.absoluteString, event.location, event.notes]))
            // Occurrences share the calendar item's identifier: the series' key (MQ3).
            found.recurring = event.hasRecurrenceRules
            found.calendarID = event.calendar?.calendarIdentifier
            found.calendarColor = event.calendar.flatMap { Self.hex($0.cgColor) }
            if event.isAllDay { found.isAllDay = true }
            return found
        }
    }

    /// Every calendar or reminder list (N3), with its account and colour.
    @concurrent public func calendars(_ kind: CalendarInfo.Kind) async -> [CalendarInfo] {
        let type: EKEntityType = kind == .events ? .event : .reminder
        guard EKEventStore.authorizationStatus(for: type) == .fullAccess else { return [] }
        return SharedEventStore.with { store in
            store.calendars(for: type).map { calendar in
                CalendarInfo(
                    id: calendar.calendarIdentifier, title: calendar.title, account: Self.account(calendar),
                    color: Self.hex(calendar.cgColor), kind: kind)
            }
        }
    }

    /// The account's name as Calendar shows it; subscribed, birthday and holiday calendars by kind.
    static func account(_ calendar: EKCalendar) -> String {
        switch calendar.type {
        case .birthday: return "Other"
        case .subscription: return "Subscribed Calendars"
        default:
            let title = calendar.source?.title ?? ""
            return title.isEmpty ? "Other" : title
        }
    }

    /// "#RRGGBB" from a calendar's colour.
    static func hex(_ color: CGColor?) -> String? {
        guard let color, let rgb = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil),
            let parts = rgb.components, parts.count >= 3
        else { return nil }
        let value = parts.prefix(3).map { Int((min(max($0, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", value[0], value[1], value[2])
    }
}

extension EventKitCalendar {
    public var remindersAllowed: Bool? {
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess: true
        case .notDetermined: nil
        default: false
        }
    }

    @concurrent public func requestReminders() async -> Bool {
        (try? await EKEventStore().requestFullAccessToReminders()) ?? false
    }

    @concurrent public func reminders(from start: Date, to end: Date, overdue: Bool) async -> [ReminderItem] {
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { return [] }
        return await withCheckedContinuation { continuation in
            // The fetch only starts under the lock; EventKit delivers the result on its own queue.
            SharedEventStore.with { store in
                let predicate = store.predicateForIncompleteReminders(withDueDateStarting: overdue ? nil : start, ending: end, calendars: nil)
                _ = store.fetchReminders(matching: predicate) { found in
                    let calendar = Calendar.current
                    let items = (found ?? []).compactMap { reminder -> ReminderItem? in
                        guard let components = reminder.dueDateComponents, let due = calendar.date(from: components) else { return nil }
                        var item = ReminderItem(
                            id: reminder.calendarItemIdentifier, title: reminder.title ?? "Reminder", due: due,
                            isAllDay: components.hour == nil, list: reminder.calendar?.title, isCompleted: reminder.isCompleted)
                        item.listID = reminder.calendar?.calendarIdentifier
                        return item
                    }
                    continuation.resume(returning: items.sorted { ($0.due ?? .distantFuture) < ($1.due ?? .distantFuture) })
                }
            }
        }
    }

    @concurrent public func setReminder(_ id: ReminderItem.ID, completed: Bool) async -> Bool {
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { return false }
        return SharedEventStore.with { store in
            guard let reminder = store.calendarItem(withIdentifier: id) as? EKReminder else { return false }
            reminder.isCompleted = completed
            do {
                try store.save(reminder, commit: true)
                return true
            } catch {
                return false
            }
        }
    }
}

extension EKEventStore: @retroactive @unchecked Sendable {}
