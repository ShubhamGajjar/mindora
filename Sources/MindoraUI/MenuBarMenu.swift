import AppKit
import Foundation
import MindoraCore
import Observation
import SwiftUI

/// What the menu-bar menu needs to know (UI2): the app in front (not Mindora), its autocomplete
/// rule, the dictation key, whether autocomplete is paused everywhere, and the routing mode.
@MainActor
@Observable
public final class MenuBarModel {
    public struct FrontApp: Equatable {
        public var name: String
        public var bundleID: String
    }

    public private(set) var front: FrontApp?
    public private(set) var dictationKey: String?
    /// The Ask Mindora key, when one is set (M5.1).
    public private(set) var askKey: String?
    /// When a timed pause ("Turn off for 5 min") ends by itself; nil for none or until resumed.
    public private(set) var pauseEnds: Date?
    /// Its minutes left, kept current while it runs so the menu's item re-renders (review fix: a
    /// menu-style MenuBarExtra doesn't redraw just because time passed).
    public private(set) var pauseMinutesLeft: Int?
    @ObservationIgnored private var pauseTicker: Task<Void, Never>?
    public private(set) var routing = RoutingMode.localOnly
    public private(set) var appRules: [String: MindoraConfig.Autocomplete.AppRule] = [:]
    public private(set) var autocompleteOn = true
    public private(set) var pausedEverywhere = false
    /// Whether autocomplete runs in the app in front, as the controller's policy decides it.
    public private(set) var autocompleteInFront = false
    /// The newest meetings, whatever the window's library is filtered to (review fix).
    public private(set) var recent: [MeetingOverview] = []
    /// Calls waiting for your OK, from any agent run (D8): the menu lists them and the icon shows a
    /// raised hand.
    public private(set) var waiting: [ApprovalRequest] = []

    @ObservationIgnored private let config: ConfigStore
    @ObservationIgnored private let autocomplete: AutocompleteController?
    @ObservationIgnored private let loadRecent: @MainActor () async -> [MeetingOverview]
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var observer: (any NSObjectProtocol)?
    /// What you just chose for the app in front, held while the controller takes the change in, so
    /// a check made before it has doesn't flip the toggle back (review fix).
    @ObservationIgnored private var chosen: (bundleID: String, on: Bool, until: Date)?

    public init(
        config: ConfigStore, autocomplete: AutocompleteController?, recent: @escaping @MainActor () async -> [MeetingOverview] = { [] }
    ) {
        self.config = config
        self.autocomplete = autocomplete
        self.loadRecent = recent
    }

    public func start() {
        guard tasks.isEmpty else { return }
        noteFront(NSWorkspace.shared.frontmostApplication)
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.noteFront(app) }
        }
        let config = config
        tasks.append(Task { [weak self] in
            for await now in await config.changes() {
                self?.dictationKey = now.dictation.enabled ? now.dictation.hotkey.label : nil
                self?.askKey = now.dictation.assistantHotkey?.label
                self?.routing = now.models.routing
                self?.appRules = now.autocomplete.apps
                self?.autocompleteOn = now.autocomplete.enabled
                self?.refreshFront()
            }
        })
        // The recent meetings and the app's verdict, now and every minute (a temporary pause ends).
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.recent = await self.loadRecent()
                self.refreshFront()
                try? await Task.sleep(for: .seconds(60))
            }
        })
        // Paused from anywhere (the accessory's menu too) shows here (review fix).
        if let autocomplete {
            tasks.append(Task { [weak self] in
                for await paused in await autocomplete.pauseChanges() {
                    self?.pausedEverywhere = paused
                    await self?.refreshPause()
                }
            })
        }
    }

    /// The app in front, unless it's Mindora (its menu is open over the app you were in).
    private func noteFront(_ app: NSRunningApplication?) {
        guard let app, let bundleID = app.bundleIdentifier, bundleID != Bundle.main.bundleIdentifier, app.activationPolicy == .regular else { return }
        front = FrontApp(name: app.localizedName ?? bundleID, bundleID: bundleID)
        refreshFront()
    }

    private func refreshFront() {
        guard let autocomplete, let bundleID = front?.bundleID else { return }
        Task { [weak self] in
            let allowed = await autocomplete.allows(bundleID)
            guard let self, self.front?.bundleID == bundleID else { return }
            if let chosen = self.chosen, chosen.bundleID == bundleID, Date() < chosen.until, chosen.on != allowed { return }
            self.autocompleteInFront = allowed
        }
    }

    /// Turns autocomplete on or off in the app in front: your rule for it, kept in Context. The
    /// state shown is the controller's own verdict, so it matches what happens (review fix).
    public func setAutocompleteInFront(_ on: Bool) {
        guard let bundleID = front?.bundleID else { return }
        autocompleteInFront = on
        chosen = (bundleID, on, Date().addingTimeInterval(3))
        let (autocomplete, config) = (autocomplete, config)
        Task { [weak self] in
            try? await config.update { $0.autocomplete.apps[bundleID, default: .init()].enabled = on }
            // Turning it on also ends a temporary pause (the accessory's "Pause in…"), which would
            // otherwise still win (review fix).
            if on { await autocomplete?.resumeApp(bundleID) }
            // Looked at again once the hold is over, so the toggle ends on the controller's verdict.
            try? await Task.sleep(for: .seconds(3.2))
            self?.refreshFront()
        }
    }

    /// Keeps `waiting` in step with the agent's approvals (D8).
    public func follow(_ broker: ApprovalBroker) {
        tasks.append(Task { [weak self] in
            for await list in await broker.changes() { self?.waiting = list }
        })
    }

    /// When the timed pause ends, asked again as the menu opens.
    public func refreshPause() async {
        guard let autocomplete, pausedEverywhere else {
            setPauseEnds(nil)
            return
        }
        setPauseEnds(await autocomplete.pauseSecondsLeft().map { Date().addingTimeInterval($0) })
    }

    private func setPauseEnds(_ ends: Date?) {
        pauseEnds = ends
        pauseTicker?.cancel()
        pauseTicker = nil
        tickPause()
        guard ends != nil else { return }
        pauseTicker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let self, self.pauseEnds != nil else { return }
                self.tickPause()
            }
        }
    }

    private func tickPause() {
        let minutes = pauseEnds.map { max(1, Int(($0.timeIntervalSinceNow / 60).rounded(.up))) }
        if minutes != pauseMinutesLeft { pauseMinutesLeft = minutes }
    }

    public func setPausedEverywhere(_ paused: Bool) {
        pausedEverywhere = paused
        setPauseEnds(nil)
        guard let autocomplete else { return }
        Task { await autocomplete.setPausedEverywhere(paused) }
    }

}

/// The menu-bar menu (UI2, B16). Top to bottom: Now (only while something is happening: a
/// recording, or the engine down), Waiting for you, the keys, Pause Autocomplete Everywhere (with
/// the time left), autocomplete in the app in front, then Open Mindora, Recent Meetings, Settings
/// and Quit. At rest there's no status line: nothing is happening, so nothing is said.
public struct MenuBarMenu: View {
    let window: MainWindowModel
    let menu: MenuBarModel
    let engine: EngineStatusModel
    /// The recording controller, current whether or not the window is open (review fix: the
    /// window's library only follows recordings while it's open).
    let recorder: MeetingModel?
    @Environment(\.openWindow) private var openWindow

    /// Check for Updates… (U1); nil hides it.
    let updates: UpdatesModel?

    public init(window: MainWindowModel, menu: MenuBarModel, engine: EngineStatusModel, recorder: MeetingModel? = nil, updates: UpdatesModel? = nil) {
        self.window = window
        self.menu = menu
        self.engine = engine
        self.recorder = recorder
        self.updates = updates
    }

    public var body: some View {
        now
        if !menu.waiting.isEmpty {
            Section("Waiting for You") {
                ForEach(menu.waiting.prefix(5), id: \.id) { request in
                    Button {
                        window.section = .assistant
                        show()
                    } label: {
                        Label(waitingTitle(request), systemImage: request.kind == .question ? "questionmark.bubble" : "hand.raised")
                    }
                }
            }
        }
        Section("Keys") {
            if let key = menu.dictationKey { Label("Dictate: \(key)", systemImage: "mic") }
            if let key = menu.askKey { Label("Ask Mindora: \(key)", systemImage: "bubble.left") }
            Label("Notch hub: \u{2303}\u{2325}M", systemImage: "macbook")
        }
        Divider()
        Toggle(pauseTitle, isOn: Binding(get: { menu.pausedEverywhere }, set: { menu.setPausedEverywhere($0) }))
        if let front = menu.front {
            Toggle("Autocomplete in \(front.name)", isOn: Binding(get: { menu.autocompleteInFront }, set: { menu.setAutocompleteInFront($0) }))
        }
        Divider()
        Button("Open Mindora") { show() }
            .keyboardShortcut("0")
            // Checked as the menu opens, so Now and the pause's time left are current without a timer.
            .onAppear {
                Task { await engine.refresh() }
                Task { await menu.refreshPause() }
            }
        if !menu.recent.isEmpty {
            Menu("Recent Meetings") {
                ForEach(menu.recent) { meeting in
                    Button(meeting.title) {
                        window.section = .meetings
                        window.meetings.path = [.meeting(meeting.id)]
                        show()
                    }
                }
            }
        }
        Button("Settings\u{2026}") {
            window.section = .settings
            show()
        }
        .keyboardShortcut(",")
        if let updates, updates.isConfigured {
            if let version = updates.waitingUpdate {
                Button("Update to \(version)\u{2026}") { updates.checkForUpdates() }
            } else {
                Button("Check for Updates\u{2026}") { updates.checkForUpdates() }
                    .disabled(!updates.canCheck)
            }
        }
        Divider()
        Button("Quit Mindora") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }

    /// Now: a recording leads with its controls; the engine not answering says so. Nothing at rest.
    @ViewBuilder private var now: some View {
        if let recorder, case .recording(let since) = recorder.phase {
            // The start time, which stays true while the menu is open (a running timer wouldn't).
            Label(
                "Recording since \(since.formatted(date: .omitted, time: .shortened))\(recorder.isPaused ? " \u{00B7} paused" : "")",
                systemImage: recorder.isPaused ? "pause.circle" : "record.circle")
            Button("Stop Recording") { Task { await recorder.stop() } }
                .keyboardShortcut("r")
            Button(recorder.isPaused ? "Resume Recording" : "Pause Recording") {
                Task { await recorder.setPaused(!recorder.isPaused) }
            }
            Button("Show Live Transcript") {
                window.section = .meetings
                window.meetings.path = [.live]
                show()
            }
            Divider()
        }
        if case .failed = engine.status {
            Label("The engine isn't answering", systemImage: "exclamationmark.triangle")
            Button("Open Diagnostics") {
                window.section = .settings
                show()
            }
            Divider()
        }
    }

    private func waitingTitle(_ request: ApprovalRequest) -> String {
        if request.kind == .question {
            let question = request.question ?? "Mindora asks"
            return question.count > 50 ? question.prefix(50) + "\u{2026}" : question
        }
        return "Allow \(request.tool.replacingOccurrences(of: "_", with: " "))?"
    }

    /// "Pause Autocomplete Everywhere", with the minutes left while a timed pause runs.
    var pauseTitle: String {
        guard menu.pausedEverywhere, let minutes = menu.pauseMinutesLeft else { return "Pause Autocomplete Everywhere" }
        return "Pause Autocomplete Everywhere \u{00B7} \(minutes) min left"
    }

    private func show() {
        openWindow(id: MainWindowView.windowID)
        NSApplication.shared.activate()
    }
}
