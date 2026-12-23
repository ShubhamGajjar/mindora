import AppKit
import Foundation
import MindoraCore
import Observation
import SwiftUI

/// A quick notice in the notch's ears, then gone (the design's state 6): "Slide 3 · Captured ✓".
public struct ShellNotice: Equatable, Sendable {
    /// The left ear, after the mark: "Slide 3", "Summary ready".
    public var title: String
    /// The right ear: "Captured", "Obsidian".
    public var detail: String
    /// A symbol in place of the Mindora mark: a battery, a speaker (N1).
    public var symbol: String?
    /// 0…1: the right ear shows a level bar instead of the detail's tick (volume, brightness).
    public var level: Double?
    /// Amber, for a problem such as low battery.
    public var isWarning = false

    public init(title: String, detail: String, symbol: String? = nil, level: Double? = nil, isWarning: Bool = false) {
        self.title = title
        self.detail = detail
        self.symbol = symbol
        self.level = level
        self.isWarning = isWarning
    }
}

/// Mindora's live activity (M0.6): what's happening, ranked, and where it shows.
@Observable
public final class ShellModel {
    public private(set) var stack = ActivityStack()
    public private(set) var setting = NotchPlacement.auto
    public private(set) var placement = NotchPlacement.notch
    public private(set) var reason = ""
    /// Another notch app that's running (Boring Notch), whose window sits over the notch.
    public private(set) var otherNotchApp: String?
    /// The quick notice showing now, if any.
    public private(set) var notice: ShellNotice?
    /// Live captions under the notch while recording (`shell.captions`).
    public private(set) var captions = true
    /// Light, dark or the system's look for Mindora's windows (`shell.appearance`).
    public private(set) var appearance = AppAppearance.system
    /// Which screens the notch and the pill show on (`shell.notchScreens`, `shell.pillScreens`).
    public private(set) var notchScreens = ShellScreens.all
    public private(set) var pillScreens = ShellScreens.all
    /// Solid instead of glass (`shell.reduceTransparency`), on top of the system's setting.
    public private(set) var reduceTransparency = false
    /// The notch's look (`shell.notchStyle`).
    public private(set) var notchStyle = NotchStyle.blackToGlass
    /// The pill's look (`shell.pillStyle`): black to glass, black, or tinted glass.
    public private(set) var pillStyle = NotchStyle.blackToGlass
    /// Liquid Glass or a plain blur for the glass styles and the pill (`shell.liquidGlass`).
    public private(set) var liquidGlass = LiquidGlassMode.exceptLowPower
    /// Mindora's menu bar icon (`shell.showMenuBarIcon`).
    public private(set) var showMenuBarIcon = true
    /// The hub's Home and Shelf tabs (`shell.hubHome`, `shell.hubShelf`; D7).
    public private(set) var hubHome = true
    public private(set) var hubShelf = true
    /// Dragging a file out of the shelf moves or copies it (`shell.shelfDragOut`).
    public private(set) var shelfDragOut = ShelfDragOut.move
    /// The visualizer's bars follow the sound (`shell.visualizerSound`; N1 fix).
    public private(set) var visualizerSound = true
    /// The three optional earcons (`shell.sounds`, B1); off by default.
    public private(set) var sounds = false
    /// Calendars and reminder lists the hub leaves out (N3), by identifier.
    public private(set) var hiddenCalendars: Set<String> = []
    public private(set) var hiddenReminderLists: Set<String> = []
    /// Called when those change, so the hub reloads its day at once.
    @ObservationIgnored var onCalendarsChange: (() -> Void)?
    /// Checkbox saves in flight, one after another: config echoes are ignored until the last has
    /// landed, so quick clicks never flick back (review fix).
    @ObservationIgnored private var calendarSaves = 0
    @ObservationIgnored private var calendarSave: Task<Void, Never>?
    /// The notch's optional features (N1), as saved under `shell`.
    public private(set) var features = Set<NotchFeature>(NotchFeature.allCases.filter { $0.isOn(in: MindoraConfig.Shell()) })
    private var noticeTask: Task<Void, Never>?
    /// Called when what should be on screen changes; the notch controller redraws.
    var onChange: (() -> Void)?
    /// Called when you press a button on an activity: the activity's id and the button's.
    public var onAction: ((String, String) -> Void)?

    private let config: ConfigStore
    private var demoTask: Task<Void, Never>?
    private var demoPlacement: NotchPlacement?
    private var observers: [any NSObjectProtocol] = []

    public init(config: ConfigStore) {
        self.config = config
        resolve()
        // Another notch app starting or quitting changes what `auto` means.
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resolve() }
            })
        }
        Task { [weak self] in
            for await config in await config.changes() {
                guard let self else { return }
                // A save of an earlier quick click arriving after a newer one isn't a change: only
                // the newest write counts until it lands (review fix: the control slid back).
                if let pending = self.pendingPlacement {
                    if config.shell.notch == pending { self.pendingPlacement = nil }
                } else if config.shell.notch != self.setting {
                    self.setting = config.shell.notch
                    self.resolve()
                }
                if config.shell.captions != self.captions {
                    self.captions = config.shell.captions
                    self.onChange?()
                }
                if config.shell.notchScreens != self.notchScreens || config.shell.pillScreens != self.pillScreens {
                    self.notchScreens = config.shell.notchScreens
                    self.pillScreens = config.shell.pillScreens
                    self.onChange?()
                }
                let features = Set(NotchFeature.allCases.filter { $0.isOn(in: config.shell) })
                if features != self.features {
                    self.features = features
                    self.onChange?()
                }
                if config.shell.visualizerSound != self.visualizerSound { self.visualizerSound = config.shell.visualizerSound }
                let hiddenCalendars = Set(config.shell.hiddenCalendars), hiddenLists = Set(config.shell.hiddenReminderLists)
                if self.calendarSaves == 0, hiddenCalendars != self.hiddenCalendars || hiddenLists != self.hiddenReminderLists {
                    self.hiddenCalendars = hiddenCalendars
                    self.hiddenReminderLists = hiddenLists
                    self.onCalendarsChange?()
                }
                if config.shell.sounds != self.sounds {
                    self.sounds = config.shell.sounds
                    Earcons.shared.enabled = config.shell.sounds
                }
                if config.shell.hubHome != self.hubHome { self.hubHome = config.shell.hubHome }
                if config.shell.hubShelf != self.hubShelf { self.hubShelf = config.shell.hubShelf }
                if config.shell.shelfDragOut != self.shelfDragOut { self.shelfDragOut = config.shell.shelfDragOut }
                if config.shell.showMenuBarIcon != self.showMenuBarIcon {
                    self.showMenuBarIcon = config.shell.showMenuBarIcon
                }
                if config.shell.notchStyle != self.notchStyle {
                    self.notchStyle = config.shell.notchStyle
                    self.onChange?()
                }
                if config.shell.pillStyle != self.pillStyle {
                    self.pillStyle = config.shell.pillStyle
                    self.onChange?()
                }
                if config.shell.liquidGlass != self.liquidGlass {
                    self.liquidGlass = config.shell.liquidGlass
                    self.onChange?()
                }
                if config.shell.reduceTransparency != self.reduceTransparency {
                    self.reduceTransparency = config.shell.reduceTransparency
                    self.onChange?()
                }
                if let pending = self.pendingAppearance {
                    if config.shell.appearance == pending { self.pendingAppearance = nil }
                } else if config.shell.appearance != self.appearance {  // The first value is the saved one, applied at launch.
                    self.appearance = config.shell.appearance
                    Self.apply(config.shell.appearance)
                }
            }
        }
    }

    public func set(_ activity: Activity) {
        let wasRecording = isRecording
        let hadWarning = stack.activities.first { $0.id == activity.id }?.warning != nil
        stack.set(activity)
        recordingChanged(from: wasRecording)
        // A problem surfacing (the call gone silent, audio not saved): the error earcon, when on.
        if activity.warning != nil, !hadWarning { Earcons.shared.play(.error) }
        onChange?()
    }

    public func remove(_ id: String) {
        let wasRecording = isRecording
        stack.remove(id)
        recordingChanged(from: wasRecording)
        onChange?()
    }

    /// Removes every activity whose id starts with `prefix` (all call prompts, say).
    public func removeAll(prefix: String) {
        let ids = stack.activities.map(\.id).filter { $0.hasPrefix(prefix) }
        guard !ids.isEmpty else { return }
        let wasRecording = isRecording
        ids.forEach { stack.remove($0) }
        recordingChanged(from: wasRecording)
        onChange?()
    }

    /// A meeting is recording, paused or not.
    var isRecording: Bool {
        stack.activities.contains { $0.id == "meeting" && $0.kind == .recording }
    }

    /// Recording starting and stopping are commit points (B1): a haptic on that frame, and the
    /// earcon when sounds are on. Pausing and resuming are neither.
    private func recordingChanged(from wasRecording: Bool) {
        let now = isRecording
        guard now != wasRecording else { return }
        Feedback.commit(.recording)
        Earcons.shared.play(now ? .recordStart : .recordStop)
    }

    /// Shows `notice` in the notch's ears for a few seconds.
    public func notify(_ notice: ShellNotice, for seconds: Double = 3) {
        self.notice = notice
        onChange?()
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.notice == notice else { return }
            self.notice = nil
            self.onChange?()
        }
    }

    /// The newest choices made here and still being saved: the config stream's echoes of earlier
    /// saves are ignored until these arrive.
    @ObservationIgnored private var pendingAppearance: AppAppearance?
    @ObservationIgnored private var pendingPlacement: NotchPlacement?

    public func setAppearance(_ appearance: AppAppearance) {
        pendingAppearance = appearance
        self.appearance = appearance
        Self.apply(appearance)
        Task { [weak self] in
            try? await self?.config.update { $0.shell.appearance = appearance }
            // Saved (or failed): edits from elsewhere count again, unless a newer click is pending.
            if self?.pendingAppearance == appearance { self?.pendingAppearance = nil }
        }
    }

    /// Sets every window's look; the notch stays dark whatever this is.
    static func apply(_ appearance: AppAppearance) {
        NSApp.appearance = switch appearance {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    /// The screens for the notch or the pill, whichever `placement` names.
    public func screens(for placement: NotchPlacement) -> ShellScreens {
        placement == .pill ? pillScreens : notchScreens
    }

    public func setScreens(_ screens: ShellScreens, for placement: NotchPlacement) {
        if placement == .pill { pillScreens = screens } else { notchScreens = screens }
        onChange?()
        Task {
            try? await config.update {
                if placement == .pill { $0.shell.pillScreens = screens } else { $0.shell.notchScreens = screens }
            }
        }
    }

    public func setShowMenuBarIcon(_ on: Bool) {
        showMenuBarIcon = on
        Task { try? await config.update { $0.shell.showMenuBarIcon = on } }
    }

    /// Turns the hub's Home or Shelf tab on or off; the last one left stays on (D7).
    public func setHubTabs(home: Bool, shelf: Bool) {
        guard home || shelf else { return }
        hubHome = home
        hubShelf = shelf
        Task { try? await config.update { $0.shell.hubHome = home; $0.shell.hubShelf = shelf } }
    }

    public func setShelfDragOut(_ choice: ShelfDragOut) {
        shelfDragOut = choice
        Task { try? await config.update { $0.shell.shelfDragOut = choice } }
    }

    public func isOn(_ feature: NotchFeature) -> Bool { features.contains(feature) }

    /// Turns one of the notch's features on or off (N1).
    public func set(_ feature: NotchFeature, on: Bool) {
        if on { features.insert(feature) } else { features.remove(feature) }
        onChange?()
        Task { try? await config.update { feature.set(on, in: &$0.shell) } }
    }

    /// Turns the earcons on or off; turning them on plays each once, so you know what you chose (B1).
    public func setSounds(_ on: Bool) {
        sounds = on
        Earcons.shared.enabled = on
        if on { Earcons.shared.preview() }
        Task { try? await config.update { $0.shell.sounds = on } }
    }

    /// Shows or hides one calendar, or one reminder list, in the hub (N3).
    public func setShown(_ calendar: CalendarInfo, _ shown: Bool) {
        let id = calendar.id
        let reminders = calendar.kind == .reminders
        if reminders {
            if shown { hiddenReminderLists.remove(id) } else { hiddenReminderLists.insert(id) }
        } else {
            if shown { hiddenCalendars.remove(id) } else { hiddenCalendars.insert(id) }
        }
        onCalendarsChange?()
        // One id in or out of what's stored, saved after the click before it, so saves can't land
        // out of order or undo each other.
        calendarSaves += 1
        let previous = calendarSave
        let config = config
        calendarSave = Task { [weak self] in
            await previous?.value
            try? await config.update { stored in
                var ids = Set(reminders ? stored.shell.hiddenReminderLists : stored.shell.hiddenCalendars)
                if shown { ids.remove(id) } else { ids.insert(id) }
                if reminders { stored.shell.hiddenReminderLists = ids.sorted() } else { stored.shell.hiddenCalendars = ids.sorted() }
            }
            self?.calendarSaves -= 1
        }
    }

    public func isShown(_ calendar: CalendarInfo) -> Bool {
        calendar.kind == .reminders ? !hiddenReminderLists.contains(calendar.id) : !hiddenCalendars.contains(calendar.id)
    }

    public func setVisualizerSound(_ on: Bool) {
        visualizerSound = on
        Task { try? await config.update { $0.shell.visualizerSound = on } }
    }

    public func setNotchStyle(_ style: NotchStyle) {
        notchStyle = style
        onChange?()
        Task { try? await config.update { $0.shell.notchStyle = style } }
    }

    public func setPillStyle(_ style: NotchStyle) {
        pillStyle = style
        onChange?()
        Task { try? await config.update { $0.shell.pillStyle = style } }
    }

    public func setLiquidGlass(_ mode: LiquidGlassMode) {
        liquidGlass = mode
        onChange?()
        Task { try? await config.update { $0.shell.liquidGlass = mode } }
    }

    public func setReduceTransparency(_ on: Bool) {
        reduceTransparency = on
        onChange?()
        Task { try? await config.update { $0.shell.reduceTransparency = on } }
    }

    public func setCaptions(_ on: Bool) {
        captions = on
        onChange?()
        Task { try? await config.update { $0.shell.captions = on } }
    }

    public func setPlacement(_ placement: NotchPlacement) {
        endDemo()
        pendingPlacement = placement
        setting = placement
        resolve()
        Task { [weak self] in
            try? await self?.config.update { $0.shell.notch = placement }
            if self?.pendingPlacement == placement { self?.pendingPlacement = nil }
        }
    }

    /// Sample activities for `seconds`, to check how the notch or pill looks without a meeting.
    /// `placement` shows them there for the demo only; your setting isn't changed.
    public func demo(seconds: Int, placement: NotchPlacement? = nil) {
        demoTask?.cancel()
        demoPlacement = placement
        resolve()
        set(Activity(id: "demo.recording", kind: .recording, title: "Recording", detail: "Teams call", started: Date().addingTimeInterval(-751), symbol: "record.circle.fill"))
        set(Activity(id: "demo.music", kind: .nowPlaying, title: "Now playing", detail: "Sample track", symbol: "music.note"))
        demoTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.endDemo()
        }
    }

    /// Ends a demo now: its samples go, and the place follows your setting again (review fix: turning
    /// live activity off during a pill demo did nothing until it ended).
    private func endDemo() {
        demoTask?.cancel()
        demoTask = nil
        guard demoPlacement != nil || stack.activities.contains(where: { $0.id.hasPrefix("demo.") }) else { return }
        demoPlacement = nil
        remove("demo.recording")
        remove("demo.music")
        resolve()
    }

    private func resolve() {
        let running = NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)
        otherNotchApp = running.compactMap { ShellPlacement.otherNotchApps[$0] }.first
        (placement, reason) = ShellPlacement.resolve(demoPlacement ?? setting, runningApps: running)
        if demoPlacement != nil { reason = "a demo; your setting is \(setting.rawValue)" }
        onChange?()
    }
}

/// A panel that takes the keyboard only when you click a text field in it (the hub's quick note),
/// so buttons and hovering never steal your typing. (Taking it on hover, so Liquid Glass draws as
/// active, was tried and taken out on 2026-12-20: it ended a password field's secure input and
/// could lose or reorder keys; see N1.md.)
private final class ShellPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// One notch or pill panel per screen (PLAN.md §9).
public final class NotchController {
    nonisolated public struct ScreenInfo: Codable, Sendable {
        public var name: String
        public var frame: ShellRect
        public var notch: ShellRect
        public var hasCameraNotch: Bool
        public var panel: ShellRect?
    }

    private struct Screen {
        var screen: NSScreen
        var notch: ShellRect
        var isReal: Bool
        var menuBarHeight: Double
        var panel: ShellPanel
        var state: NotchState
    }

    private let model: ShellModel
    /// The open notch's hub (M1.8): meeting, now playing, calendar, shelf, mirror. Without it the
    /// notch shows activities only.
    public var hub: HubModel? { didSet { refresh() } }
    /// A menu-bar Live Activity stands in for the pill (N2): the pill stays hidden meanwhile.
    public var pillReplaced = false {
        didSet { if pillReplaced != oldValue { refresh() } }
    }
    /// The notch's optional features (N1), for the Notch section's switches.
    public var features: NotchFeatures? {
        didSet { features?.setGestures = { [weak self] on in self?.setGestures(on) } }
    }
    /// Dictation's strip (M2.1): while it's up it takes the notch (or the pill), over everything else.
    public var dictation: DictationHUDModel? {
        didSet {
            dictation?.onVisibilityChange = { [weak self] in self?.refresh() }
            refresh()
        }
    }
    /// Autocomplete's suggestion (M3.14), on the screen you're typing on.
    public var suggestion: NotchSuggestionModel? {
        didSet {
            suggestion?.canShow = { [weak self] in self?.takesSuggestion ?? false }
            suggestion?.isPill = { [weak self] in self?.model.placement == .pill }
            suggestion?.onVisibilityChange = { [weak self] in self?.refresh() }
            refresh()
        }
    }

    /// A notch or pill on the screen with the key window, with nothing in it that comes before a
    /// suggestion: dictation, a prompt's buttons, or the hub open under the pointer.
    private var takesSuggestion: Bool {
        guard model.placement == .notch || model.placement == .pill, dictation?.isVisible != true, let index = currentActiveIndex else { return false }
        if suggestion?.isVisible == true, index != lastActiveIndex { refresh() }
        let names = screens.map(\.screen.localizedName)
        guard model.screens(for: model.placement).pick(screens: names, active: index).contains(index) else { return false }
        return screens[index].state.takesSuggestion
    }

    // MARK: The pill's suggestion island (M3.14)

    private var islandPanel: NSPanel?
    private let island = SuggestionIslandState()
    /// Bumped by every change, so an older grow or hide does nothing.
    private var islandGeneration = 0

    /// Shows, moves or takes away the island for the current suggestion. The pill under it is hidden
    /// meanwhile, but keeps its panel: its clicks and its hub don't change.
    private func updateIsland() {
        let wanted = suggestion?.isVisible == true && model.placement == .pill
        guard wanted, let index = currentActiveIndex ?? lastActiveIndex, screens.indices.contains(index) else { return closeIsland() }
        let item = screens[index]
        let recording = model.stack.activities.first { $0.id == "meeting" && $0.kind == .recording }
        island.suggestion = suggestion
        if island.recording != recording { island.recording = recording }
        island.style = model.pillStyle
        island.reduceTransparency = model.reduceTransparency
        island.liquid = model.liquidGlass.isOn(lowPowerMode: MotionTierModel.shared.effective.lowPowerMode)
        island.menuBarHeight = item.menuBarHeight
        // Another notch app keeps the camera to itself: under the menu bar then (review fix).
        island.camera = item.isReal && model.otherNotchApp == nil ? CGSize(width: item.notch.width, height: item.notch.height) : nil
        for (other, screen) in screens.enumerated() { screen.state.underIsland = other == index }
        let panel = islandPanel ?? makeIslandPanel()
        islandPanel = panel
        let size = SuggestionIslandView.panelSize
        let screen = item.screen.frame
        let frame = CGRect(x: screen.midX - size.width / 2, y: screen.maxY - size.height, width: size.width, height: size.height)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        guard !panel.isVisible || !island.open else { return }
        island.closing = false
        islandGeneration += 1
        let generation = islandGeneration
        if !panel.isVisible {
            island.fromPill = item.panel.isVisible && item.state.stack.top != nil
            island.pillWidth = item.panel.frame.width
            panel.orderFrontRegardless()
            // Drawn closed first, so it grows from the pill or the camera, not from midway.
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.islandGeneration == generation else { return }
            withAnimation(NotchView.morph) { self.island.open = true }
        }
    }

    /// Shrinks the island back where it came from, then takes its panel away.
    private func closeIsland() {
        guard let panel = islandPanel, panel.isVisible, island.open || !screens.allSatisfy({ !$0.state.underIsland }) else { return }
        islandGeneration += 1
        let generation = islandGeneration
        // It fades as it shrinks, so no empty capsule covers the pill, dictation or a prompt (review fix).
        withAnimation(NotchView.morph) { island.open = false }
        withAnimation(NotchView.morph == nil ? nil : .easeOut(duration: 0.18)) { island.closing = true }
        screens.forEach { $0.state.underIsland = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.morphTime) { [weak self] in
            guard let self, self.islandGeneration == generation else { return }
            panel.orderOut(nil)
            self.island.suggestion = nil
        }
    }

    private func makeIslandPanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 4)  // Over the pill's.
        panel.collectionBehavior = [.fullScreenAuxiliary, .stationary, .canJoinAllSpaces, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.sharingType = .none  // Never in a screen share, like the notch.
        panel.contentView = NSHostingView(rootView: SuggestionIslandView(state: island))
        return panel
    }

    private var screens: [Screen] = []
    private var hoverTimer: Timer?
    /// Mouse monitors that drive hovering while any notch is on screen (Q1).
    private var hoverMonitors: [Any] = []
    /// Counts `openHub` calls; while one holds the hub open, hovering stays off (review fix: a
    /// refresh meanwhile, from a caption say, turned it back on and the pointer closed the hub).
    private var pinnedHub = 0
    private var hubPinned = false
    private var observer: (any NSObjectProtocol)?
    private var activeObserver: (any NSObjectProtocol)?
    /// The screen you were working on at the last refresh, for "The screen you're working on".
    private var lastActiveIndex: Int?

    static let activitySize = (width: 400.0, height: 132.0)
    static let hubSize = (width: 520.0, height: 248.0)
    /// The open notch: the hub's size when there is one.
    @MainActor static var expandedSize = activitySize
    /// The notch panel's size: room for its largest scene (the hub); scenes draw top-centred in it.
    static let panelSize = (width: 520.0, height: 248.0)
    static let pillSize = (width: 260.0, height: 30.0)
    /// The pill grows to fit buttons, such as Record on a call prompt.
    static let pillWithActionsWidth = 430.0
    static let wing = 84.0
    /// How close to the top a drawn notch's hover must be, in points.
    static let drawnNotchEdge = 3.0

    public init(model: ShellModel) {
        self.model = model
        model.onChange = { [weak self] in self?.refresh() }
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuild() }
        }
        // Switching to an app on another display moves a notch set to follow you.
        activeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.followActiveScreen() }
        }
        // A menu open from the hub (a shelf file's) reaches outside it: the hub stays while it's
        // open, and the pointer is checked again once it closes (the user's report: choosing Ask
        // closed the notch).
        menuObservers.append(NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.menuOpen = true }
        })
        menuObservers.append(NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.menuOpen = false
                self?.recheckHover(after: Self.hoverGrace)
            }
        })
        // Typing in the hub keeps it open; clicking elsewhere (the panel giving up the keyboard)
        // lets it close.
        menuObservers.append(NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] note in
            let isPanel = note.object is ShellPanel
            MainActor.assumeIsolated {
                guard isPanel else { return }
                self?.recheckHover(after: 0.05)
            }
        })
        rebuild()
    }

    private var menuObservers: [any NSObjectProtocol] = []
    /// A menu is open: the hub doesn't close under it.
    private var menuOpen = false

    /// A text field in this panel has the keyboard: the hub stays while you type.
    private func typing(in item: Screen) -> Bool {
        item.panel.isKeyWindow && item.panel.firstResponder is NSText
    }

    /// The screens and what's shown on each, for `shell.status`.
    public var screenInfo: [ScreenInfo] {
        screens.map { item in
            ScreenInfo(
                name: item.screen.localizedName, frame: ShellRect(item.screen.frame), notch: item.notch, hasCameraNotch: item.isReal,
                panel: item.panel.isVisible ? ShellRect(item.panel.frame) : nil)
        }
    }

    /// New panels for the current screens.
    private func rebuild() {
        screens.forEach { $0.panel.orderOut(nil) }
        screens = NSScreen.screens.map { screen in
            let frame = ShellRect(screen.frame)
            let menuBar = max(screen.frame.maxY - screen.visibleFrame.maxY, NSStatusBar.system.thickness)
            let (notch, isReal) = ShellGeometry.notch(
                screen: frame, leftAreaWidth: screen.auxiliaryTopLeftArea.map { Double($0.width) }, rightAreaWidth: screen.auxiliaryTopRightArea.map { Double($0.width) },
                topInset: screen.safeAreaInsets.top, menuBarHeight: menuBar)
            let panel = ShellPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
            panel.collectionBehavior = [.fullScreenAuxiliary, .stationary, .canJoinAllSpaces, .ignoresCycle]
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.isReleasedWhenClosed = false
            panel.becomesKeyOnlyIfNeeded = true
            // Yours only: left out of screen sharing, recordings and screenshots, so a call never
            // sees the notch, the hub or dictation, even while you have it open.
            panel.sharingType = .none
            let state = NotchState()
            state.notchWidth = notch.width
            state.notchHeight = notch.height
            state.isReal = isReal
            state.onPillHub = { [weak self] in self?.suggestion?.recheck() }
            return Screen(screen: screen, notch: notch, isReal: isReal, menuBarHeight: menuBar, panel: panel, state: state)
        }
        refresh()
    }

    /// Shows, hides and places the panels for the current activities and placement.
    func refresh() {
        Self.expandedSize = hub == nil ? Self.activitySize : Self.hubSize
        let hasActivity = !model.stack.isEmpty && model.placement != .off
        // Dictating shows on the screen you're working on: the one with the key window.
        let dictating = dictation?.isVisible == true && model.placement != .off
        // Only the screens chosen in Settings; "active" follows the screen with the key window.
        let names = screens.map(\.screen.localizedName)
        let activeIndex = currentActiveIndex
        lastActiveIndex = activeIndex
        let chosen = Set(model.screens(for: model.placement).pick(screens: names, active: activeIndex))
        // Dictating shows on the screen you're working on, if it's one of them; else the first.
        let dictationIndex = activeIndex.flatMap { chosen.contains($0) ? $0 : nil } ?? chosen.min()
        var anyShown = false
        for (index, item) in screens.enumerated() {
            guard chosen.contains(index) else {
                collapse(item)
                item.state.hub = nil
                item.state.dictation = nil
                item.state.suggestion = nil
                hide(item)
                continue
            }
            item.state.stack = model.stack
            item.state.pill = model.placement == .pill
            item.state.dictation = dictating && index == dictationIndex ? dictation : nil
            item.state.suggestion = suggestion?.isVisible == true && model.placement == .notch && index == activeIndex ? suggestion : nil
            item.state.notice = model.notice
            item.state.captions = model.captions
            item.state.reduceTransparency = model.reduceTransparency
            item.state.style = model.notchStyle
            item.state.pillStyle = model.pillStyle
            item.state.liquidGlass = model.liquidGlass
            // The hub lives in every notch shown, always there to hover: the camera notch's, and
            // on a screen without one a drawn notch at the top centre (invisible until it opens).
            let hubHere = hub != nil && model.placement == .notch
            item.state.hub = hubHere ? hub : nil
            item.state.pillHub = model.placement == .pill ? hub : nil
            var show = hasActivity || (hubHere && item.isReal) || item.state.dictation != nil || item.state.suggestion != nil || (model.notice != nil && model.placement != .off)
            // The Live Activity beside the clock says it instead (N2); dictation's strip still shows.
            if model.placement == .pill, pillReplaced, item.state.dictation == nil { show = false }
            anyShown = anyShown || (show && model.placement == .notch)
            // A drawn notch keeps its panel up (empty and click-through) so a drag can open it.
            let waiting = hubHere && !item.isReal && !show
            anyShown = anyShown || waiting
            guard show || waiting else {
                hide(item)
                continue
            }
            item.state.hideGeneration += 1  // Cancels a hide still waiting for its shrink, or a pending grow.
            item.state.hiding = false
            let hasActions = !(model.stack.top?.actions.isEmpty ?? true)
            item.state.onAction = model.onAction
            let pillWidth = item.state.dictation != nil ? DictationPillView.size.width : hasActions ? Self.pillWithActionsWidth : Self.pillSize.width
            let scene = item.state.liveScene
            // A prompt takes clicks, so its panel is exactly its size; other scenes are click-through
            // and share the largest size, so they can change without moving the window.
            let notchSize = if case .prompt = scene {
                scene.size(notchWidth: item.notch.width, notchHeight: item.notch.height)
            } else {
                Self.panelSize
            }
            let frame = model.placement == .pill
                ? ShellGeometry.pill(
                    screen: ShellRect(item.screen.frame), menuBarHeight: item.menuBarHeight, width: pillWidth, height: Self.pillSize.height)
                : ShellGeometry.expanded(notch: item.notch, width: notchSize.width, height: notchSize.height)
            // A new panel comes with an empty default view, so check for the view this placement needs.
            if model.placement == .pill, !(item.panel.contentView is NSHostingView<PillView>) {
                item.panel.contentView = NSHostingView(rootView: PillView(state: item.state))
            } else if model.placement == .notch, !(item.panel.contentView is NSHostingView<NotchView>) {
                item.panel.contentView = NSHostingView(rootView: NotchView(state: item.state))
            }
            // Another notch app keeps a window over the notch at the same level; when you've chosen
            // the notch anyway, Mindora goes one level higher while it has something to show.
            let raised = model.otherNotchApp != nil && model.placement == .notch
            let level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + (raised ? 4 : 3))
            let levelChanged = item.panel.level != level
            if levelChanged { item.panel.level = level }
            let target = CGRect(frame)
            let comingOn = !item.panel.isVisible
            let current = item.panel.frame
            let frameChanged = current != target
            item.state.frameGeneration += 1
            if model.placement == .notch, !comingOn, target.width < current.width || target.height < current.height {
                // Shrinking (to a prompt's tight frame): wait for the shape to finish morphing, or
                // the window would cut it off mid-animation. Both frames are centred on the notch
                // and hang from the top, so the content never moves.
                let generation = item.state.frameGeneration
                let panel = item.panel
                let state = item.state
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.morphTime) {
                    guard state.frameGeneration == generation, panel.isVisible else { return }
                    panel.setFrame(target, display: true)
                }
            } else if frameChanged {
                item.panel.setFrame(target, display: true)
            }
            // The pill takes clicks only while it has buttons; otherwise it's click-through.
            // The notch takes clicks only while open; closed it's click-through (a panel reused
            // from the pill could otherwise keep catching clicks under the hub's area).
            // Dictation's strip is always click-through: it must never take a click or the keyboard.
            // The pill takes clicks while it has buttons or a hub to open (UI5).
            item.panel.ignoresMouseEvents = item.state.dictation != nil
                || (model.placement == .pill ? !hasActions && item.state.pillHub == nil : !scene.isInteractive)
            if comingOn, model.placement == .notch {
                // Appear behind the camera notch, then grow out of it on the next pass.
                item.state.presented = false
                item.panel.orderFrontRegardless()
                // Draw the empty notch first, so the grow starts from the camera, not mid-way.
                item.panel.contentView?.layoutSubtreeIfNeeded()
                item.panel.displayIfNeeded()
                let state = item.state
                let generation = state.hideGeneration
                DispatchQueue.main.async {
                    // A hide (or another refresh) since then wins.
                    guard state.hideGeneration == generation else { return }
                    withAnimation(NotchView.morph) { state.presented = true }
                }
            } else {
                item.state.presented = true
                // Only when something about the window changed (Q1): captions change the activity on
                // every line, and ordering each panel front every time was a window-server round trip.
                if comingOn || frameChanged || levelChanged { item.panel.orderFrontRegardless() }
            }
        }
        updateHoverTimer(anyShown)
        // Now playing is read only while a hub notch is on screen.
        // The pill's hub counts too (review fix: in pill placement the hub stopped polling).
        hub?.setShown(screens.contains { ($0.state.hub != nil || $0.state.pillHub != nil) && $0.panel.isVisible })
        // Something that comes first may have arrived: the suggestion goes back to the cursor.
        suggestion?.recheck()
        updateIsland()
    }

    /// The index of the screen with the key window.
    private var currentActiveIndex: Int? {
        NSScreen.main.flatMap { main in screens.firstIndex { $0.screen == main } }
    }

    /// Redraws when you've moved to another screen and a choice follows the active one.
    private func followActiveScreen() {
        guard model.screens(for: model.placement) == .active || dictation?.isVisible == true || suggestion?.isVisible == true else { return }
        if currentActiveIndex != lastActiveIndex { refresh() }
    }

    /// How long the morph takes to settle, before a window can shrink or go.
    static let morphTime = 0.5

    /// Shrinks the notch back behind the camera, then takes the panel away. The pill just goes.
    private func hide(_ item: Screen) {
        guard item.panel.isVisible else { return }
        guard item.panel.contentView is NSHostingView<NotchView> else {
            item.panel.orderOut(nil)
            return
        }
        // Already shrinking: let that finish rather than restart its clock on every refresh.
        guard !item.state.hiding else { return }
        item.state.hiding = true
        item.state.presented = false
        item.panel.ignoresMouseEvents = true
        item.state.hideGeneration += 1
        let generation = item.state.hideGeneration
        let panel = item.panel
        let state = item.state
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.morphTime) {
            guard state.hideGeneration == generation else { return }
            state.hiding = false
            panel.orderOut(nil)
        }
    }

    /// Expands a notch while the pointer is over it. Mouse events drive it (Q1, R4 4.3), so nothing
    /// runs while the pointer is still. A 10 Hz poll runs only while a notch is open (it closes even
    /// if the pointer leaves between events) or a mouse button is held (a drag session from another
    /// app sends no events to monitors, and a file dragged onto the notch must still open it).
    /// Checking the pointer, rather than tracking areas, keeps the collapsed notch click-through:
    /// an invisible panel never steals clicks.
    private func updateHoverTimer(_ needed: Bool) {
        guard needed else {
            stopHovering()
            screens.forEach { collapse($0) }
            return
        }
        guard !hubPinned, hoverMonitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        // Never from a held button: a drag under way (out of the shelf, as a pinned hub hands over
        // to hovering) would count as no drag (review fix).
        if NSEvent.pressedMouseButtons & 1 == 0 { dragBaseline = NSPasteboard(name: .drag).changeCount }
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            let down = event.type == .leftMouseDown
            MainActor.assumeIsolated { self?.pointerMoved(mouseDown: down) }
        }) {
            hoverMonitors.append(monitor)
        }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            let down = event.type == .leftMouseDown
            MainActor.assumeIsolated { self?.pointerMoved(mouseDown: down) }
            return event
        }) {
            hoverMonitors.append(monitor)
        }
        pointerMoved()
    }

    /// The drag pasteboard's count the last time no button was held. A real drag of files changes it;
    /// moving a window, selecting text or drawing a selection box doesn't (the user's report,
    /// 2026-12-21: dragging a window past the top of the screen opened the Shelf).
    private var dragBaseline = 0

    /// Files are being dragged now: the button is held, and the drag pasteboard has changed since
    /// it went down and carries files.
    private var draggingFiles: Bool {
        let pasteboard = NSPasteboard(name: .drag)
        return NotchController.isFileDrag(
            buttonHeld: NSEvent.pressedMouseButtons & 1 != 0, pasteboardChanged: pasteboard.changeCount != dragBaseline,
            hasFiles: pasteboard.types?.contains(.fileURL) == true)
    }

    nonisolated static func isFileDrag(buttonHeld: Bool, pasteboardChanged: Bool, hasFiles: Bool) -> Bool {
        buttonHeld && pasteboardChanged && hasFiles
    }

    /// Something is being dragged out of the hub now (the button went down inside the open hub, is
    /// still held, and the drag pasteboard changed since), so the hub stays open: closing it
    /// mid-drag removed the drag's source and cancelled the drop (the user's report, 2026-12-22:
    /// a file couldn't be dragged out of the shelf). A drag that only passes over the notch, from
    /// Finder say, doesn't keep it open (review fix). It closes as usual once the button is let go.
    nonisolated static func keepsOpenForDrag(buttonHeld: Bool, pasteboardChanged: Bool, startedInHub: Bool) -> Bool {
        buttonHeld && pasteboardChanged && startedInHub
    }

    /// Whether the left button, while held, went down inside an open hub; nil while it's up.
    private var pressStartedInHub: Bool?

    private var dragInProgress: Bool {
        NotchController.keepsOpenForDrag(
            buttonHeld: NSEvent.pressedMouseButtons & 1 != 0, pasteboardChanged: NSPasteboard(name: .drag).changeCount != dragBaseline,
            startedInHub: pressStartedInHub == true)
    }

    private func pointerInOpenHub() -> Bool {
        let pointer = NSEvent.mouseLocation
        return screens.contains { item in
            item.state.expanded
                && ShellGeometry.expanded(notch: item.notch, width: Self.expandedSize.width, height: Self.expandedSize.height)
                    .contains(x: pointer.x, y: pointer.y)
        }
    }

    private func pointerMoved(mouseDown: Bool = false) {
        // The baseline is taken while no button is held, never from the mouse-down itself: that
        // event can be handled after Finder has already written the drag (review fix).
        if NSEvent.pressedMouseButtons & 1 == 0 {
            dragBaseline = NSPasteboard(name: .drag).changeCount
            pressStartedInHub = nil
        } else if pressStartedInHub == nil {
            // The first look at a held button: the mouse-down itself (the local monitor sees clicks
            // in the hub at once), or the poll.
            pressStartedInHub = pointerInOpenHub()
        }
        checkHover()
        updateHoverPoll()
    }

    /// Polls only while a notch is open or a button is held, and stops otherwise.
    private func updateHoverPoll() {
        let needed = screens.contains { $0.state.expanded } || NSEvent.pressedMouseButtons != 0
        if needed, hoverTimer == nil {
            let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.pointerMoved() }
            }
            timer.tolerance = 0.03
            RunLoop.main.add(timer, forMode: .common)
            hoverTimer = timer
        } else if !needed, let timer = hoverTimer {
            timer.invalidate()
            hoverTimer = nil
        }
    }

    private func stopHovering() {
        // Nothing watches the button meanwhile, so what it pressed on is forgotten.
        pressStartedInHub = nil
        hoverMonitors.forEach(NSEvent.removeMonitor)
        hoverMonitors = []
        hoverTimer?.invalidate()
        hoverTimer = nil
    }

    private func checkHover() {
        // A hub opened on purpose (⌃⌥M, Preview) stays until its time is up: a check queued before
        // it opened mustn't close it (review fix).
        guard !hubPinned else { return }
        // A window moved to another display within the same app sends no notification.
        followActiveScreen()
        let pointer = NSEvent.mouseLocation
        for item in screens {
            var area = item.state.expanded
                ? ShellGeometry.expanded(notch: item.notch, width: Self.expandedSize.width, height: Self.expandedSize.height)
                : item.notch.widened(by: NotchView.ear)
            // A drawn notch (no camera) opens only with the pointer right at the top edge, not
            // anywhere in the menu bar's height: full-screen apps keep their toolbars up there.
            if !item.isReal, !item.state.expanded {
                area = ShellRect(x: area.x, y: area.maxY - Self.drawnNotchEdge, width: area.width, height: Self.drawnNotchEdge)
            }
            // A notch with nothing in it (no hub here, no activity) doesn't open, nor while dictating
            // or asking something (a prompt's buttons stay put).
            guard item.state.dictation == nil, item.state.hub != nil || !item.state.stack.isEmpty else { continue }
            if case .prompt = item.state.scene { continue }
            // Only a real drag of files counts: with the button held for anything else (moving a
            // window, selecting), the notch doesn't open at all.
            let dragging = draggingFiles
            let buttonHeld = NSEvent.pressedMouseButtons & 1 != 0
            let inside = area.contains(x: pointer.x, y: pointer.y)
            let now = Date()
            if inside {
                item.state.leftSince = nil
                guard !item.state.expanded, !item.state.dismissedUntilExit else { continue }
                if buttonHeld, !dragging {
                    item.state.hoverSince = nil
                    continue
                }
                // Opens after the pointer rests 150 ms (UI5), so passing it on the way to the menu
                // bar doesn't flash the hub; a drag opens at once, on the shelf.
                if !dragging, item.state.hoverSince.map({ now.timeIntervalSince($0) < Self.hoverIntent }) ?? true {
                    if item.state.hoverSince == nil {
                        item.state.hoverSince = now
                        recheckHover(after: Self.hoverIntent)
                    }
                    continue
                }
                item.state.hoverSince = nil
                withAnimation(NotchView.morph) { item.state.expanded = true }
                suggestion?.recheck()
                item.panel.ignoresMouseEvents = false
                item.state.hub?.opened()
                // Opened by dragging something onto it (the button is still held): the shelf is
                // where a drop goes.
                if dragging, item.state.hub?.visibleTabs.contains(.shelf) == true { item.state.hub?.tab = .shelf }
            } else {
                item.state.hoverSince = nil
                item.state.dismissedUntilExit = false
                guard item.state.expanded else { continue }
                // Not while a menu from it is open, you're typing in it, or a drag (out of the
                // shelf) is under way.
                if menuOpen || typing(in: item) || dragInProgress {
                    item.state.leftSince = nil
                    continue
                }
                // Closes 300 ms after the pointer leaves; coming back meanwhile keeps it open.
                guard let left = item.state.leftSince else {
                    item.state.leftSince = now
                    recheckHover(after: Self.hoverGrace)
                    continue
                }
                if now.timeIntervalSince(left) >= Self.hoverGrace {
                    item.state.leftSince = nil
                    collapse(item)
                }
            }
        }
    }

    /// How long the pointer rests on the notch before the hub opens, and how long it stays open
    /// after the pointer leaves (UI5).
    static let hoverIntent: TimeInterval = 0.15
    static let hoverGrace: TimeInterval = 0.3

    /// Looks again once a wait is up, in case the pointer stays still (no move events come).
    private func recheckHover(after seconds: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 0.02) { [weak self] in
            MainActor.assumeIsolated { self?.checkHover() }
        }
    }

    private var hubShortcutMonitors: [Any] = []

    /// ⌃⌥M opens the hub from anywhere (UI5). The monitors look only for that combination; no
    /// other key is kept or passed on.
    public func startHubShortcut() {
        guard hubShortcutMonitors.isEmpty else { return }
        func matches(_ event: NSEvent) -> Bool {
            event.keyCode == 46 && event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock) == [.control, .option]
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard matches(event) else { return }
            MainActor.assumeIsolated { _ = self?.toggleHubFromKeyboard() }
        }) {
            hubShortcutMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard matches(event) else { return event }
            // Swallowed only when a hub opened or closed (review fix: in pill placement none does,
            // and the key must still reach Mindora's own fields and shortcut recorders).
            let handled = MainActor.assumeIsolated { self?.toggleHubFromKeyboard() ?? false }
            return handled ? nil : event
        }) {
            hubShortcutMonitors.append(local)
        }
    }

    /// ⌃⌥M: closes an open hub, else opens one with the keyboard.
    private func toggleHubFromKeyboard() -> Bool {
        if let open = screens.first(where: { $0.state.expanded && $0.state.hub != nil }) {
            closeFromKeyboard(open)
            return true
        }
        return openHub(seconds: 10)
    }

    /// Closes a hub from the keyboard, and keeps it closed until the pointer leaves the notch.
    private func closeFromKeyboard(_ item: Screen) {
        pinnedHub += 1
        hubPinned = false
        collapse(item)
        item.state.dismissedUntilExit = true
        refresh()
    }

    /// Opens the hub on the camera-notch screen for `seconds`, as hovering does (`shell.hub`);
    /// false when no notch has a hub (pill placement, live activity off).
    @discardableResult
    public func openHub(seconds: Int, tab: HubTab? = nil) -> Bool {
        guard let item = screens.first(where: { $0.state.hub != nil && $0.isReal }) ?? screens.first(where: { $0.state.hub != nil })
        else { return false }
        item.state.hoverSince = nil
        item.state.leftSince = nil
        // No hovering until it closes again (`refresh` starts it then), or the pointer would close it at once.
        pinnedHub += 1
        let pin = pinnedHub
        hubPinned = true
        stopHovering()
        withAnimation(NotchView.morph) { item.state.expanded = true }
        suggestion?.recheck()
        item.panel.ignoresMouseEvents = false
        item.state.hub?.opened()
        if let tab { item.state.hub?.tab = tab }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, self.pinnedHub == pin else { return }  // A later openHub holds it now.
            self.hubPinned = false
            // Still under the pointer (you're using it): hovering takes over and keeps it open
            // (review fix: it closed under you, taking a quick note's keyboard with it).
            let pointer = NSEvent.mouseLocation
            let area = ShellGeometry.expanded(notch: item.notch, width: Self.expandedSize.width, height: Self.expandedSize.height)
            if !area.contains(x: pointer.x, y: pointer.y) {
                // A file being dragged out of the pinned hub's shelf: hovering takes over and
                // keeps it open until the drop (review fix: the pin's end closed it mid-drag).
                let held = NSEvent.pressedMouseButtons & 1 != 0
                if held, NSPasteboard(name: .drag).changeCount != self.dragBaseline {
                    self.pressStartedInHub = true
                } else {
                    self.collapse(item)
                }
            }
            self.refresh()
        }
        return true
    }

    // MARK: Gestures (N1)

    private var gestureMonitors: [Any] = []
    private var swipe = NotchSwipe()

    /// Two-finger swipes on the notch (`shell.gestures`, off by default): down over the closed
    /// notch opens the hub, up closes it, sideways over the open hub's Home tab skips the track.
    /// Only scroll events with the pointer on a notch count; nothing else is read.
    public func setGestures(_ on: Bool) {
        if !on {
            gestureMonitors.forEach(NSEvent.removeMonitor)
            gestureMonitors = []
            return
        }
        guard gestureMonitors.isEmpty else { return }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] event in
            MainActor.assumeIsolated { _ = self?.handleScroll(event) }
        }) {
            gestureMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] event in
            // The hub's own lists still scroll: only a swipe that did something is swallowed.
            MainActor.assumeIsolated { self?.handleScroll(event) == true } ? nil : event
        }) {
            gestureMonitors.append(local)
        }
    }

    /// True when the event made a swipe that did something.
    private func handleScroll(_ event: NSEvent) -> Bool {
        // Trackpad gestures only: a mouse wheel has no phases.
        guard event.hasPreciseScrollingDeltas, event.momentumPhase == [] else { return false }
        let pointer = NSEvent.mouseLocation
        guard let item = screens.first(where: { $0.state.hub != nil && $0.isReal && Self.gestureArea($0).contains(x: pointer.x, y: pointer.y) })
        else { return false }
        // Open, only the tab bar's strip closes it and only the now-playing card skips, so the
        // hub's own lists (the calendar, the day strip, an answer) still scroll (review fix).
        let hub = ShellGeometry.expanded(notch: item.notch, width: Self.expandedSize.width, height: Self.expandedSize.height)
        let inTopStrip = pointer.y >= hub.maxY - item.notch.height - Self.gestureStrip
        let overTrack = !inTopStrip && pointer.x <= hub.minX + Self.trackCardWidth
        guard let direction = swipe.add(
            deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY, inverted: event.isDirectionInvertedFromDevice,
            began: event.phase.contains(.began))
        else { return false }
        switch (direction, item.state.expanded) {
        case (.down, false):
            return openHub(seconds: 4)
        case (.up, true):
            guard inTopStrip else { return false }
            pinnedHub += 1
            hubPinned = false
            collapse(item)
            refresh()
            return true
        case (.left, true), (.right, true):
            guard overTrack, let model = item.state.hub, model.shownTab == .home, model.nowPlaying != nil else { return false }
            model.send(direction == .left ? .next : .previous)
            return true
        default:
            return false
        }
    }

    /// The open hub's top strip under the notch where an up-swipe closes it: the tabs' row.
    static let gestureStrip = 44.0
    /// The now-playing card's width from the hub's left edge, where a sideways swipe skips.
    static let trackCardWidth = 250.0

    /// Where a swipe counts: the camera notch and its ears while closed, the hub while open.
    private static func gestureArea(_ item: Screen) -> ShellRect {
        if item.state.expanded {
            return ShellGeometry.expanded(notch: item.notch, width: expandedSize.width, height: expandedSize.height)
        }
        let notch = item.notch
        return ShellRect(x: notch.x - NotchView.ear, y: notch.y, width: notch.width + 2 * NotchView.ear, height: notch.height)
    }

    private func collapse(_ item: Screen) {
        item.state.hoverSince = nil
        item.state.leftSince = nil
        if item.state.expanded {
            withAnimation(NotchView.morph) { item.state.expanded = false }
            item.state.hub?.closed()
        }
        item.panel.ignoresMouseEvents = true
        // A quick note field that had the keyboard gives it back, so your typing never goes
        // into a closed notch.
        if item.panel.isKeyWindow {
            item.panel.makeFirstResponder(nil)
            item.panel.orderOut(nil)
            item.panel.orderFrontRegardless()
        }
    }
}

extension ShellRect {
    init(_ rect: CGRect) {
        self.init(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
    }
}

extension CGRect {
    init(_ rect: ShellRect) {
        self.init(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
    }
}

/// What one screen's notch or pill shows.
@Observable
final class NotchState {
    var stack = ActivityStack()
    var expanded = false
    /// When the pointer came over the closed notch, and when it left the open one (UI5's hover
    /// intent and grace).
    @ObservationIgnored var hoverSince: Date?
    @ObservationIgnored var leftSince: Date?
    /// Closed with ⌃⌥M with the pointer still on it: it doesn't open again until the pointer has
    /// left, or hovering would reopen it at once.
    @ObservationIgnored var dismissedUntilExit = false
    /// The hub, reached from the pill by a click (UI5): Macs without a notch get Meeting, Home and
    /// Shelf too.
    var pillHub: HubModel?
    var pill = false
    var notchWidth = 200.0
    var notchHeight = 32.0
    var isReal = false
    var onAction: ((String, String) -> Void)?
    var hub: HubModel?
    /// Set while dictating on this screen: the strip replaces everything else.
    var dictation: DictationHUDModel?
    /// Set while autocomplete suggests on this screen (M3.14).
    var suggestion: NotchSuggestionModel?
    /// The suggestion's island is over this pill, which it grew out of (M3.14).
    var underIsland = false
    /// The pill's hub popover is open.
    var pillHubOpen = false {
        didSet { if pillHubOpen != oldValue { onPillHub?() } }
    }
    @ObservationIgnored var onPillHub: (() -> Void)?
    /// A quick notice in the ears.
    var notice: ShellNotice?
    /// Live captions under the notch while recording.
    var captions = true
    /// Solid instead of glass (Settings → General → Reduce transparency).
    var reduceTransparency = false
    var style = NotchStyle.blackToGlass
    var pillStyle = NotchStyle.blackToGlass
    var liquidGlass = LiquidGlassMode.exceptLowPower
    /// False while the panel is coming on screen or going away: the scene is then empty, so the
    /// shape grows out of the camera notch and shrinks back into it.
    var presented = true
    /// Bumped to cancel a pending hide or frame change when something new arrives.
    @ObservationIgnored var hideGeneration = 0
    /// True while shrinking away, before the panel is ordered out.
    @ObservationIgnored var hiding = false
    @ObservationIgnored var frameGeneration = 0
}

/// What the notch shows (the design's states): nothing but the camera notch; its ears; a quick
/// notice; a prompt with buttons (a call detected); a recording's live caption; dictation; or the
/// hub, open under the pointer.
enum NotchScene: Equatable {
    case empty
    case ears
    case notice(ShellNotice)
    case prompt(Activity)
    case recording
    case dictation
    /// Autocomplete's suggestion, on as many lines as it needs.
    case suggestion(lines: Int)
    case hub

    /// The panel's size for it: the ears are as wide as the notch plus an ear on each side.
    func size(notchWidth: Double, notchHeight: Double) -> (width: Double, height: Double) {
        switch self {
        case .empty: (notchWidth, notchHeight)  // Hidden behind the camera notch.
        case .ears, .notice: (notchWidth + 2 * NotchView.ear, notchHeight)
        case .prompt: (470, notchHeight + 56)
        case .recording: (460, notchHeight + 48)
        case .dictation: (DictationNotchView.size.width, DictationNotchView.size.height)
        case .suggestion(let lines): (SuggestionNotchView.width, notchHeight + 44 + Double(lines - 1) * SuggestionNotchView.lineHeight)
        case .hub: (NotchController.expandedSize.width, NotchController.expandedSize.height)
        }
    }

    /// The bottom corners' radius: small for the ears, rounder for a body.
    var cornerRadius: Double {
        switch self {
        case .empty: 8
        case .ears, .notice: 12
        case .prompt, .recording, .dictation, .suggestion: 22
        case .hub: 24
        }
    }

    /// Which scene, ignoring what's in it: content cross-fades only when this changes.
    var kind: Int {
        switch self {
        case .empty: 0
        case .ears: 1
        case .notice: 2
        case .prompt: 3
        case .recording: 4
        case .dictation: 5
        case .hub: 6
        case .suggestion: 7
        }
    }

    /// Takes clicks (it has buttons); every other scene is click-through.
    var isInteractive: Bool {
        switch self {
        case .prompt, .hub: true
        default: false
        }
    }
}

extension NotchState {
    /// The scene to show now, in priority order: dictation, a prompt, the hub when hovered, a
    /// notice, the recording's caption, the ears, nothing.
    var scene: NotchScene {
        presented ? liveScene : .empty
    }

    /// The scene as it is once on screen, ignoring `presented`: what the panel is sized and made
    /// clickable for, even while it's still growing out of the notch.
    var liveScene: NotchScene {
        // Dictating comes first; the voice assistant's answer gives way to an approval it may be
        // waiting on (M5.1 review fix: the strip is click-through, so the prompt couldn't be
        // answered and the run timed out).
        if let dictation, !dictation.showsAssistant { return .dictation }
        if let prompt { return .prompt(prompt) }
        if dictation != nil { return .dictation }
        if expanded, hub != nil { return .hub }
        // A warning is always seen; the suggestion goes back to the app meanwhile. Otherwise a
        // suggestion comes over a notice: Tab is armed for it. An empty strip gives way (review fix).
        if let notice, notice.isWarning { return .notice(notice) }
        if let suggestion, suggestion.hasContent { return .suggestion(lines: suggestion.lines) }
        if let notice { return .notice(notice) }
        if let suggestion { return .suggestion(lines: suggestion.lines) }
        if captions, hub != nil, stack.activities.contains(where: { $0.id == "meeting" && $0.kind == .recording }) { return .recording }
        // Music never opens the ears: what's playing is in the hub (the user's ask, 2026-12-20).
        if !stack.isEmpty { return .ears }
        return .empty
    }

    /// The prompt waiting for an answer. A call prompt never covers a recording that's already running.
    private var prompt: Activity? {
        let recording = stack.activities.contains { $0.id == "meeting" && $0.kind == .recording }
        return stack.activities.first { !$0.actions.isEmpty && $0.kind == .approval && !(recording && $0.id.hasPrefix("call.")) }
    }

    /// Nothing here comes before a suggestion (the same order as `liveScene`).
    var takesSuggestion: Bool {
        guard dictation == nil, prompt == nil, notice?.isWarning != true, !(expanded && hub != nil) else { return false }
        // The island hides the whole pill: not over a warning, a question (a second call's prompt
        // while recording too, which only the pill shows) or its open hub (review fix). A recording's
        // Pause and Stop come back with the pill, and a click there still opens the hub.
        guard pill else { return true }
        return !pillHubOpen && stack.top?.warning == nil
            && !stack.activities.contains { $0.kind == .approval && !$0.actions.isEmpty }
    }
}

/// The notch: black, hanging from the top. Its ears either side of the camera carry the Mindora
/// mark (left) and a status (right); a body opens below when there's more to say.
struct NotchView: View {
    let state: NotchState
    /// Each ear's width beside the camera.
    static let ear = 104.0
    /// The mark is one mark that travels between the ear and the hub's header (B13): matched
    /// geometry, never a fade out and in.
    @Namespace private var markSpace

    /// One motion for every change: the shape morphs, nothing pops. On power it's a spring
    /// critically damped enough not to wobble at the camera's edge; on battery a short ease; when
    /// saving power a shorter ease, with the content only fading (D1).
    static var morph: Animation? { MotionTierModel.shared.inputs.reduceMotion ? nil : MotionTierModel.shared.tier.morph }

    /// A panel's root view: it reads the tier itself and hands it to everything inside.
    private var motion: MotionTier { MotionTierModel.shared.tier }
    private var reduceMotion: Bool { MotionTierModel.shared.inputs.reduceMotion }

    var body: some View {
        let scene = state.scene
        var size = scene.size(notchWidth: state.notchWidth, notchHeight: state.notchHeight)
        // Without a camera notch there's nothing to hide behind: shrink up into the screen's edge.
        if scene == .empty, !state.isReal { size.height = 0 }
        let shape = UnevenRoundedRectangle(bottomLeadingRadius: scene.cornerRadius, bottomTrailingRadius: scene.cornerRadius)
        // One container, one clip: the outgoing scene can never draw outside the shrinking shape.
        return ZStack(alignment: .top) {
            content(scene)
                .id(scene.kind)
                .transition(.asymmetric(
                    insertion: (motion == .full ? AnyTransition.opacity.combined(with: .scale(scale: 0.94, anchor: .top)) : .opacity)
                        .animation(motion.morphContentIn),
                    removal: .opacity.animation(.easeIn(duration: 0.08))))
        }
        .frame(width: size.width, height: size.height, alignment: .top)
        .modifier(NotchSurface(
            style: state.style, shape: shape, height: size.height,
            camera: state.isReal ? CGSize(width: state.notchWidth, height: state.notchHeight) : nil, reduce: state.reduceTransparency,
            // Never Liquid Glass at the notch (the user's ask, 2026-12-20): macOS draws it as active
            // only in the key window, so it waited on the keyboard. The plain blur, drawn as active,
            // looks the same with or without it.
            glass: .off))
        .clipShape(shape)
        // Every tier morphs the shape, Efficient with a short ease: a jump read as broken (the
        // user's report, 2026-12-19, in Low Power Mode). One shape for 0.2 s costs next to nothing;
        // what Efficient stops is motion that loops.
        // Reduce Motion alone keeps the jump: the shape growing is the motion it asks to drop.
        .animation(reduceMotion ? nil : motion.morph, value: scene.kind)
        .animation(reduceMotion ? nil : motion.morph, value: size.width)
        .animation(reduceMotion ? nil : motion.morph, value: size.height)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        // Drawn as active always: the panel is rarely the key window, and controls and glass
        // shown inactive go grey (the user's report, 2026-12-19).
        .environment(\.controlActiveState, .key)
        .motionTier()
        .transparencyRoot(state.reduceTransparency)
    }

    @ViewBuilder private func content(_ scene: NotchScene) -> some View {
        switch scene {
        case .dictation:
            if let dictation = state.dictation {
                DictationNotchView(hud: dictation, notchWidth: state.notchWidth, notchHeight: state.notchHeight, drawsBackground: false)
            }
        case .suggestion:
            if let suggestion = state.suggestion {
                VStack(spacing: 0) {
                    // A recording keeps its dot and timer.
                    ears(left: { mark(suggestion.done ? .success : earMark) }, right: { StatusEar(state: state) })
                    SuggestionNotchView(model: suggestion).padding(.top, 9)
                    Spacer(minLength: 0)
                }
            }
        case .hub:
            if let hub = state.hub {
                VStack(spacing: 0) {
                    // The ear's mark has glided down into the hub's header.
                    ears(left: { EmptyView() }, right: { EmptyView() })
                    HubView(hub: hub, state: state, markSpace: markSpace, markState: earMark)
                        .padding(.horizontal, 22)
                        .padding(.bottom, 14)
                }
            }
        case .prompt(let prompt):
            VStack(spacing: 0) {
                ears(left: { mark(.idle) }, right: { earText(prompt.badge ?? "", weight: .semibold) })
                PromptBody(activity: prompt) { state.onAction?(prompt.id, $0) }
                    .padding(.horizontal, 22)
                    .padding(.top, 6)
                Spacer(minLength: 0)
            }
        case .recording:
            VStack(spacing: 0) {
                ears(left: { mark(recordingMark) }, right: { RecordingEar(activity: recording) })
                CaptionBody(meetings: state.hub?.meetings)
                    .padding(.horizontal, 22)
                    .padding(.top, 4)
                Spacer(minLength: 0)
            }
        case .notice(let notice):
            ears(left: {
                HStack(spacing: 7) {
                    if let symbol = notice.symbol {
                        Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).frame(width: 18)
                            .foregroundStyle(notice.isWarning ? Brand.needsApproval : .white)
                    } else {
                        mark(.success)
                    }
                    Text(notice.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                }
            }, right: {
                if let level = notice.level {
                    LevelBar(level: level).frame(width: 64)
                } else {
                    HStack(spacing: 4) {
                        Text(notice.detail).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                            .foregroundStyle(notice.isWarning ? Brand.needsApproval : .white)
                        if notice.symbol == nil {
                            Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Brand.success)
                        }
                    }
                }
            })
        case .ears:
            ears(left: {
                mark(earMark)
            }, right: { StatusEar(state: state) })
        case .empty:
            Color.clear
        }
    }

    private var recording: Activity? { state.stack.activities.first { $0.id == "meeting" } }

    private var recordingMark: MindoraMarkState { recording?.started == nil ? .muted : .recording }

    /// The left ear's mark for what's going on.
    private var earMark: MindoraMarkState {
        switch state.stack.top?.kind {
        case .recording?: recordingMark
        case .summarizing?: .thinking
        default: .idle
        }
    }

    private func mark(_ markState: MindoraMarkState) -> some View {
        MindoraMark(state: markState)
            .frame(width: MarkSize.notchEar, height: MarkSize.notchEar)
            .matchedGeometryEffect(id: "mark", in: markSpace)
    }

    private func earText(_ text: String, weight: Font.Weight = .regular) -> some View {
        Text(text).font(.system(size: 12, weight: weight)).lineLimit(1)
    }

    /// The row at menu-bar height: the left ear, the camera, the right ear.
    private func ears<Left: View, Right: View>(@ViewBuilder left: () -> Left, @ViewBuilder right: () -> Right) -> some View {
        HStack(spacing: 0) {
            left().padding(.leading, 18).frame(maxWidth: .infinity, alignment: .leading)
            Color.clear.frame(width: state.notchWidth)
            right().padding(.trailing, 16).frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(height: state.notchHeight)
    }
}

/// Volume or brightness as a bar in the right ear (N1).
struct LevelBar: View {
    let level: Double

    var body: some View {
        Capsule().fill(.white.opacity(0.22))
            .frame(height: 5)
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    Capsule().fill(.white).frame(width: proxy.size.width * min(1, max(0, level)))
                }
            }
            .accessibilityElement()
            .accessibilityValue("\(Int((level * 100).rounded())) percent")
    }
}

/// The right ear while recording: the timer, bold, and the call app's name.
private struct RecordingEar: View {
    let activity: Activity?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            HStack(spacing: 5) {
                // A problem stays in amber, in the app's place, until it's fixed (UI5).
                if let warning = activity?.warning {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10))
                    Text(warning).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                } else {
                    Text(activity?.elapsed(at: context.date) ?? "Paused").font(.system(size: 12, weight: .bold)).monospacedDigit()
                    if let app = activity?.badge {
                        Text(app).font(.system(size: 10)).foregroundStyle(.white.opacity(0.6))
                    }
                }
            }
            .foregroundStyle(activity?.warning == nil ? Color.white : Brand.needsApproval)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The right ear when closed: the recording's timer or "Summarizing"; never music (2026-12-20).
private struct StatusEar: View {
    let state: NotchState

    var body: some View {
        if let recording = state.stack.activities.first(where: { $0.id == "meeting" && $0.kind == .recording }) {
            RecordingEar(activity: recording)
        } else if let top = state.stack.top, top.kind == .summarizing {
            Text(top.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.8))
        } else if let top = state.stack.top {
            Text(top.badge ?? top.title).font(.system(size: 12)).lineLimit(1)
                .foregroundStyle(top.warning == nil ? Color.white : Brand.needsApproval)
        }
    }
}

/// "Teams call detected", "Weekly sync · 4 people", and its buttons (the design's state 1).
private struct PromptBody: View {
    let activity: Activity
    let act: (String) -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(activity.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                if let detail = activity.detail {
                    Text(detail).font(.system(size: 11)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            // The design shows two buttons; "Never" stays in the menu-bar window.
            ForEach(activity.actions.filter { $0.id != "never" }) { action in
                Button(action.title) { act(action.id) }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: action.isPrimary ? .semibold : .medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(action.isPrimary ? Brand.blue : Color.white.opacity(0.16)))
                    .accessibilityLabel("\(action.title): \(activity.title)")
            }
        }
    }
}

/// The recording's latest line: who said it, in color, and what (the design's state 2).
private struct CaptionBody: View {
    let meetings: MeetingModel?

    var body: some View {
        let line = meetings?.transcript.last
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let line {
                Text(line.displayName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(line.speaker == .me ? Brand.success : Brand.blue)
                Text(line.text)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(2)
                    .truncationMode(.head)
            } else {
                Text(meetings?.isPaused == true ? "Paused" : "Listening…").font(.system(size: 13)).foregroundStyle(.white.opacity(0.6))
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The pill: the top activity in a small capsule below the menu bar, used when the notch is taken.
struct PillView: View {
    let state: NotchState

    /// The pill's mark for an activity: recording (muted while paused), thinking while a summary
    /// is written, idle otherwise (B14), as the notch's left ear shows it.
    static func markState(for activity: Activity) -> MindoraMarkState {
        switch activity.kind {
        case .recording: activity.started == nil ? .muted : .recording
        case .summarizing: .thinking
        default: .idle
        }
    }
    @State private var showsHub = false
    @Environment(\.accessibilityReduceTransparency) private var systemReduce
    /// The system's Reduce transparency or Mindora's own (Settings → General).
    private var reduceTransparency: Bool { systemReduce || state.reduceTransparency }

    var body: some View {
        Group {
            if let dictation = state.dictation {
                DictationPillView(hud: dictation)
            } else {
                activityPill
                    .opacity(state.underIsland ? 0 : 1)
                    .animation(.easeInOut(duration: 0.12), value: state.underIsland)
                    .overlay {
                        // A faded view takes no clicks: this one opens the hub meanwhile (review fix).
                        if state.underIsland, state.pillHub != nil {
                            Color.clear.contentShape(Capsule()).onTapGesture { showsHub.toggle() }
                        }
                    }
            }
        }
        .transparencyRoot(state.reduceTransparency)
        .motionTier()
    }

    @ViewBuilder private var activityPill: some View {
        if let top = state.stack.top {
            // One container for the pill's glass and its buttons, so they render as one layer.
            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 6) {
                    // The mark leads, in the activity's state (B14, BPillLive); a warning keeps its
                    // amber triangle, since the mark's problem look settles back to idle.
                    if top.warning != nil {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Brand.needsApproval)
                    } else {
                        MindoraMark(state: PillView.markState(for: top))
                            .frame(width: MarkSize.pill, height: MarkSize.pill)
                    }
                    Text(top.warning ?? top.title).fontWeight(.semibold)
                    if top.elapsed(at: .now) != nil {
                        // Only the clock ticks each second (Q1), not the whole glass pill.
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Text(top.elapsed(at: context.date) ?? "").monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    if let detail = top.detail, !top.actions.isEmpty {
                        Text(detail).foregroundStyle(.secondary)
                    }
                    if !top.actions.isEmpty {
                        ActionButtons(actions: top.actions) { state.onAction?(top.id, $0) }
                    } else if state.stack.activities.count > 1 {
                        Text("+\(state.stack.activities.count - 1)").foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 12))
                .padding(.horizontal, 12)
                .frame(height: NotchController.pillSize.height)
                .pillSurface(style: state.pillStyle, reduceTransparency: reduceTransparency, liquid: state.liquidGlass.isOn(lowPowerMode: MotionTierModel.shared.effective.lowPowerMode))
                .overlay(Capsule().strokeBorder(.white.opacity(0.15)))
            }
            .frame(width: top.actions.isEmpty ? NotchController.pillSize.width : NotchController.pillWithActionsWidth, height: NotchController.pillSize.height)
            .foregroundStyle(.white)
            .environment(\.colorScheme, .dark)
            // A click opens the same hub as the notch's, as a glass popover under the pill (UI5).
            .contentShape(Capsule())
            .onTapGesture { if state.pillHub != nil { showsHub.toggle() } }
            // Opened and closed like the notch's hub, so it loads today's events and the track
            // playing, and starts on Meeting while recording (review fix).
            .onChange(of: showsHub) { _, shown in
                state.pillHubOpen = shown
                if shown { state.pillHub?.opened() } else { state.pillHub?.closed() }
            }
            // Gone with its pill (dictation took over, the activity ended): closed too (review fix).
            .onDisappear {
                if showsHub {
                    showsHub = false
                    state.pillHubOpen = false
                    state.pillHub?.closed()
                }
            }
            .popover(isPresented: $showsHub, arrowEdge: .bottom) {
                if let hub = state.pillHub {
                    HubView(hub: hub, state: state)
                        .padding(14)
                        .frame(width: 440, height: 300)
                        .environment(\.colorScheme, .dark)
                        .motionTier()
                }
            }
            .accessibilityHint(state.pillHub == nil ? "" : "Click to open the hub")
        }
    }
}

/// A live activity's buttons (Not now, Record) in the pill and the notch hub: small glass
/// capsules, the primary one red `.glassProminent`. Always on a dark surface, so the dark scheme
/// keeps their text white. The caller puts them in a `GlassEffectContainer` with the row.
struct ActionButtons: View {
    let actions: [ActivityAction]
    /// False at the notch: plain capsules on its blur, no Liquid Glass buttons (the user's ask,
    /// 2026-12-20). The pill keeps its glass buttons.
    var glass = true
    let act: (String) -> Void

    var body: some View {
        HStack(spacing: 6) {
            ForEach(actions) { action in
                if glass {
                    Button(action.title) { act(action.id) }
                        .font(.system(size: 11, weight: action.isPrimary ? .semibold : .regular))
                        .glassActionStyle(primary: action.isPrimary)
                } else {
                    Button(action.title) { act(action.id) }
                        .font(.system(size: 11, weight: action.isPrimary ? .semibold : .regular))
                        .buttonStyle(NotchButtonStyle(fill: action.isPrimary ? Brand.recording : nil))
                }
            }
        }
        .controlSize(.small)
        .environment(\.colorScheme, .dark)
    }
}

/// A button in the notch and its hub (the user's ask, 2026-12-20: no Liquid Glass buttons there,
/// the background blur stays): a plain capsule, white at low opacity, or a solid colour for the
/// primary action; a little brighter while pressed.
struct NotchButtonStyle: ButtonStyle {
    var fill: Color?

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(fill.map { AnyShapeStyle($0.opacity(configuration.isPressed ? 0.8 : 1)) }
                    ?? AnyShapeStyle(Color.white.opacity(configuration.isPressed ? 0.26 : 0.16))))
            .contentShape(Capsule())
    }
}

extension View {
    /// A small action button on a dark surface: `.glass`, or red `.glassProminent` for the primary one.
    @ViewBuilder
    func glassActionStyle(primary: Bool) -> some View {
        if primary {
            adaptiveGlassButton(prominent: true).tint(.red)
        } else {
            adaptiveGlassButton()
        }
    }

    /// The pill's capsule in its style (`shell.pillStyle`), as the notch's:
    /// - Black: solid black.
    /// - Black to glass: black along the top, fading into glass by the middle.
    /// - Tinted glass: Mindora blue through the glass all over.
    /// The glass is clear Liquid Glass, or a plain blur when Liquid Glass is off (`shell.liquidGlass`,
    /// off in Low Power Mode by default). Reduce Transparency makes it 85% black. The pill's panel is
    /// borderless, non-opaque and clear, so the glass samples the desktop behind it. Only the
    /// background changes between styles, so a change keeps the pill's content (review fix).
    func pillSurface(style: NotchStyle, reduceTransparency: Bool, liquid: Bool, shape: some Shape = Capsule()) -> some View {
        let glassy = !reduceTransparency && style != .black
        return background {
            ZStack {
                if glassy && !liquid {
                    shape.fill(.ultraThinMaterial)
                        // Drawn as active: the pill's panel is never key, and an inactive material greys out.
                        .environment(\.controlActiveState, .key)
                        .environment(\.colorScheme, .dark)
                }
                // The colour is drawn over the glass, not asked of it as a tint, which macOS mutes
                // while the panel isn't key (as the notch's surface).
                if !glassy {
                    shape.fill(.black.opacity(reduceTransparency ? 0.85 : 1))
                } else if style == .tinted {
                    shape.fill(liquid ? NotchSurface<Capsule>.liquidTintColor : NotchSurface<Capsule>.tintColor)
                    shape.fill(.black.opacity(NotchSurface<Capsule>.depth(liquid: liquid)))
                } else {
                    shape.fill(.black.opacity(liquid ? NotchSurface<Capsule>.liquidGlassTint : NotchSurface<Capsule>.glassTint))
                    shape.fill(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.18), .init(color: .clear, location: 0.62)], startPoint: .top, endPoint: .bottom))
                }
            }
        }
        .glassEffect(glassy && liquid ? .clear : .identity, in: AnyShape(shape))
    }
}

/// The notch's surface for its style.
/// - Black: solid black, as the camera housing.
/// - Black to glass: black at the top, a gradient into dark Liquid Glass by about half way down
///   (the same on every screen). The gradient sits in front of the glass, both in the notch's one
///   shape, so they morph together.
/// - Tinted glass: dark glass all over (best on screens without a camera notch).
/// On a screen with a camera notch, the glass styles keep solid black only behind the camera itself,
/// feathered at its edge, so the camera housing never shows as a hole in the glass; the ears and the
/// body fade into glass as on any other screen. (Before: everything down to just below the camera was
/// solid black, which left the ears, notices, captions and prompts black on the MacBook's own screen.)
/// A faint black under the glass keeps white text readable on a busy wallpaper. Reduce
/// transparency (the system's or Mindora's) makes every style solid black.
///
/// The glass is Apple's clear Liquid Glass (`Glass.clear`), which bends and lights what's behind
/// it rather than frosting it (the user's ask, 2026-12-20: "instead of using blur it actually uses
/// liquid glass"). With Liquid Glass off (`shell.liquidGlass`; off in Low Power Mode by default)
/// the same styles are drawn over a plain blur, which costs less.
struct NotchSurface<S: Shape>: ViewModifier {
    let style: NotchStyle
    let shape: S
    let height: Double
    /// The camera notch's size on this screen; nil for a drawn notch.
    let camera: CGSize?
    let reduce: Bool
    var glass: LiquidGlassMode = .exceptLowPower
    @Environment(\.accessibilityReduceTransparency) private var systemReduce

    /// Liquid Glass now: the setting, and Low Power Mode as macOS reports it (observed, so the
    /// notch switches as Low Power Mode turns on or off).
    private var liquid: Bool { glass.isOn(lowPowerMode: MotionTierModel.shared.effective.lowPowerMode) }

    /// Black to glass's and the black notch's dark tint.
    static var tint: Double { 0.62 }
    /// Tinted glass's colour: Mindora blue through the glass, so it reads as tinted rather than as
    /// plain dark glass (the user's ask, 2026-12-19). Strong enough that white text stays clear.
    static var tintColor: Color { Brand.blueFill.opacity(0.55) }
    /// Black to glass's tint below the black: light, so the glass shows, yet dark enough that white
    /// text stays readable over a bright wallpaper.
    static var glassTint: Double { 0.28 }
    /// The same over clear Liquid Glass: the frosted middle (`frostInset`) keeps text readable, so
    /// no more dimming than over the blur.
    static var liquidGlassTint: Double { 0.28 }
    /// Liquid Glass as in macOS's own large glass panels (the user's reference, 2026-12-20): clear,
    /// bending glass around the rim, frosted toward the middle where the text is. The frost starts
    /// this far in from the edge and fades in over `frostFeather`.
    static var frostInset: Double { 14 }
    static var frostFeather: Double { 10 }
    /// Tinted glass over clear Liquid Glass: lighter than over the blur, so the glass still shows.
    static var liquidTintColor: Color { Brand.blueFill.opacity(0.42) }
    static func depth(liquid: Bool) -> Double { liquid ? 0.2 : 0.25 }
    /// How far the camera's black reaches past the housing on each side and below before its soft
    /// edge (a blur of `cameraFeather`): wide enough that the housing's own edge stays fully black.
    static var cameraMargin: Double { 6 }
    static var cameraFeather: Double { 3 }
    /// The camera housing's bottom corners (a MacBook's notch).
    static var cameraRadius: Double { 10 }

    func body(content: Content) -> some View {
        if reduce || systemReduce || style == .black {
            content.background(shape.fill(.black))
        } else {
            // Tinted glass: one even tint all over. Black to glass: no base wash, so below the black
            // gradient it really is glass (it used to sit under the same heavy tint as Tinted and
            // looked black; the user's report, 2026-12-19).
            // The colour is drawn over the glass rather than asked of it: macOS mutes a glass tint
            // to grey while the panel isn't the key window, and the notch almost never is (the
            // user's report, 2026-12-19: grey until a right-click made it key, then blue).
            let liquid = liquid
            // One view path for both, so turning Liquid Glass on or off (Low Power Mode changing)
            // keeps the content's state, such as a question half typed in Ask (review fix).
            content
                .background {
                    ZStack(alignment: .top) {
                        // The blur: all over without Liquid Glass; with it, only toward the middle,
                        // fading out before the rim so the clear glass shows there. Drawn as active
                        // (an inactive material greys out).
                        Rectangle().fill(.ultraThinMaterial)
                            .environment(\.controlActiveState, .key)
                            .environment(\.colorScheme, .dark)
                            .mask {
                                if liquid {
                                    shape.fill(.black).padding(Self.frostInset).blur(radius: Self.frostFeather)
                                } else {
                                    Rectangle()
                                }
                            }
                        if style == .tinted {
                            liquid ? Self.liquidTintColor : Self.tintColor
                            // A little depth under the blue, so text keeps its contrast on a bright wallpaper.
                            Color.black.opacity(Self.depth(liquid: liquid))
                        }
                        if style == .blackToGlass {
                            Color.black.opacity(liquid ? Self.liquidGlassTint : Self.glassTint)
                            gradient
                        }
                        if let camera { cameraBlack(camera) }
                    }
                    .clipShape(shape)
                }
                .glassEffect(liquid ? .clear : .identity, in: shape)
        }
    }

    /// Solid black behind the camera housing, a little wider and deeper than it, with a soft edge. It
    /// starts above the surface, so the blur softens only its sides and bottom.
    private func cameraBlack(_ size: CGSize) -> some View {
        let radius = Self.cameraRadius + Self.cameraMargin
        let lift = 2 * Self.cameraFeather
        return UnevenRoundedRectangle(bottomLeadingRadius: radius, bottomTrailingRadius: radius)
            .fill(.black)
            .frame(width: size.width + 2 * Self.cameraMargin, height: size.height + Self.cameraMargin + lift)
            .blur(radius: Self.cameraFeather)
            .offset(y: -lift)
    }

    /// Black at the top, fading out by about half way down (over at least 24 points, so small scenes
    /// such as the ears still blend).
    private var gradient: some View {
        let height = max(height, 1)
        let clear = min(max(24 / height, 0.55), 1)
        return LinearGradient(
            stops: [.init(color: .black, location: 0), .init(color: .black.opacity(0), location: clear)],
            startPoint: .top, endPoint: .bottom)
    }
}
