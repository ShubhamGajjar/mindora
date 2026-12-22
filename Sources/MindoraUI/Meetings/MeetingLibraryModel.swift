import Foundation
import MindoraCore
import Observation
import os

/// A place in the meetings screens' navigation stack.
public enum MeetingRoute: Hashable, Sendable {
    case meeting(MeetingOverview.ID)
    case live
}

/// The meetings library: what the list shows, the recording in progress, and navigation. It talks
/// to a `MeetingStore` and nothing else, so the views never see storage.
@Observable
public final class MeetingLibraryModel {
    public private(set) var meetings: [MeetingOverview] = []
    public private(set) var live: LiveMeeting?
    /// Whether a recording is on, changing only at start and stop (Q3): menus and buttons that read
    /// `live` itself were redrawn on every caption.
    public private(set) var isRecording = false
    /// The recording's start and pause state, changing only when they do (UI1 review fix: the
    /// sidebar read `live`, which changes with every caption, so the whole window redrew).
    public private(set) var recordingSince: Date?
    public private(set) var recordingPaused = false
    /// The lines typed for the recording in progress (the live screen's My notes, UI3).
    public private(set) var liveNotes: [String] = []
    /// Why the last note couldn't be added.
    public private(set) var noteError: String?
    public private(set) var isLoading = true
    public private(set) var errorMessage: String?
    /// Why the last start, stop, pause or resume failed. Kept apart from load errors so a reload
    /// doesn't erase it and the empty library doesn't present it as a load failure.
    public var recordingError: String?
    /// Search text, app filter and order. Changing it reloads the list (search text after a short pause).
    /// All meetings by default (B5's "All meetings ▾"); Folders narrows it.
    public var query = MeetingQuery(unfiledOnly: false) {
        didSet { if query != oldValue { scheduleReload(debounce: query.text != oldValue.text) } }
    }
    public var path: [MeetingRoute] = []
    /// The library's folders, in order, with their meeting counts.
    public private(set) var folders: [MeetingFolder] = []
    /// The folder whose name is being edited in place (a new folder starts out this way).
    public var renamingFolderID: MeetingFolder.ID?
    /// Why the last folder change failed.
    public var folderError: String?
    /// Bumped to ask the library to focus its search field (⌘F).
    public var searchFocusRequest = 0

    /// The library's views (B5): the list beside the latest outcome, and the Trash. Folders live in
    /// the list itself, with + and − under it (the user's ask, 2026-12-21: no Folders tab).
    public enum View: String, CaseIterable, Identifiable, Sendable {
        case meetings, trash
        public var id: Self { self }
        public var title: String {
            switch self {
            case .meetings: "Meetings"
            case .trash: "Trash"
            }
        }
    }

    public var view = View.meetings {
        didSet { if view == .trash, oldValue != .trash { Task { await loadTrash() } } }
    }
    /// The meeting the Meetings view's page shows; nil shows the newest (B5: it opens on the latest outcome).
    public var selectedID: MeetingOverview.ID?
    /// What's in the Trash, for its view.
    public private(set) var trashed: [TrashedMeeting] = []
    /// Why the last Trash change failed.
    public var trashError: String?

    @ObservationIgnored let store: any MeetingStore
    @ObservationIgnored private var details: [MeetingOverview.ID: MeetingDetailModel] = [:]
    /// The cached details, least recently opened first (Q3: the cache kept every meeting ever opened).
    @ObservationIgnored private var detailOrder: [MeetingOverview.ID] = []
    /// Details kept besides the open ones.
    static let keptDetails = 10
    /// A library change came while one was being handled: it's handled again once that's done.
    @ObservationIgnored private var changeTask: Task<Void, Never>?
    @ObservationIgnored private var changedAgain = false
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var isToggling = false
    /// Bumped by each reload; only the newest one may write `meetings`.
    @ObservationIgnored private var reloadGeneration = 0

    private static let log = Logger(subsystem: "dev.mindora", category: "main-window")

    public init(store: any MeetingStore) {
        self.store = store
    }

    /// Nothing picked: a click on the list's empty space or on a folder shows no meeting (the user's
    /// ask, 2026-12-21). A click on a meeting shows it again.
    public var showsNothing = false

    /// The meeting the page shows: the one picked, while the list still has it, else the newest;
    /// none after a click on empty space or a folder.
    public var shownID: MeetingOverview.ID? {
        if showsNothing { return nil }
        if let selectedID, meetings.contains(where: { $0.id == selectedID }) { return selectedID }
        return meetings.first?.id
    }

    // MARK: Trash (B5)

    public func loadTrash() async {
        do {
            trashed = try await store.trashedMeetings()
        } catch {
            trashError = "Mindora couldn't read the Trash: \(error.localizedDescription)"
        }
    }

    /// Moves a meeting to the Trash (the list follows through the store's change).
    public func moveToTrash(_ id: MeetingOverview.ID) async {
        do {
            try await store.trash(id)
            if selectedID == id { selectedID = nil }
            path.removeAll { $0 == .meeting(id) }
        } catch {
            trashError = "Mindora couldn't move that meeting to the Trash: \(error.localizedDescription)"
        }
    }

    /// Several meetings to the Trash at once (a selection's right-click).
    public func moveToTrash(_ ids: [MeetingOverview.ID]) async {
        for id in ids { await moveToTrash(id) }
    }

    public func restore(_ id: MeetingOverview.ID) async {
        do {
            try await store.restore(id)
            await loadTrash()
        } catch {
            trashError = "Mindora couldn't restore that meeting: \(error.localizedDescription)"
        }
    }

    /// Deletes everything in the Trash now (after you've confirmed, once).
    public func emptyTrash() async {
        do {
            try await store.emptyTrash()
            await loadTrash()
        } catch {
            trashError = "Mindora couldn't empty the Trash: \(error.localizedDescription)"
        }
    }

    /// True when the library itself is empty, not just this search.
    public var isLibraryEmpty: Bool {
        !isLoading && meetings.isEmpty && query.text.trimmingCharacters(in: .whitespaces).isEmpty && query.app == nil
            && query.folderID == nil && (!query.unfiledOnly || folders.isEmpty)
    }

    /// Which meetings the list shows: those in no folder (the default), every meeting, or one folder's.
    public enum Scope: Hashable, Sendable {
        case unfiled
        case all
        case folder(MeetingFolder.ID)
    }

    public var scope: Scope {
        get {
            if let id = query.folderID { return .folder(id) }
            return query.unfiledOnly ? .unfiled : .all
        }
        set {
            switch newValue {
            case .unfiled: query.folderID = nil; query.unfiledOnly = true
            case .all: query.folderID = nil; query.unfiledOnly = false
            case .folder(let id): query.folderID = id; query.unfiledOnly = false
            }
        }
    }

    /// The folder the list is filtered to; nil for "All Meetings".
    public var selectedFolderID: MeetingFolder.ID? {
        get { query.folderID }
        set { scope = newValue.map(Scope.folder) ?? .all }
    }

    /// The folder the list is filtered to, if it still exists.
    public var selectedFolder: MeetingFolder? {
        query.folderID.flatMap { id in folders.first { $0.id == id } }
    }

    /// Loads the list, then follows the store's changes until the task is cancelled (the window closes).
    public func run() async {
        await reload()
        for await event in store.events() {
            switch event {
            case .libraryChanged:
                // Handled beside this loop, so the live meeting's updates never wait behind reloads (Q3).
                libraryChanged()
            case .live(let meeting):
                live = meeting
                noteRecording(meeting)
            }
        }
    }

    /// The error alert was closed.
    public func dismissError() { errorMessage = nil }

    /// Opens a meeting from a `mindora://` link (Q6), at its time when it has one.
    public func open(_ link: MeetingLink) {
        let model = detail(for: link.meetingID)
        model.pendingJump = link.time
        path = [.meeting(link.meetingID)]
        if model.detail != nil, let time = link.time {
            model.jump(toTime: time)
            model.pendingJump = nil
        }
    }

    public func reload() async {
        reloadGeneration += 1
        let generation = reloadGeneration
        let asked = query
        do {
            let found = try await store.meetings(matching: asked)
            // A newer reload (another keystroke, a library change) started meanwhile: its answer wins.
            guard generation == reloadGeneration, asked == query else { return }
            meetings = found
            errorMessage = nil
            await reloadFolders()
        } catch {
            guard generation == reloadGeneration else { return }
            errorMessage = "Mindora couldn't load your meetings: \(error.localizedDescription)"
            Self.log.error("Loading meetings failed: \(error.localizedDescription, privacy: .public)")
        }
        isLoading = false
    }

    /// Reads the folders again. A filter on a folder that's gone falls back to "All meetings".
    func reloadFolders() async {
        do {
            folders = try await store.folders()
            if let id = query.folderID, !folders.contains(where: { $0.id == id }) { scope = .all }
            if let id = renamingFolderID, !folders.contains(where: { $0.id == id }) { renamingFolderID = nil }
        } catch {
            Self.log.error("Loading folders failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Folders

    /// "New Folder", or "New Folder 2" and so on when that name is taken.
    public var nextFolderName: String {
        let names = Set(folders.map { $0.name.lowercased() })
        var name = "New Folder"
        var number = 2
        while names.contains(name.lowercased()) {
            name = "New Folder \(number)"
            number += 1
        }
        return name
    }

    /// Makes a folder (moving `meetingIDs` into it) and starts renaming it in place.
    @discardableResult
    public func createFolder(named name: String? = nil, moving meetingIDs: [MeetingOverview.ID] = []) async -> MeetingFolder? {
        folderError = nil
        do {
            let folder = try await store.createFolder(named: name ?? nextFolderName)
            if !meetingIDs.isEmpty { try await store.moveMeetings(meetingIDs, toFolder: folder.id) }
            await reload()
            renamingFolderID = folder.id
            return folder
        } catch {
            folderError = "Mindora couldn't make the folder: \(error.localizedDescription)"
            return nil
        }
    }

    /// Renames a folder. Returns false, changing nothing, for a blank name (the field stays open)
    /// or when the store refuses.
    @discardableResult
    public func renameFolder(_ folderID: MeetingFolder.ID, to name: String) async -> Bool {
        guard StoredMeetingFolder.cleanName(name) != nil else { return false }
        folderError = nil
        do {
            try await store.renameFolder(folderID, to: name)
            if renamingFolderID == folderID { renamingFolderID = nil }
            await reload()
            return true
        } catch {
            folderError = "Mindora couldn't rename the folder: \(error.localizedDescription)"
            return false
        }
    }

    /// Deletes a folder. Its meetings stay in the library, out of any folder.
    public func deleteFolder(_ folderID: MeetingFolder.ID) async {
        folderError = nil
        if renamingFolderID == folderID { renamingFolderID = nil }
        do {
            try await store.deleteFolder(folderID)
            if query.folderID == folderID { scope = .all }
            await reload()
        } catch {
            folderError = "Mindora couldn't delete the folder: \(error.localizedDescription)"
        }
    }

    /// Files meetings in a folder, or takes them out of their folder when `folderID` is nil.
    /// IDs that aren't meetings in the list (text dropped from elsewhere) are ignored. Returns
    /// true when something was moved.
    @discardableResult
    public func move(_ meetingIDs: [MeetingOverview.ID], toFolder folderID: MeetingFolder.ID?) async -> Bool {
        let known = Set(meetings.map(\.id))
        var seen: Set<MeetingOverview.ID> = []
        let ids = meetingIDs.filter { known.contains($0) && seen.insert($0).inserted }
        guard !ids.isEmpty else { return false }
        folderError = nil
        do {
            try await store.moveMeetings(ids, toFolder: folderID)
            await reload()
            return true
        } catch {
            folderError = "Mindora couldn't move \(ids.count == 1 ? "the meeting" : "the meetings"): \(error.localizedDescription)"
            return false
        }
    }

    /// Starts a recording and shows it, or stops it and opens the meeting it became.
    /// The newest meetings, filed or not, whatever the library is showing (the menu bar).
    public func recentMeetings(limit: Int = 8) async -> [MeetingOverview] {
        let all = (try? await store.meetings(matching: MeetingQuery(unfiledOnly: false))) ?? []
        return Array(all.sorted { $0.start > $1.start }.prefix(limit))
    }

    /// Reads the recording's notes (typed here or in the notch).
    public func loadLiveNotes() async {
        liveNotes = await store.liveNotes()
    }

    /// Adds a line to the recording's notes, kept word for word; the summary adds details under it.
    @discardableResult
    public func addLiveNote(_ text: String) async -> Bool {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return false }
        if await store.addLiveNote(line) {
            noteError = nil
            await loadLiveNotes()
            return true
        }
        noteError = "The note couldn't be added: the recording has stopped, or its folder can't be written."
        return false
    }

    /// Sets the recording's state only when it changed, so its readers don't redraw on captions.
    private func noteRecording(_ meeting: LiveMeeting?) {
        if isRecording != (meeting != nil) { isRecording = meeting != nil }
        if recordingSince != meeting?.startedAt {
            recordingSince = meeting?.startedAt
            if meeting == nil { liveNotes = [] }
        }
        if recordingPaused != (meeting?.isPaused ?? false) { recordingPaused = meeting?.isPaused ?? false }
    }

    public func toggleRecording() async {
        guard !isToggling else { return }
        isToggling = true
        defer { isToggling = false }
        recordingError = nil
        do {
            if live != nil {
                let finished = try await store.stopRecording()
                live = nil
                noteRecording(nil)
                if let finished { path = [.meeting(finished.id)] } else { path.removeAll { $0 == .live } }
            } else {
                try await store.startRecording()
                path = [.live]
            }
        } catch {
            recordingError = "Mindora couldn't \(live == nil ? "start" : "stop") recording: \(error.localizedDescription)"
        }
    }

    /// Pauses or resumes the recording in progress.
    public func togglePause() async {
        guard let live else { return }
        do {
            try await store.setRecordingPaused(!live.isPaused)
        } catch {
            recordingError = "Mindora couldn't \(live.isPaused ? "resume" : "pause") the recording: \(error.localizedDescription)"
        }
    }

    /// "12 meetings", under the title.
    public var subtitle: String {
        guard !isLoading else { return "" }
        let count = meetings.count
        return "\(count) \(count == 1 ? "meeting" : "meetings")"
    }

    /// One model per meeting, kept while the window is open so state such as the scroll target survives navigation.
    public func detail(for id: MeetingOverview.ID) -> MeetingDetailModel {
        detailOrder.removeAll { $0 == id }
        detailOrder.append(id)
        if let model = details[id] { return model }
        let model = MeetingDetailModel(id: id, store: store)
        details[id] = model
        // The open meetings plus the most recent few (Q3); a dropped one is read again when reopened.
        let open = openMeetingIDs
        while details.count > Self.keptDetails + open.count, let oldest = detailOrder.first(where: { !open.contains($0) && $0 != id }) {
            details[oldest] = nil
            detailOrder.removeAll { $0 == oldest }
        }
        return model
    }

    private var openMeetingIDs: Set<MeetingOverview.ID> {
        Set(path.compactMap { if case .meeting(let id) = $0 { id } else { nil } })
    }

    /// The library changed: the list reloads and the open meetings refresh. Meetings opened before
    /// aren't read now (Q3: every one was, one after another, on each change); their view reads
    /// them again when it next appears.
    private func libraryChanged() {
        guard changeTask == nil else {
            changedAgain = true
            return
        }
        changeTask = Task { [weak self] in
            guard let self else { return }
            repeat {
                self.changedAgain = false
                await self.reload()
                // The Meetings view's page counts as open too (B5 review): a summary finishing shows there.
                var open = self.openMeetingIDs
                if let shown = self.shownID { open.insert(shown) }
                for id in open { await self.details[id]?.refresh() }
            } while self.changedAgain
            self.changeTask = nil
        }
    }

    private func scheduleReload(debounce: Bool) {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            if debounce { try? await Task.sleep(for: .milliseconds(150)) }
            guard !Task.isCancelled else { return }
            await self?.reload()
        }
    }
}

/// One meeting's detail screen: the record, action items, slide jumps and the Ask composer.
@Observable
public final class MeetingDetailModel {
    public let id: MeetingOverview.ID
    public private(set) var detail: MeetingDetail?
    public private(set) var isLoading: Bool
    public private(set) var errorMessage: String?
    /// The transcript entry to scroll to (a slide's), set by `jump(to:)`.
    public var scrollTarget: TranscriptEntry.ID?
    /// The line being spoken when the jumped-to slide appeared, highlighted briefly.
    public var highlightedLineID: TranscriptLine.ID?
    /// A time to jump to once the meeting has loaded (a `mindora://` link, Q6).
    public var pendingJump: TimeInterval?
    /// The Ask composer's text.
    public var question = ""
    /// Questions asked so far, in order.
    public private(set) var askedQuestions: [String] = []
    /// Each question with its answer (or why there isn't one), newest last.
    public private(set) var exchanges: [AskExchange] = []
    /// True while a question is being answered.
    public var isAsking: Bool { exchanges.contains { $0.isBusy } }
    /// The voices heard, for the Speakers inspector (UI3); loaded when it opens.
    public private(set) var voices: [MeetingVoice] = []
    /// Why the last rename or merge failed.
    public private(set) var voiceError: String?

    @ObservationIgnored private let store: any MeetingStore
    private static let log = Logger(subsystem: "dev.mindora", category: "main-window")

    public init(id: MeetingOverview.ID, store: any MeetingStore, preloaded: MeetingDetail? = nil) {
        self.id = id
        self.store = store
        detail = preloaded
        isLoading = preloaded == nil
    }

    public var entries: [TranscriptEntry] {
        guard let detail else { return [] }
        return TranscriptTimeline.entries(lines: detail.transcript, slides: detail.slides)
    }

    /// Reloads quietly, keeping what's shown if it fails (the store changed while this was open).
    public func refresh() async {
        guard detail != nil, let fresh = try? await store.meeting(id: id) else { return }
        detail = fresh
    }

    public func load() async {
        do {
            detail = try await store.meeting(id: id)
            errorMessage = detail == nil ? "This meeting is no longer in your library." : nil
            if detail != nil, let time = pendingJump {
                pendingJump = nil
                jump(toTime: time)
            }
        } catch {
            errorMessage = "Mindora couldn't open this meeting: \(error.localizedDescription)"
        }
        isLoading = false
    }

    /// Ticks an item off (or back on) right away, and puts it back if the store refuses.
    public func setDone(_ itemID: MeetingActionItem.ID, _ done: Bool) async {
        guard let index = detail?.actionItems.firstIndex(where: { $0.id == itemID }) else { return }
        detail?.actionItems[index].isDone = done
        do {
            try await store.setActionItem(itemID, done: done, inMeeting: id)
        } catch {
            if let again = detail?.actionItems.firstIndex(where: { $0.id == itemID }) { detail?.actionItems[again].isDone = !done }
            errorMessage = "Mindora couldn't update that action item."
        }
    }

    // MARK: Voices (UI3)

    public func loadVoices() async {
        voices = (try? await store.voices(inMeeting: id)) ?? []
    }

    /// Names a voice where it shows: every line by it follows, and it's remembered for later meetings.
    public func rename(_ voice: MeetingVoice, to name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != voice.name else { return }
        do {
            try await store.renameVoice(voice.label, to: name, inMeeting: id)
            voiceError = nil
        } catch {
            voiceError = "Mindora couldn't rename \(voice.name): \(error.localizedDescription)"
        }
        await loadVoices()
        await refresh()
    }

    /// Two voices that are one person.
    public func merge(_ voice: MeetingVoice, into other: MeetingVoice) async {
        do {
            try await store.mergeVoice(voice.label, into: other.label, inMeeting: id)
            voiceError = nil
        } catch {
            voiceError = "Mindora couldn't merge \(voice.name) into \(other.name): \(error.localizedDescription)"
        }
        await loadVoices()
        await refresh()
    }

    /// Names to offer for a voice: the meeting's invitees not yet given to another voice.
    public var suggestedNames: [String] {
        guard let detail else { return [] }
        let used = Set(voices.filter(\.named).map { $0.name.lowercased() })
        return detail.overview.participants.filter { !$0.isMe && !$0.name.hasPrefix("Speaker") && $0.name != "Them" }
            .map(\.name).filter { !used.contains($0.lowercased()) }
    }

    public func toggle(_ itemID: MeetingActionItem.ID) async {
        guard let item = detail?.actionItems.first(where: { $0.id == itemID }) else { return }
        // A to-do ticked off is a small commit point (B5): a tick under the finger.
        if !item.isDone { Feedback.commit(.tick) }
        await setDone(itemID, !item.isDone)
    }

    /// Scrolls the transcript to the moment a slide appeared and highlights what was being said.
    public func jump(to slide: CapturedSlide) {
        scrollTarget = TranscriptEntry.id(for: slide)
        highlightedLineID = detail.flatMap { TranscriptTimeline.line(for: slide, in: $0.transcript)?.id }
    }

    /// Sends the composer's question; the answer arrives in `exchanges`.
    public func ask() {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        askedQuestions.append(text)
        question = ""
        let exchange = AskExchange(question: text)
        exchanges.append(exchange)
        Self.log.info("Ask about meeting \(self.id, privacy: .public): \(text, privacy: .private)")
        Task { await answer(exchange.id) }
    }

    /// Waits for the store's answer to one question.
    func answer(_ exchangeID: AskExchange.ID) async {
        guard let question = exchanges.first(where: { $0.id == exchangeID })?.question else { return }
        let result: Result<MeetingAnswer, any Error>
        do {
            result = .success(try await store.ask(question, aboutMeeting: id))
        } catch {
            result = .failure(error)
        }
        guard let index = exchanges.firstIndex(where: { $0.id == exchangeID }) else { return }
        switch result {
        case .success(let answer): exchanges[index].answer = answer
        case .failure(let error): exchanges[index].failure = AskExchange.explain(error)
        }
    }

    /// Hides an answer.
    public func dismiss(_ exchangeID: AskExchange.ID) {
        exchanges.removeAll { $0.id == exchangeID }
    }

    /// Scrolls the transcript to a moment (an answer's source) and highlights the line spoken then.
    public func jump(toTime time: TimeInterval) {
        guard let detail else { return }
        let ordered = detail.transcript.sorted { $0.start < $1.start }
        guard let line = ordered.last(where: { $0.start <= time + 0.5 }) ?? ordered.first else { return }
        scrollTarget = TranscriptEntry.id(for: line)
        highlightedLineID = line.id
    }
}

/// A question about a meeting and its answer.
nonisolated public struct AskExchange: Identifiable, Hashable, Sendable {
    public let id = UUID()
    public var question: String
    public var answer: MeetingAnswer?
    /// Why there's no answer, in plain words.
    public var failure: String?

    public var isBusy: Bool { answer == nil && failure == nil }

    /// Plain words for why a question couldn't be answered.
    static func explain(_ error: any Error) -> String {
        switch error {
        case ModelError.noModelAvailable(let reason):
            "No model could answer (\(reason)). Start Ollama or LM Studio, then ask again."
        case ModelError.blocked(let reason):
            "Mindora's model settings don't allow this: \(reason)"
        case ModelError.refused(let reason):
            "The model declined: \(reason)"
        case let error as any LocalizedError where error.errorDescription != nil:
            error.errorDescription ?? "Mindora couldn't answer that."
        default:
            "Mindora couldn't answer that: \(error)"
        }
    }
}
