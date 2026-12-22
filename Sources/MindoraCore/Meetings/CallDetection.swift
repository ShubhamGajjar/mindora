import Foundation

/// An app that holds calls. Browsers count, because Meet runs in one.
public struct CallApp: Codable, Sendable, Hashable, CustomStringConvertible {
    /// "teams", "zoom", "meet", "webex", "slack", "facetime", "discord", "whatsapp", or "browser" for a call in a browser that no calendar event names.
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    public var description: String { name }

    public static let teams = CallApp(id: "teams", name: "Teams")
    public static let zoom = CallApp(id: "zoom", name: "Zoom")
    public static let meet = CallApp(id: "meet", name: "Meet")
    public static let webex = CallApp(id: "webex", name: "Webex")
    public static let slack = CallApp(id: "slack", name: "Slack")
    public static let facetime = CallApp(id: "facetime", name: "FaceTime")
    public static let discord = CallApp(id: "discord", name: "Discord")
    public static let whatsapp = CallApp(id: "whatsapp", name: "WhatsApp")
    public static let browser = CallApp(id: "browser", name: "Browser")

    /// Bundle ID prefixes of call apps and their helper processes (Teams plays and records from ModuleHost).
    static let byBundlePrefix: [(String, CallApp)] = [
        ("com.microsoft.teams", .teams), ("us.zoom.", .zoom), ("com.cisco.webex", .webex), ("com.webex.", .webex),
        ("com.tinyspeck.slackmacgap", .slack), ("com.apple.FaceTime", .facetime), ("com.apple.avconferenced", .facetime),
        ("com.hnc.Discord", .discord),
        // WhatsApp's Mac app (Catalyst) and the older Electron one. A voice message also takes the mic,
        // so with the default "ask" rule one shows a prompt that goes away when the recording ends.
        ("net.whatsapp.WhatsApp", .whatsapp), ("desktop.WhatsApp", .whatsapp),
    ]

    static let browsers = [
        "com.google.Chrome", "com.apple.Safari", "com.apple.WebKit", "company.thebrowser.Browser", "company.thebrowser.dia",
        "com.microsoft.edgemac", "org.mozilla.firefox", "com.brave.Browser", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
    ]

    /// The call app a process belongs to, from its bundle ID; nil for other apps (a dictation app, a voice memo).
    /// Case doesn't matter: Arc's helper reports itself as `company.thebrowser.browser.helper`.
    public static func from(bundleID: String) -> CallApp? {
        let id = bundleID.lowercased()
        if let match = byBundlePrefix.first(where: { id.hasPrefix($0.0.lowercased()) }) { return match.1 }
        if browsers.contains(where: { id.hasPrefix($0.lowercased()) }) { return .browser }
        return nil
    }
}

/// A calendar event around now, with its call link (from EventKit on macOS).
public struct CalendarEvent: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var start: Date
    public var end: Date
    public var attendees: [String]
    /// The meeting link found in the event's URL, location or notes.
    public var link: String?
    /// One occurrence of a recurring event (MQ3): its `id` is then the series' own.
    public var recurring: Bool? = nil
    /// Its calendar (N3): for hiding a calendar in the hub, and the colour of its bar ("#RRGGBB").
    public var calendarID: String? = nil
    public var calendarColor: String? = nil
    /// An all-day event (a birthday, a holiday); only the hub's day list asks for these.
    public var isAllDay: Bool? = nil

    public init(id: String, title: String, start: Date, end: Date, attendees: [String] = [], link: String? = nil) {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
        self.attendees = attendees
        self.link = link
    }

    /// Which app the link opens.
    public var app: CallApp? {
        guard let link = link?.lowercased() else { return nil }
        if link.contains("teams.microsoft.com") || link.contains("teams.live.com") { return .teams }
        if link.contains("meet.google.com") { return .meet }
        if link.contains("zoom.us/") { return .zoom }
        if link.contains("webex.com") { return .webex }
        return nil
    }

    /// The first call link in any of these texts.
    public static func findLink(in texts: [String?]) -> String? {
        let hosts = ["teams.microsoft.com", "teams.live.com", "meet.google.com", "zoom.us/", "webex.com"]
        for text in texts.compactMap({ $0 }) {
            for word in text.split(whereSeparator: { $0.isWhitespace || "<>\"'()".contains($0) }) {
                let candidate = String(word)
                if candidate.lowercased().hasPrefix("http"), hosts.contains(where: { candidate.lowercased().contains($0) }) {
                    return candidate
                }
            }
        }
        return nil
    }
}

/// A call Mindora noticed.
public struct DetectedCall: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var app: CallApp
    /// The process that held the microphone.
    public var bundleID: String
    public var started: Date
    /// The calendar event it matches, if any.
    public var event: CalendarEvent?

    public init(id: String = UUID().uuidString, app: CallApp, bundleID: String, started: Date = Date(), event: CalendarEvent? = nil) {
        self.id = id
        self.app = app
        self.bundleID = bundleID
        self.started = started
        self.event = event
    }

    /// The app whose audio to record: the browser when the call runs in one, even if its
    /// calendar link names Teams or Zoom.
    public var captureApp: String {
        CallApp.from(bundleID: bundleID) == .browser ? CallApp.browser.id : app.id
    }

    /// "Weekly sync (Teams)", or "Teams call".
    public var title: String {
        if let event { return event.title }
        return app == .browser ? "Call in the browser" : "\(app.name) call"
    }
}

/// Turns "which apps are using the microphone" into calls that start and end. A call starts
/// once a call app has held the microphone for `startAfter`, and ends once it has let go for
/// `endAfter`, so a quick device check or a moment's gap doesn't count (PLAN.md §6).
public struct CallDetector: Sendable {
    public enum Change: Sendable, Equatable {
        case started(DetectedCall)
        case ended(DetectedCall)
    }

    public var startAfter: TimeInterval
    public var endAfter: TimeInterval
    public private(set) var call: DetectedCall?
    private var heldSince: [String: Date] = [:]
    private var releasedAt: Date?

    public init(startAfter: TimeInterval = 1.5, endAfter: TimeInterval = 3) {
        self.startAfter = startAfter
        self.endAfter = endAfter
    }

    /// Ends the current call at once, such as when detection is turned off.
    public mutating func reset() -> DetectedCall? {
        defer {
            call = nil
            heldSince = [:]
            releasedAt = nil
        }
        return call
    }

    /// Feeds one look at the microphone's users and the calendar; returns what changed.
    public mutating func update(micUsers: Set<String>, events: [CalendarEvent], now: Date) -> [Change] {
        let calls = micUsers.compactMap { bundleID in CallApp.from(bundleID: bundleID).map { (bundleID, $0) } }
        for (bundleID, _) in calls where heldSince[bundleID] == nil { heldSince[bundleID] = now }
        heldSince = heldSince.filter { bundleID, _ in micUsers.contains(bundleID) }

        if let current = call {
            if heldSince[current.bundleID] != nil || calls.contains(where: { $0.1 == current.app }) {
                releasedAt = nil
                // A meeting that runs past its calendar slot stays one call (Q6, your call): it ends
                // only when the app lets go of the microphone, never because the next event began.
                return []
            }
            let released = releasedAt ?? now
            releasedAt = released
            guard now.timeIntervalSince(released) >= endAfter else { return [] }
            call = nil
            releasedAt = nil
            return [.ended(current)]
        }

        // A dedicated call app wins over a browser that also has the microphone.
        let ready = calls.filter { now.timeIntervalSince(heldSince[$0.0] ?? now) >= startAfter }
        guard let (bundleID, app) = ready.min(by: { ($0.1 == .browser ? 1 : 0, $0.0) < ($1.1 == .browser ? 1 : 0, $1.0) }) else { return [] }
        let event = Self.match(app, events: events, now: now)
        let resolved = app == .browser ? (event?.app ?? .browser) : app
        let started = heldSince[bundleID] ?? now
        let detected = DetectedCall(
            id: "call_" + MeetingNote.makeID(at: started).dropFirst(4), app: resolved, bundleID: bundleID, started: started, event: event)
        call = detected
        return [.started(detected)]
    }

    /// The event this call most likely is: one happening now (give or take 10 minutes) whose
    /// link opens this app, or for a browser, any meeting link a browser opens.
    static func match(_ app: CallApp, events: [CalendarEvent], now: Date) -> CalendarEvent? {
        let current = events.filter { $0.start.addingTimeInterval(-600) <= now && now <= $0.end.addingTimeInterval(600) }
        let fits = current.filter { event in
            guard let linked = event.app else { return false }
            return app == .browser ? [.meet, .zoom, .teams, .webex].contains(linked) : linked == app
        }
        return (fits.isEmpty ? current.filter { $0.link == nil && app != .browser } : fits)
            .min { abs($0.start.timeIntervalSince(now)) < abs($1.start.timeIntervalSince(now)) }
    }
}

/// What to do when a call starts (`meetings.detection` in `config.json`).
public enum CallRule: String, Codable, Sendable, CaseIterable {
    case auto, ask, never
}

public struct CallDecision: Equatable, Sendable {
    public enum Action: String, Sendable { case record, ask, ignore }
    public var action: Action
    public var reason: String
}

extension MindoraConfig.Detection {
    /// The rule for this call: the app's own rule, except that calendar meetings may record
    /// on their own when you've turned that on.
    public func decide(_ call: DetectedCall) -> CallDecision {
        guard enabled else { return CallDecision(action: .ignore, reason: "call detection is off") }
        let rule = rules[call.app.id] ?? .ask
        if rule == .never { return CallDecision(action: .ignore, reason: "you chose never to record \(call.app.name) calls") }
        if rule == .auto { return CallDecision(action: .record, reason: "you chose to record \(call.app.name) calls automatically") }
        if autoRecordCalendarMeetings, call.event?.link != nil {
            return CallDecision(action: .record, reason: "it's a calendar meeting, and those record automatically")
        }
        return CallDecision(action: .ask, reason: "asking before recording")
    }
}
