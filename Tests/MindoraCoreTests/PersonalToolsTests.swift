import Foundation
import Synchronization
import Testing
@testable import MindoraCore

// M4.2b: Reminders, Calendar, Contacts, messaging and automation tools, with fake services.

final class FakePersonalData: AgentPersonalData {
    let added = Mutex<[(title: String, due: DateComponents?, list: String?)]>([])
    let removed = Mutex<[String]>([])
    let done = Mutex<[String: Bool]>([:])
    let events = Mutex<[AgentCalendarEvent]>([])
    let asked = Mutex<[(Date, Date)]>([])
    let addedEvents = Mutex<[(title: String, start: Date, end: Date, allDay: Bool)]>([])

    func reminders(list: String?) async throws -> [ReminderItem] {
        [ReminderItem(id: "r1", title: "Pay rent", due: Date(timeIntervalSince1970: 1_797_700_000), isAllDay: true, list: "Home")]
    }
    func addReminder(title: String, due: DateComponents?, list: String?, notes: String?) async throws -> String {
        added.withLock { $0.append((title, due, list)) }
        return "new-reminder"
    }
    func setReminderDone(id: String, done: Bool) async throws { self.done.withLock { $0[id] = done } }
    func removeReminder(id: String) async throws { removed.withLock { $0.append(id) } }
    func events(from start: Date, to end: Date) async throws -> [AgentCalendarEvent] {
        asked.withLock { $0.append((start, end)) }
        return events.withLock { $0 }
    }
    func addEvent(title: String, start: Date, end: Date, allDay: Bool, calendar: String?, location: String?, notes: String?) async throws -> String {
        addedEvents.withLock { $0.append((title, start, end, allDay)) }
        return "new-event"
    }
    func removeEvent(id: String) async throws { removed.withLock { $0.append(id) } }
    func contacts(matching query: String, limit: Int) async throws -> [AgentContact] {
        [AgentContact(name: "Priya Sharma", phones: ["+91 98765 43210 (mobile)"], emails: ["priya@example.com"])]
    }
}

final class FakeMessaging: AgentMessaging {
    let whatsApp = Mutex<[(phone: String, text: String, expected: [String])]>([])
    let messages = Mutex<[(String, String)]>([])
    let drafts = Mutex<[[String]]>([])

    func sendWhatsApp(phone: String, text: String, expected: [String]) async throws -> String {
        whatsApp.withLock { $0.append((phone, text, expected)) }
        return "Sent on WhatsApp."
    }
    func sendMessage(to handle: String, text: String) async throws { messages.withLock { $0.append((handle, text)) } }
    func draftEmail(to: [String], cc: [String], subject: String, body: String) async throws { drafts.withLock { $0.append(to + cc) } }
}

final class FakeAutomation: AgentAutomation {
    let shells = Mutex<[(command: String, folder: URL, blocked: [URL])]>([])

    func shortcuts() async throws -> [String] { ["Focus on", "Log water"] }
    func runShortcut(_ name: String, input: String?) async throws -> String { "ran \(name)" }
    func runScript(_ source: String, javaScript: Bool) async throws -> String { javaScript ? "js" : "as" }
    func runShell(_ command: String, folder: URL, blocked: [URL]) async throws -> (output: String, status: Int32) {
        shells.withLock { $0.append((command, folder, blocked)) }
        return ("hi", 0)
    }
}

struct PersonalFixture {
    let mac: MacToolsFixture
    let personal = FakePersonalData()
    let messaging = FakeMessaging()
    let automation = FakeAutomation()
    let utc = TimeZone(identifier: "UTC")!
    let now = Date(timeIntervalSince1970: 1_797_600_000)  // 2026-12-18 in UTC

    init() throws { mac = try MacToolsFixture() }

    var tools: [AgentTool] {
        let paths = mac.paths
        return PersonalTools(personal: personal, messaging: messaging, automation: automation, paths: { paths }, clock: { [now] in now }, timeZone: utc).tools()
    }

    func run(_ name: String, _ arguments: [String: JSONValue]) async throws -> ToolResult {
        guard let tool = tools.first(where: { $0.name == name }) else { throw AgentToolError("no \(name)") }
        return try await tool.handler(.object(arguments), ToolContext(runID: "r", broker: ApprovalBroker()))
    }

    func cleanUp() { mac.cleanUp() }
}

@Suite struct PersonalToolsTests {
    @Test func risksAndAsking() throws {
        let fixture = try PersonalFixture()
        defer { fixture.cleanUp() }
        let byName = Dictionary(uniqueKeysWithValues: fixture.tools.map { ($0.name, $0) })
        for name in ["whatsapp_send", "messages_send"] { #expect(byName[name]?.risk == .external && byName[name]?.alwaysAsk == true) }
        for name in ["shortcut_run", "applescript_run", "shell_run"] { #expect(byName[name]?.risk == .system && byName[name]?.alwaysAsk == true) }
        #expect(byName["mail_draft"]?.risk == .write)
        #expect(byName["contacts_search"]?.risk == .read)
    }

    @Test func datesTheModelWrites() throws {
        let utc = TimeZone(identifier: "UTC")!
        let day = try PersonalTools.date("2026-12-19", timeZone: utc)
        #expect(day.allDay && day.components.day == 19 && day.components.hour == nil)
        let time = try PersonalTools.date("2026-12-19T15:30", timeZone: utc)
        #expect(!time.allDay && time.components.hour == 15 && time.components.minute == 30)
        #expect(try PersonalTools.date("2026-12-19 15:30", timeZone: utc).date == time.date)
        let zoned = try PersonalTools.date("2026-12-19T15:30:00+05:30", timeZone: utc)
        #expect(zoned.date == time.date.addingTimeInterval(-5.5 * 3_600))
        for bad in ["tomorrow", "19/12/2026", ""] {
            #expect(throws: AgentToolError.self) { try PersonalTools.date(bad, timeZone: utc) }
        }
    }

    @Test func phoneNumbers() {
        #expect(PersonalTools.phoneDigits("+91 98765-43210") == "919876543210")
        #expect(PersonalTools.phoneDigits("0091 98765 43210") == "919876543210")
        #expect(PersonalTools.phoneDigits("(617) 555-0100") == "6175550100")
        #expect(PersonalTools.phoneDigits("Mom") == nil)
        #expect(PersonalTools.phoneDigits("123") == nil)
    }

    @Test func remindersAddAndUndo() async throws {
        let fixture = try PersonalFixture()
        defer { fixture.cleanUp() }
        let result = try await fixture.run("reminder_add", ["title": .string("Call Priya"), "due": .string("2026-12-19T09:00")])
        #expect(result.text.contains("Call Priya") && result.text.contains("2026-12-19 09:00"))
        #expect(fixture.personal.added.withLock { $0.first?.due?.hour } == 9)
        try await result.undo?()
        #expect(fixture.personal.removed.withLock { $0 } == ["new-reminder"])
        let done = try await fixture.run("reminder_done", ["id": .string("r1")])
        #expect(fixture.personal.done.withLock { $0["r1"] } == true)
        try await done.undo?()
        #expect(fixture.personal.done.withLock { $0["r1"] } == false)
        #expect(try await fixture.run("reminders_list", [:]).text == "- Pay rent (due Sat 2026-12-19) [Home] id: r1")
    }

    @Test func calendarRangesAndAdding() async throws {
        let fixture = try PersonalFixture()
        defer { fixture.cleanUp() }
        func lastSpan() -> TimeInterval? {
            guard let range = fixture.personal.asked.withLock({ $0.last }) else { return nil }
            return range.1.timeIntervalSince(range.0)
        }
        let empty = try await fixture.run("calendar_events", [:])
        #expect(empty.text.hasPrefix("No events from Fri 2026-12-18 13:20"))
        #expect(lastSpan() == TimeInterval(7 * 86_400))
        fixture.personal.events.withLock { $0 = [AgentCalendarEvent(id: "e1", title: "Standup", start: fixture.now, end: fixture.now.addingTimeInterval(900))] }
        let listed = try await fixture.run("calendar_events", ["from": .string("2026-12-18"), "to": .string("2027-06-01")])
        #expect(listed.untrusted && listed.text.contains("Standup"))
        #expect(lastSpan() == TimeInterval(62 * 86_400))
        await #expect(throws: (any Error).self) { try await fixture.run("calendar_events", ["from": .string("2026-12-20"), "to": .string("2026-12-19T10:00")]) }
        let added = try await fixture.run("calendar_add", ["title": .string("Offsite"), "start": .string("2026-12-22")])
        let event = try #require(fixture.personal.addedEvents.withLock { $0.first })
        #expect(event.allDay && event.end.timeIntervalSince(event.start) == 86_400)
        try await added.undo?()
        #expect(fixture.personal.removed.withLock { $0 } == ["new-event"])
        // A day as the end means through that day (review fix).
        _ = try await fixture.run("calendar_add", ["title": .string("Trip"), "start": .string("2026-12-19"), "end": .string("2026-12-21")])
        let trip = try #require(fixture.personal.addedEvents.withLock { $0.last })
        #expect(trip.end.timeIntervalSince(trip.start) == TimeInterval(3 * 86_400))
        _ = try await fixture.run("calendar_add", ["title": .string("Sync"), "start": .string("2026-12-22T10:00")])
        let sync = try #require(fixture.personal.addedEvents.withLock { $0.last })
        #expect(sync.end.timeIntervalSince(sync.start) == 3_600)
    }

    @Test func contactsStayLocal() async throws {
        let fixture = try PersonalFixture()
        defer { fixture.cleanUp() }
        let found = try await fixture.run("contacts_search", ["query": .string("Priya")])
        #expect(found.localOnly && found.untrusted && found.text.contains("+91 98765 43210"))
        #expect(try await fixture.run("reminders_list", [:]).untrusted)
    }

    @Test func whatsAppNeedsACountryCodeAndChecksTheName() async throws {
        let fixture = try PersonalFixture()
        defer { fixture.cleanUp() }
        await #expect(throws: (any Error).self) { try await fixture.run("whatsapp_send", ["phone": .string("98765 4321"), "text": .string("hi")]) }
        await #expect(throws: (any Error).self) { try await fixture.run("whatsapp_send", ["phone": .string("Mom"), "text": .string("hi")]) }
        // An 11-digit national number isn't taken as having a country code (review fix).
        await #expect(throws: (any Error).self) { try await fixture.run("whatsapp_send", ["phone": .string("13812345678"), "text": .string("hi")]) }
        _ = try await fixture.run("whatsapp_send", ["phone": .string("+91 98765 43210"), "name": .string("Priya Sharma"), "text": .string("Running 20 min late")])
        let sent = try #require(fixture.messaging.whatsApp.withLock { $0.first })
        #expect(sent.phone == "919876543210")
        // The whole name and the whole number, never a first name or four digits.
        #expect(sent.expected == ["Priya Sharma", "919876543210"])
    }

    @Test func messagesAndMail() async throws {
        let fixture = try PersonalFixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.run("messages_send", ["to": .string("+1 (617) 555-0100"), "text": .string("hi")])
        _ = try await fixture.run("messages_send", ["to": .string("priya@example.com"), "text": .string("hi")])
        #expect(fixture.messaging.messages.withLock { $0.map(\.0) } == ["+16175550100", "priya@example.com"])
        await #expect(throws: (any Error).self) { try await fixture.run("messages_send", ["to": .string("Priya"), "text": .string("hi")]) }
        // Without a country code: refused, never guessed (review fix).
        await #expect(throws: (any Error).self) { try await fixture.run("messages_send", ["to": .string("98765 43210"), "text": .string("hi")]) }
        #expect(try await fixture.run("messages_send", ["to": .string("+91 98765 43210"), "text": .string("hi")]).text.hasPrefix("Handed to Messages"))
        _ = try await fixture.run("mail_draft", ["to": list("priya@example.com"), "subject": .string("Notes"), "body": .string("Here")])
        await #expect(throws: (any Error).self) { try await fixture.run("mail_draft", ["to": list("priya"), "subject": .string("x"), "body": .string("y")]) }
    }

    @Test func theShellWorksInAFolderTheRulesAllow() async throws {
        let fixture = try PersonalFixture()
        defer { fixture.cleanUp() }
        let result = try await fixture.run("shell_run", ["command": .string("ls"), "folder": .string("~/Downloads")])
        #expect(result.text == "exit status 0\nhi" && result.untrusted)
        let call = try #require(fixture.automation.shells.withLock { $0.first })
        #expect(call.folder.lastPathComponent == "Downloads")
        #expect(call.blocked == fixture.mac.paths.blocked)
        // Without a folder: a new empty one.
        _ = try await fixture.run("shell_run", ["command": .string("pwd")])
        #expect(fixture.automation.shells.withLock { $0.last?.folder.lastPathComponent.hasPrefix("mindora-shell-") } == true)
        for refused in ["~", "~/Documents/Vault", "~/Library", "~/Documents"] {
            await #expect(throws: (any Error).self, "\(refused)") { try await fixture.run("shell_run", ["command": .string("ls"), "folder": .string(refused)]) }
        }
    }
}
