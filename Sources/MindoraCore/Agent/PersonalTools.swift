import Foundation

// M4.2b: Reminders, Calendar and Contacts; WhatsApp, Messages and Mail; Shortcuts, scripts and a
// sandboxed shell. Sending and scripting always ask, showing what they'd do verbatim. See
// `docs/specs/M4.2.md`.

public struct PersonalTools: Sendable {
    let personal: any AgentPersonalData
    let messaging: any AgentMessaging
    let automation: any AgentAutomation
    let paths: @Sendable () async -> AgentPaths
    let clock: @Sendable () -> Date
    let timeZone: TimeZone

    public init(
        personal: any AgentPersonalData, messaging: any AgentMessaging, automation: any AgentAutomation,
        paths: @escaping @Sendable () async -> AgentPaths, clock: @escaping @Sendable () -> Date = Date.init, timeZone: TimeZone = .current
    ) {
        self.personal = personal
        self.messaging = messaging
        self.automation = automation
        self.paths = paths
        self.clock = clock
        self.timeZone = timeZone
    }

    public func tools() -> [AgentTool] { personalTools() + messagingTools() + automationTools() }

    // MARK: Dates

    /// A date the model wrote: "2026-12-19" (a day), "2026-12-19T15:30" or "2026-12-19 15:30" (local
    /// time), or a full ISO 8601 time with its zone.
    static func date(_ text: String, timeZone: TimeZone) throws -> (date: Date, components: DateComponents, allDay: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: trimmed) {
            return (date, calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date), false)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                return (date, calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date), false)
            }
        }
        formatter.dateFormat = "yyyy-MM-dd"
        if let date = formatter.date(from: trimmed) {
            return (date, calendar.dateComponents([.year, .month, .day], from: date), true)
        }
        throw AgentToolError("\"\(text)\" isn't a date like 2026-12-19 or 2026-12-19T15:30")
    }

    func show(_ date: Date, allDay: Bool = false) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = allDay ? "EEE yyyy-MM-dd" : "EEE yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    /// Digits of a phone number, country code first ("+91 98765-43210" → "919876543210"); nil when
    /// it isn't one.
    static func phoneDigits(_ text: String) -> String? {
        let allowed = CharacterSet(charactersIn: "+0123456789 -().")
        guard text.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        var digits = text.filter(\.isNumber)
        if digits.hasPrefix("00") { digits.removeFirst(2) }
        return (7...15).contains(digits.count) ? digits : nil
    }

    /// The number starts with + or 00: its country is in it.
    static func hasCountryCode(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("+") || trimmed.hasPrefix("00")
    }

    // MARK: Reminders, Calendar, Contacts

    func personalTools() -> [AgentTool] {
        let personal = personal
        let timeZone = timeZone
        let clock = clock
        return [
            AgentTool(
                name: "reminders_list", description: "The person's open reminders (Reminders app), soonest first, with their ids.",
                parameters: .schema(["list": .property("string", "Only this list (optional)")]), risk: .read
            ) { [self] arguments, _ in
                let items = try await personal.reminders(list: arguments["list"]?.stringValue)
                if items.isEmpty { return ToolResult(text: "No open reminders.") }
                let lines = items.prefix(100).map { item in
                    "- \(item.title)" + (item.due.map { " (due \(show($0, allDay: item.isAllDay)))" } ?? "") + (item.list.map { " [\($0)]" } ?? "") + " id: \(item.id)"
                }
                // Shared lists hold other people's words (review fix).
                return ToolResult(text: lines.joined(separator: "\n"), untrusted: true)
            },
            AgentTool(
                name: "reminder_add", description: "Adds a reminder in the Reminders app. Can be undone.",
                parameters: .schema([
                    "title": .property("string", "What to be reminded of"),
                    "due": .property("string", "When: 2026-12-19 (a day) or 2026-12-19T15:30 (a time), local; optional"),
                    "list": .property("string", "Which list (default: the default list)"), "notes": .property("string", "Notes (optional)"),
                ], required: ["title"]),
                risk: .write
            ) { [self] arguments, _ in
                let title = try MacTools.string(arguments, "title")
                let due = try arguments["due"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }.map { try Self.date($0, timeZone: timeZone) }
                let id = try await personal.addReminder(
                    title: String(title.prefix(500)), due: due?.components, list: arguments["list"]?.stringValue, notes: arguments["notes"]?.stringValue)
                return ToolResult(
                    text: "Added the reminder \"\(title)\"" + (due.map { " for \(show($0.date, allDay: $0.allDay))" } ?? "") + ".",
                    undo: { try await personal.removeReminder(id: id) }, undoSummary: "remove the reminder \"\(title)\"")
            },
            AgentTool(
                name: "reminder_done", description: "Ticks a reminder off (or back on with done false), by its id from reminders_list. Can be undone.",
                parameters: .schema(["id": .property("string", "The reminder's id"), "done": .property("boolean", "Default true")], required: ["id"]),
                risk: .write
            ) { arguments, _ in
                let id = try MacTools.string(arguments, "id")
                let done = arguments["done"].map { $0 != .bool(false) } ?? true
                try await personal.setReminderDone(id: id, done: done)
                return ToolResult(
                    text: done ? "Ticked off." : "Ticked back on.", undo: { try await personal.setReminderDone(id: id, done: !done) },
                    undoSummary: done ? "tick the reminder back on" : "tick the reminder off again")
            },
            AgentTool(
                name: "calendar_events", description: "Events on the person's calendars between two dates (default: the next 7 days).",
                parameters: .schema([
                    "from": .property("string", "Start: 2026-12-19 or 2026-12-19T09:00 (default now)"),
                    "to": .property("string", "End (default 7 days after the start; at most 62 days)"),
                ]),
                risk: .read
            ) { [self] arguments, _ in
                let start = try arguments["from"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }.map { try Self.date($0, timeZone: timeZone).date } ?? clock()
                var end = try arguments["to"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }.map { try Self.date($0, timeZone: timeZone) }.map { value in
                    // A day as the end means through that day.
                    value.allDay ? value.date.addingTimeInterval(86_400) : value.date
                } ?? start.addingTimeInterval(7 * 86_400)
                guard end > start else { throw AgentToolError("to must come after from") }
                end = min(end, start.addingTimeInterval(62 * 86_400))
                let events = try await personal.events(from: start, to: end)
                if events.isEmpty { return ToolResult(text: "No events from \(show(start)) to \(show(end)).") }
                let lines = events.prefix(200).map { event in
                    "- \(show(event.start, allDay: event.allDay))" + (event.allDay ? " (all day)" : "–\(show(event.end).suffix(5))") + " \(event.title)"
                        + (event.location.map { " @ \($0)" } ?? "") + (event.calendar.map { " [\($0)]" } ?? "") + " id: \(event.id)"
                }
                // Titles and places come from other people's invitations.
                return ToolResult(text: lines.joined(separator: "\n"), untrusted: true)
            },
            AgentTool(
                name: "calendar_add",
                description: "Adds an event to the person's calendar (never with attendees, so no invitation goes out). Can be undone.",
                parameters: .schema([
                    "title": .property("string", "The event"), "start": .property("string", "2026-12-19T15:30, or 2026-12-19 for all day"),
                    "end": .property("string", "When it ends (default an hour after the start); a day means through that day"),
                    "calendar": .property("string", "Which calendar (optional)"),
                    "location": .property("string", "Where (optional)"), "notes": .property("string", "Notes (optional)"),
                ], required: ["title", "start"]),
                risk: .write
            ) { [self] arguments, _ in
                let title = try MacTools.string(arguments, "title")
                let start = try Self.date(try MacTools.string(arguments, "start"), timeZone: timeZone)
                // A day as the end means through that day, as in calendar_events (review fix: a trip
                // to the 21st ended on the 20th).
                var end = try arguments["end"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }.map { text in
                    let value = try Self.date(text, timeZone: timeZone)
                    return value.allDay ? value.date.addingTimeInterval(86_400) : value.date
                } ?? start.date.addingTimeInterval(start.allDay ? 86_400 : 3_600)
                if start.allDay, end <= start.date { end = start.date.addingTimeInterval(86_400) }
                guard end > start.date else { throw AgentToolError("end must come after start") }
                let id = try await personal.addEvent(
                    title: String(title.prefix(500)), start: start.date, end: end, allDay: start.allDay, calendar: arguments["calendar"]?.stringValue,
                    location: arguments["location"]?.stringValue, notes: arguments["notes"]?.stringValue)
                return ToolResult(
                    text: "Added \"\(title)\" on \(show(start.date, allDay: start.allDay)).", undo: { try await personal.removeEvent(id: id) },
                    undoSummary: "remove the event \"\(title)\"")
            },
            AgentTool(
                name: "contacts_search", description: "Finds people in the person's Contacts by name, with their phone numbers and email addresses.",
                parameters: .schema(["query": .property("string", "A name"), "limit": .property("number", "Most to return (default 5, at most 20)")], required: ["query"]),
                risk: .read
            ) { arguments, _ in
                let query = try MacTools.string(arguments, "query")
                let found = try await personal.contacts(matching: query, limit: arguments["limit"]?.clampedInt(1...20) ?? 5)
                if found.isEmpty { return ToolResult(text: "No contact matches \"\(query)\".") }
                let lines = found.map { contact in
                    "- \(contact.name)" + (contact.organization.map { " (\($0))" } ?? "")
                        + (contact.phones.isEmpty ? "" : "; phone: " + contact.phones.joined(separator: ", "))
                        + (contact.emails.isEmpty ? "" : "; email: " + contact.emails.joined(separator: ", "))
                }
                // Other people's numbers and addresses stay on this Mac; names can come from imported
                // cards (review fix).
                return ToolResult(text: lines.joined(separator: "\n"), untrusted: true, localOnly: true)
            },
        ]
    }

    // MARK: Messaging

    func messagingTools() -> [AgentTool] {
        let messaging = messaging
        return [
            AgentTool(
                name: "whatsapp_send",
                description: "Sends a WhatsApp message from WhatsApp Desktop. Find the number with contacts_search first. Mindora checks the chat's header shows the name (or the number) before pressing Send; if it doesn't, nothing is sent.",
                parameters: .schema([
                    "phone": .property("string", "The number with its country code, such as +91 98765 43210"),
                    "name": .property("string", "The contact's name, as the chat should show it"), "text": .property("string", "The message"),
                ], required: ["phone", "text"]),
                risk: .external, alwaysAsk: true
            ) { arguments, _ in
                let phoneText = try MacTools.string(arguments, "phone")
                guard let phone = Self.phoneDigits(phoneText) else { throw AgentToolError("\(phoneText) isn't a phone number") }
                // Only a number that says its country (review fix: an 11-digit national number read
                // as another country's).
                guard Self.hasCountryCode(phoneText) else { throw AgentToolError("give the number with its country code, such as +91…") }
                let text = try MacTools.string(arguments, "text")
                guard text.count <= 4_000 else { throw AgentToolError("the message is too long for one WhatsApp message") }
                // What the chat's header must show: the whole number, or the whole name (review fix:
                // a first name or four digits matched too easily).
                var expected = [phone]
                if let name = arguments["name"]?.stringValue?.trimmingCharacters(in: .whitespaces), name.count >= 2 { expected.insert(name, at: 0) }
                let seen = try await messaging.sendWhatsApp(phone: phone, text: text, expected: expected)
                return ToolResult(text: seen)
            },
            AgentTool(
                name: "messages_send", description: "Sends an iMessage or text from the Messages app to a phone number or email address.",
                parameters: .schema(["to": .property("string", "A phone number (with country code) or an email address"), "text": .property("string", "The message")], required: ["to", "text"]),
                risk: .external, alwaysAsk: true
            ) { arguments, _ in
                let to = try MacTools.string(arguments, "to")
                let handle: String
                if to.contains("@") {
                    guard to.split(separator: "@").count == 2, !to.contains(" ") else { throw AgentToolError("\(to) isn't an email address") }
                    handle = to
                } else if let digits = Self.phoneDigits(to) {
                    // Only with its country (review fix: "98765 43210" became +98…, another country).
                    guard Self.hasCountryCode(to) else { throw AgentToolError("give the number with its country code, such as +91…") }
                    handle = "+" + digits
                } else {
                    throw AgentToolError("to must be a phone number or an email address (find it with contacts_search)")
                }
                let text = try MacTools.string(arguments, "text")
                try await messaging.sendMessage(to: handle, text: String(text.prefix(10_000)))
                // Messages doesn't say whether it arrived (review fix: "Sent" was claimed).
                return ToolResult(text: "Handed to Messages for \(handle). Messages shows whether it was delivered.")
            },
            AgentTool(
                name: "mail_draft", description: "Opens a new email in the person's mail app, filled in, for them to read and send. It is never sent by Mindora.",
                parameters: .schema([
                    "to": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
                    "cc": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
                    "subject": .property("string", "The subject"), "body": .property("string", "The text"),
                ], required: ["to", "subject", "body"]),
                risk: .write
            ) { arguments, _ in
                let to = try MacTools.strings(arguments, "to", max: 50)
                let cc = (try? MacTools.strings(arguments, "cc", max: 50)) ?? []
                for address in to + cc where !(address.contains("@") && !address.contains(" ") && !address.contains(",")) {
                    throw AgentToolError("\(address) isn't an email address")
                }
                try await messaging.draftEmail(
                    to: to, cc: cc, subject: arguments["subject"]?.stringValue ?? "", body: String((arguments["body"]?.stringValue ?? "").prefix(50_000)))
                return ToolResult(text: "The email is open in your mail app, not sent.")
            },
        ]
    }

    // MARK: Shortcuts, scripts, shell

    func automationTools() -> [AgentTool] {
        let automation = automation
        let paths = paths
        return [
            AgentTool(name: "shortcuts_list", description: "The person's Shortcuts, by name.", parameters: .schema([:]), risk: .read) { _, _ in
                let names = try await automation.shortcuts()
                return ToolResult(text: names.isEmpty ? "No shortcuts." : names.prefix(300).map { "- \($0)" }.joined(separator: "\n"))
            },
            AgentTool(
                name: "shortcut_run", description: "Runs one of the person's Shortcuts by name, with optional text input, and gives its text output.",
                parameters: .schema(["name": .property("string", "The shortcut's exact name"), "input": .property("string", "Text input (optional)")], required: ["name"]),
                risk: .system, alwaysAsk: true
            ) { arguments, _ in
                let name = try MacTools.string(arguments, "name")
                let output = try await automation.runShortcut(name, input: arguments["input"]?.stringValue)
                return ToolResult(text: output.isEmpty ? "Ran \(name)." : output, untrusted: true)
            },
            AgentTool(
                name: "applescript_run", description: "Runs an AppleScript (or JavaScript for Automation with language \"javascript\") and gives its result. Shown to the person before it runs.",
                parameters: .schema(["source": .property("string", "The script"), "language": .property("string", "applescript (default) or javascript")], required: ["source"]),
                risk: .system, alwaysAsk: true
            ) { arguments, _ in
                let source = try MacTools.string(arguments, "source")
                let language = arguments["language"]?.stringValue?.lowercased() ?? "applescript"
                guard ["applescript", "javascript", "jxa"].contains(language) else { throw AgentToolError("language must be applescript or javascript") }
                let result = try await automation.runScript(source, javaScript: language != "applescript")
                return ToolResult(text: result.isEmpty ? "(the script returned nothing)" : result, untrusted: true)
            },
            AgentTool(
                name: "shell_run",
                description: "Runs a shell command (zsh) in a sandbox: no network of its own, no opening apps or web pages, writes only in folder (default: a new empty folder), never reading ~/Library or hidden folders in the home folder. Gives its output and exit status.",
                parameters: .schema(["command": .property("string", "The command"), "folder": .property("string", "The folder it works in (optional)")], required: ["command"]),
                risk: .system, alwaysAsk: true
            ) { arguments, _ in
                let command = try MacTools.string(arguments, "command")
                let policy = await paths()
                let folder: URL
                if let given = arguments["folder"]?.stringValue, !given.isEmpty {
                    folder = try policy.whole(given)
                    var isFolder: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue else {
                        throw AgentToolError("\(given) isn't a folder")
                    }
                } else {
                    folder = FileManager.default.temporaryDirectory.appending(path: "mindora-shell-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                }
                let (output, status) = try await automation.runShell(command, folder: folder, blocked: policy.blocked)
                let shown = output.trimmingCharacters(in: .whitespacesAndNewlines)
                return ToolResult(text: "exit status \(status)\n" + (shown.isEmpty ? "(no output)" : shown), untrusted: true)
            },
        ]
    }
}
