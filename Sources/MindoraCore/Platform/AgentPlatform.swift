import Foundation

// What the agent's Mac tools need from the system (M4.2), implemented in MindoraPlatform.

/// Files: Spotlight, the Trash, Finder tags and windows, archives.
public protocol AgentFileServices: Sendable {
    /// Files under `folder` whose name or text matches `query` (Spotlight), at most `limit`, leaving
    /// out hidden folders and those under `excluding` before counting.
    func search(_ query: String, in folder: URL, excluding: [URL], limit: Int) async throws -> [URL]
    /// Moves `url` to the Trash; returns where it is there.
    func trash(_ url: URL) throws -> URL
    func tags(of url: URL) throws -> [String]
    func setTags(_ tags: [String], on url: URL) throws
    /// Selects the files in a Finder window.
    func reveal(_ urls: [URL]) async
    /// Zips `items` (one folder or several files) into `output`.
    func zip(_ items: [URL], to output: URL) async throws
}

/// Converting and reading documents, images and media.
public protocol AgentConverting: Sendable {
    func imagesToPDF(_ images: [URL], output: URL) async throws
    func mergePDFs(_ pdfs: [URL], output: URL) async throws
    /// The pages of `pdf` (1-based, inclusive) into one file per range.
    func splitPDF(_ pdf: URL, ranges: [ClosedRange<Int>], outputs: [URL]) async throws
    func pageCount(of pdf: URL) async throws -> Int
    func compressPDF(_ pdf: URL, output: URL) async throws
    /// To "jpg" or "png", scaled down so neither side passes `maxPixels` when given.
    func convertImage(_ image: URL, format: String, maxPixels: Int?, output: URL) async throws
    /// The text in an image (OCR, on this Mac).
    func recognizeText(in image: URL) async throws -> String
    /// The text of a PDF, DOCX, RTF, HTML or other document.
    func extractText(from file: URL) async throws -> String
    /// A document's text by page (PDF), slide (PPTX), sheet (XLSX) or as one page (the rest; an
    /// image's is its OCR), and which of those it is: "page", "slide" or "sheet" (M4.3).
    func extractPages(from file: URL) async throws -> (pages: [String], unit: String)
    func markdownToPDF(_ markdown: String, output: URL) async throws
    /// Audio to "m4a", video to "mp4".
    func transcode(_ media: URL, format: String, output: URL) async throws
}

/// One running app.
public struct AgentRunningApp: Sendable, Equatable, Codable {
    public var name: String
    public var bundleID: String?
    public var frontmost: Bool

    public init(name: String, bundleID: String?, frontmost: Bool) {
        self.name = name
        self.bundleID = bundleID
        self.frontmost = frontmost
    }
}

/// Battery, power, Wi-Fi and volume now.
public struct AgentSystemStatus: Sendable, Equatable {
    /// 0–100; nil without a battery.
    public var battery: Int?
    public var charging: Bool?
    public var onBattery: Bool?
    /// The network's name; nil when not connected or macOS won't say.
    public var wifi: String?
    public var wifiOn: Bool?
    /// 0–100.
    public var volume: Int?
    public var muted: Bool?

    public init(battery: Int? = nil, charging: Bool? = nil, onBattery: Bool? = nil, wifi: String? = nil, wifiOn: Bool? = nil, volume: Int? = nil, muted: Bool? = nil) {
        self.battery = battery
        self.charging = charging
        self.onBattery = onBattery
        self.wifi = wifi
        self.wifiOn = wifiOn
        self.volume = volume
        self.muted = muted
    }
}

/// Apps, the clipboard, the screen, the camera and the system.
public protocol AgentSystemServices: Sendable {
    func runningApps() async -> [AgentRunningApp]
    /// Opens or brings forward an app by name or bundle id; returns its name.
    func openApp(_ app: String) async throws -> String
    /// Quits a running app by name or bundle id; returns its name.
    func quitApp(_ app: String) async throws -> String
    func openURL(_ url: URL) async throws
    func clipboardText() async -> String?
    func setClipboardText(_ text: String) async
    /// The text on the main display (OCR).
    func screenText() async throws -> String
    /// A screenshot of the main display, as PNG.
    func screenshot(to output: URL) async throws
    /// A still from the camera, as JPEG.
    func cameraStill(to output: URL) async throws
    func status() async -> AgentSystemStatus
    /// 0–100.
    func setVolume(_ percent: Int) async throws
    /// Opens an app only by its exact name or bundle id ("Teams" for Microsoft Teams too), never
    /// the first whose name starts that way: the voice fast path (M5.1), which has no approval.
    func openApp(exactly app: String) async throws -> String
}

extension AgentSystemServices {
    public func openApp(exactly app: String) async throws -> String { throw AgentToolError("no app called \(app)") }
}

// MARK: - M4.2b

/// One calendar event, for the agent.
public struct AgentCalendarEvent: Sendable, Equatable {
    public var id: String
    public var title: String
    public var start: Date
    public var end: Date
    public var allDay: Bool
    public var calendar: String?
    public var location: String?

    public init(id: String, title: String, start: Date, end: Date, allDay: Bool = false, calendar: String? = nil, location: String? = nil) {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
        self.allDay = allDay
        self.calendar = calendar
        self.location = location
    }
}

/// One contact, for the agent.
public struct AgentContact: Sendable, Equatable {
    public var name: String
    public var phones: [String]
    public var emails: [String]
    public var organization: String?

    public init(name: String, phones: [String] = [], emails: [String] = [], organization: String? = nil) {
        self.name = name
        self.phones = phones
        self.emails = emails
        self.organization = organization
    }
}

/// Reminders, Calendar and Contacts. Each asks macOS for access the first time.
public protocol AgentPersonalData: Sendable {
    /// Open reminders, soonest first; `list` keeps one list.
    func reminders(list: String?) async throws -> [ReminderItem]
    /// Returns the new reminder's id.
    func addReminder(title: String, due: DateComponents?, list: String?, notes: String?) async throws -> String
    func setReminderDone(id: String, done: Bool) async throws
    func removeReminder(id: String) async throws
    func events(from start: Date, to end: Date) async throws -> [AgentCalendarEvent]
    /// Returns the new event's id. Never with attendees, so no invitation is sent.
    func addEvent(title: String, start: Date, end: Date, allDay: Bool, calendar: String?, location: String?, notes: String?) async throws -> String
    func removeEvent(id: String) async throws
    func contacts(matching query: String, limit: Int) async throws -> [AgentContact]
}

/// Sending messages: always previewed and confirmed by you first.
public protocol AgentMessaging: Sendable {
    /// WhatsApp Desktop: opens the chat with `phone` (digits, country code first) with `text`, checks
    /// the chat's header names `expected` (a name, or the number's last digits), presses Send and
    /// checks it went. Returns what it saw. Throws, sending nothing, when the header doesn't match.
    func sendWhatsApp(phone: String, text: String, expected: [String]) async throws -> String
    /// Messages, to a phone number or an email address.
    func sendMessage(to handle: String, text: String) async throws
    /// A new email in your mail app, filled in and never sent.
    func draftEmail(to: [String], cc: [String], subject: String, body: String) async throws
}

/// Shortcuts, AppleScript or JavaScript, and a shell in a sandbox.
public protocol AgentAutomation: Sendable {
    func shortcuts() async throws -> [String]
    /// Runs a shortcut with optional text input; returns its text output.
    func runShortcut(_ name: String, input: String?) async throws -> String
    /// Runs a script; returns its result.
    func runScript(_ source: String, javaScript: Bool) async throws -> String
    /// Runs `command` with no network, writing only in `folder` (and a temporary folder), never
    /// reading ~/Library, hidden folders in your home or `blocked`. Returns its output and exit status.
    func runShell(_ command: String, folder: URL, blocked: [URL]) async throws -> (output: String, status: Int32)
}
