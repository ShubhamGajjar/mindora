import AppKit
import MindoraCore
import SwiftUI

/// The gallery's sample data (D10): a song, a day's calendar, shelf files and a meeting's lines,
/// over throwaway services in a temporary folder. Nothing personal.
@MainActor
final class GallerySamples {
    let hub: HubModel
    let shell: ShellModel

    private init(hub: HubModel, shell: ShellModel) {
        self.hub = hub
        self.shell = shell
    }

    /// The Notch section's preview (B15): one set per run, its song paused so nothing on the page
    /// moves at rest (B's idle budget).
    private static var forPreview: GallerySamples?

    static func preview() async throws -> GallerySamples {
        if let forPreview { return forPreview }
        let samples = try await make(playing: false)
        forPreview = samples
        return samples
    }

    static func make(playing: Bool = true) async throws -> GallerySamples {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-gallery-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let config = try ConfigStore(url: folder.appending(path: "config.json")) {
            var config = MindoraConfig()
            config.vault.path = folder.appending(path: "Vault").path
            return config
        }
        let store = try Store.inMemory()
        let events = EventBus()
        let service = MeetingService(
            store: store, config: config, events: events, jobs: JobQueue(store: store, events: events),
            meetingsFolder: folder.appending(path: "meetings"),
            makeRecorder: { _, _, _, _, _ in fatalError("The gallery shows a sample recording; it never records.") },
            summarizer: { _, _, _ in throw ChatClientError.unreachable("the gallery has no model") })
        let meetings = MeetingModel(service: service)
        let shell = ShellModel(config: config)
        // Files on the shelf: empty, named as a person's might be.
        let shelfFolder = folder.appending(path: "Shelf", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: shelfFolder, withIntermediateDirectories: true)
        let files = ["Q1 Roadmap.pdf", "Design review.key", "Budget 2027.xlsx", "Launch notes.md"].map { shelfFolder.appending(path: $0) }
        for file in files { FileManager.default.createFile(atPath: file.path, contents: Data()) }
        let shelfStore = ShelfStore(file: folder.appending(path: "shelf.json"))
        _ = await shelfStore.add(files)
        let hub = HubModel(
            meetings: meetings, shell: shell, media: SampleMedia(playing: playing), calendar: SampleCalendar(), shelfStore: shelfStore, config: config)
        hub.setShown(true)
        try? await Task.sleep(for: .milliseconds(300))  // The shelf and now playing load.
        return GallerySamples(hub: hub, shell: shell)
    }

    /// A notch's state, as on a MacBook with a camera notch; with the hub or without.
    func notch(hub withHub: Bool = true) -> NotchState {
        let state = NotchState()
        state.notchWidth = 185
        state.notchHeight = 32
        state.isReal = true
        if withHub { state.hub = hub }
        return state
    }

    // MARK: Activities

    static func recordingActivity(since: Date) -> Activity {
        Activity(
            id: "meeting", kind: .recording, title: "Design review", detail: "Priya: Can we lock the Q1 roadmap today?", started: since,
            symbol: "record.circle.fill",
            actions: [ActivityAction(id: "pause", title: "Pause"), ActivityAction(id: "stop", title: "Stop", isPrimary: true)], badge: "Teams")
    }

    static let callActivity = Activity(
        id: "call.sample", kind: .approval, title: "Teams call detected", detail: "Design review · 4 people", symbol: "phone.fill",
        actions: [ActivityAction(id: "dismiss", title: "Not now"), ActivityAction(id: "record", title: "Record", isPrimary: true)], badge: "Teams")

    static let transcript: [TranscriptSegment] = [
        TranscriptSegment(speaker: .them, start: 742, end: 746, text: "Can we lock the Q1 roadmap today?", name: "Priya Sharma"),
        TranscriptSegment(speaker: .me, start: 747, end: 751, text: "Yes, if design signs off on the onboarding flow."),
        TranscriptSegment(speaker: .them, start: 752, end: 757, text: "Review ko Thursday pe shift karte hain, theek hai?", name: "Raj Mehta"),
        TranscriptSegment(speaker: .me, start: 758, end: 760, text: "Theek hai, Thursday afternoon."),
    ]

    // MARK: Autocomplete

    static let suggestionDisplay = SuggestionDisplay(
        text: " revised deck by Friday", caret: nil, fieldFrame: nil, placement: .mirror, lead: "Thanks for the notes, I'll send the",
        wordKey: "Tab", allKey: "`")

    static let spellingDisplay = SuggestionDisplay(
        text: "receive", caret: nil, fieldFrame: nil, placement: .mirror, spelling: SpellingDisplay(word: "recieve", fix: "receive"),
        wordKey: "Tab", allKey: "`", wordArmed: true, allArmed: false)

    static func toolbar(_ selection: GalleryToolbarModel.Selection, state: SelectionToolbarDisplay.State) -> SelectionToolbarDisplay {
        switch selection {
        case .word:
            SelectionToolbarDisplay(caret: nil, fieldFrame: nil, selected: "move", kind: .word, actions: [], synonyms: ["shift", "push", "reschedule", "bump"])
        case .sentence:
            SelectionToolbarDisplay(
                caret: nil, fieldFrame: nil, selected: "can we move the review to thursday afternoon", kind: .text,
                actions: [.rewrite, .casual, .formal, .shorter, .fix], state: state)
        }
    }
}

/// A song playing in Music, with a drawn cover.
struct SampleMedia: MediaControl {
    var playing = true

    func current() async -> NowPlaying? {
        var playing = NowPlaying(
            app: "music", title: "Midnight Drive", artist: "The Coast Lines", album: "Night Roads", duration: 214, position: 71, isPlaying: playing,
            artwork: await MainActor.run { SampleMedia.cover() })
        playing.appTitle = "Music"
        return playing
    }

    func send(_ command: MediaCommand, to app: String) async {}

    /// A square cover: dusk colours and a road line.
    @MainActor static func cover() -> Data? {
        let size = NSSize(width: 300, height: 300)
        let image = NSImage(size: size, flipped: false) { rect in
            NSGradient(colors: [NSColor(red: 0.98, green: 0.55, blue: 0.36, alpha: 1), NSColor(red: 0.45, green: 0.2, blue: 0.55, alpha: 1)])?
                .draw(in: rect, angle: -70)
            NSColor(white: 1, alpha: 0.85).setFill()
            NSBezierPath(ovalIn: NSRect(x: 190, y: 170, width: 70, height: 70)).fill()
            let road = NSBezierPath()
            road.move(to: NSPoint(x: 0, y: 40))
            road.curve(to: NSPoint(x: 300, y: 120), controlPoint1: NSPoint(x: 120, y: 10), controlPoint2: NSPoint(x: 200, y: 160))
            road.lineWidth = 14
            NSColor(white: 0.08, alpha: 0.7).setStroke()
            road.stroke()
            return true
        }
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .png, properties: [:])
    }
}

/// Today's calls and reminders.
struct SampleCalendar: CalendarProvider {
    func events(from start: Date, to end: Date) async -> [CalendarEvent] {
        let today = Calendar.current.startOfDay(for: Date())
        func at(_ hour: Double) -> Date { today.addingTimeInterval(hour * 3600) }
        let now = Date()
        // Times around now, so they're upcoming whenever the gallery runs.
        let base = max(now, at(9))
        return [
            CalendarEvent(
                id: "e1", title: "Design review", start: base.addingTimeInterval(25 * 60), end: base.addingTimeInterval(85 * 60),
                attendees: ["Priya Sharma", "Raj Mehta"], link: "https://teams.microsoft.com/l/meetup-join/sample"),
            CalendarEvent(
                id: "e2", title: "1:1 meeting", start: base.addingTimeInterval(150 * 60), end: base.addingTimeInterval(180 * 60),
                attendees: ["Priya Sharma"], link: "https://zoom.us/j/000000"),
            CalendarEvent(id: "e3", title: "Gym", start: base.addingTimeInterval(300 * 60), end: base.addingTimeInterval(360 * 60)),
        ].filter { $0.end > start && $0.start < end }
    }

    func reminders(from start: Date, to end: Date, overdue: Bool) async -> [ReminderItem] { [] }
}
