@preconcurrency import AVFoundation
import AppKit
import Foundation
import MindoraCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// The tabs of the open notch (M1.8).
public enum HubTab: String, CaseIterable, Sendable {
    case meeting, home, shelf

    var title: String {
        switch self {
        case .meeting: "Meeting"
        case .home: "Home"
        case .shelf: "Shelf"
        }
    }

    /// The tabs the hub shows (D7, N1): Meeting always (the recording, or Record and today's
    /// calls), then Home and Shelf where they're on. With both off (a hand edit), Home.
    static func visible(home: Bool, shelf: Bool) -> [HubTab] {
        var tabs: [HubTab] = [.meeting]
        if home || !shelf { tabs.append(.home) }
        if shelf { tabs.append(.shelf) }
        return tabs
    }
}

/// What the notch hub shows: the meeting while recording, now playing, the calendar, the shelf
/// and the camera mirror. It replaces the Boring Notch features you use.
@Observable
public final class HubModel {
    /// Never a tab that's switched off: any change lands on a shown one (D7 review).
    public var tab = HubTab.home {
        didSet { if !visibleTabs.contains(tab), let first = visibleTabs.first { tab = first } }
    }
    /// What the hub shows now: the chosen tab, or the first shown one if it was just switched off or
    /// a recording ended.
    var shownTab: HubTab { visibleTabs.contains(tab) ? tab : visibleTabs.first ?? .home }
    public private(set) var nowPlaying: NowPlaying? {
        didSet {
            nowPlayingReadAt = Date()
            updateListening()
            updatePalette()
        }
    }
    /// The album art's colours for the player (N3): from the artwork's bytes, or fetched once per
    /// track from its address (Spotify and Music read by script give only an address; review fix).
    private(set) var artPalette: ArtPalette?
    @ObservationIgnored private var paletteKey: String?
    @ObservationIgnored private var paletteFetch: Task<Void, Never>?
    /// The playing app's sound for the visualizer's bars (N1 fix, 2026-12-20): only while the hub is
    /// open (the one place the bars show), a track plays, the bars may follow the sound and Mindora
    /// may record system audio. Nil, the bars only move.
    public private(set) var playbackLevels: PlaybackLevels?
    /// The app being listened to, if any.
    @ObservationIgnored private var listeningTo: String?
    /// Tracks whose tap heard only silence for `silenceGrace` (system audio recording turned off
    /// since, or a muted player): not listened to again this launch, so macOS's recording indicator
    /// doesn't come on for nothing each time the hub opens (review).
    @ObservationIgnored private var silentTracks: Set<String> = []
    @ObservationIgnored private var silenceCheck: Task<Void, Never>?
    @ObservationIgnored var silenceGrace: Duration = .seconds(4)
    /// When `nowPlaying` was read: the seek bar moves on from its position between reads.
    @ObservationIgnored private(set) var nowPlayingReadAt = Date()
    /// The visualizer is on (N1): bars beside the track in the hub's now-playing card. Music never
    /// opens the notch's ears (the user's ask, 2026-12-20).
    var visualizerOn: Bool { shell.isOn(.visualizer) }
    /// Now playing reads any app, not just Spotify and Music (N1).
    var anyAppOn: Bool { shell.isOn(.nowPlayingAnyApp) }
    public private(set) var events: [CalendarEvent] = []
    /// The day the notch's calendar shows (start of day), and its events, earliest first.
    public private(set) var selectedDay = Calendar.current.startOfDay(for: Date())
    public private(set) var dayEvents: [CalendarEvent] = []
    /// The chosen day's open reminders (and, today, overdue ones), earliest due first.
    public private(set) var dayReminders: [ReminderItem] = []
    /// Whether reminders can be read: nil until macOS has asked.
    public private(set) var remindersAllowed: Bool? = false
    /// The day the calendar last opened on, to notice midnight passing.
    private var shownToday = Calendar.current.startOfDay(for: Date())
    public private(set) var shelf: [ShelfItem] = []
    public var mirror = false
    /// A line about the last thing done, such as "Added to Inbox", shown briefly.
    public private(set) var notice: String?
    /// The question asked from the hub and its answer (N1): anything (with the meeting so far while
    /// recording), or a file.
    public private(set) var question: HubQuestion?
    /// The Assistant's conversation: a file's question goes there, so it can carry on in the window.
    @ObservationIgnored public weak var assistant: AssistantChatModel?
    /// The notch's features (N1): the battery's level shows in the hub while that's on.
    @ObservationIgnored public weak var features: NotchFeatures?

    let meetings: MeetingModel
    let shell: ShellModel
    private let media: (any MediaControl)?
    private let meter: (any PlaybackMeter)?
    /// Whether Mindora may record system audio now; never asks (that happens on the first call).
    private let canListen: @MainActor () -> Bool
    private let calendar: (any CalendarProvider)?
    private let shelfStore: ShelfStore
    private let config: ConfigStore
    private var polling: Task<Void, Never>?
    /// The polling loop, asleep while the notch is closed until it opens again.
    @ObservationIgnored private var openWaiter: CheckedContinuation<Void, Never>?
    private var eventsLoaded = Date.distantPast
    /// The hub is open: now playing is read more often.
    private var isOpen = false

    public init(
        meetings: MeetingModel, shell: ShellModel, media: (any MediaControl)?, calendar: (any CalendarProvider)?, shelfStore: ShelfStore,
        config: ConfigStore, meter: (any PlaybackMeter)? = nil, canListen: @escaping @MainActor () -> Bool = { false }
    ) {
        self.meetings = meetings
        self.shell = shell
        self.media = media
        self.meter = meter
        self.canListen = canListen
        self.calendar = calendar
        self.shelfStore = shelfStore
        self.config = config
        Task { [weak self] in
            guard let self else { return }
            self.shelf = await shelfStore.items
        }
        followListeningInputs()
        // A calendar or reminder list ticked or unticked in the Notch section: the day reloads (N3).
        shell.onCalendarsChange = { [weak self] in
            guard let self else { return }
            Task { await self.refreshEvents() }
        }
    }

    private func updatePalette() {
        guard let playing = nowPlaying else {
            paletteKey = nil
            paletteFetch?.cancel()
            if artPalette != nil { artPalette = nil }
            return
        }
        let key = "\(playing.app)|\(playing.title)|\(playing.artist ?? "")|\(playing.artwork?.count ?? 0)|\(playing.artworkURL?.absoluteString ?? "")"
        guard key != paletteKey else { return }
        paletteKey = key
        paletteFetch?.cancel()
        if playing.artwork != nil {
            artPalette = ImageCaches.palette(for: playing)
            return
        }
        artPalette = nil
        guard let url = playing.artworkURL, url.scheme == "https" || url.isFileURL else { return }
        paletteFetch = Task { [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: url), !Task.isCancelled else { return }
            let palette = await Task.detached(priority: .utility) {
                NSImage(data: data)?.cgImage(forProposedRect: nil, context: nil, hints: nil).flatMap(ArtPalette.from)
            }.value
            guard let self, self.paletteKey == key else { return }
            self.artPalette = palette
        }
    }

    /// Whether a hub notch is on screen: now playing is polled only then, so no player is asked
    /// (and no Automation prompt shows) on a Mac without the hub.
    func setShown(_ shown: Bool) {
        if shown, polling == nil {
            startPolling()
        } else if !shown, let task = polling {
            task.cancel()
            wakePolling()
            polling = nil
            nowPlaying = nil
        }
    }

    /// Wakes the polling loop: the notch opened, or the loop is ending.
    private func wakePolling() {
        openWaiter?.resume()
        openWaiter = nil
    }

    // MARK: Open and close

    /// The notch opened: start on the meeting while recording, else where it was.
    func opened() {
        isOpen = true
        updateListening()
        // A file moved or deleted since (dragged out with Move, say) leaves the shelf (review fix:
        // the drag's own end can arrive after the hub closed, or not at all).
        Task { shelf = await shelfStore.pruneMissing() }
        // The calendar always opens on today, whichever day was picked last (the user's ask,
        // 2026-12-20); a new day since it was last shown also reloads the next two days' calls.
        let today = Calendar.current.startOfDay(for: Date())
        if today != shownToday {
            shownToday = today
            eventsLoaded = .distantPast
        }
        if selectedDay != today {
            selectedDay = today
            dayEvents = []
            dayReminders = []
            // Within the minute `refreshEvents` waits, today's list loads on its own.
            if Date().timeIntervalSince(eventsLoaded) <= 60 { Task { await loadDay(today) } }
        }
        // A recording opens on its Meeting tab; otherwise Home (or Shelf, with Home off), even if
        // Meeting was last shown: Meeting is for while a call is on (the user's ask, N1).
        if meetings.isRecording {
            tab = .meeting
        } else if tab == .meeting || !visibleTabs.contains(tab) {
            tab = visibleTabs.first { $0 != .meeting } ?? .home
        }
        wakePolling()
        if Date().timeIntervalSince(eventsLoaded) > 60 { Task { await refreshEvents() } }
    }

    func closed() {
        isOpen = false
        mirror = false
        updateListening()
    }

    // MARK: The visualizer's sound

    /// Whether the bars should follow the sound now. Low Power and Reduce Motion keep them still,
    /// so nothing is tapped then either.
    var wantsListening: Bool {
        guard meter != nil, isOpen, visualizerOn, shell.visualizerSound, let playing = nowPlaying, playing.isPlaying,
            !silentTracks.contains(Self.trackKey(playing)), !MotionTierModel.shared.tier.isStill
        else { return false }
        // The permission is asked of macOS only to start (it's a call to its privacy service), not
        // on every read of now playing; a revoke while listening only brings silence.
        return listeningTo == playing.app || canListen()
    }

    private static func trackKey(_ playing: NowPlaying) -> String { "\(playing.app)\n\(playing.title)" }

    /// Starts, moves or stops the tap to match `wantsListening`: called when the hub opens or
    /// closes, whenever now playing is read, and when a switch or the motion tier changes.
    func updateListening() {
        let app = wantsListening ? nowPlaying?.app : nil
        guard app != listeningTo else { return }
        listeningTo = app
        silenceCheck?.cancel()
        silenceCheck = nil
        guard let app, let meter else {
            meter?.stop()
            playbackLevels = nil
            return
        }
        let levels = meter.start(app: app)
        playbackLevels = levels
        let grace = silenceGrace
        silenceCheck = Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled, let self, self.playbackLevels === levels, !levels.receivedSound else { return }
            if let playing = self.nowPlaying { self.silentTracks.insert(Self.trackKey(playing)) }
            self.updateListening()
        }
    }

    /// Re-checks `wantsListening` whenever the visualizer's switches or the motion tier change, so
    /// turning them off (or Low Power Mode coming on) stops the tap at once, not when the hub
    /// next closes (review).
    private func followListeningInputs() {
        withObservationTracking {
            _ = shell.visualizerSound
            _ = shell.features
            _ = MotionTierModel.shared.tier
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.updateListening()
                self?.followListeningInputs()
            }
        }
    }

    /// Now playing every 2 s while the notch is open; closed, nothing shows it (music never opens
    /// the ears, 2026-12-20), so the loop sleeps until the notch opens. While no player runs it
    /// waits for an app to launch instead (Q1, R4 4.2): nothing can be playing until one does.
    private func startPolling() {
        let changes = media?.playerChanges()
        polling = Task { [weak self] in
            var launches = changes?.makeAsyncIterator()
            while !Task.isCancelled {
                guard let self else { return }
                if !self.isOpen {
                    // `opened()` (or `setShown(false)`, which cancels this task) resumes it.
                    await withCheckedContinuation { self.openWaiter = $0 }
                    continue
                }
                await self.refreshNowPlaying()
                if launches != nil, let media = self.media, !(await media.playerRunning()) {
                    // Cancelling the task ends this wait too.
                    guard await launches?.next() != nil else { return }
                    continue
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func refreshNowPlaying() async {
        guard let media else { return }
        let current = await media.current()
        guard current != nowPlaying else { return }
        nowPlaying = current
    }

    /// Moves the track to `seconds` (the seek bar, N1), then reads it again.
    func seek(to seconds: Double) {
        guard let media, let app = nowPlaying?.app else { return }
        Task {
            await media.seek(to: seconds, in: app)
            try? await Task.sleep(for: .milliseconds(300))
            await refreshNowPlaying()
        }
    }

    /// The playing track's position now: the last read, moved on while it plays.
    func position(at date: Date) -> Double? {
        guard let playing = nowPlaying, let position = playing.position else { return nil }
        let moved = playing.isPlaying ? max(0, date.timeIntervalSince(nowPlayingReadAt)) : 0
        return min(playing.duration ?? .infinity, position + moved)
    }

    func send(_ command: MediaCommand) {
        guard let media, let app = nowPlaying?.app else { return }
        Task {
            await media.send(command, to: app)
            try? await Task.sleep(for: .milliseconds(300))
            await refreshNowPlaying()
        }
    }

    // MARK: Calendar

    func refreshEvents() async {
        guard let calendar else { return }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = .current
        let now = Date()
        let end = gregorian.date(byAdding: .day, value: 2, to: gregorian.startOfDay(for: now)) ?? now.addingTimeInterval(172_800)
        events = CalendarFilter.visible(await calendar.events(from: now.addingTimeInterval(-15 * 60), to: end), hidden: shell.hiddenCalendars)
            .filter { $0.end > now }
            .sorted { $0.start < $1.start }
        eventsLoaded = Date()
        await loadDay(selectedDay)
    }

    /// The days the calendar strip offers: a week back and two weeks ahead.
    var days: [Date] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        return (-7...14).compactMap { calendar.date(byAdding: .day, value: $0, to: today) }
    }

    func selectDay(_ day: Date) {
        selectedDay = Calendar.current.startOfDay(for: day)
        Task { await loadDay(selectedDay) }
    }

    private func loadDay(_ day: Date) async {
        guard let calendar else { return }
        let end = Calendar.current.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400)
        // All-day events too (N3: birthdays, holidays), first; only the calendars you ticked.
        let found = CalendarFilter.visible(await calendar.events(from: day, to: end, includeAllDay: true), hidden: shell.hiddenCalendars)
            .sorted { ($0.isAllDay == true ? 0 : 1, $0.start) < ($1.isAllDay == true ? 0 : 1, $1.start) }
        // Today also lists what's overdue, so nothing slips past midnight unseen.
        let reminders = CalendarFilter.visible(
            await calendar.reminders(from: day, to: end, overdue: Calendar.current.isDateInToday(day)), hidden: shell.hiddenReminderLists)
        remindersAllowed = calendar.remindersAllowed
        if day == selectedDay {
            dayEvents = found
            dayReminders = reminders
        }
    }

    /// Asks macOS for Reminders access (from the notch's prompt), then shows them.
    func allowReminders() {
        guard let calendar else { return }
        Task {
            _ = await calendar.requestReminders()
            remindersAllowed = calendar.remindersAllowed
            await loadDay(selectedDay)
        }
    }

    /// Ticks a reminder off right away, and puts it back if Reminders refuses. A ticked one
    /// leaves the list after a moment, as in Reminders.
    func toggleReminder(_ id: ReminderItem.ID) {
        guard let calendar, let index = dayReminders.firstIndex(where: { $0.id == id }) else { return }
        let done = !dayReminders[index].isCompleted
        dayReminders[index].isCompleted = done
        Task {
            if await !calendar.setReminder(id, completed: done) {
                if let i = dayReminders.firstIndex(where: { $0.id == id }) { dayReminders[i].isCompleted = !done }
                return
            }
            guard done else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if let i = dayReminders.firstIndex(where: { $0.id == id }), dayReminders[i].isCompleted {
                withAnimation(MotionTierModel.shared.tier.travel) { _ = dayReminders.remove(at: i) }
            }
        }
    }

    /// Opens the event's call link and starts recording it, named after the event.
    func joinAndRecord(_ event: CalendarEvent) {
        guard let link = event.link, let url = URL(string: link) else { return }
        NSWorkspace.shared.open(url)
        // Teams, Zoom and Webex links open their app, where the call's sound plays, even though
        // the browser opens the https link first; Meet (and unknown links) run in the browser.
        let native = ["teams": "com.microsoft.teams2", "zoom": "us.zoom.xos", "webex": "com.cisco.webexmeetingsapp"]
        let opener = NSWorkspace.shared.urlForApplication(toOpen: url).flatMap { Bundle(url: $0)?.bundleIdentifier } ?? "com.apple.Safari"
        let app = event.app ?? .browser
        let call = DetectedCall(app: app, bundleID: native[app.id] ?? opener, event: event)
        Task { await meetings.start(call: call) }
    }

    /// Record from the hub (moved here from the menu-bar window): records the call that's on,
    /// if Mindora sees one, else the microphone and system sound. Then shows the Meeting tab.
    func record() {
        Task {
            await meetings.start()
            if meetings.isRecording {
                tab = .meeting
            } else if case .failed(let reason) = meetings.phase {
                show(reason)
            }
        }
    }

    // MARK: Ask (N1)

    /// Asks the assistant about a file on the shelf. The agent reads it with its own tools and
    /// rules; the conversation is the Assistant section's, so it can go on there.
    func askAboutFile(_ item: ShelfItem, _ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard let assistant else {
            question = HubQuestion(subject: .file(item.name), text: text, failure: "The assistant isn't available.")
            return
        }
        let turn = assistant.send(HubQuestion.fileTask(path: item.path, question: text), shown: "About \(item.name): \(text)")
        question = HubQuestion(subject: .file(item.name), text: text, turnID: turn)
    }

    /// Asks the Assistant anything from the Meeting tab; while recording, the question carries
    /// what's been said so far, so it answers about the meeting too (the user merged the two,
    /// 2026-12-20). The turn carries on in the Assistant section.
    func askAnything(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard let assistant else {
            question = HubQuestion(subject: .anything, text: text, failure: "The assistant isn't available.")
            return
        }
        let said = meetings.isRecording ? meetings.transcript.filter { !$0.isPartial } : []
        // The chat shows your words; what was said in the meeting goes to the agent as untrusted
        // text, and stays on this Mac (review fix: the transcript could reach a cloud model).
        let turn = assistant.send(HubQuestion.anythingTask(question: text, meeting: said), shown: text, untrusted: !said.isEmpty, localOnly: !said.isEmpty)
        question = HubQuestion(subject: .anything, text: text, turnID: turn)
    }

    /// The answer so far: a file's comes from the Assistant's turn.
    var questionState: HubQuestion? {
        guard var question else { return nil }
        if let id = question.turnID, let turn = assistant?.turn(id) {  // Still found after switching chats (A2).
            question.answer = turn.answer
            question.failure = turn.failure
            question.running = turn.running
        } else if question.turnID != nil {
            // Its turn is gone (long since left): finished, never a spinner for good (review fix).
            question.running = false
            if question.answer == nil, question.failure == nil { question.failure = "The answer is in the Assistant" }
        } else if question.turnID == nil {
            question.running = question.answer == nil && question.failure == nil
        }
        return question
    }

    func dismissQuestion() {
        question = nil
    }

    // MARK: Quick note

    /// Adds a line to the recording's My notes. False, with a notice, when it couldn't be saved,
    /// so the field keeps the text (D1 review).
    func addQuickNote(_ text: String) async -> Bool {
        let added = await meetings.addQuickNote(text)
        show(added ? "Added to My notes" : "Couldn't add the note; it's still in the field")
        return added
    }

    // MARK: Shelf

    /// The tabs shown now (D7).
    var visibleTabs: [HubTab] { HubTab.visible(home: shell.hubHome, shelf: shell.hubShelf) }

    /// Today's calls still to come or under way, for the Meeting tab while nothing records.
    var upcomingCalls: [CalendarEvent] {
        let now = Date()
        let endOfDay = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: now)) ?? now
        return events.filter { $0.link != nil && $0.end > now && $0.start < endOfDay }.sorted { $0.start < $1.start }
    }

    func addToShelf(_ urls: [URL]) {
        // With Shelf off, a dropped file isn't kept where you can't see it (D7 review).
        guard visibleTabs.contains(.shelf) else { return }
        Task {
            shelf = await shelfStore.add(urls)
            tab = .shelf
        }
    }

    func removeFromShelf(_ item: ShelfItem) {
        Task { shelf = await shelfStore.remove(item.id) }
    }

    func airDrop(_ item: ShelfItem) {
        guard let service = NSSharingService(named: .sendViaAirDrop) else { return show("AirDrop isn't available") }
        service.perform(withItems: [item.url])
    }

    /// Every file on the shelf in one AirDrop.
    func airDropAll() {
        guard let service = NSSharingService(named: .sendViaAirDrop) else { return show("AirDrop isn't available") }
        service.perform(withItems: shelf.map(\.url))
    }

    /// Several files in one AirDrop.
    func airDrop(_ items: [ShelfItem]) {
        guard let service = NSSharingService(named: .sendViaAirDrop) else { return show("AirDrop isn't available") }
        service.perform(withItems: items.map(\.url))
    }

    func removeFromShelf(_ ids: Set<String>) {
        Task { shelf = await shelfStore.remove(ids: ids) }
    }

    /// Files dragged out with Move: those no longer where they were (Finder moved them) leave the
    /// shelf. Where they went isn't known, and a copy (another disk, an app) stays. Finder can take
    /// a while (a big file to another disk, a Replace or Keep Both question), so this looks for 15 s;
    /// opening the hub prunes what's gone after that.
    func shelfFilesMovedOut(_ ids: [String]) {
        guard shelf.contains(where: { ids.contains($0.id) }) else { return }
        Task {
            for _ in 0..<30 {
                try? await Task.sleep(for: .milliseconds(500))
                shelf = await shelfStore.pruneMissing()
                if !shelf.contains(where: { ids.contains($0.id) }) { return }
            }
        }
    }

    /// Asks for a folder, then moves or copies `items` into it. Moved files stay on the shelf at
    /// their new place.
    func transfer(_ items: [ShelfItem], move: Bool) {
        guard !items.isEmpty else { return }
        // The notch's panel never activates the app; the folder picker needs it in front.
        NSApp.activate()
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = move ? "Move Here" : "Copy Here"
        panel.message = "\(move ? "Move" : "Copy") \(items.count == 1 ? items[0].name : "\(items.count) files") to…"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        Task {
            let result = await Task.detached { () -> Result<[String: URL], ShelfStore.TransferError> in
                do throws(ShelfStore.TransferError) { return .success(try ShelfStore.transfer(items, to: folder, move: move)) } catch { return .failure(error) }
            }.value
            let done: [String: URL]
            switch result {
            case .success(let all):
                done = all
                show("\(move ? "Moved" : "Copied") \(all.count == 1 ? items[0].name : "\(all.count) files") to \(folder.lastPathComponent)")
            case .failure(let error):
                done = error.done
                show("Couldn't \(move ? "move" : "copy") \(error.name): \(error.reason)")
            }
            if move, !done.isEmpty { shelf = await shelfStore.moved(done) }
        }
    }

    func clearShelf() {
        Task { shelf = await shelfStore.clear() }
    }

    func reveal(_ item: ShelfItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    func addToVault(_ item: ShelfItem) {
        Task {
            guard let vault = Vault(await config.config.vault) else { return show("Choose a vault first, in Mindora's menu") }
            guard vault.problems().isEmpty else { return show("The vault folder isn't there; check Mindora's vault setting") }
            do {
                // Off the main actor: a big file mustn't freeze the notch while it copies.
                let target = try await Task.detached { try ShelfStore.addToVault(item, vault: vault) }.value
                show("Added to \(vault.mainFolder)/Inbox as \(target.lastPathComponent)")
            } catch {
                show("Couldn't add it to the vault: \(error.localizedDescription)")
            }
        }
    }

    private func show(_ text: String) {
        notice = text
        Task {
            try? await Task.sleep(for: .seconds(3))
            if notice == text { notice = nil }
        }
    }
}

// MARK: - Views

/// The open notch: tabs, then the tab's content.
struct HubView: View {
    let hub: HubModel
    let state: NotchState
    /// Shared with the ears, so the mark glides from the left ear into the header (B13).
    var markSpace: Namespace.ID?
    var markState: MindoraMarkState = .idle

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // A prompt with buttons (Record this call?) shows above the tabs, so the hub never
            // hides it; the recording's own Pause and Stop live in the Meeting tab.
            if let prompt = state.stack.top, !prompt.actions.isEmpty, !(prompt.id == "meeting" && hub.shownTab == .meeting) {
                GlassEffectContainer(spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: prompt.symbol).foregroundStyle(prompt.kind == .recording ? .red : .orange)
                        Text(prompt.title).font(.system(size: 12, weight: .semibold))
                        if let detail = prompt.detail { Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1) }
                        Spacer()
                        ActionButtons(actions: prompt.actions, glass: false) { state.onAction?(prompt.id, $0) }
                    }
                }
            }
            // Meeting, Home and Shelf, centred at the top (N1) (plain capsules, no Liquid Glass at the notch since 2026-12-20).
            // The header (B13, BNotchHub): the mark leading, in Mindora's state, having glided down
            // from the ear; Meeting, Home and Shelf centred; battery trailing.
            HubTabBar(tabs: hub.visibleTabs, selected: hub.shownTab) { hub.tab = $0 }
            .frame(maxWidth: .infinity)
            .overlay(alignment: .leading) {
                if let markSpace {
                    MindoraMark(state: markState)
                        .frame(width: MarkSize.hubHeader, height: MarkSize.hubHeader)
                        .matchedGeometryEffect(id: "mark", in: markSpace)
                } else {
                    MindoraMark(state: markState).frame(width: MarkSize.hubHeader, height: MarkSize.hubHeader)
                }
            }
            .overlay(alignment: .trailing) {
                HStack(spacing: 8) {
                    // A volume or brightness key while the hub is open: its level here, since the ears
                    // are covered (review fix).
                    if let level = state.notice, let value = level.level {
                        HStack(spacing: 6) {
                            Image(systemName: level.symbol ?? "speaker.wave.2.fill").font(.system(size: 11))
                            LevelBar(level: value).frame(width: 56)
                        }
                    } else if let notice = hub.notice {
                        Text(notice).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).frame(maxWidth: 110, alignment: .trailing)
                    }
                    if let battery = hub.features?.battery {
                        HStack(spacing: 4) {
                            Text("\(battery.level)%").monospacedDigit()
                            Image(systemName: battery.isCharging ? "battery.100percent.bolt" : NotchFeatures.batterySymbol(battery.level))
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(battery.level <= 20 && !battery.isPluggedIn ? Brand.needsApproval : .secondary)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Battery \(battery.level) percent\(battery.isCharging ? ", charging" : "")")
                    }
                }
            }
            Group {
                switch hub.shownTab {
                case .meeting where hub.meetings.isRecording: MeetingTab(hub: hub, stack: state.stack)
                case .meeting: MeetingIdleTab(hub: hub)
                case .shelf: ShelfTab(hub: hub)
                default: HomeTab(hub: hub)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onDrop(of: [.fileURL], isTargeted: Binding(get: { false }, set: { if $0, hub.visibleTabs.contains(.shelf) { hub.tab = .shelf } })) { providers in
            // Shelf off: the drop is refused, so the file goes back where it came from.
            guard hub.visibleTabs.contains(.shelf) else { return false }
            HubDrop.load(providers) { hub.addToShelf($0) }
            return true
        }
    }
}

enum HubDrop {
    /// The file URLs in a drop.
    static func load(_ providers: [NSItemProvider], then: @escaping @MainActor ([URL]) -> Void) {
        let urls = MutexBox<[URL]>([])
        let group = DispatchGroup()
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                // Finder hands over file reference URLs (/.file/id=…); the shelf keeps the real path,
                // so the file shows and travels under its own name.
                if let url { urls.mutate { $0.append((url as NSURL).filePathURL ?? url) } }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let found = urls.value
            MainActor.assumeIsolated { then(found) }
        }
    }
}

/// A tiny lock box for gathering drop results from callbacks.
nonisolated final class MutexBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.lock(); defer { lock.unlock() }; return stored }
    func mutate(_ change: (inout Value) -> Void) { lock.lock(); change(&stored); lock.unlock() }
}

/// While recording: timer, controls, live captions with the speaker, slides and a quick note.
private struct MeetingTab: View {
    let hub: HubModel
    let stack: ActivityStack
    @State private var note = ""
    /// What the field does with Return: ask (the default, the user's ask, 2026-12-20) or a note.
    @State private var mode = MeetingFieldMode.ask

    var body: some View {
        let meetings = hub.meetings
        let activity = stack.activities.first { $0.id == "meeting" }
        VStack(alignment: .leading, spacing: 8) {
            // A capture problem, in amber, with the button that fixes it (UI5).
            if let problem = meetings.captureProblem {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Brand.needsApproval)
                    Text(problem.bannerTitle).font(.system(size: 11, weight: .semibold)).lineLimit(2)
                    Spacer()
                    HubButton("Fix", tint: Brand.needsApproval) {
                        if let url = URL(string: problem.fix.url) { NSWorkspace.shared.open(url) }
                    }
                    .help(problem.fix.title)
                }
            }
            HStack(spacing: 10) {
                Image(systemName: meetings.isPaused ? "pause.circle.fill" : "record.circle.fill")
                    .foregroundStyle(meetings.isPaused ? .orange : .red)
                // Only the clock ticks each second (Q1), not the whole tab with its text field.
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(activity?.elapsed(at: context.date) ?? (meetings.isPaused ? "Paused" : "Recording"))
                        .font(.title3.monospacedDigit())
                }
                if meetings.slideCount > 0 {
                    Label("\(meetings.slideCount)", systemImage: "rectangle.on.rectangle")
                        .font(.caption).foregroundStyle(.secondary)
                        .help("Slides captured")
                }
                Spacer()
                GlassEffectContainer(spacing: 6) {
                    HStack(spacing: 6) {
                        HubButton(meetings.isPaused ? "Resume" : "Pause") { Task { await meetings.setPaused(!meetings.isPaused) } }
                        HubButton("Stop", primary: true) { Task { await meetings.stop() } }
                    }
                }
            }
            if let question = hub.questionState, question.subject == .anything {
                // The turn lives in the Assistant, where it can carry on.
                HubAnswerView(question: question, openAssistant: true) { hub.dismissQuestion() }
            } else {
            VStack(alignment: .leading, spacing: 3) {
                let lines = Array(meetings.transcript.suffix(2))
                if lines.isEmpty {
                    Text("Listening…").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                    // The current speaker stands out; the line before is dimmer.
                    Text("\(Text(line.displayName).fontWeight(.semibold))  \(line.text)")
                        .foregroundStyle(index == lines.count - 1 ? Color.white : Color.secondary)
                        .font(.system(size: 12))
                        .lineLimit(2)
                }
            }
            }
            HStack(spacing: 6) {
                // Ask or Note from a dropdown, Ask first (the user's ask, 2026-12-20); one field, so
                // the tab keeps its height (N1).
                Menu {
                    ForEach(MeetingFieldMode.allCases, id: \.self) { option in
                        Button { mode = option } label: { Label(option.menuTitle, systemImage: option.symbol) }
                    }
                } label: {
                    Label(mode.title, systemImage: mode.symbol)
                        .labelStyle(.titleAndIcon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.visible)
                .fixedSize()
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(Capsule().fill(.white.opacity(0.18)))
                .help("Choose what Return does: ask, or add a note")
                TextField(mode.prompt, text: $note)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .onSubmit {
                        let sent = note
                        if mode == .ask {
                            hub.askAnything(sent)
                            note = ""
                            return
                        }
                        Task {
                            // Cleared only once saved, and only if nothing new was typed meanwhile.
                            if await hub.addQuickNote(sent), note == sent { note = "" }
                        }
                    }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            // Round ends, as the Assistant's Ask field (the user's ask, 2026-12-21).
            .background(Capsule().fill(.white.opacity(0.1)))
        }
    }
}

/// What the recording Meeting tab's field does with Return.
enum MeetingFieldMode: CaseIterable, Hashable {
    /// Anything, the meeting included: one Ask (the user merged Ask anything and Ask about this
    /// meeting, 2026-12-20).
    case ask
    case note

    /// On the dropdown.
    var title: String {
        switch self {
        case .ask: "Ask"
        case .note: "Note"
        }
    }

    /// In the dropdown's list.
    var menuTitle: String {
        switch self {
        case .ask: "Ask anything (knows this meeting)"
        case .note: "Quick note to My notes"
        }
    }

    var symbol: String {
        switch self {
        case .ask: "sparkles"
        case .note: "note.text"
        }
    }

    var prompt: String {
        switch self {
        case .ask: "Ask anything, this meeting included, then Return"
        case .note: "Quick note for My notes, then Return"
        }
    }
}

/// The hub's tabs: one plain capsule (no Liquid Glass at the notch, 2026-12-20) with a highlight that slides to
/// the chosen tab. Drawn in SwiftUI rather than as `NSSegmentedControl`: AppKit dims a control's
/// labels while its window isn't key, and the notch's panel almost never is, so the labels read
/// too dark on black (the user's report, 2026-12-19); SwiftUI's segmented Picker likewise turned
/// blue only once Ask's field made the panel key.
///
/// Press and hold, as on Apple's own glass tabs (the user's ask, 2026-12-20): the highlight lifts
/// into a larger clear glass bubble under the pointer, follows a drag along the bar (a haptic tick
/// as it enters each tab) and, on release, settles into the nearest tab and chooses it. A plain
/// click just chooses, with the slide.
struct HubTabBar: View {
    let tabs: [HubTab]
    let selected: HubTab
    let choose: (HubTab) -> Void
    @Environment(\.motionTier) private var motion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Each tab's label, in the bar's coordinates.
    @State private var frames: [HubTab: CGRect] = [:]
    /// Where the press went down; nil when nothing is pressed.
    @State private var pressedAt: CGPoint?
    /// The bubble's centre while it's lifted; nil when it rests in the chosen tab.
    @State private var liftedX: CGFloat?
    /// The tab under the lifted bubble.
    @State private var under: HubTab?
    @State private var lift: Task<Void, Never>?
    /// The bubble's jello: how far it stretches along the bar (and squashes across it) from how
    /// fast it's dragged, -1…1 scaled by `maxStretch`; springs back with a wobble when it stops.
    @State private var stretch: CGFloat = 0
    @State private var wobble: Task<Void, Never>?
    /// The bubble is dropping into the tab just chosen: the choice animates with the jelly settle,
    /// not the plain slide (review fix: an implicit slide replaced the explicit springs).
    @State private var settling = false
    /// True only while the press lasts: SwiftUI resets it when the gesture ends *or is cancelled*
    /// (onEnded doesn't run then), so the bubble never stays lifted (review fix).
    @GestureState private var pressing = false

    var body: some View {
        GlassEffectContainer {
            HStack(spacing: 0) {
                ForEach(tabs, id: \.self) { tab in
                    let isOn = tab == shownTab
                    Text(tab.title)
                        .font(.system(size: 12, weight: isOn ? .semibold : .medium))
                        .foregroundStyle(.white.opacity(isOn ? 1 : Self.idleLabel))
                        // Under the lifted bubble, as through a lens: a little larger.
                        .scaleEffect(liftedX != nil && tab == under ? Self.lens : 1)
                        .padding(.horizontal, 14)
                        .frame(height: 24)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { frames[tab] = $0 }
                        .accessibilityElement()
                        .accessibilityLabel(tab.title)
                        .accessibilityAddTraits(tab == selected ? [.isButton, .isSelected] : .isButton)
                        .accessibilityAction { choose(tab) }
                }
            }
            .padding(3)
            .background(alignment: .topLeading) { thumb }
            .coordinateSpace(.named(Self.space))
            .contentShape(Capsule())
            .gesture(press)
            // A plain capsule on the notch's blur, no Liquid Glass (the user's ask, 2026-12-20).
            .background(Capsule().fill(.white.opacity(0.1)))
        }
        // A click's choice slides; a release's drops in with the jelly settle. The lift, the drag and
        // crossing tabs animate explicitly where they happen, so the bubble follows the pointer.
        .animation(
            settling ? Self.settleSpring(motion: motion, reduceMotion: reduceMotion) : Self.slide(motion: motion, reduceMotion: reduceMotion),
            value: selected)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Hub tab")
        .onChange(of: pressing) { _, now in if !now { settle() } }
        .onChange(of: tabs) { _, _ in settle() }
        .onDisappear { settle() }
    }

    /// Back to rest without choosing: a cancelled press, the tabs changing, the hub closing.
    private func settle() {
        lift?.cancel()
        lift = nil
        wobble?.cancel()
        wobble = nil
        stretch = 0
        pressedAt = nil
        guard liftedX != nil || under != nil else { return }
        withAnimation(Self.slide(motion: motion, reduceMotion: reduceMotion)) {
            liftedX = nil
            under = nil
        }
    }

    /// The tab drawn as chosen: the one under the bubble while it's lifted.
    private var shownTab: HubTab { liftedX == nil ? selected : (under ?? selected) }

    /// The highlight: a soft fill in the chosen tab, or, lifted, a clear glass bubble a little
    /// larger than the bar under the pointer, kept within the bar.
    @ViewBuilder private var thumb: some View {
        if let rest = frames[selected] {
            let lifted = liftedX != nil
            let rect = lifted ? bubbleRect(rest: rest) : rest
            let jello = Self.jello(stretch)
            Capsule()
                .fill(.white.opacity(lifted ? 0.28 : 0.2))
                .shadow(color: .black.opacity(lifted ? 0.35 : 0), radius: 6, y: 2)
                .frame(width: rect.width, height: rect.height)
                .scaleEffect(x: jello.width, y: jello.height)
                .offset(x: rect.minX, y: rect.minY)
                .allowsHitTesting(false)
        }
    }

    private func bubbleRect(rest: CGRect) -> CGRect {
        Self.bubble(at: liftedX ?? rest.midX, rest: rest, under: frames[under ?? selected] ?? rest,
                    bounds: frames.values.reduce(rest) { $0.union($1) })
    }

    /// The lifted bubble: as wide as the tab under it and a little larger all round, centred on the
    /// pointer but reaching no more than `bubbleGrowth` past the bar's ends.
    static func bubble(at x: CGFloat, rest: CGRect, under: CGRect, bounds: CGRect) -> CGRect {
        let width = under.width + 2 * bubbleGrowth
        let height = rest.height + 2 * bubbleGrowth
        let centre = min(max(x, bounds.minX + width / 2 - bubbleGrowth), bounds.maxX - width / 2 + bubbleGrowth)
        return CGRect(x: centre - width / 2, y: rest.midY - height / 2, width: width, height: height)
    }

    /// How far the lifted bubble reaches past a tab on every side.
    static let bubbleGrowth: CGFloat = 5
    /// The label under the lifted bubble, magnified.
    static let lens: CGFloat = 1.08
    /// The most the bubble stretches along the bar, and the drag speed (points a second) that
    /// stretches it that far.
    static let maxStretch: CGFloat = 0.3
    static let fullStretchSpeed: CGFloat = 1600

    /// The jello's stretch for a drag speed: along the bar with the speed either way, capped.
    static func stretch(forSpeed speed: CGFloat) -> CGFloat {
        min(abs(speed) / fullStretchSpeed, 1) * maxStretch
    }

    /// The bubble's scale for a stretch: wider along the bar, a little flatter across it, so it
    /// reads as the same drop of glass changing shape.
    static func jello(_ stretch: CGFloat) -> CGSize {
        CGSize(width: 1 + stretch, height: 1 - stretch * 0.45)
    }
    /// A press held this long without moving lifts the bubble.
    static let holdToLift = 0.18
    private static let space = "hubTabs"

    private var press: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space))
            .updating($pressing) { _, pressing, _ in pressing = true }
            .onChanged { value in
                if pressedAt == nil {
                    pressedAt = value.startLocation
                    let start = value.startLocation.x
                    lift?.cancel()
                    lift = Task { @MainActor in
                        try? await Task.sleep(for: .seconds(Self.holdToLift))
                        guard !Task.isCancelled, pressedAt != nil, liftedX == nil else { return }
                        raise(at: start)
                    }
                    return
                }
                if liftedX == nil {
                    // A drag lifts it at once.
                    guard abs(value.translation.width) > 3 || abs(value.translation.height) > 3 else { return }
                    raise(at: value.location.x)
                    return
                }
                // Lifted: follows the pointer directly, with a tick on entering another tab, and
                // stretches with the speed, springing back with a wobble once it stops.
                liftedX = value.location.x
                stretchWithDrag(speed: value.velocity.width)
                let now = nearest(to: value.location.x)
                if now != under {
                    // Only the bubble's width and the lens follow the new tab with a spring; its
                    // position was set above, outside any animation.
                    withAnimation(Self.slide(motion: motion, reduceMotion: reduceMotion)) { under = now }
                    Feedback.commit(.tabCrossed)
                }
            }
            .onEnded { value in
                lift?.cancel()
                lift = nil
                wobble?.cancel()
                wobble = nil
                pressedAt = nil
                let tab = nearest(to: value.location.x)
                let wasLifted = liftedX != nil
                // Drops back into its tab with a squish and a wobble (the settle spring).
                if wasLifted {
                    settling = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(700))
                        settling = false
                    }
                }
                withAnimation(Self.settleSpring(motion: motion, reduceMotion: reduceMotion)) {
                    liftedX = nil
                    under = nil
                    stretch = 0
                }
                // Released off the bar's ends still picks the end tab; a click picks the tab clicked.
                if let tab, tab != selected { choose(tab) }
            }
    }

    private func raise(at x: CGFloat) {
        let tab = nearest(to: x)
        // No haptic for the lift itself: only crossing a tab is a commit point (B1, rule 4).
        withAnimation(Self.lift(motion: motion, reduceMotion: reduceMotion)) {
            under = tab
            liftedX = x
        }
    }

    private func nearest(to x: CGFloat) -> HubTab? {
        Self.nearest(to: x, among: tabs.compactMap { tab in frames[tab].map { (tab, $0) } })
    }

    /// The tab whose label is nearest `x` along the bar: the one it's over, else the closer end.
    static func nearest(to x: CGFloat, among frames: [(HubTab, CGRect)]) -> HubTab? {
        func distance(_ rect: CGRect) -> CGFloat { x < rect.minX ? rect.minX - x : (x > rect.maxX ? x - rect.maxX : 0) }
        return frames.min { distance($0.1) < distance($1.1) }?.0
    }

    /// The tabs not chosen: clearly readable white on the notch's black, a step below the chosen one.
    static let idleLabel = 0.8

    /// The highlight's slide: a slightly bouncy spring, as Apple's glass tabs (a click slides with
    /// the same jelly settle as a release), a short ease when saving power, none with Reduce Motion.
    static func slide(motion: MotionTier, reduceMotion: Bool) -> Animation? {
        if reduceMotion { return nil }
        return motion.isStill ? .easeOut(duration: 0.15) : .spring(response: 0.36, dampingFraction: 0.66)
    }

    /// The bubble rising: a jelly pop that overshoots, a short ease when saving power, none with
    /// Reduce Motion.
    static func lift(motion: MotionTier, reduceMotion: Bool) -> Animation? {
        if reduceMotion { return nil }
        return motion.isStill ? .easeOut(duration: 0.12) : .spring(response: 0.32, dampingFraction: 0.5)
    }

    /// The bubble dropping back into a tab, and its stretch springing back: underdamped, so it
    /// wobbles like Apple's glass tabs; a short ease when saving power, none with Reduce Motion.
    static func settleSpring(motion: MotionTier, reduceMotion: Bool) -> Animation? {
        if reduceMotion { return nil }
        return motion.isStill ? .easeOut(duration: 0.15) : .spring(response: 0.4, dampingFraction: 0.52)
    }

    /// Stretches the bubble with the drag's speed (not when saving power or with Reduce Motion),
    /// and, once the pointer stops for a moment, lets it spring back with a wobble.
    private func stretchWithDrag(speed: CGFloat) {
        guard !reduceMotion, !motion.isStill else { return }
        withAnimation(.interactiveSpring(response: 0.18, dampingFraction: 0.6)) {
            stretch = Self.stretch(forSpeed: speed)
        }
        wobble?.cancel()
        wobble = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(70))
            guard !Task.isCancelled else { return }
            withAnimation(Self.settleSpring(motion: motion, reduceMotion: reduceMotion)) { stretch = 0 }
        }
    }
}

/// The Meeting tab while nothing records (N1): Record now, and today's calls with Join & record.
private struct MeetingIdleTab: View {
    let hub: HubModel
    /// Ask anything, without a recording (the user's ask, 2026-12-19).
    @State private var question = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "record.circle").font(.title2).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Not recording").font(.system(size: 13, weight: .semibold))
                    Text("Records the call that's on, or your microphone and the Mac's sound")
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                GlassEffectContainer(spacing: 6) {
                    HubButton("● Record", primary: true) { hub.record() }
                        .disabled(hub.meetings.isBusy)
                        .accessibilityLabel("Record")
                }
            }
            // An answer takes the calls' place until it's dismissed.
            if let answer = hub.questionState, answer.subject == .anything {
                HubAnswerView(question: answer, openAssistant: true) { hub.dismissQuestion() }
            } else {
                let calls = hub.upcomingCalls.prefix(3)
                if calls.isEmpty {
                    Text("No more calls on your calendar today").font(.system(size: 11)).foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(calls)) { event in
                            HStack(spacing: 8) {
                                Text(event.start.formatted(date: .omitted, time: .shortened))
                                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary).frame(width: 58, alignment: .leading)
                                Text(event.title).font(.system(size: 12)).lineLimit(1)
                                Spacer(minLength: 6)
                                HubButton("Join & record", primary: event.start.timeIntervalSinceNow < 10 * 60) { hub.joinAndRecord(event) }
                            }
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                Image(systemName: MeetingFieldMode.ask.symbol).font(.system(size: 11)).foregroundStyle(Brand.blue)
                TextField("Ask Mindora anything, then Return", text: $question)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .onSubmit {
                        hub.askAnything(question)
                        question = ""
                    }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            // Round ends, as the Assistant's Ask field (the user's ask, 2026-12-21).
            .background(Capsule().fill(.white.opacity(0.1)))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Ask anything")
        }
    }
}

/// Now playing, the calendar and the camera mirror.
private struct HomeTab: View {
    let hub: HubModel
    @Environment(\.motionTier) private var motion
    /// The camera's own width ÷ height (16:9 on Mac cameras until it reports its format).
    @State private var cameraAspect: CGFloat = 16 / 9

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            NowPlayingCard(hub: hub).frame(width: 205)
            ZStack {
                if hub.mirror, hub.shell.isOn(.cameraButton) {
                    // The whole picture in its own ratio, never cropped, as large as the calendar's
                    // area allows and centred in it (the user's ask, 2026-12-19).
                    CameraMirror(aspect: $cameraAspect)
                        .aspectRatio(cameraAspect, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .transition(motion.isStill ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
                } else {
                    CalendarList(hub: hub)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // The camera's button on the calendar's side, where the picture appears; Notch ›
            // Camera preview button hides it (and the picture with it).
            if hub.shell.isOn(.cameraButton) {
                Button { hub.mirror.toggle() } label: {
                    Image(systemName: hub.mirror ? "video.slash.fill" : "video.fill").font(.system(size: 11))
                        .frame(width: 26, height: 26)
                        .background(.white.opacity(hub.mirror ? 0.22 : 0.1), in: Circle())
                }
                .buttonStyle(.plain)
                .help(hub.mirror ? "Hide the camera" : "Camera mirror")
                .accessibilityLabel(hub.mirror ? "Hide the camera" : "Camera mirror")
            }
        }
        .animation(motion.glide, value: hub.mirror)
    }
}

/// Now playing (N1, the user's layout): the picture on top at 16:9, so a video's thumbnail shows
/// whole, with the controls over its foot; the title and a seek bar below it.
private struct NowPlayingCard: View {
    let hub: HubModel
    private var shell: ShellModel { hub.shell }
    /// The album art's colours (N3); nil without art, or for grey art.
    private var palette: ArtPalette? { hub.artPalette }

    var body: some View {
        content
            // A soft wash of the album's colour behind the player (N3).
            .background {
                if shell.isOn(.artTint), let palette {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(LinearGradient(
                            colors: [palette.primary.color.opacity(0.32), palette.secondary.color.opacity(0.12)],
                            startPoint: .topLeading, endPoint: .bottomTrailing))
                        .padding(-6)
                        .allowsHitTesting(false)
                }
            }
            .animation(.easeOut(duration: 0.4), value: palette)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            CoverArt(playing: hub.nowPlaying)
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay(alignment: .bottom) {
                    if let playing = hub.nowPlaying { controls(playing).padding(.bottom, 6) }
                }
            if let playing = hub.nowPlaying {
                HStack(spacing: 6) {
                    // The title, then who or what plays it, on one line.
                    (Text(playing.title).font(.system(size: 12, weight: .semibold))
                        + Text("  \(playing.artist ?? playing.appName)").font(.system(size: 11)).foregroundStyle(.secondary))
                        .lineLimit(1)
                    if hub.visualizerOn {
                        Spacer(minLength: 0)
                        VisualizerBars(
                            playing: playing.isPlaying, sound: hub.playbackLevels, color: .white.opacity(0.8),
                            gradient: shell.isOn(.artVisualizer) ? palette.map { [$0.secondary.color, $0.primary.color] } : nil,
                            barWidth: 2, height: 10)
                    }
                }
                SeekBar(hub: hub, playing: playing, fill: shell.isOn(.artSeekBar) ? palette?.primary.color : nil)
            } else {
                Label(hub.anyAppOn ? "Nothing playing" : "Nothing playing in Spotify or Music", systemImage: "music.note")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    /// Previous, play or pause, next, in a dark capsule over the picture.
    private func controls(_ playing: NowPlaying) -> some View {
        HStack(spacing: 18) {
            // Named for VoiceOver (Q6): they're pictures only.
            Button { hub.send(.previous) } label: { Image(systemName: "backward.fill") }.accessibilityLabel("Previous track")
            Button { hub.send(.playPause) } label: { Image(systemName: playing.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 15)) }
                .accessibilityLabel(playing.isPlaying ? "Pause" : "Play")
            Button { hub.send(.next) } label: { Image(systemName: "forward.fill") }.accessibilityLabel("Next track")
        }
        .font(.system(size: 12))
        .buttonStyle(.plain)
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(.black.opacity(0.5), in: Capsule())
    }
}

/// The picture in a 16:9 frame: a wide one (a video's thumbnail) fills it; a square album cover
/// sits in the middle over a blurred copy of itself.
private struct CoverArt: View {
    let playing: NowPlaying?

    var body: some View {
        Color.clear
            .overlay {
                if let playing, let image = ImageCaches.artwork(for: playing) {
                    if image.size.height > 0, image.size.width / image.size.height > 1.3 {
                        Image(nsImage: image).resizable().scaledToFill()
                    } else {
                        ZStack {
                            Image(nsImage: image).resizable().scaledToFill().blur(radius: 14).overlay(.black.opacity(0.35))
                            Image(nsImage: image).resizable().scaledToFit()
                        }
                    }
                } else if let playing, let url = playing.artworkURL {
                    AsyncImage(url: url) { image in
                        ZStack {
                            image.resizable().scaledToFill().blur(radius: 14).overlay(.black.opacity(0.35))
                            image.resizable().scaledToFit()
                        }
                    } placeholder: { placeholder }
                } else {
                    placeholder
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            // A clip hides the cropped picture's overflow but not its clicks: a square cover's
            // filled, blurred copy reached up over the Meeting tab and took them, so Home → Meeting
            // did nothing (the user's report, 2026-12-19). The picture takes no clicks at all.
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var placeholder: some View {
        RoundedRectangle(cornerRadius: 10).fill(.white.opacity(0.1))
            .overlay(Image(systemName: "music.note").font(.title2).foregroundStyle(.secondary))
    }
}

/// Where the track is, to drag to another point: elapsed time, the bar, time left. A live stream
/// with no length says Live instead.
struct SeekBar: View {
    let hub: HubModel
    let playing: NowPlaying
    /// The played part's colour: the album's (N3), or white.
    var fill: Color? = nil
    /// 0…1 while dragging.
    @State private var dragging: Double?

    var body: some View {
        if let duration = playing.duration, duration > 0 {
            // Once a second while it plays, so the bar and times move between reads.
            TimelineView(.periodic(from: .now, by: playing.isPlaying ? 1 : 3600)) { context in
                let position = dragging.map { $0 * duration } ?? hub.position(at: context.date) ?? 0
                HStack(spacing: 6) {
                    Text(Self.clock(position)).frame(width: 34, alignment: .leading)
                    track(fraction: min(1, max(0, position / duration)), duration: duration)
                    Text("-" + Self.clock(max(0, duration - position))).frame(width: 38, alignment: .trailing)
                }
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .frame(height: 12)
        } else {
            Text("Live").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary).frame(height: 12)
        }
    }

    private func track(fraction: Double, duration: Double) -> some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.2)).frame(height: 4)
                Capsule().fill(fill ?? .white).frame(width: width * fraction, height: 4)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { dragging = min(1, max(0, $0.location.x / width)) }
                    .onEnded { value in
                        hub.seek(to: min(1, max(0, value.location.x / width)) * duration)
                        dragging = nil
                    })
        }
        .accessibilityElement()
        .accessibilityLabel("Position")
        .accessibilityValue("\(Self.clock(fraction * duration)) of \(Self.clock(duration))")
        .accessibilityAdjustableAction { direction in
            let step = 10.0
            let now = fraction * duration
            hub.seek(to: direction == .increment ? min(duration, now + step) : max(0, now - step))
        }
    }

    /// "1:23", "1:02:05".
    static func clock(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let (hours, minutes, rest) = (total / 3600, total / 60 % 60, total % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }
}

/// The calendar as Boring Notch shows it: a strip of days to scroll through, and the chosen
/// day's events below, with Join & record on calls that haven't ended.
private struct CalendarList: View {
    let hub: HubModel
    @Environment(\.motionTier) private var motion
    /// The day in the middle of the strip.
    @State private var centered: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Like Boring Notch: scroll the strip and the day in the middle is the chosen one; it
            // snaps day by day, and each new day taps the trackpad.
            GeometryReader { geometry in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(hub.days, id: \.self) { day in
                            DayChip(day: day, selected: day == hub.selectedDay) {
                                withAnimation(motion.snap) { centered = day }
                            }
                            .id(day)
                        }
                    }
                    .scrollTargetLayout()
                }
                // Room on both sides, so the first and last days can reach the middle too.
                .contentMargins(.horizontal, max(0, (geometry.size.width - DayChip.width) / 2), for: .scrollContent)
                .scrollTargetBehavior(.viewAligned)
                .scrollPosition(id: $centered, anchor: .center)
                .onAppear { centered = hub.selectedDay }
                .onChange(of: centered) { _, day in
                    guard let day, day != hub.selectedDay else { return }
                    hub.selectDay(day)
                    Feedback.commit(.tabCrossed)
                }
                .onChange(of: hub.selectedDay) { _, day in
                    if centered != day { centered = day }  // A new day (midnight) moves the strip.
                }
            }
            .frame(height: 42)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 6) {
                    if hub.dayEvents.isEmpty, hub.dayReminders.isEmpty {
                        Label("No events or reminders", systemImage: "calendar").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    ForEach(hub.dayEvents) { event in
                        HStack(spacing: 8) {
                            RoundedRectangle(cornerRadius: 1).fill(event.end < Date() ? Color.secondary : Self.color(event)).frame(width: 3, height: 26)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(event.title).font(.system(size: 12)).lineLimit(1)
                                    .foregroundStyle(event.end < Date() ? .secondary : .primary)
                                Text(Self.time(event)).font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            // Not on an all-day event: it'd offer to record all day (review fix).
                            if event.link != nil, event.isAllDay != true, event.end > Date(), !hub.meetings.isRecording {
                                HubButton("Join & record", primary: event.start.timeIntervalSinceNow < 10 * 60) { hub.joinAndRecord(event) }
                            }
                        }
                    }
                    ForEach(hub.dayReminders) { reminder in
                        ReminderRow(reminder: reminder, day: hub.selectedDay) { hub.toggleReminder(reminder.id) }
                    }
                    if hub.remindersAllowed == nil {
                        Button { hub.allowReminders() } label: {
                            Label("Show reminders", systemImage: "checklist").font(.system(size: 11))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    /// The event's calendar colour (N3), or the accent when it has none.
    static func color(_ event: CalendarEvent) -> Color {
        event.calendarColor.flatMap(Color.init(hex:)) ?? .accentColor
    }

    /// "9:00 – 9:30 AM", or "All day".
    static func time(_ event: CalendarEvent) -> String {
        if event.isAllDay == true || event.end.timeIntervalSince(event.start) >= 86_399 { return "All day" }
        return event.start.formatted(date: .omitted, time: .shortened) + " – " + event.end.formatted(date: .omitted, time: .shortened)
    }
}

/// A reminder under the day's events: a circle to tick it off, its title, and when it's due.
private struct ReminderRow: View {
    let reminder: ReminderItem
    let day: Date
    let toggle: () -> Void

    var body: some View {
        let overdue = reminder.isOverdue(on: day)
        HStack(spacing: 8) {
            Button(action: toggle) {
                Image(systemName: reminder.isCompleted ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 13))
                    .foregroundStyle(reminder.isCompleted ? Color.accentColor : .secondary)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .frame(width: 14)
            .accessibilityLabel(reminder.isCompleted ? "Mark \(reminder.title) not done" : "Complete \(reminder.title)")
            VStack(alignment: .leading, spacing: 1) {
                Text(reminder.title).font(.system(size: 12)).lineLimit(1)
                    .strikethrough(reminder.isCompleted)
                    .foregroundStyle(reminder.isCompleted ? .secondary : .primary)
                Text(Self.when(reminder, overdue: overdue))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(overdue ? Brand.recording : .secondary)
            }
            Spacer(minLength: 0)
        }
    }

    /// "Reminder · 3:00 PM", "Reminder · Overdue, Mon", "Reminder · Today", with its list.
    static func when(_ reminder: ReminderItem, overdue: Bool) -> String {
        var parts = ["Reminder"]
        if let due = reminder.due {
            if overdue {
                parts.append("Overdue, " + due.formatted(.dateTime.weekday(.abbreviated)))
            } else if !reminder.isAllDay {
                parts.append(due.formatted(date: .omitted, time: .shortened))
            }
        }
        if let list = reminder.list { parts.append(list) }
        return parts.joined(separator: " · ")
    }
}

/// One day in the strip: weekday letter, date, a dot under today.
private struct DayChip: View {
    static let width = 30.0
    let day: Date
    let selected: Bool
    let select: () -> Void

    var body: some View {
        let isToday = Calendar.current.isDateInToday(day)
        Button(action: select) {
            VStack(spacing: 1) {
                Text(day.formatted(.dateTime.weekday(.abbreviated))).font(.system(size: 9)).foregroundStyle(.secondary)
                Text(day.formatted(.dateTime.day())).font(.system(size: 13, weight: selected ? .bold : .regular)).monospacedDigit()
                Circle().fill(isToday ? Color.accentColor : .clear).frame(width: 4, height: 4)
            }
            .frame(width: Self.width, height: 40)
            .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Color.white.opacity(0.18) : .clear))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(day.formatted(date: .complete, time: .omitted) + (isToday ? ", today" : ""))
    }
}

/// Files dropped on the notch: drag them out, AirDrop, add to the vault, show, remove. Click
/// files to select them (or Select all); dragging a selected file carries every selected one, and
/// Move to… or Copy to… puts them in a folder you pick.
private struct ShelfTab: View {
    let hub: HubModel
    @State private var selection: Set<String> = []
    /// The file being asked about, while its question is typed (N1).
    @State private var asking: ShelfItem?
    @State private var draft = ""

    private var selected: [ShelfItem] { hub.shelf.filter { selection.contains($0.id) } }

    var body: some View {
        if hub.shelf.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "tray.and.arrow.down").font(.title2)
                Text("Drop files on the notch to keep them here").font(.system(size: 11))
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if let item = asking {
                    HubAskField(prompt: "Ask about \(item.name)", text: $draft) {
                        hub.askAboutFile(item, draft)
                        draft = ""
                        asking = nil
                    } cancel: {
                        draft = ""
                        asking = nil
                    }
                } else {
                    header
                }
                if let question = hub.questionState, case .file = question.subject {
                    HubAnswerView(question: question, openAssistant: true) { hub.dismissQuestion() }
                } else {
                    tiles
                }
            }
            // Files that left the shelf leave the selection too.
            .onChange(of: hub.shelf.map(\.id)) { _, ids in selection.formIntersection(ids) }
        }
    }

    private var tiles: some View {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(hub.shelf) { item in
                            tile(item)
                        }
                    }
                }
                .dragContainer(for: ShelfFile.self) { (id: String) in
                    // A selected file brings the whole selection; any other just itself.
                    let items = selection.contains(id) ? selected : hub.shelf.filter { $0.id == id }
                    return items.map(ShelfFile.init)
                }
                .dragContainerSelection(Array(selection))
                // Move or Copy where a file lands outside Mindora (`shell.shelfDragOut`).
                .dragConfiguration(DragConfiguration(
                    operationsOutsideApp: .init(allowCopy: true, allowMove: hub.shell.shelfDragOut == .move)))
                .onDragSessionUpdated { session in
                    if case .ended(.move) = session.phase { hub.shelfFilesMovedOut(session.draggedItemIDs(for: String.self)) }
                }
    }

    private var header: some View {
        GlassEffectContainer(spacing: 6) { headerRow }
    }

    @ViewBuilder private var headerRow: some View {
        HStack(spacing: 6) {
            if selection.isEmpty {
                Text(hub.shelf.count == 1 ? "1 file" : "\(hub.shelf.count) files").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                if hub.shelf.count > 1 {
                    HubButton("Select all") { selection = Set(hub.shelf.map(\.id)) }
                    HubButton("AirDrop all") { hub.airDropAll() }
                }
                HubButton("Clear") { hub.clearShelf() }
            } else {
                Text("\(selection.count) selected").font(.system(size: 11, weight: .semibold))
                Spacer()
                if selected.count == 1, let item = selected.first {
                    HubButton("Ask") { asking = item }
                        .help("Ask the assistant about this file")
                }
                HubButton("Move to…") { hub.transfer(selected, move: true) }
                HubButton("Copy to…") { hub.transfer(selected, move: false) }
                HubButton("AirDrop") { hub.airDrop(selected) }
                HubButton("Remove") {
                    hub.removeFromShelf(selection)
                    selection = []
                }
                if selection.count < hub.shelf.count {
                    HubButton("Select all") { selection = Set(hub.shelf.map(\.id)) }
                }
                HubButton("Done") { selection = [] }
            }
        }
    }

    private func tile(_ item: ShelfItem) -> some View {
        let isSelected = selection.contains(item.id)
        return VStack(spacing: 4) {
            Image(nsImage: ImageCaches.icon(forFile: item.path)).resizable().frame(width: 44, height: 44)
            Text(item.name).font(.system(size: 10)).lineLimit(1).frame(width: 84)
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 2)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.35) : Color.clear))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 1.5))
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onTapGesture {
            if isSelected { selection.remove(item.id) } else { selection.insert(item.id) }
        }
        .draggable(containerItemID: item.id)
        .contextMenu {
            let group = isSelected && selection.count > 1 ? selected : [item]
            let many = group.count > 1
            Button(many ? "Move \(group.count) Files to…" : "Move to…") { hub.transfer(group, move: true) }
            Button(many ? "Copy \(group.count) Files to…" : "Copy to…") { hub.transfer(group, move: false) }
            Button("AirDrop") { hub.airDrop(group) }
            if !many {
                Button("Ask About This File…") { asking = item }
                Button("Add to vault Inbox") { hub.addToVault(item) }
                Button("Show in Finder") { hub.reveal(item) }
            }
            Divider()
            Button(many ? "Remove \(group.count) from Shelf" : "Remove from shelf") {
                hub.removeFromShelf(Set(group.map(\.id)))
                selection.subtract(group.map(\.id))
            }
        }
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : [.isButton])
        .help("Click to select; drag out, or right-click to move, copy, AirDrop or add to the vault")
    }
}

/// A shelf file as it's dragged out: its file URL, which Finder and other apps take as the file.
private struct ShelfFile: Transferable, Identifiable {
    let id: String
    let url: URL

    init(_ item: ShelfItem) {
        id = item.id
        url = item.url
    }

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(exporting: \.url)
    }
}

private struct HubButton: View {
    let title: String
    let primary: Bool
    /// A prominent button in this colour instead of the primary red (Record is brand blue, so it
    /// never looks like Stop).
    let tint: Color?
    let action: () -> Void

    init(_ title: String, primary: Bool = false, tint: Color? = nil, action: @escaping () -> Void) {
        self.title = title
        self.primary = primary
        self.tint = tint
        self.action = action
    }

    /// Glass on the hub's black: the dark scheme keeps the text white. Rows put these in a
    /// `GlassEffectContainer`.
    var body: some View {
        Group {
            // Plain capsules, no Liquid Glass, in the notch's hub (the user's ask, 2026-12-20).
            Button(title, action: action).buttonStyle(NotchButtonStyle(fill: tint ?? (primary ? Brand.recording : nil)))
        }
        .font(.system(size: 11, weight: primary || tint != nil ? .semibold : .regular))
        .controlSize(.small)
            .environment(\.colorScheme, .dark)
    }
}

// MARK: - Camera mirror

/// The front camera, mirrored, while shown. macOS asks for camera access the first time.
struct CameraMirror: NSViewRepresentable {
    /// Set to the camera's width ÷ height once it starts.
    @Binding var aspect: CGFloat

    func makeNSView(context: Context) -> CameraView {
        let view = CameraView()
        view.onAspect = { value in aspect = value }
        return view
    }
    func updateNSView(_ view: CameraView, context: Context) {}
    static func dismantleNSView(_ view: CameraView, coordinator: ()) { view.stop() }
}

final class CameraView: NSView {
    private let session = AVCaptureSession()
    private let preview: AVCaptureVideoPreviewLayer
    /// Called on the main thread with the camera's width ÷ height.
    var onAspect: ((CGFloat) -> Void)?

    override init(frame: NSRect) {
        preview = AVCaptureVideoPreviewLayer(session: session)
        super.init(frame: frame)
        wantsLayer = true
        // The whole frame, letterboxed if the box is ever off by a point: never cropped.
        preview.videoGravity = .resizeAspect
        layer = CALayer()
        layer?.addSublayer(preview)
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            guard granted else { return }
            DispatchQueue.main.async { self?.start() }
        }
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        preview.frame = bounds
    }

    /// Start and stop run in order on one queue; once stopped, a late start does nothing.
    private let queue = DispatchQueue(label: "dev.mindora.camera")
    private var stopped = false

    private func start() {
        guard !stopped else { return }
        let session = session
        // Opening the camera takes a moment: on the camera queue, not the main thread (Q4). Start and
        // stop stay in order there, so a stop that comes first still wins.
        queue.async { [weak self] in
            guard session.inputs.isEmpty,
                let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) ?? AVCaptureDevice.default(for: .video),
                let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input)
            else { return }
            session.addInput(input)
            let size = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                if size.width > 0, size.height > 0 { self.onAspect?(CGFloat(size.width) / CGFloat(size.height)) }
                // Automatic mirroring must be off before mirroring is set, or AVFoundation throws.
                if let connection = self.preview.connection, connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = true
                }
            }
            session.startRunning()
        }
    }

    func stop() {
        stopped = true
        let session = session
        queue.async { session.stopRunning() }
    }
}

extension HubView {
    /// "Now", "14:30" today, "Tue 9:00" after: an event's start, as the notch and the Notch section show it.
    static func when(_ event: CalendarEvent) -> String {
        if event.start <= Date() { return event.end > Date() ? "Now" : event.start.formatted(date: .omitted, time: .shortened) }
        return Calendar.current.isDateInToday(event.start)
            ? event.start.formatted(date: .omitted, time: .shortened)
            : event.start.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }
}

/// A question asked from the hub (N1).
public struct HubQuestion: Equatable, Sendable {
    public enum Subject: Equatable, Sendable {
        case file(String)
        /// Anything, asked from the Meeting tab (with the meeting so far while recording).
        case anything
    }

    public var subject: Subject
    public var text: String
    public var answer: String?
    public var failure: String?
    public var running = true
    /// The Assistant's turn that answers it.
    public var turnID: String?

    public init(subject: Subject, text: String, answer: String? = nil, failure: String? = nil, turnID: String? = nil) {
        self.subject = subject
        self.text = text
        self.answer = answer
        self.failure = failure
        self.turnID = turnID
        running = answer == nil && failure == nil
    }

    /// The task the agent gets for a file on the shelf: the path, and the question as asked.
    static func fileTask(path: String, question: String) -> String {
        "About the file at \(path) (dropped on the notch's shelf): \(question)\nRead the file to answer. Keep the answer short; it's shown in the notch."
    }

    /// The task the agent gets for a question asked from the Meeting tab: the question as asked and,
    /// while recording, what's been said so far (the newest lines, up to `meetingBudget` characters),
    /// kept short for the notch.
    static func anythingTask(question: String, meeting said: [TranscriptSegment] = []) -> String {
        guard !said.isEmpty else { return "\(question)\nKeep the answer short; it's shown in the notch." }
        var lines: [String] = []
        var used = 0
        for line in said.reversed() {
            let text = "[\(HubAnswerView.clock(line.start))] \(line.displayName): \(line.text)"
            guard used + text.count <= meetingBudget else { break }
            lines.append(text)
            used += text.count + 1
        }
        let cut = lines.count < said.count ? " (the earlier part is left out)" : ""
        return """
            A meeting is being recorded now. What's been said so far\(cut), oldest first:
            \(lines.reversed().joined(separator: "\n"))

            Question: \(question)
            If it's about the meeting, answer from what's been said; otherwise answer as usual. Keep the answer short; it's shown in the notch.
            """
    }

    /// How much of the meeting a question carries, in characters.
    static let meetingBudget = 12_000
}

/// A one-line question field in the hub, with Cancel (N1).
struct HubAskField: View {
    let prompt: String
    @Binding var text: String
    let submit: () -> Void
    let cancel: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles").font(.system(size: 11)).foregroundStyle(Brand.blue)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($focused)
                .onSubmit(submit)
                .onExitCommand(perform: cancel)
            HubButton("Cancel", action: cancel)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 6).fill(.white.opacity(0.1)))
        .onAppear { focused = true }
    }
}

/// The question and its answer in the hub, short and scrollable (N1).
struct HubAnswerView: View {
    /// "12:03" into the meeting, for the lines a question carries.
    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    let question: HubQuestion
    /// A file's answer can carry on in the Assistant section.
    let openAssistant: Bool
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(question.text).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 4)
                if openAssistant {
                    Button("Open in Assistant") {
                        if let url = URL(string: "mindora://section/assistant") { NSWorkspace.shared.open(url) }
                    }
                    .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Brand.blue)
                }
                Button(action: dismiss) { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel("Dismiss the answer")
            }
            ScrollView {
                Group {
                    if let answer = question.answer {
                        Text(answer).textSelection(.enabled)
                    } else if let failure = question.failure {
                        Text(failure).foregroundStyle(Brand.needsApproval)
                    } else {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Thinking…").foregroundStyle(.secondary)
                        }
                    }
                }
                .font(.system(size: 12))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 64)
        }
    }
}
