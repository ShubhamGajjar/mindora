import Foundation
import Logging
import Synchronization

/// What the engine gives autocomplete: `CompletionClient` (M3.1), or a fake in tests.
public protocol SuggestionEngine: Sendable {
    @discardableResult
    func load(_ model: CompletionModelLoad) async throws -> CompletionModelInfo
    /// `preamble` and `bias` are M3.4's personalization: nil and empty change nothing.
    func complete(
        session: String, textBeforeCaret: String, textAfterCaret: String?, maxTokens: Int, stop: CompletionStopRules,
        preamble: String?, bias: [CompletionBias]
    ) async throws -> CompletionReply
    func cancelAll() async
    /// Frees the model (the sidebar's manual override); the next suggestion loads it again.
    func unload() async throws
}

extension SuggestionEngine {
    public func unload() async throws {}
}

extension CompletionClient: SuggestionEngine {}

/// Autocomplete's OS parts, put together by the app (macOS) or a test (fakes).
public struct AutocompleteControllerParts: Sendable {
    public var reader: any TextContextReading
    /// A new listen-only key tap; nil to poll only.
    public var keystrokes: (@Sendable () -> any KeystrokeMonitoring)?
    /// The consuming tap, armed only while a suggestion shows.
    public var keys: any SuggestionKeyCapturing
    public var presenter: any SuggestionPresenting
    public var shortcuts: any GlobalShortcutRegistering
    public var engine: any SuggestionEngine
    public var inserter: any TextInserting
    public var spelling: any SpellChecking
    public var stats: (any AutocompleteStatsRecording)?
    /// Models on disk autocomplete can load (a discovery scan, off the main actor).
    public var installedModels: @Sendable () async -> [InstalledCompletionModel]
    public var fileExists: @Sendable (String) -> Bool
    /// How the key above Tab is labelled on this keyboard (\` or §).
    public var keyAboveTabSymbol: String
    /// The typing history and word counts (M3.4); nil turns personalization's recording and word choice off.
    public var history: TypingHistory?
    /// This Mac's specs, for the automatic model (M3.4); nil falls back to the fixed order.
    public var macSpecs: @Sendable () async -> MacSpecs?
    /// Your own notes in the vault, for word choice (M3.4): read off the actor, never stored.
    public var vaultTexts: @Sendable (URL, [String]) async -> [String]
    /// Swaps a misspelled word for its fix (M3.3b); nil offers no fixes.
    public var replacer: (any WordReplacing)?
    /// Reads text on screen with OCR, for the conversation above a field that Accessibility can't
    /// read (R5b); nil never reads the screen.
    public var screenText: (any ScreenTextReading)?
    /// Whether the Mac runs on battery now (M3.8); false on a Mac without one.
    public var onBattery: @Sendable () -> Bool
    /// Whether power is short (Low Power Mode, heat, a low battery): the model then unloads after
    /// 2 idle minutes instead of 15 (D5).
    public var savingPower: @Sendable () -> Bool
    /// Low Power Mode itself (B7): Battery's choices follow it, not heat (a hot Mac flapping would
    /// swap models every 30 s, B7 review).
    public var lowPowerMode: @Sendable () -> Bool = { false }
    /// Home › Memory's Auto unload: off, the engine keeps the model however long it idles.
    public var autoUnload: @Sendable () -> Bool = { true }
    /// On battery under 20%: Low Power Mode too, while Battery's "Under 20%" switch is on (B7).
    public var lowBattery: @Sendable () -> Bool = { false }
    /// Rewrites selected text by an instruction (M3.12's Rewrite, Casual, Formal, Shorter, Fix):
    /// instruction, selection, the app's bundle ID → the new text. Local models only. nil offers
    /// synonyms only.
    public var rewrite: (@Sendable (_ instruction: String, _ selection: String, _ bundleID: String?) async throws -> String)?

    public init(
        reader: any TextContextReading, keystrokes: (@Sendable () -> any KeystrokeMonitoring)?, keys: any SuggestionKeyCapturing,
        presenter: any SuggestionPresenting, shortcuts: any GlobalShortcutRegistering, engine: any SuggestionEngine,
        inserter: any TextInserting, spelling: any SpellChecking, stats: (any AutocompleteStatsRecording)?,
        installedModels: @escaping @Sendable () async -> [InstalledCompletionModel],
        fileExists: @escaping @Sendable (String) -> Bool = { FileManager.default.isReadableFile(atPath: $0) },
        keyAboveTabSymbol: String = "`", history: TypingHistory? = nil, macSpecs: @escaping @Sendable () async -> MacSpecs? = { nil },
        vaultTexts: @escaping @Sendable (URL, [String]) async -> [String] = { url, excluded in
            await Task.detached(priority: .utility) { VaultWriting.texts(vault: url, excludedFolders: excluded) }.value
        },
        replacer: (any WordReplacing)? = nil, screenText: (any ScreenTextReading)? = nil, onBattery: @escaping @Sendable () -> Bool = { false },
        savingPower: @escaping @Sendable () -> Bool = { false },
        rewrite: (@Sendable (_ instruction: String, _ selection: String, _ bundleID: String?) async throws -> String)? = nil
    ) {
        self.savingPower = savingPower
        self.rewrite = rewrite
        self.reader = reader
        self.keystrokes = keystrokes
        self.keys = keys
        self.presenter = presenter
        self.shortcuts = shortcuts
        self.engine = engine
        self.inserter = inserter
        self.spelling = spelling
        self.stats = stats
        self.installedModels = installedModels
        self.fileExists = fileExists
        self.keyAboveTabSymbol = keyAboveTabSymbol
        self.history = history
        self.macSpecs = macSpecs
        self.vaultTexts = vaultTexts
        self.replacer = replacer
        self.screenText = screenText
        self.onBattery = onBattery
    }
}

/// Autocomplete itself (M3.3): follows the focused field, asks the engine for a suggestion after
/// you type, shows it at the caret (or in a mirror card), and takes it with Tab or the key above
/// Tab. See `docs/specs/M3.3.md`.
///
/// Field text lives only in memory here, for the model and the ghost text; nothing logs it, and the
/// statistics keep counts.
public actor AutocompleteController {
    /// What the controller is doing, without text (`autocomplete.runtime`, the settings pane).
    public struct Status: Codable, Sendable, Equatable {
        public var running = false
        public var keyTap = false
        /// The listen-only tap that notices typing (Q2): without it no suggestion ever appears, so a
        /// tap that couldn't start (Input Monitoring off) shows here instead of failing silently.
        public var typingTap = false
        public var armed = false
        public var model: String?
        /// "none", "loading", "ready" or "failed".
        public var modelState = "none"
        public var problem: String?
        public var paused = false
        public var pausedEverywhere = false
        /// Another autocompleter that also takes Tab (Cotypist) is running: Mindora steps aside.
        public var blockedBy: String?
        /// Apps turned off or on for a few minutes.
        public var appsOff: [String] = []
        public var appsOn: [String] = []
        public var shown = 0
        public var accepted = 0
        /// Spelling fixes shown and taken (M3.3b).
        public var fixesOffered = 0
        public var fixesAccepted = 0
        public var lastLatencyMilliseconds: Double?
        public var lastStopReason: String?
        public var frontmost: String?
        public var frontmostVerdict: String?
        /// Seconds left of the overlay's "Turn off for 5 min"; nil when no timed pause runs (B9).
        public var snoozeSeconds: Double?
        /// The front app's field is in a private browsing window (B9 review).
        public var frontmostPrivate = false

        public init() {}
    }

    /// The suggestion on screen.
    struct Shown {
        /// The suggestion as it came, after `shownAfter`.
        var text: String
        /// The text before the caret it was shown after.
        var shownAfter: String
        /// What's been typed or accepted into it since (read back, or still optimistic).
        var typed: String
        /// Optimistic `typed` beyond the last reading survives readings that are behind until then.
        var optimisticUntil: Double
        /// The part of `typed` the last reading's caret already includes.
        var anchored: String
        var field: String
        /// Other suggestions the model nearly gave, likeliest first, switched to when what's typed
        /// leaves `text` but fits one of them.
        var alternatives: [String] = []
        /// Taken at least in part already: counted once as taken (M3.10).
        var taken = false
    }

    /// A spelling fix on screen (M3.3b): it takes the place of a completion until it's taken,
    /// dismissed or typed past.
    struct PendingFix: Equatable {
        var replacement: SpellingReplacement
        /// The text before the caret it was offered after.
        var shownAfter: String
        var field: String
        var caret: ScreenRect?
        /// An emoji for a name or emoticon (M3.7), not a spelling fix: never learned as a word.
        var isEmoji = false
    }

    enum SpellingVerdict: Equatable {
        case fine
        /// The typo guard: no suggestion while this word looks wrong.
        case wait
        case fix(SpellingReplacement)
    }

    struct Override: Equatable {
        var enabled: Bool
        var until: Double
    }

    enum ModelState: Equatable {
        case none
        case loading(String)
        case ready(String)
        case failed(String)
    }

    private let parts: AutocompleteControllerParts
    private let config: ConfigStore
    private let clock: @Sendable () -> Double
    private let schedule: ReadSchedule
    private let log = Logger(label: "autocomplete")

    private var settings = MindoraConfig.Autocomplete()
    /// MQ1's counts and MQ5's per-kind settings (`AutocompleteController+Quality.swift`).
    var quality = MindoraConfig.Quality()
    var qualityRecorder: (any AutocompleteQualityRecording)?
    var keptChecks: [KeptCheck] = []
    private var started = false
    private var watcher: ContextWatcher?
    private var tasks: [Task<Void, Never>] = []
    private var watchTask: Task<Void, Never>?
    private var shortcutTask: Task<Void, Never>?
    private var registeredShortcuts: [AutocompleteShortcut: Hotkey]?
    private var keyTapRunning = false
    private var keyTask: Task<Void, Never>?
    private var appliedOnce = false
    /// Rises with every model change, so a load that was running for the old one can't mark it ready.
    private var modelGeneration = 0
    private var modelFailedAt = -1.0
    /// A forced suggestion where nothing is watched (completions off): that app's field is watched
    /// for a short while, so typing, clicks and focus changes still hide it (review fix).
    private var forcedWatch: (bundleID: String, until: Double)?
    /// Wakes the drawing task; what it draws is in `mailbox`, the newest of each kind (Q2).
    private var renders: AsyncStream<Void>.Continuation?
    private let mailbox = RenderMailbox()

    private var context: TextContext? {
        didSet {
            // The last field read in another app, for Context › Now while Mindora is in front (B9
            // review): never Mindora's own windows, and never the field's text (B10–B12 review).
            if let context, let bundleID = context.bundleID, context.denied != .mindora {
                lastSeen = SeenField(bundleID: bundleID, isPrivateWindow: context.isPrivateWindow, verdict: Self.verdict(context))
            }
        }
    }
    /// What Context › Now shows of the last field read outside Mindora: the app and the verdict only.
    private struct SeenField {
        let bundleID: String
        let isPrivateWindow: Bool
        let verdict: String
    }
    private var lastSeen: SeenField?

    /// A field's verdict as `Status.frontmostVerdict` names it.
    static func verdict(_ context: TextContext) -> String {
        context.canComplete ? "allow" : (context.denied?.rawValue ?? (context.isSecure ? "secureField" : "notEditable"))
    }
    private var shown: Shown?
    private var pendingFix: PendingFix?
    private var clickHide: Task<Void, Never>?
    static let clickHideDelay = 0.6
    private var dismissals = SpellingDismissals()
    /// Your custom words and dictation dictionary, lowercased: never flagged.
    private var knownWords: Set<String> = []
    private var displayed = false
    /// The selection toolbar is on screen (M3.12).
    private var displayedSelection = false
    private var armed = false
    private var accessory: AccessoryDisplay?
    private var pending: Task<Void, Never>?
    private var typingDetected = false
    private var debounce = AdaptiveDebounce()
    private var lastKey = -1.0
    /// The last keyboard or mouse pulse of any kind (R2): a key taken by the tap is replayed only if
    /// nothing came after it, and a reply is placed against a fresh reading only if something did.
    private var lastPulse = -1.0
    /// When Mindora last typed into the field itself (an accept, a fix): its own keys never reach the
    /// listen-only tap, so they don't move `lastPulse`, but the field changed (review fix).
    private var lastInsert = -1.0
    private var lastSwallow = -1.0
    /// The request being asked, and the last one answered with its reply (R2): the same field and
    /// text aren't asked again (the model is greedy, it would say the same), the reply is shown again.
    private var asking: RequestKey?
    private var answered: (key: RequestKey, reply: String, alternatives: [String])?
    /// Spelling verdicts by word (R2): the checker runs on the main actor, and words repeat.
    private var spellingMemo = SpellingMemo()
    /// `.text` pulses the controller itself asked the watcher for (after inserting).
    private var selfPulses = 0
    private var pausedUntil = -1.0
    private var pausedEverywhere = false
    /// Nobody's at the screen: asleep, locked or switched away (Q1).
    private var suspended = false
    /// What the field should hold once the app has drawn everything: the last reading taken as it
    /// is, plus every key typed and every change Mindora made since. Nil when that can't be known
    /// (after a delete, an arrow, a click or a shortcut) until the next reading. In memory only.
    /// Any app may draw late (Electron and Chromium ones by hundreds of milliseconds): a reading
    /// equal to a state in `passed` is the app running behind, not a change of its own.
    private var expected: String?
    /// The field's length once the app draws everything in `expected` (its own count): a reading of
    /// that length has the letters in its text even when its caret stands before them (review fix).
    private var expectedLength: Int?
    private var passed: [String] = []
    /// Keys typed while the field's text was unknown (after a delete, an arrow or a click), applied
    /// to the next reading: an app drawing late may not show them yet, and they mustn't be lost.
    private var unseen = ""
    /// Recent events as numbers and fixed words only, never text: `autocomplete.trace`.
    private var traceEvents: [AutocompleteTraceEvent] = []
    /// The other autocompleter running now, if any; Mindora shows nothing until it quits.
    private var blockedBy: String?
    private var overrides: [String: Override] = [:]
    private var overrideTimer: Task<Void, Never>?
    private var warmed: [String] = []
    /// The alternatives listed under the suggestion now, in their numbers' order (M3.11 labs).
    private var listedAlternatives: [String] = []
    /// The selection toolbar's selection (M3.12), from when it's seen until it changes or collapses.
    private var selection: SelectionSession?
    /// The toolbar's pause, its synonyms or its rewrite: one at a time.
    private var selectionTask: Task<Void, Never>?
    /// A selection whose toolbar was closed (Esc, or used): not offered again until the
    /// selection changes.
    private var closedSelection: (field: String, raw: String)?
    /// Word choice's nudges on the latest request, for the trace (a count, never words).
    private var lastNudges = 0
    /// The power source, read at most every few seconds (M3.8).
    private var batteryReading: (at: Double, value: Bool)?
    /// The model in memory was chosen for battery power (M3.8's smaller model).
    private var loadedForBattery = false
    /// The last failed load was for battery power.
    private var failedForBattery = false
    /// Websites seen in browser readings lately, newest first (M3.9's "Add Website"): in memory
    /// only, never from a private window, and only the domain.
    private var recentHosts: [String] = []
    /// The conversation above a field, as last read, and the field it's being read for (R5b).
    private var conversation: (field: String, text: String?, at: Double)?
    private var conversationReading: String?
    /// Fields that needed the card during this visit (see `read`).
    private var cardFields: Set<String> = []
    /// A suggestion that stopped fitting is still drawn while its replacement is asked for.
    private var held = false
    private var heldHide: Task<Void, Never>?
    /// The last reading's refusal, so a repeated one is traced once.
    private var previousRefusal: String?
    /// When the engine was last asked anything (a suggestion or a warm-up), by `clock`.
    private var lastEngineUse: Double = 0
    /// Idle this long, the next reading in a field warms it again (R5a): one token through the
    /// model pages its weights back in and wakes the GPU before the first real request.
    static let idleWarmAfter = 180.0
    private var modelState = ModelState.none
    private var loading: (task: Task<Bool, Never>, generation: Int)?
    private var methods: [String: InsertionMethod] = [:]
    private var status = Status()
    private var statBuffer: [String: AutocompleteStatsDelta] = [:]

    /// The field being typed in, for the typing history (M3.4): its last reading, and whether you
    /// typed or took a suggestion there this visit.
    struct Visit {
        var field: String
        var latest: TextContext
        var typed = false
        var accepted = false
    }

    private var visit: Visit?
    private var recordTimer: Task<Void, Never>?
    /// The latest recording sent to the history; the next one waits for it.
    private var recordChain: Task<Void, Never>?
    /// What the word counts were last built from: recording's history and the vault setting.
    private var countsSource: (vault: String?, learn: Bool)?
    /// Seconds after the last key that a field is recorded, while you're still in it.
    static let recordPause = 4.0

    enum Render: Sendable {
        case show(SuggestionDisplay)
        case hide
        case accessory(AccessoryDisplay?)
        /// The selection toolbar (M3.12); nil hides it.
        case selection(SelectionToolbarDisplay?)
    }

    /// The newest drawing of each kind, the suggestion and the accessory, waiting to be drawn.
    final class RenderMailbox: Sendable {
        private let state = Mutex<(suggestion: Render?, accessory: Render?, selection: Render?)>((nil, nil, nil))

        func put(_ render: Render) {
            state.withLock { state in
                switch render {
                case .accessory: state.accessory = render
                case .selection: state.selection = render
                case .show, .hide: state.suggestion = render
                }
            }
        }

        func take() -> [Render] {
            state.withLock { state in
                defer { state = (nil, nil, nil) }
                return [state.suggestion, state.accessory, state.selection].compactMap { $0 }
            }
        }
    }

    public init(
        parts: AutocompleteControllerParts, config: ConfigStore,
        clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
        schedule: ReadSchedule = ReadSchedule(delay: 0.015, maxWait: 0.12, poll: 0.5)
    ) {
        self.parts = parts
        self.config = config
        self.clock = clock
        self.schedule = schedule
    }

    // MARK: - Running

    /// Starts following settings, the consuming tap, the shortcuts and (while completions are on)
    /// the focused field.
    public func start() async {
        guard !started else { return }
        started = true
        status.running = true
        let (renderStream, renderContinuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        renders = renderContinuation
        let presenter = parts.presenter
        let mailbox = mailbox
        // Drawing off this actor, the newest state of each kind: after a stall on the main thread the
        // overlay draws what's current, not every show and hide in between (Q2), and a show never
        // lands after the hide that followed it.
        tasks.append(Task {
            for await _ in renderStream {
                for render in mailbox.take() {
                    switch render {
                    case .show(let display): await presenter.show(display)
                    case .hide: await presenter.hide()
                    case .accessory(let accessory): await presenter.showAccessory(accessory)
                    case .selection(let display): await presenter.showSelection(display)
                    }
                }
            }
        })
        startKeyTap()
        // Accessibility granted later: the tap starts on the next try (review fix).
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                await self?.startKeyTap()
            }
        })
        let events = presenter.events()
        tasks.append(Task { [weak self] in
            for await event in events { await self?.handle(event) }
        })
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                await self?.flushStats()
            }
        })
        let changes = await config.changes()
        tasks.append(Task { [weak self] in
            for await config in changes {
                await self?.apply(config.autocomplete)
                await self?.applyKnownWords(config)
                await self?.applyPersonalization(config)
                await self?.applyQuality(config.quality)
            }
        })
        // Retention, now and every few hours.
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                await self?.pruneHistory()
                try? await Task.sleep(for: .seconds(6 * 3600))
            }
        })
    }

    static let accessibilityProblem =
        "Mindora can't take Tab without Accessibility: allow it in System Settings → Privacy & Security → Accessibility."

    /// Starts the consuming tap if it isn't running; it can't start until Accessibility is allowed.
    func startKeyTap() {
        guard started, !keyTapRunning else { return }
        do {
            let keys = try parts.keys.start()
            keyTapRunning = true
            if status.problem == Self.accessibilityProblem { status.problem = nil }
            keyTask = Task { [weak self] in
                for await key in keys { await self?.handle(key) }
                // The tap ended (macOS took it down when a permission changed): the retry starts a
                // new one, rather than believing Tab is still held.
                await self?.keyTapEnded()
            }
        } catch {
            status.problem = Self.accessibilityProblem
        }
        status.keyTap = keyTapRunning
    }

    private func keyTapEnded() {
        guard keyTapRunning else { return }
        keyTapRunning = false
        status.keyTap = false
        if armed {
            armed = false
            hide()
        }
        note("keyTap", [:], "ended")
    }

    public func stop() async {
        finishVisit()
        recordTimer?.cancel()
        keyTask?.cancel()
        keyTask = nil
        keyTapRunning = false
        status.keyTap = false
        tasks.forEach { $0.cancel() }
        tasks = []
        watchTask?.cancel()
        shortcutTask?.cancel()
        overrideTimer?.cancel()
        pending?.cancel()
        await watcher?.stop()
        watcher = nil
        hide()
        endSelection()
        render(.accessory(nil))
        parts.keys.stop()
        renders?.finish()
        await flushStats()
        started = false
        status.running = false
        // A later start() applies the settings and shortcuts again (Q2).
        appliedOnce = false
        registeredShortcuts = nil
        selfPulses = 0
    }

    public var currentStatus: Status {
        get async {
            var status = status
            status.typingTap = await watcher?.keyTapRunning ?? false
            let now = clock()
            status.armed = armed
            status.paused = pausedUntil > now
            status.pausedEverywhere = pausedEverywhere
            status.blockedBy = blockedBy
            status.appsOff = overrides.filter { !$0.value.enabled && $0.value.until > now }.keys.sorted()
            status.appsOn = overrides.filter { $0.value.enabled && $0.value.until > now }.keys.sorted()
            // The field in front, or the last one read in another app while Mindora is in front
            // (its own windows read as Mindora, which Context › Now never means; review fix).
            if let current = context, current.denied != .mindora {
                status.frontmost = current.bundleID
                status.frontmostPrivate = current.isPrivateWindow
                status.frontmostVerdict = Self.verdict(current)
            } else if let lastSeen {
                status.frontmost = lastSeen.bundleID
                status.frontmostPrivate = lastSeen.isPrivateWindow
                status.frontmostVerdict = lastSeen.verdict
            }
            status.snoozeSeconds = snooze.map { max(0, $0.until - now) }.flatMap { $0 > 0 ? $0 : nil }
            switch modelState {
            case .none: status.modelState = "none"
            case .loading(let path):
                status.modelState = "loading"
                status.model = path
            case .ready(let path):
                status.modelState = "ready"
                status.model = path
            case .failed(let message):
                status.modelState = "failed"
                status.problem = status.problem ?? message
            }
            return status
        }
    }

    // MARK: - Settings

    func apply(_ new: MindoraConfig.Autocomplete) async {
        let old = settings
        // Other sections' changes reach here too: nothing to do unless autocomplete's changed (review fix).
        guard new != old || !appliedOnce else { return }
        appliedOnce = true
        settings = new
        if !new.selectionActions { endSelection() }
        // The model in use changed: the usual one, or the battery one while it's the one loaded (M3.8 review fix).
        let batteryChanged = new.battery.model != old.battery.model || new.battery.smallerModel != old.battery.smallerModel
        let batteryInPlay: Bool = {
            switch modelState {
            case .loading: true
            case .failed: failedForBattery
            default: loadedForBattery
            }
        }()
        if new.model != old.model || (batteryChanged && batteryInPlay) {
            modelGeneration += 1
            modelState = .none
        }
        if appliedOnce, new.personalization.retentionDays != old.personalization.retentionDays
            || new.personalization.maxEntriesPerApp != old.personalization.maxEntriesPerApp
        {
            await pruneHistory()
        }
        startKeyTap()
        if registeredShortcuts != new.shortcuts.global { registerShortcuts(new.shortcuts.global) }
        if !new.accessoryButton { showAccessory(nil) }
        await updateWatching()
    }

    /// Your custom words (meetings) and dictation dictionary: spelling never flags them.
    func applyKnownWords(_ config: MindoraConfig) {
        let known = SpellingFix.knownWords(customWords: config.meetings.customWords, dictionary: config.dictation.dictionary)
        // Verdicts change only with the words Mindora knows (Q3: any section's change cleared them).
        guard known != knownWords else { return }
        knownWords = known
        spellingMemo = SpellingMemo()
    }

    private func registerShortcuts(_ keys: [AutocompleteShortcut: Hotkey]) {
        registeredShortcuts = keys
        shortcutTask?.cancel()
        let shortcuts = parts.shortcuts
        shortcutTask = Task { [weak self] in
            let presses = await shortcuts.register(keys)
            for await press in presses { await self?.handle(press) }
        }
    }

    /// The policy the watcher reads with: your rules, the temporary per-app toggles over them, and
    /// only listed apps while completions are off.
    /// Whether autocomplete runs in an app now, as the policy decides it: your rules, the built-in
    /// deny categories, listed-only mode and the app's temporary pause (the menu bar, UI2).
    public func allows(_ bundleID: String) -> Bool {
        policy().denial(bundleID: bundleID, host: nil, secure: false) == nil
    }

    func policy() -> AutocompletePolicy {
        var rules = settings.apps
        let now = clock()
        if let forced = forcedWatch, forced.until > now, rules[forced.bundleID]?.enabled == nil {
            var rule = rules[forced.bundleID] ?? MindoraConfig.Autocomplete.AppRule()
            rule.enabled = true
            rules[forced.bundleID] = rule
        }
        var current = settings
        current.apps = rules
        // Temporary pauses and turn-ons go in on their own: they beat website rules (review fix).
        let live = overrides.filter { $0.value.until > now }.mapValues(\.enabled)
        return AutocompletePolicy(settings: current, overrides: live)
    }

    private func readRequest(policy: AutocompletePolicy? = nil, conversation: Bool = false) -> ContextReadRequest {
        ContextReadRequest(
            policy: policy ?? self.policy(), before: settings.before, after: settings.after, includeFont: true, includeHints: false,
            includeConversation: conversation)
    }

    /// Watching runs while completions are on, or while some app is turned on; never while another
    /// autocompleter that takes Tab runs, or while nobody's at the screen (Q1: no readings or key
    /// tap for nothing).
    private var shouldWatch: Bool {
        guard blockedBy == nil, !suspended else { return false }
        // A website or app turned on is watched for even while completions are off elsewhere (review fix).
        return settings.enabled || policy().turnsSomethingOn
    }

    // MARK: - Battery (M3.8)

    /// On battery now, read at most every 5 s.
    private var onBatteryNow: Bool {
        let now = clock()
        if let reading = batteryReading, now - reading.at < 5 { return reading.value }
        let value = parts.onBattery()
        batteryReading = (now, value)
        return value
    }

    /// Suggestions come only when asked for (force-activate): on battery, when that's turned on;
    /// or while power is short, when Battery says to pause then (B7).
    private var onDemandOnly: Bool {
        (settings.battery.onDemandOnly && onBatteryNow) || (settings.battery.lowPower == .pause && shortOfPower)
    }

    /// Low Power Mode, or (when that counts) a battery under 20% (B7): read with the power reading.
    private var shortOfPower: Bool {
        _ = powerIsShort  // Refreshes the reading at most every 30 s.
        guard let reading = powerReading else { return false }
        return reading.lowPowerMode || (settings.battery.lowBatteryCounts && reading.lowBattery)
    }

    /// The typing pause before asking the model: longer on battery when that's chosen (B7).
    var pauseFactor: Double { settings.battery.longerPause && onBatteryNow ? 2 : 1 }

    /// The length suggestions run to now: a step shorter on battery when that's turned on.
    var length: CompletionLength { settings.battery.shorter && onBatteryNow ? settings.length.shorter : settings.length }

    /// The smaller model is wanted now: on battery when turned on, or while power is short (B7's default).
    private var wantsBatteryModel: Bool {
        (settings.battery.smallerModel && onBatteryNow) || (settings.battery.lowPower == .smallerModel && shortOfPower)
    }

    private func updateWatching() async {
        if shouldWatch {
            if let watcher {
                await watcher.update(readRequest())
            } else {
                let watcher = ContextWatcher(reader: parts.reader, keystrokes: parts.keystrokes, request: readRequest(), schedule: schedule, clock: clock)
                self.watcher = watcher
                let updates = await watcher.start()
                // Stopped or replaced while it started (review fix: callers can now overlap).
                guard self.watcher === watcher else {
                    await watcher.stop()
                    return
                }
                watchTask = Task { [weak self] in
                    for await update in updates { await self?.handle(update) }
                }
            }
        } else if let watcher {
            // Cleared before the await, so an overlapping call never updates a watcher being stopped
            // and then finds none (review fix).
            self.watcher = nil
            watchTask?.cancel()
            watchTask = nil
            context = nil
            // Nothing is read while off: Now shows no field, not the last one (review fix).
            lastSeen = nil
            hide()
            endSelection()
            showAccessory(nil)
            await watcher.stop()
        }
        scheduleOverrideExpiry()
    }

    private func scheduleOverrideExpiry() {
        overrideTimer?.cancel()
        let now = clock()
        overrides = overrides.filter { $0.value.until > now }
        if let forced = forcedWatch, forced.until <= now { forcedWatch = nil }
        guard let next = (overrides.values.map(\.until) + [forcedWatch?.until].compactMap { $0 }).min() else { return }
        overrideTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0.05, next - now)))
            guard !Task.isCancelled else { return }
            await self?.updateWatching()
        }
    }

    // MARK: - Watcher

    func handle(_ update: ContextWatcher.Update) async {
        switch update {
        case .typing(let kind): pulse(kind)
        case .characters(let characters):
            // Only real keys bring characters (Mindora's own are left out by the tap).
            if expected != nil {
                expect { $0 += characters }
            } else if unseen.count < Self.unseenLimit {
                unseen += characters
            }
            // A field that hasn't redrawn reads the same as before, which the watcher would drop:
            // this reading must still come through, to be caught up.
            if let watcher { Task { await watcher.refresh() } }
        case .context(let context): await read(context)
        }
    }

    private func pulse(_ kind: KeystrokePulse.Kind) {
        let now = clock()
        if kind == .text, selfPulses > 0 {
            // Only just after Mindora's own insert (Q2): a pulse of its own that never came must not
            // swallow your next key's.
            if now - lastInsert < 1 {
                selfPulses -= 1
                return
            }
            selfPulses = 0
        }
        // Every real key or click counts for the replay guard, even one ignored below (review fix).
        lastPulse = now
        // The listen-only tap sits after the consuming one, so a key the consuming tap took never
        // gets here: a Tab, Esc or chord here went to the app, as does an accept key left unarmed
        // because it would insert nothing (R2 review fix: it hides the suggestion). Only a copy just
        // after a key was taken, should one ever come, is ignored.
        if kind == .tab || kind == .escape || kind == .shortcut, now - lastSwallow < 0.15 { return }
        switch kind {
        case .text:
            typingDetected = true
            debounce.keystroke(at: now)
            lastKey = now
            pending?.cancel()
            noteTyping()
        case .delete:
            forgetExpected()
            typingDetected = true
            debounce.keystroke(at: now)
            lastKey = now
            pending?.cancel()
            noteTyping()
            // Like a letter the suggestion didn't have: its picture stays while a new one is asked for.
            hold()
        case .click where pendingFix != nil:
            // Maybe on the fix's own card ("Learn spelling") or the accessory: hidden a moment
            // later, so the click can land. Tab meanwhile still re-reads before changing anything.
            typingDetected = false
            pending?.cancel()
            let fix = pendingFix
            clickHide?.cancel()
            clickHide = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.clickHideDelay))
                guard !Task.isCancelled else { return }
                await self?.hideFix(ifStill: fix)
            }
        case .newline, .tab, .navigation, .click, .scroll, .shortcut:
            forgetExpected()
            typingDetected = false
            pending?.cancel()
            hide()
        case .escape:
            break
        }
    }

    static func fieldKey(_ context: TextContext) -> String {
        "\(context.bundleID ?? "")#\(context.fieldID ?? "")"
    }

    private func read(_ context: TextContext) async {
        let previous = self.context
        // In order (R2): a reading started before the one already applied for this field is older
        // news. Applied, it would make the letters typed since look missing to the lag model.
        if let previous, Self.fieldKey(previous) == Self.fieldKey(context), context.readAt < previous.readAt {
            note("stale", ["age": (previous.readAt - context.readAt) * 1000])
            return
        }
        // A reading the app hasn't caught up with gets the letters typed since added back, so the
        // suggestion follows what's really in the field.
        let sameField = previous.map { Self.fieldKey($0) == Self.fieldKey(context) } ?? false
        if !sameField { cardFields.removeAll() }
        // Only a field that can be completed is followed for late drawing: a terminal's or a
        // refused app's readings never were, and flooded the trace with "behind".
        var context = sameField && context.canComplete ? catchUp(context) : fresh(context)
        // Once a field has needed the card (its caret couldn't be found), it keeps the card while
        // you're in it: switching between ghost text at the caret and a card elsewhere looked like
        // the suggestion closing and opening again.
        if context.canComplete {
            let key = Self.fieldKey(context)
            if context.trust.placement == .mirror, context.caret == nil {
                cardFields.insert(key)
            } else if context.trust.placement == .inline, cardFields.contains(key) {
                context.trust.placement = .mirror
            }
        }
        self.context = context
        let refusal = context.canComplete ? nil : (context.denied?.rawValue ?? (context.isEditable == false ? "notEditable" : "cannot"))
        // The same refusal again in the same field is noted once, so it can't push out what matters.
        let repeatedRefusal = refusal != nil && sameField && previous?.canComplete == false && previousRefusal == refusal
        previousRefusal = refusal
        if !repeatedRefusal { note("read", ["length": Double(context.before.count), "behind": context.behind ? 1 : 0, "undrawn": Double(context.undrawn.count),
                      "canComplete": context.canComplete ? 1 : 0, "ms": context.readMilliseconds, "caret": context.caret == nil ? 0 : 1],
             // Why it can't complete, when it can't: a reason's name, never text.
             context.denied?.rawValue ?? (context.isEditable == false ? "notEditable" : context.trust.placement.rawValue), app: context.bundleID) }
        let key = Self.fieldKey(context)
        if !context.isPrivateWindow, context.denied != .privateWindow, let host = context.host.flatMap(MindoraConfig.Autocomplete.SiteRule.domain) {
            recentHosts.removeAll { $0 == host }
            recentHosts.insert(host, at: 0)
            if recentHosts.count > 12 { recentHosts.removeLast() }
        }
        let newField = previous.map { Self.fieldKey($0) != key } ?? true
        if newField {
            hide()
            typingDetected = false
            pending?.cancel()
            finishVisit()
            if context.canComplete, !isPaused(context), !holdsOffWarming, !selecting(context) { prepare(context) }
        } else if context.canComplete, !isPaused(context), !holdsOffWarming, !selecting(context), clock() - lastEngineUse > Self.idleWarmAfter {
            warmed.removeAll { $0 == key }
            warm(context)
        }
        if context.canComplete {
            if visit?.field == key {
                visit?.latest = context
            } else {
                visit = Visit(field: key, latest: context)
            }
        }
        updateAccessory(context)
        guard context.canComplete, !isPaused(context) else {
            hide()
            endSelection()
            return
        }
        // Selected text gets the selection toolbar (M3.12); nothing is suggested meanwhile.
        if selecting(context), let target = SelectionActions.target(context.selectedText) {
            hide()
            pending?.cancel()  // A suggestion asked for before the selection mustn't land beside it.
            followSelection(context, target: target, field: key)
            return
        }
        closedSelection = nil
        endSelection()
        if let fix = pendingFix {
            if fix.field == key, context.before == fix.shownAfter {
                // Still right after the word: drawn again only if the caret moved.
                if let a = fix.caret, let b = context.caret, abs(a.x - b.x) > 2 || abs(a.y - b.y) > 2 { showFix() }
                return
            }
            // Typed on past a finished word's fix: that's a no, remembered for this field. A fix shown
            // while the word was still being typed isn't refused by finishing it (a space, more
            // letters): it's offered again at the word's end. A caret moved elsewhere isn't a no.
            let typedOn = context.before.count > fix.shownAfter.count && context.before.hasPrefix(fix.shownAfter)
            dismissFix(remember: fix.field == key && typedOn && !fix.replacement.suffix.isEmpty)
        }
        if shown != nil {
            if reconcile(context, previous: previous) { return }
            // Typed something the suggestion didn't have: an alternative that fits is shown at once;
            // either way the model is asked again now, and the overlay stays until its answer
            // replaces it (no blink), or for `heldFor` at most.
            if snapToAlternative(context) {
                askNow(context)
                return
            }
            hold(context)
            guard typingDetected, eligible(context, force: false) else {
                hide()
                return
            }
            askNow(context)
            return
        }
        guard typingDetected, eligible(context, force: false) else {
            hideHeld()
            return
        }
        // The overlay is up with no suggestion: your line follows, and no typing pause.
        if held {
            drawEmpty(context)
            askNow(context)
        } else {
            scheduleRequest()
        }
    }

    /// Shows the first alternative of the shown suggestion that fits what's typed now; false when none does.
    private func snapToAlternative(_ context: TextContext) -> Bool {
        guard let current = shown, current.field == Self.fieldKey(context),
            let typedNow = CompletionText.typedSince(current.shownAfter, now: context.before),
            let next = current.alternatives.first(where: {
                CompletionText.remainder(of: $0, shownAfter: current.shownAfter, now: current.shownAfter + typedNow) != nil
            })
        else { return false }
        shown = Shown(
            text: next, shownAfter: current.shownAfter, typed: typedNow, optimisticUntil: 0, anchored: typedNow, field: current.field,
            alternatives: current.alternatives.filter { $0 != next }, taken: current.taken)
        note("snap", ["length": Double(next.count)], "alternative")
        return showCurrent()
    }

    /// Asks for this reading at once, without the typing pause: the suggestion on screen no longer fits.
    private func askNow(_ context: TextContext) {
        guard typingDetected, eligible(context, force: false), !onDemandOnly else { return }
        pending?.cancel()
        startRequest()
    }

    /// How long the overlay stays up with no suggestion while you type, before it hides.
    static let heldFor = 1.0
    /// How long the last suggestion stays drawn, unchanged, waiting for the one that replaces it,
    /// before it's cleared: the model usually answers well within this, so the overlay just changes.
    static let staleFor = 0.25

    /// The suggestion no longer fits (or ran out, or the model had nothing): the overlay stays up
    /// with your line and no suggestion, and Tab takes nothing, until the next suggestion is drawn
    /// in its place, or for `heldFor` at most. A card that hid and came back on every word boundary
    /// read as closing and opening.
    private func hold(_ context: TextContext? = nil) {
        shown = nil
        pendingFix = nil
        if armed {
            parts.keys.arm(nil)
            armed = false
        }
        guard displayed else { return }
        guard !held else {
            // Typing on while it waits: the old suggestion no longer belongs there.
            if let context { drawEmpty(context) }
            return
        }
        // The last suggestion stays as drawn for `staleFor` (no blink when its replacement comes
        // quickly), then the overlay shows no suggestion until one comes, for `heldFor` in all.
        held = true
        heldHide?.cancel()
        heldHide = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.staleFor))
            guard !Task.isCancelled else { return }
            await self?.clearHeld()
            try? await Task.sleep(for: .seconds(Self.heldFor - Self.staleFor))
            guard !Task.isCancelled else { return }
            await self?.hideHeld()
        }
    }

    /// A held overlay still showing the old suggestion: shown empty now.
    private func clearHeld() {
        guard held, shown == nil, pendingFix == nil, let context else { return }
        drawEmpty(context)
    }

    /// The overlay with your line and no suggestion: a card keeps its place, ghost text shows nothing.
    private func drawEmpty(_ context: TextContext) {
        let shortcuts = settings.shortcuts
        let symbol = parts.keyAboveTabSymbol
        render(.show(SuggestionDisplay(
            text: "", typedAhead: context.undrawn, caret: context.caret, fieldFrame: context.fieldFrame, placement: context.trust.placement,
            font: context.font, textAfterOnLine: SuggestionText.blocksInsideText(after: context.after), hint: nil,
            lead: Self.lead(context.before + context.undrawn), wordKey: shortcuts.acceptWord.label(keyAboveTab: symbol),
            allKey: shortcuts.acceptAll.label(keyAboveTab: symbol), wordArmed: false, allArmed: false,
            bundleID: context.bundleID, appName: context.appName)))
    }

    /// Hides a held picture, when one is up (its replacement didn't come, or came empty).
    private func hideHeld() {
        guard held else { return }
        held = false
        heldHide?.cancel()
        if shown == nil, pendingFix == nil { hide() }
    }

    /// The shown suggestion against a new reading: true while it still fits what's typed.
    private func reconcile(_ context: TextContext, previous: TextContext?) -> Bool {
        guard var current = shown, current.field == Self.fieldKey(context) else { return false }
        // Matched by the end of the text, not its start: the reader's window slides in long fields (review fix).
        guard let typedNow = CompletionText.typedSince(current.shownAfter, now: context.before),
            typedNow.isEmpty
                || CompletionText.remainder(of: current.text, shownAfter: current.shownAfter, now: current.shownAfter + typedNow) != nil
        else { return false }
        // Same text but the caret went elsewhere: a scroll, a moved window, a click.
        // (Not when the app was drawing late keys meanwhile: its caret moving to them is expected.)
        if let previous, previous.before == context.before, previous.undrawn == context.undrawn, !previous.behind, !context.behind,
            typedNow == current.anchored, let a = previous.caret, let b = context.caret, abs(a.x - b.x) > 2 || abs(a.y - b.y) > 2
        {
            return false
        }
        if !(current.typed.hasPrefix(typedNow) && typedNow.count < current.typed.count && clock() < current.optimisticUntil) {
            current.typed = typedNow
        }
        current.anchored = typedNow
        shown = current
        return showCurrent()
    }

    func isPaused(_ context: TextContext?) -> Bool {
        expireSnooze()
        return pausedEverywhere || blockedBy != nil || pausedUntil > clock()
    }

    /// Steps aside while another autocompleter that takes Tab runs, so two never fight over a key.
    public func setBlocked(by tool: String?) async {
        guard tool != blockedBy else { return }
        blockedBy = tool
        if tool != nil {
            hide()
            endSelection()
        }
        await updateWatching()
    }

    /// Stops watching while the screen sleeps or is locked, or another user's session is in front
    /// (Q1), and starts again when someone's back.
    public func setSuspended(_ value: Bool) async {
        guard value != suspended else { return }
        suspended = value
        if value {
            hide()
            endSelection()
        }
        await updateWatching()
    }

    private func eligible(_ context: TextContext, force: Bool) -> Bool {
        guard context.canComplete, context.selectionLength == 0,
            context.before.contains(where: { !$0.isWhitespace })
        else { return false }
        if force { return true }
        if isPaused(context) { return false }
        if !settings.insideText, SuggestionText.blocksInsideText(after: context.after) { return false }
        return true
    }

    // MARK: - Requests

    private func scheduleRequest() {
        pending?.cancel()
        // On battery with "only on demand": nothing is asked until you force-activate.
        guard !onDemandOnly else { return }
        // Counted from the last key: the reading itself already took some of it.
        let wait = max(0, lastKey + debounce.delay * pauseFactor - clock())
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            // A request of its own: a keystroke cancels the wait, not a request already sent (the
            // engine's newest-wins replaces it, and its reply still counts if typing runs into it).
            await self?.startRequest()
        }
    }

    private func startRequest() {
        Task { [weak self] in await self?.request(force: false) }
    }

    /// What a request asks: the same field and text are the same question (R2).
    struct RequestKey: Equatable {
        var field: String
        var before: String
        var after: String
    }

    /// Accepting reads the field again only after a key, a click or an insert since the stored
    /// reading, or when it's over 2 s old (Q2): with nothing since, the field is what it showed.
    private func acceptNeedsReread(_ stored: TextContext) -> Bool {
        lastPulse > stored.readAt || lastInsert > stored.readAt || clock() - stored.readAt > 2
    }

    /// How old a reading may be, counted from when it finished, and still be asked from without
    /// reading the field again (R2). Long enough to cover the debounce (Q1: at 50 ms from the
    /// reading's start nearly every request read the field again); keys, clicks and inserts after
    /// the reading still always force a new one.
    static let freshEnough = 0.15

    private func request(force: Bool) async {
        guard keyTapRunning, let stored = context, eligible(stored, force: force) else { return }
        // Read again just before asking only when something happened after the stored reading (a key,
        // a click, Mindora's own insert), or it's old (R2): the lag model already adds keys the app
        // hasn't drawn, so a fresh reading needs none.
        var current = stored
        let finished = stored.readAt + stored.readMilliseconds / 1000
        if lastPulse > stored.readAt || lastInsert > stored.readAt || clock() - finished > Self.freshEnough {
            guard let fresh = await freshContext(matching: stored) else { return }
            current = fresh
        }
        guard eligible(current, force: force) else { return }
        let key = RequestKey(field: Self.fieldKey(current), before: current.before, after: current.after)
        if !force, key == asking {
            note("skip", [:], "asking")
            return
        }
        if !force, let answered, answered.key == key {
            // The same question: the same answer, shown again without the model.
            note("skip", [:], "answered")
            receive(answered.reply, alternatives: answered.alternatives, after: key.before, field: key.field, force: false)
            return
        }
        asking = key
        defer { if asking == key { asking = nil } }
        // A pause: the conversation above is read again in the background when it's gone stale
        // (a new message came in); this request uses what was read last.
        if conversationStale(current) {
            let reading = current
            Task { [weak self] in await self?.refreshConversation(reading) }
        }
        let before = current.before
        let started = clock()
        note("ask", ["length": Double(before.count), "behind": current.behind ? 1 : 0])
        // An emoji being named (":sweat") or an emoticon just typed (":)"): offered in place of the
        // text, like a spelling fix, and the model isn't asked (M3.7).
        if !force, parts.replacer != nil, let emoji = EmojiSuggestions.replacement(before: current.before, settings: settings.emoji),
            !dismissals.isDismissed(emoji.word, in: Self.fieldKey(current))
        {
            note("emoji", ["word": Double(emoji.word.count)], "fix")
            offerFix(emoji, after: current, emoji: true)
            return
        }
        // The model and the spelling verdict at once, the verdict first (R2 review fix): it's ready in
        // a moment and needs no model, so a fix or a wait shows at once, with or without a model, and
        // the model's reply is then dropped (leaving this scope cancels it).
        async let asked = completion(for: current)
        switch force ? .fine : await spelling(current) {
        case .fine: break
        case .wait:
            note("spelling", [:], "wait")
            return
        case .fix(let replacement):
            note("spelling", ["word": Double(replacement.word.count)], "fix")
            offerFix(replacement, after: current)
            return
        }
        guard let reply = await asked else { return }
        status.lastLatencyMilliseconds = ((clock() - started) * 10_000).rounded() / 10
        status.lastStopReason = reply.stopReason.rawValue
        let timings = reply.timings
        note("reply", ["length": Double(reply.text.count), "ms": (clock() - started) * 1000, "prompt": Double(timings.promptTokens),
                       "reused": Double(timings.reusedTokens), "decoded": Double(timings.decodedTokens),
                       "p": timings.firstProbability ?? -1, "nudges": Double(lastNudges)], reply.stopReason.rawValue)
        // Read again before showing it only when something happened while it was asked (R2): a key,
        // a click, or Mindora typing into the field itself. Otherwise the field is as asked.
        if lastPulse > started || lastInsert > started {
            guard await freshContext(matching: current) != nil else {
                note("drop", [:], "fieldChanged")
                return
            }
        }
        // Checked against the text the model continued: `receive` reads the reply as following it.
        let text = await repairingOverlap(reply.text, after: before)
        let dropped = reply.text.count - text.count
        if dropped > 0 { note("repair", ["dropped": Double(dropped)]) }
        // The alternatives share the reply's start: the same overlap comes off them.
        let overlap = String(reply.text.prefix(dropped))
        let alternatives = reply.alternatives.compactMap { $0.hasPrefix(overlap) ? String($0.dropFirst(dropped)) : nil }
        answered = (key, text, alternatives)
        receive(text, alternatives: alternatives, after: before, field: Self.fieldKey(current), force: force)
    }

    /// The model's reply for `context`: nil when there's no model, the request failed, or it was
    /// cancelled (a newer request replaced it, or a spelling verdict won).
    private func completion(for context: TextContext) async -> CompletionReply? {
        lastEngineUse = clock()
        guard await ensureModel() else { return nil }
        let personal = settings.personalization
        let conversation = conversationText(for: context)
        let bias = await parts.history?.bias(before: context.before, strength: personal.wordChoice, category: wordChoiceCategory(context)) ?? []
        lastNudges = bias.count
        do {
            return try await parts.engine.complete(
                session: Self.fieldKey(context), textBeforeCaret: context.before,
                textAfterCaret: context.after.isEmpty ? nil : context.after,
                maxTokens: length.maxTokens, stop: Self.stopRules(length, before: context.before),
                preamble: WriterPreamble.text(instructions: instructions(for: context), appName: context.appName, conversation: conversation),
                bias: bias)
        } catch is CancellationError {
            return nil
        } catch {
            if !Task.isCancelled { log.error("A completion failed", metadata: ["error": "\(error)"]) }
            return nil
        }
    }

    /// A suggestion for text typed in Autocomplete's own preview field (D7): the same model, length,
    /// stop rules and your instructions, straight to the engine. Nothing is shown at a caret,
    /// recorded or learned: Mindora's window still never gets the overlay. Nil for empty text or
    /// no model; a newer preview cancels an older one (its session is shared).
    public func preview(_ text: String) async -> String? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        lastEngineUse = clock()
        guard await ensureModel() else { return nil }
        let reply = try? await parts.engine.complete(
            session: "mindora-preview", textBeforeCaret: text, textAfterCaret: nil,
            maxTokens: length.maxTokens, stop: Self.stopRules(length, before: text),
            preamble: WriterPreamble.text(instructions: settings.personalization.instructions, appName: nil, conversation: nil),
            bias: [])
        guard let reply, !Task.isCancelled else { return nil }
        let shown = length.trim(reply.text, midWord: SuggestionText.endsMidWord(text))
        return shown.isEmpty ? nil : shown
    }

    /// The length's stop rules, with the first-token gate only at an open start (R5a).
    public static func stopRules(_ length: CompletionLength, before: String) -> CompletionStopRules {
        var rules = length.stopRules
        if !CompletionText.atOpenStart(before) { rules.minFirstProbability = nil }
        return rules
    }

    /// The word before the caret (M3.3b): a fix to offer, a typo to wait on, or fine. A fix comes
    /// first when "Fix spelling" is on and the checker has one; otherwise the typo guard waits.
    /// Your custom words, dictionary and dismissed words are never flagged.
    func spelling(_ context: TextContext) async -> SpellingVerdict {
        let field = Self.fieldKey(context)
        if settings.fixSpelling, parts.replacer != nil, let candidate = SpellingFix.candidate(before: context.before),
            !SpellingFix.isKnown(candidate.word, known: knownWords), !dismissals.isDismissed(candidate.word, in: field),
            await misspelled(candidate.word, partial: candidate.partial),
            let correction = await parts.spelling.correction(for: candidate.word, sample: String(context.before.suffix(400))),
            let replacement = SpellingFix.replacement(for: candidate, correction: correction)
        {
            return .fix(replacement)
        }
        if settings.typoGuard, let word = SuggestionText.wordToCheck(before: context.before),
            !SpellingFix.isKnown(word.word, known: knownWords), !dismissals.isDismissed(word.word, in: field),
            await misspelled(word.word, partial: word.partial)
        {
            return .wait
        }
        return .fine
    }

    /// The spell checker's verdict on a word, remembered (R2): each check is a hop to the main actor,
    /// and while you type the same words are asked about again and again.
    func misspelled(_ word: String, partial: Bool) async -> Bool {
        if let known = spellingMemo.verdict(word, partial: partial) { return known }
        let verdict = await parts.spelling.looksMisspelled(word, partial: partial)
        spellingMemo.remember(word, partial: partial, verdict)
        return verdict
    }

    /// Shows a fix if the field is still as it was when the word was checked.
    private func offerFix(_ replacement: SpellingReplacement, after checked: TextContext, emoji: Bool = false) {
        guard let context, Self.fieldKey(context) == Self.fieldKey(checked), context.before == checked.before,
            eligible(context, force: false)
        else { return }
        hide()
        pendingFix = PendingFix(
            replacement: replacement, shownAfter: context.before, field: Self.fieldKey(context), caret: context.caret, isEmoji: emoji)
        if showFix() {
            status.fixesOffered += 1
            count(context.bundleID) { $0.fixesOffered += 1 }
        } else {
            pendingFix = nil
        }
    }

    /// Draws the pending fix and arms the tap; false (and hidden) when it can't be drawn.
    @discardableResult
    private func showFix() -> Bool {
        guard var fix = pendingFix, let context else {
            hide()
            return false
        }
        guard context.trust.placement != .hidden || context.fieldFrame != nil else {
            hide()
            return false
        }
        fix.caret = context.caret
        pendingFix = fix
        render(.show(SuggestionDisplay(
            text: fix.replacement.fix, caret: context.caret, fieldFrame: context.fieldFrame, placement: context.trust.placement,
            font: context.font, textAfterOnLine: SuggestionText.blocksInsideText(after: context.after), hint: nil,
            spelling: SpellingDisplay(word: fix.replacement.word, fix: fix.replacement.fix, learnable: !fix.isEmoji),
            lead: Self.lead(String(context.before.dropLast(fix.replacement.word.count + fix.replacement.suffix.count))),
            wordKey: settings.shortcuts.acceptWord.label(keyAboveTab: parts.keyAboveTabSymbol), allKey: "esc",
            bundleID: context.bundleID, appName: context.appName)))
        displayed = true
        held = false
        heldHide?.cancel()
        arm(context)
        return true
    }

    private func hideFix(ifStill fix: PendingFix?) {
        if let fix, pendingFix == fix { hide() }
    }

    /// Hides the fix; `remember`: you said no, so the word isn't offered again in this field.
    private func dismissFix(remember: Bool) {
        guard let fix = pendingFix else { return }
        if remember { dismissals.dismiss(fix.replacement.word, in: fix.field) }
        hide()
    }

    /// A reading of the field now, with anything the app hasn't drawn yet completed from what was
    /// typed; kept as the current context. Nil when it's another field or a selection.
    private func freshContext(matching context: TextContext) async -> TextContext? {
        await freshContext(field: Self.fieldKey(context))
    }

    private func freshContext(field: String) async -> TextContext? {
        let reading = await parts.reader.read(readRequest())
        guard Self.fieldKey(reading) == field, reading.canComplete, reading.selectionLength == 0 else {
            note("reread", ["sameField": Self.fieldKey(reading) == field ? 1 : 0, "canComplete": reading.canComplete ? 1 : 0,
                            "selection": Double(reading.selectionLength)], "different")
            return nil
        }
        // In order (R2): a newer reading of this field arrived while this one was taken.
        if let applied = self.context, Self.fieldKey(applied) == field, reading.readAt < applied.readAt {
            return applied.canComplete && applied.selectionLength == 0 ? applied : nil
        }
        let current = catchUp(reading)
        // Always kept (Q1): even with the same text, it's newer (its time, the after-text, the field's
        // length), so later requests needn't read again.
        self.context = current
        return current
    }

    /// The reading as the field really is. A reading that shows a state the field passed through
    /// on the way to `expected` (the app is drawing late: typed letters, an inserted word or a fix
    /// not on screen yet) is completed to `expected`; one that matches, or went its own way (the
    /// app's autocorrect, a paste), is taken as it is and becomes the new base.
    func catchUp(_ reading: TextContext) -> TextContext {
        guard let expected, !Self.sameEnd(reading.before, expected),
            let state = passed.last(where: { Self.sameEnd(reading.before, $0) })
        else {
            if let expected, !Self.sameEnd(reading.before, expected), !passed.isEmpty {
                note("diverged", ["readLength": Double(reading.before.count), "expectedLength": Double(expected.count)])
            }
            return fresh(reading)
        }
        return completed(reading, showing: state, expected: expected)
    }

    /// `reading`, which shows `state`, completed to `expected`.
    private func completed(_ reading: TextContext, showing state: String, expected: String) -> TextContext {
        let common = Self.commonPrefixCount(state, expected)
        let removed = String(state.dropFirst(common))
        let added = String(expected.dropFirst(common))
        var context = reading
        context.before = String(reading.before.dropLast(removed.count)) + added
        context.caretLocation = context.caretLocation.map { $0 - removed.utf16.count + added.utf16.count }
        context.behind = true
        if removed.isEmpty {
            // The caret the app reports stands before the letters it hasn't drawn: the ghost moves
            // right by their width.
            context.undrawn = added
            // An app that updated its text but not yet its caret shows those letters after the caret:
            // they're typed, not text that follows (R2; left there, the field looks mid-line). Only
            // when its length says the letters are in its text: an app drawing nothing yet shows the
            // real text after the caret, which may begin the same way (review fix).
            if !added.isEmpty, context.after.hasPrefix(added), let length = reading.fieldLength, length == expectedLength {
                context.after.removeFirst(added.count)
            }
        } else if context.trust.placement == .inline {
            // A fix not drawn yet: the caret's place can't be worked out from the old word, so the card.
            context.trust = CaretTrust(score: min(context.trust.score, 0.5), placement: .mirror, reasons: context.trust.reasons)
        }
        note("behind", ["undrawn": Double(added.count), "replaced": Double(removed.count), "readLength": Double(reading.before.count)])
        return context
    }

    /// A reading taken as it is: the new base. Keys typed while the text was unknown that it
    /// doesn't show yet (the longest start of them it ends with is drawn; all of them when the app
    /// kept up) are added as typed, so this reading counts as the app behind.
    private func fresh(_ reading: TextContext) -> TextContext {
        let pending = unseen
        unseen = ""
        expected = reading.before
        expectedLength = reading.fieldLength
        passed = []
        guard !pending.isEmpty else { return reading }
        let drawn = (0...pending.count).last { reading.before.hasSuffix(String(pending.prefix($0))) } ?? 0
        guard drawn < pending.count else { return reading }
        for character in pending.dropFirst(drawn) { expect { $0.append(character) } }
        guard let expected else { return reading }
        return completed(reading, showing: reading.before, expected: expected)
    }

    /// Notes a change the field should show once the app draws it (a typed key, an inserted word,
    /// a fix). Ignored while the field's text is unknown.
    private func expect(_ change: (inout String) -> Void) {
        guard var text = expected else { return }
        let old = text.utf16.count
        passed.append(text)
        if passed.count > Self.passedLimit { passed.removeFirst(passed.count - Self.passedLimit) }
        change(&text)
        expected = text
        expectedLength = expectedLength.map { $0 + text.utf16.count - old }
    }

    private func forgetExpected() {
        expected = nil
        expectedLength = nil
        passed = []
        unseen = ""
    }

    static let passedLimit = 64
    static let unseenLimit = 256

    /// Two texts before the caret are the same state: equal, or (both being windows of a long
    /// field, whose starts slide) equal over their last 600 characters.
    static func sameEnd(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let tail = 600
        // UTF-8 lengths are free to read; 600 characters take at least 600 bytes.
        guard a.utf8.count >= tail, b.utf8.count >= tail, a.count >= tail, b.count >= tail else { return false }
        return a.suffix(tail) == b.suffix(tail)
    }

    static func commonPrefixCount(_ a: String, _ b: String) -> Int {
        var count = 0
        for (x, y) in zip(a, b) {
            guard x == y else { break }
            count += 1
        }
        return count
    }

    /// Events the trace keeps.
    static let traceLimit = 1_000

    /// Records an event for `autocomplete.trace`: a kind, numbers and a fixed word, never text.
    private func note(_ kind: String, _ numbers: [String: Double] = [:], _ word: String? = nil, app: String? = nil) {
        traceEvents.append(AutocompleteTraceEvent(time: clock(), kind: kind, numbers: numbers, word: word, app: app))
        if traceEvents.count > Self.traceLimit { traceEvents.removeFirst(traceEvents.count - Self.traceLimit) }
    }

    /// The trace: what autocomplete did lately, as lengths, timings and outcomes (never text).
    public var trace: [AutocompleteTraceEvent] { traceEvents }

    /// The safety net for a reply that starts by repeating the end of the word being typed: when
    /// the typed word plus the reply's first letters isn't a word but dropping the repeated
    /// letters makes one ("tomor" + "rrow" → drop "r"), those letters go.
    func repairingOverlap(_ reply: String, after asked: String) async -> String {
        let drop = await SuggestionText.repeatedLetters(in: reply, after: asked, isMisspelled: { await self.misspelled($0, partial: false) })
        return String(reply.dropFirst(drop))
    }

    /// Tab on a fix: reads the field again and, only if it still ends with the misspelled word and
    /// what followed it, swaps in the fix (Accessibility, else Backspace and keystrokes).
    private func acceptFix(_ key: SuggestionKey = .acceptWord) async {
        guard let fix = pendingFix, let replacer = parts.replacer else {
            hide()
            return
        }
        // Disarmed before anything is typed.
        hide()
        let swallowed = lastSwallow
        // What the field holds now, completed from what was typed when the app is drawing late
        // (its own text can't show the word yet then, and a plain re-read would find nothing to fix).
        guard let fresh = await freshContext(field: fix.field) else {
            note("fix", [:], "noField")
            await replaySwallowed(key)
            return
        }
        // A key typed while the field was read went to the app first: the fix's Backspaces would
        // eat it (Q2), so the fix is dropped and the key stays.
        guard lastPulse <= swallowed else {
            note("fix", [:], "overtaken")
            return
        }
        guard fix.replacement.stillApplies(before: fresh.before) else {
            note("fix", ["behind": fresh.behind ? 1 : 0], "movedOn")
            await replaySwallowed(key)
            return
        }
        let bundleID = fresh.bundleID
        var replaced = false
        // Behind, only keys: ranges from the app's stale positions could hit the wrong letters.
        let order = fresh.behind ? [.keystrokes] : InsertionPlanner.autocompleteOrder(for: bundleID, remembered: bundleID.flatMap { methods[$0] })
        for method in order {
            if await replacer.replace(fix.replacement, using: method, bundleID: bundleID, fieldIsBehind: fresh.behind) {
                replaced = true
                note("fix", ["behind": fresh.behind ? 1 : 0], method.rawValue)
                break
            }
        }
        guard replaced else {
            note("fix", ["behind": fresh.behind ? 1 : 0], "refused")
            await replaySwallowed(key)
            return
        }
        lastInsert = clock()
        // The field will show the fix once the app draws it.
        let replacement = fix.replacement
        if expected?.hasSuffix(replacement.word + replacement.suffix) == true {
            expect { $0 = String($0.dropLast((replacement.word + replacement.suffix).count)) + replacement.fix + replacement.suffix }
        } else {
            forgetExpected()
        }
        status.fixesAccepted += 1
        count(bundleID) { $0.fixesAccepted += 1 }
        // Completion picks up from the fixed word.
        typingDetected = true
        if let watcher {
            selfPulses += 1
            // Reported even if it reads as before (an app drawing late shows the old text a while).
            await watcher.refresh()
            await watcher.trigger(.text)
        }
    }

    /// "Learn spelling": the word is right; never flagged again.
    private func learnSpelling(_ word: String) async {
        // An emoji's name or emoticon is never a word to learn (M3.7 review fix).
        if let fix = pendingFix, fix.isEmoji { return }
        if let fix = pendingFix, fix.replacement.word == word { dismissFix(remember: true) }
        if let context { dismissals.dismiss(word, in: Self.fieldKey(context)) }
        await parts.spelling.learn(word)
        spellingMemo = SpellingMemo()
    }

    /// A reply: shown if the field is still where it was asked, or typing since runs into it.
    private func receive(_ text: String, alternatives: [String] = [], after before: String, field: String, force: Bool) {
        let midWord = SuggestionText.endsMidWord(before)
        let trimmed = length.trim(text, midWord: midWord)
        guard trimmed.contains(where: { !$0.isWhitespace }), let context, Self.fieldKey(context) == field,
            eligible(context, force: force)
        else {
            let empty = !trimmed.contains(where: { !$0.isWhitespace })
            note("drop", ["length": Double(trimmed.count)], empty ? "empty" : "notEligible")
            // Nothing to add right now: a held overlay shows no suggestion and waits out `heldFor`.
            if !empty {
                hideHeld()
            } else if held {
                clearHeld()
            }
            return
        }
        guard let typed = CompletionText.typedSince(before, now: context.before) else {
            note("drop", [:], "typedPastIt")
            return
        }
        let others = alternatives.map { length.trim($0, midWord: midWord) }.filter { $0.contains(where: { !$0.isWhitespace }) }
        // Typed past the reply meanwhile: one of its alternatives may still fit.
        let fitting = ([trimmed] + others).first { CompletionText.remainder(of: $0, shownAfter: before, now: before + typed) != nil }
        guard let chosen = fitting else {
            note("drop", [:], "typedPastIt")
            return
        }
        if chosen != trimmed { note("snap", ["length": Double(chosen.count)], "reply") }
        shown = Shown(
            text: chosen, shownAfter: before, typed: typed, optimisticUntil: 0, anchored: typed, field: field,
            alternatives: ([trimmed] + others).filter { $0 != chosen })
        if showCurrent() {
            status.shown += 1
            count(context.bundleID) { $0.shown += 1 }
            noteShown(context, model: status.model)
        }
    }

    // MARK: - Conversation context (R5b)

    /// A field gained focus: the conversation above it is read first (a short field only), then the
    /// field is warmed with the same preamble the requests will send, so the cache is the one they reuse.
    private func prepare(_ context: TextContext) {
        // Suggestions only on demand (M3.8): nothing is read or run ahead of an ask (review fix).
        guard !onDemandOnly else { return }
        guard settings.conversationContext, ConversationContext.wanted(for: context) else {
            warm(context)
            return
        }
        let focused = clock()
        Task { [weak self] in
            await self?.refreshConversation(context)
            await self?.warmIfNotAsked(context, since: focused)
        }
    }

    /// The deferred warm-up: skipped when a real request went out meanwhile (its newer id would
    /// cancel that request: review fix), and made from the field's latest reading, not the one
    /// it had when it gained focus.
    private func warmIfNotAsked(_ context: TextContext, since: Double) {
        guard lastEngineUse <= since else { return }
        let key = Self.fieldKey(context)
        guard let latest = self.context, Self.fieldKey(latest) == key else { return }
        warm(latest)
    }

    /// The conversation read last for this field, when it's on.
    private func conversationText(for context: TextContext) -> String? {
        guard settings.conversationContext, let known = conversation, known.field == Self.fieldKey(context) else { return nil }
        return known.text
    }

    private func conversationStale(_ context: TextContext) -> Bool {
        guard settings.conversationContext, ConversationContext.wanted(for: context) else { return false }
        guard let known = conversation, known.field == Self.fieldKey(context) else { return true }
        return clock() - known.at >= ConversationContext.freshFor
    }

    /// Reads the conversation above the field (one reading of its own, never applied as the field's
    /// text), unless a fresh one is kept or one is being read. Only its length goes in the trace.
    private func refreshConversation(_ context: TextContext) async {
        let key = Self.fieldKey(context)
        guard conversationStale(context), conversationReading != key else { return }
        conversationReading = key
        defer { if conversationReading == key { conversationReading = nil } }
        let started = clock()
        let read = await parts.reader.read(readRequest(conversation: true))
        guard Self.fieldKey(read) == key, read.canComplete else { return }
        var text = read.conversation
        var byScreen = false
        // Nothing (or only a scrap, such as the window's title) through Accessibility: the screen
        // above the field, inside its window, with OCR; the longer reading is kept.
        if settings.labs.screenText, (text?.count ?? 0) < ConversationContext.enough, let screen = parts.screenText, let window = read.windowFrame,
            let region = ConversationContext.ocrRegion(field: read.fieldFrame, window: window),
            let seen = ConversationContext.cleaned(await screen.lines(in: region, window: window, bundleID: read.bundleID)),
            seen.count > (text?.count ?? 0)
        {
            text = seen
            byScreen = true
        }
        // Still the same field after the screen was read (it takes a moment).
        guard self.context.map(Self.fieldKey) == key else { return }
        conversation = (key, text, clock())
        note("context", ["length": Double(text?.count ?? 0), "ms": ((clock() - started) * 1000).rounded(), "ocr": byScreen ? 1 : 0], app: read.bundleID)
    }

    /// Warms a field's KV cache when it gains focus: a one-token completion of its text, not shown.
    private func warm(_ context: TextContext) {
        // Nothing loaded or run ahead of an ask while suggestions are on demand only.
        guard !onDemandOnly else { return }
        let key = Self.fieldKey(context)
        guard !warmed.contains(key), context.before.contains(where: { !$0.isWhitespace }), keyTapRunning else { return }
        warmed.append(key)
        lastEngineUse = clock()
        // As many as the engine keeps sessions (Q1): a field it dropped is warmed again.
        if warmed.count > 3 { warmed.removeFirst() }
        let before = context.before
        let engine = parts.engine
        // With the same preamble as the requests, so the warm cache is the one they reuse.
        let preamble = WriterPreamble.text(
            instructions: instructions(for: context), appName: context.appName, conversation: conversationText(for: context))
        Task { [weak self] in
            guard await self?.ensureModel() == true else { return }
            _ = try? await engine.complete(
                session: key, textBeforeCaret: before, textAfterCaret: nil, maxTokens: 1, stop: .phrase, preamble: preamble, bias: [])
        }
    }

    /// Websites seen lately in browsers, newest first, for adding a website rule (M3.9).
    public func recentSites() -> [String] { recentHosts }

    /// The focused field's key and text now, for MQ1's kept check; never stored or logged.
    func currentFieldText() -> (field: String, text: String, now: Double)? {
        guard let context else { return nil }
        return (Self.fieldKey(context), context.before + context.after, clock())
    }

    /// A setting of the controller's, for its extensions.
    func settings<T>(_ path: KeyPath<MindoraConfig.Autocomplete, T>) -> T { settings[keyPath: path] }

    /// How long the engine keeps the model after its last suggestion: 15 minutes, or 2 while power
    /// is short (D5); nil (for good) when Auto unload is off.
    public static func idleUnloadSeconds(savingPower: Bool, autoUnload: Bool = true) -> Double? {
        guard autoUnload else { return nil }
        return savingPower ? 120 : 900
    }

    /// The idle time the model should have now.
    private var wantedIdleSeconds: Double? {
        Self.idleUnloadSeconds(savingPower: powerIsShort, autoUnload: parts.autoUnload())
    }

    /// Tells the engine the loaded model's idle time again, when power or Auto unload changed
    /// since it loaded. The same model is kept, not reloaded (D5 review).
    public func applyIdleTime() async {
        guard case .ready(let path) = modelState else { return }
        // The engine already freed it after idling: asking again would load it for nothing.
        if let idle = loadedIdleSeconds, clock() - lastEngineUse > idle { return }
        let idle = wantedIdleSeconds
        guard idle != loadedIdleSeconds else { return }
        loadedIdleSeconds = idle
        guard (try? await parts.engine.load(CompletionModelLoad(path: path, idleUnloadSeconds: idle))) != nil else { return }
        // The engine restarts its idle clock on this; so does the controller, so the memory list
        // and the engine agree on when the model leaves.
        lastEngineUse = clock()
    }

    /// The idle time the loaded model was given.
    private var loadedIdleSeconds: Double? = 900

    /// `parts.savingPower`, read at most every 30 s: it asks IOKit for the battery.
    private var powerReading: (short: Bool, lowPowerMode: Bool, lowBattery: Bool, at: Double)?
    /// Timed by the system's uptime, not `clock`: reading power mustn't move the controller's own
    /// clock (tests step it).
    var powerIsShort: Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if let reading = powerReading, now - reading.at < 30 { return reading.short }
        let short = parts.savingPower()
        powerReading = (short, parts.lowPowerMode(), parts.lowBattery(), now)
        return short
    }

    /// While power is short and the model has idled out, nothing loads it again until you type:
    /// focusing a field doesn't warm it (D5 review: that reloaded the model every few minutes).
    private var holdsOffWarming: Bool {
        guard powerIsShort else { return false }
        return clock() - lastEngineUse > (loadedIdleSeconds ?? .infinity)
    }

    /// The autocomplete model in memory now (its file), for the sidebar's list; nil when none is.
    public var loadedModelPath: String? {
        guard case .ready(let path) = modelState else { return nil }
        // The engine frees it after this long unused, and loads it again on the next suggestion:
        // the list mustn't claim memory that's already free.
        if let idle = loadedIdleSeconds, clock() - lastEngineUse > idle { return nil }
        return path
    }

    /// Frees the autocomplete model now (the sidebar's manual override). It loads again on the next
    /// suggestion.
    public func unloadModel() async {
        guard case .ready = modelState else { return }
        modelGeneration += 1
        modelState = .none
        hide()
        try? await parts.engine.unload()
    }

    /// Loads the model on first use (your choice, else the automatic one). False when there's none.
    func ensureModel() async -> Bool {
        // Power became short, or came back, since the model loaded: tell the engine its new idle
        // time. The same model is kept, not reloaded (D5 review).
        await applyIdleTime()
        // Power changed since the model was loaded (M3.8): the other model is loaded instead.
        if case .ready = modelState, loadedForBattery != wantsBatteryModel {
            modelGeneration += 1
            modelState = .none
        }
        if case .ready = modelState { return true }
        // A failure is retried after a while, or at once when models change (review fix).
        if case .failed = modelState {
            // A failure for the other power mode doesn't wait (M3.8 review fix): plugging in after
            // the battery model failed loads the usual one now.
            guard clock() - modelFailedAt > Self.modelRetrySeconds || failedForBattery != wantsBatteryModel else { return false }
            modelState = .none
        }
        if let loading {
            // Loads run one at a time; one for a model since replaced doesn't count.
            let ok = await loading.task.value
            if loading.generation == modelGeneration { return ok }
            if self.loading?.generation == loading.generation { self.loading = nil }
            return await ensureModel()
        }
        let generation = modelGeneration
        let task = Task { () -> Bool in await self.loadModel(generation: generation) }
        loading = (task, generation)
        let ok = await task.value
        if self.loading?.generation == generation { self.loading = nil }
        guard generation == modelGeneration else { return await ensureModel() }
        return ok
    }

    static let modelRetrySeconds = 60.0

    /// Models on disk changed (a download finished, one was deleted): a model that failed is tried again.
    public func modelsChanged() {
        if case .failed = modelState { modelState = .none }
    }

    private func loadModel(generation: Int) async -> Bool {
        let choice = settings.model
        let fileExists = parts.fileExists
        let battery = wantsBatteryModel
        var path: String?
        if let choice, fileExists(choice) {
            path = choice
        } else {
            path = AutocompleteModels.resolve(
                choice: nil, installed: await parts.installedModels(), specs: await parts.macSpecs(), fileExists: fileExists)
        }
        if battery {
            // On battery: your smaller model, or the smallest plain transformer below the usual one.
            if let small = settings.battery.model, fileExists(small) {
                path = small
            } else if let smaller = AutocompleteModels.smaller(than: path, in: await parts.installedModels()) {
                path = smaller
            }
        }
        guard generation == modelGeneration else { return false }
        guard let path else {
            modelState = .failed("No autocomplete model is on this Mac yet: pick or download one in Autocomplete → General.")
            modelFailedAt = clock()
            failedForBattery = battery
            return false
        }
        modelState = .loading(path)
        do {
            let idle = wantedIdleSeconds
            try await parts.engine.load(CompletionModelLoad(path: path, idleUnloadSeconds: idle))
            loadedIdleSeconds = idle
            // The model changed while this one loaded: the next request loads the new one (review fix).
            guard generation == modelGeneration else { return false }
            modelState = .ready(path)
            loadedForBattery = battery
            lastEngineUse = clock()
            if status.problem?.hasPrefix("The autocomplete model") == true { status.problem = nil }
            log.notice("Autocomplete model loaded", metadata: ["file": "\(URL(filePath: path).lastPathComponent)"])
            return true
        } catch {
            guard generation == modelGeneration else { return false }
            modelState = .failed("The autocomplete model couldn't load: \(error)")
            modelFailedAt = clock()
            failedForBattery = battery
            log.error("The autocomplete model couldn't load", metadata: ["error": "\(error)"])
            return false
        }
    }

    // MARK: - Showing

    /// What's left of the shown suggestion after what's been typed into it.
    private func visibleText() -> String? {
        guard let shown else { return nil }
        return CompletionText.remainder(of: shown.text, shownAfter: shown.shownAfter, now: shown.shownAfter + shown.typed)
    }

    /// Draws the shown suggestion and arms the tap; false (and hidden) when nothing's left.
    @discardableResult
    private func showCurrent() -> Bool {
        guard let current = shown, let context, let text = visibleText() else {
            // Typed to its end: the overlay waits, empty, for the next one (`hold`).
            if shown != nil, let context { hold(context) } else { hide() }
            return false
        }
        guard context.trust.placement != .hidden || context.fieldFrame != nil else {
            hide()
            return false
        }
        // Each accept key is taken only if it would insert something (R2): otherwise it goes to the app.
        let punctuation = settings.shortcuts.punctuation
        let wordInserts = !SuggestionText.nextWord(of: text, punctuation: punctuation, addSpace: settings.shortcuts.wordAddsSpace).isEmpty
        let allInserts = !SuggestionText.all(of: text, punctuation: punctuation).isEmpty
        guard wordInserts || allInserts else {
            hold(context)
            return false
        }
        let typedAhead = context.undrawn
            + String(String.UnicodeScalarView(current.typed.unicodeScalars.dropFirst(current.anchored.unicodeScalars.count)))
        let shortcuts = settings.shortcuts
        let symbol = parts.keyAboveTabSymbol
        // Labs: up to three of the model's other suggestions that still fit, listed under it (⌥1…).
        var choices: [String] = []
        listedAlternatives = []
        if settings.labs.alternatives {
            for alternative in current.alternatives {
                guard choices.count < 3,
                    let rest = CompletionText.remainder(of: alternative, shownAfter: current.shownAfter, now: current.shownAfter + current.typed),
                    rest != text, !choices.contains(rest)
                else { continue }
                choices.append(rest)
                listedAlternatives.append(alternative)
            }
        }
        render(.show(SuggestionDisplay(
            text: text, typedAhead: typedAhead, caret: context.caret, fieldFrame: context.fieldFrame, placement: context.trust.placement,
            font: context.font, textAfterOnLine: SuggestionText.blocksInsideText(after: context.after), hint: nil,
            lead: Self.lead(context.before + typedAhead), wordKey: shortcuts.acceptWord.label(keyAboveTab: symbol),
            allKey: shortcuts.acceptAll.label(keyAboveTab: symbol), choices: choices, wordArmed: wordInserts, allArmed: allInserts,
            bundleID: context.bundleID, appName: context.appName)))
        note("show", ["length": Double(text.count), "typedAhead": Double(typedAhead.count), "behind": context.behind ? 1 : 0,
                      "x": (context.caret?.x ?? -1).rounded(), "y": (context.caret?.y ?? -1).rounded(), "h": (context.caret?.height ?? -1).rounded()],
             context.trust.placement.rawValue)
        displayed = true
        // Drawn over a held picture: replaced in place.
        held = false
        heldHide?.cancel()
        arm(context, wordInserts: wordInserts, allInserts: allInserts, picks: choices.count)
        return true
    }

    private func arm(_ context: TextContext, wordInserts: Bool = true, allInserts: Bool = true, picks: Int = 0) {
        guard keyTapRunning else { return }
        parts.keys.arm(AcceptKeyMap(
            acceptWord: settings.shortcuts.acceptWord, acceptAll: settings.shortcuts.acceptAll, bundleID: context.bundleID,
            wordInserts: wordInserts, allInserts: allInserts, picks: picks))
        armed = true
    }

    /// The tap took an accept key and nothing came of it: the key goes to the app after all, but only
    /// if no other key or click has come since (else it would land after them and reorder the text).
    /// Mindora's taps let the replay by, so the expected text can't follow it: forgotten (R2).
    private func replaySwallowed(_ key: SuggestionKey) async {
        let hotkey: Hotkey
        switch key {
        case .acceptWord: hotkey = settings.shortcuts.acceptWord
        case .acceptAll: hotkey = settings.shortcuts.acceptAll
        default: return
        }
        // Keys come on the listen-only tap's stream, not the consuming tap's: a moment for one pressed
        // after this key to arrive before deciding (review fix).
        try? await Task.sleep(for: .milliseconds(30))
        guard lastPulse < lastSwallow else {
            note("replay", [:], "skipped")
            return
        }
        hide()
        forgetExpected()
        parts.keys.replay(hotkey)
        note("replay", [:], key == .acceptAll ? "all" : "word")
    }

    private func hide() {
        shown = nil
        pendingFix = nil
        held = false
        heldHide?.cancel()
        listedAlternatives = []
        // The selection toolbar's keys stay while it shows (M3.12): readings of the selection hide
        // suggestions, not it.
        if armed, selection?.shown != true {
            parts.keys.arm(nil)
            armed = false
        }
        if displayed {
            displayed = false
            render(.hide)
        }
    }

    private func render(_ render: Render) {
        mailbox.put(render)
        renders?.yield()
    }

    private func updateAccessory(_ context: TextContext) {
        guard settings.accessoryButton, let frame = context.fieldFrame, let bundleID = context.bundleID else {
            showAccessory(nil)
            return
        }
        let now = clock()
        let pausedHere = overrides[bundleID].map { !$0.enabled && $0.until > now } ?? false
        guard context.canComplete || (pausedHere && context.isSecure == false && context.isEditable != false) else {
            showAccessory(nil)
            return
        }
        showAccessory(AccessoryDisplay(
            fieldFrame: frame, bundleID: bundleID, appName: context.appName, pausedHere: pausedHere, pausedEverywhere: pausedEverywhere))
    }

    private func showAccessory(_ display: AccessoryDisplay?) {
        guard display != accessory else { return }
        accessory = display
        render(.accessory(display))
    }

    /// The card's lead: the caret's line so far, its last 40 characters from a word's start.
    static func lead(_ before: String) -> String {
        let line = before.split(separator: "\n", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        guard line.count > 40 else { return line.trimmingCharacters(in: .newlines) }
        let tail = line.suffix(40)
        return String(tail.drop { !$0.isWhitespace }.drop { $0.isWhitespace })
    }

    // MARK: - Keys

    func handle(_ key: SuggestionKey) async {
        // The selection toolbar's keys (M3.12): Tab takes an answer, ⌥n a synonym, Esc closes it.
        if let session = selection, session.shown {
            switch key {
            case .acceptWord, .acceptAll:
                if case .result = session.state {
                    lastSwallow = clock()
                    await acceptSelection()
                    return
                }
            case .pick(let number):
                lastSwallow = clock()
                if session.synonyms.indices.contains(number - 1) {
                    await replaceSelection(with: session.synonyms[number - 1], noting: "synonym", keepPunctuation: true)
                }
                return
            case .dismiss:
                lastSwallow = clock()
                closeSelection()
                return
            case .realTab, .typed:
                break
            }
        }
        if pendingFix != nil {
            switch key {
            case .acceptWord, .acceptAll:
                lastSwallow = clock()
                await acceptFix(key)
                return
            case .dismiss:
                lastSwallow = clock()
                pending?.cancel()
                dismissFix(remember: true)
                return
            case .typed:
                // Finishing a word whose fix showed mid-word isn't a no: the fix comes back at its end.
                dismissFix(remember: !(pendingFix?.replacement.suffix.isEmpty ?? true))
                return
            case .realTab, .pick:
                break
            }
        }
        switch key {
        case .acceptWord:
            lastSwallow = clock()
            await accept(all: false)
        case .acceptAll:
            lastSwallow = clock()
            await accept(all: true)
        case .dismiss:
            lastSwallow = clock()
            hide()
            pending?.cancel()
            if settings.shortcuts.escape == .pause { pausedUntil = max(pausedUntil, clock() + Double(settings.shortcuts.pauseSeconds)) }
        case .realTab:
            lastSwallow = clock()
            hide()
        case .typed(let characters):
            guard var current = shown, let visible = visibleText() else { return }
            if visible.hasPrefix(characters) {
                current.typed += characters
                current.optimisticUntil = clock() + 0.3
                shown = current
                showCurrent()
            } else if let next = current.alternatives.first(where: {
                CompletionText.remainder(of: $0, shownAfter: current.shownAfter, now: current.shownAfter + current.typed + characters) != nil
            }) {
                // A letter the suggestion lacks but an alternative has: switched at once, no blink.
                shown = Shown(
                    text: next, shownAfter: current.shownAfter, typed: current.typed + characters, optimisticUntil: clock() + 0.3,
                    anchored: current.anchored, field: current.field, alternatives: current.alternatives.filter { $0 != next },
                    taken: current.taken)
                note("snap", ["length": Double(next.count)], "typed")
                showCurrent()
            } else {
                // Kept on screen, Tab off, until the reading that follows asks again (it used to hide here: a blink).
                hold(context)
            }
        case .pick(let number):
            lastSwallow = clock()
            await pick(number)
        }
    }

    /// ⌥n (M3.11 labs): the nth alternative is taken whole.
    private func pick(_ number: Int) async {
        guard var current = shown, listedAlternatives.indices.contains(number - 1) else { return }
        let chosen = listedAlternatives[number - 1]
        current.alternatives = ([current.text] + current.alternatives).filter { $0 != chosen }
        current.text = chosen
        shown = current
        note("pick", ["number": Double(number)], "alternative")
        await accept(all: true, replays: false)
    }

    // MARK: - Selection toolbar (M3.12)

    /// A selection being offered the toolbar: where it is and what's on screen for it.
    struct SelectionSession {
        var field: String
        /// The selected text as the field holds it, whitespace and all: it must still be this to be replaced.
        var raw: String
        /// Trimmed: what a rewrite is asked to change.
        var text: String
        /// Without the punctuation at its ends: what synonyms are asked for.
        var bare: String
        var kind: SelectionKind
        var caret: ScreenRect?
        var fieldFrame: ScreenRect?
        /// On screen (after the pause).
        var shown = false
        var synonyms: [String] = []
        var state = SelectionToolbarDisplay.State.ready

        func isSame(field: String, raw: String) -> Bool { self.field == field && self.raw == raw }
        var isFailed: Bool { if case .failed = state { true } else { false } }
    }

    /// A reading with selected text: the same selection keeps its toolbar (moved with its line); a new
    /// one waits `SelectionActions.pause` so a drag doesn't flash it.
    private func followSelection(_ context: TextContext, target: SelectionTarget, field: String) {
        let raw = context.selectedText ?? target.text
        // Only a caret that can be trusted places it (review fix: the same filter on every reading).
        let caret = context.caret.flatMap { $0.isZero || context.trust.placement == .hidden ? nil : $0 }
        if var session = selection, session.isSame(field: field, raw: raw) {
            let moved = switch (session.caret, caret) {
            case let (a?, b?): abs(a.x - b.x) > 2 || abs(a.y - b.y) > 2
            case (nil, nil): false
            default: true
            }
            session.caret = caret
            session.fieldFrame = context.fieldFrame
            selection = session
            if moved, session.shown { renderSelection() }
            return
        }
        endSelection()
        if let closed = closedSelection {
            if closed.field == field, closed.raw == raw { return }
            closedSelection = nil
        }
        // Nothing to offer (long text without a rewrite model), or nowhere to draw it: no toolbar.
        guard target.kind != .text || parts.rewrite != nil else { return }
        guard caret != nil || context.fieldFrame != nil else { return }
        selection = SelectionSession(
            field: field, raw: raw, text: target.text, bare: target.bare, kind: target.kind, caret: caret, fieldFrame: context.fieldFrame)
        selectionTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(SelectionActions.pause))
            guard !Task.isCancelled else { return }
            await self?.showSelection(field: field, raw: raw)
        }
    }

    private func showSelection(field: String, raw: String) async {
        guard var session = selection, session.isSame(field: field, raw: raw), !session.shown else { return }
        session.shown = true
        selection = session
        renderSelection()
        note("selection", ["length": Double(session.text.count), "words": Double(session.text.split(whereSeparator: \.isWhitespace).count)], "shown")
        // A word's synonyms come at once, unless suggestions wait to be asked for on battery (M3.8).
        if session.kind == .word, !onDemandOnly { await askSelectionSynonyms(field: field, raw: raw) }
    }

    /// Synonyms for the selected word or phrase (without its punctuation), from the autocomplete model.
    private func askSelectionSynonyms(field: String, raw: String) async {
        guard let session = selection, session.isSame(field: field, raw: raw), await ensureModel() else { return }
        var reply: CompletionReply?
        // A request the engine cancelled (a newer one from the same scope) isn't "none found": asked
        // once more (review fix).
        for attempt in 0..<2 {
            lastEngineUse = clock()
            do {
                reply = try await parts.engine.complete(
                    session: "synonyms", textBeforeCaret: Synonyms.prompt(for: session.bare), textAfterCaret: nil, maxTokens: 24,
                    stop: CompletionStopRules(sentenceEnd: false, newline: true, maxCharacters: 160, wholeWords: true), preamble: nil, bias: [])
                break
            } catch is CancellationError {
                guard attempt == 0, !Task.isCancelled, selection?.isSame(field: field, raw: raw) == true else { return }
            } catch {
                break
            }
        }
        let items = Synonyms.parse(reply?.text ?? "", for: session.bare)
        guard var current = selection, current.isSame(field: field, raw: raw) else { return }
        current.synonyms = items
        // An answer on screen is kept: only an idle toolbar says none were found (review fix).
        if items.isEmpty, current.state == .ready || current.isFailed { current.state = .failed("No synonyms found") }
        selection = current
        renderSelection()
        note("synonyms", ["count": Double(items.count)])
    }

    /// A chip: synonyms, or a rewrite through `parts.rewrite`, its answer shown to accept or drop.
    private func runSelectionAction(_ action: SelectionAction) async {
        guard var session = selection, session.shown else { return }
        let (field, raw) = (session.field, session.raw)
        if action == .synonyms {
            selectionTask?.cancel()
            selectionTask = Task { [weak self] in await self?.askSelectionSynonyms(field: field, raw: raw) }
            return
        }
        guard let instruction = action.instruction else { return }
        guard let rewrite = parts.rewrite else {
            session.state = .failed("No model for rewriting: choose one in Models")
            selection = session
            renderSelection()
            return
        }
        // Still the same selection: the last reading may be from before a click collapsed it.
        let fresh = await parts.reader.read(readRequest())
        guard Self.fieldKey(fresh) == field, fresh.selectionLength > 0, fresh.selectedText == raw, var current = selection, current.isSame(field: field, raw: raw)
        else {
            endSelection()
            return
        }
        current.state = .working(action)
        selection = current
        renderSelection()
        let (text, bundleID) = (current.text, fresh.bundleID)
        selectionTask?.cancel()
        selectionTask = Task { [weak self] in
            let outcome: Result<String, any Error>
            do {
                outcome = .success(try await Self.firstOf(SelectionActions.rewriteTimeout) { try await rewrite(instruction, text, bundleID) })
            } catch {
                outcome = .failure(error)
            }
            guard !Task.isCancelled else { return }
            await self?.finishRewrite(action, field: field, raw: raw, outcome: outcome)
        }
    }

    private func finishRewrite(_ action: SelectionAction, field: String, raw: String, outcome: Result<String, any Error>) {
        guard var session = selection, session.isSame(field: field, raw: raw), session.state == .working(action) else { return }
        switch outcome {
        case .success(let answer):
            let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            session.state = text.isEmpty ? .failed("The model gave no answer; try again") : .result(action, text)
            note("rewrite", ["length": Double(text.count)], action.rawValue)
        case .failure(let error):
            session.state = .failed(error is RewriteTimedOut ? "The model took too long; try again" : "Couldn't rewrite: \(Self.shortReason(error))")
            note("rewrite", [:], "failed")
        }
        selection = session
        renderSelection()
    }

    struct RewriteTimedOut: Error {}

    /// `work`'s answer, or `RewriteTimedOut` after `limit`, whichever comes first, without waiting
    /// for `work` to notice it was cancelled (review fix: a task group waits for every child).
    static func firstOf<T: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let claimed = Mutex(false)
        let claim: @Sendable () -> Bool = { claimed.withLock { done in defer { done = true }; return !done } }
        let worker = Mutex<Task<Void, Never>?>(nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
                worker.withLock {
                    $0 = Task {
                        do {
                            let value = try await work()
                            if claim() { continuation.resume(returning: value) }
                        } catch {
                            if claim() { continuation.resume(throwing: error) }
                        }
                    }
                }
                Task {
                    try? await Task.sleep(for: limit)
                    if claim() {
                        worker.withLock { $0?.cancel() }
                        continuation.resume(throwing: RewriteTimedOut())
                    }
                }
            }
        } onCancel: {
            worker.withLock { $0?.cancel() }
        }
    }

    /// An error's description, short enough for the toolbar.
    static func shortReason(_ error: any Error) -> String {
        let text = (error as? any LocalizedError)?.errorDescription ?? String(describing: error)
        return text.count > 80 ? String(text.prefix(79)) + "…" : text
    }

    /// Accept: the rewrite's answer replaces the selection.
    private func acceptSelection() async {
        guard let session = selection, case .result(let action, let answer) = session.state else { return }
        await replaceSelection(with: answer, noting: action.rawValue)
    }

    /// Types `replacement` over the selection, if the field still holds that selection (read again:
    /// a click may have collapsed it, and the text would go beside it).
    /// - Parameter keepPunctuation: a synonym keeps the punctuation the selection took ("world." →
    ///   "earth."); a rewrite brings its own.
    private func replaceSelection(with replacement: String, noting word: String, keepPunctuation: Bool = false) async {
        // Claimed before the read (review fix): an Accept click and Tab together mustn't both type it.
        guard let session = selection else { return }
        closedSelection = (session.field, session.raw)
        endSelection()
        let context = await parts.reader.read(readRequest())
        guard Self.fieldKey(context) == session.field, context.selectionLength > 0, context.selectedText == session.raw else { return }
        let text = SelectionActions.fitted(replacement, replacing: session.raw, keepPunctuation: keepPunctuation)
        let inserted = await insert(text, into: context)
        note("replace", ["length": Double(replacement.count), "inserted": inserted ? 1 : 0], word)
    }

    /// Whether this reading's selection is the toolbar's business (not a warm-up's or a suggestion's).
    private func selecting(_ context: TextContext) -> Bool {
        settings.selectionActions && context.selectionLength > 0
    }

    /// The toolbar as the session stands, and the keys it takes: Tab while an answer shows, ⌥1… for
    /// synonyms, Esc.
    private func renderSelection() {
        guard let session = selection, session.shown else { return }
        var actions = SelectionActions.actions(for: session.kind, canRewrite: parts.rewrite != nil)
        if session.kind == .word, session.synonyms.isEmpty, onDemandOnly { actions.insert(.synonyms, at: 0) }
        if !session.synonyms.isEmpty { actions.removeAll { $0 == .synonyms } }
        render(.selection(SelectionToolbarDisplay(
            caret: session.caret, fieldFrame: session.fieldFrame, selected: session.bare, kind: session.kind, actions: actions,
            synonyms: session.synonyms, state: session.state,
            acceptKey: settings.shortcuts.acceptWord.label(keyAboveTab: parts.keyAboveTabSymbol),
            bundleID: context?.bundleID, appName: context?.appName)))
        displayedSelection = true
        guard let context else { return }
        let answering = if case .result = session.state { true } else { false }
        arm(context, wordInserts: answering, allInserts: false, picks: session.synonyms.count)
    }

    /// Closed by you (Esc): gone, and not offered again for this selection.
    private func closeSelection() {
        if let session = selection { closedSelection = (session.field, session.raw) }
        endSelection()
    }

    /// The toolbar goes: the selection changed or collapsed, or it was used or closed.
    private func endSelection() {
        selectionTask?.cancel()
        selectionTask = nil
        guard selection != nil else { return }
        selection = nil
        if displayedSelection {
            displayedSelection = false
            render(.selection(nil))
        }
        if armed, shown == nil, pendingFix == nil {
            parts.keys.arm(nil)
            armed = false
        }
    }

    /// - Parameter replays: a key that does nothing goes on to the app (Tab, the key above it); a
    ///   ⌥n pick replays nothing (Labs review fix: the accept-all key used to land in the text).
    private func accept(all: Bool, replays: Bool = true) async {
        let swallowed = lastSwallow  // When this accept key was taken.
        // What the field holds now, so the inserted part never repeats letters already typed. Read
        // again only when something happened after the stored reading (Q2): the read takes 20–40
        // calls in a browser, and a key typed meanwhile reached the app before the accepted text.
        if shown != nil, let stored = context {
            let reading = acceptNeedsReread(stored) ? await freshContext(matching: stored) : stored
            // A key or click while the field was read went to the app first: inserting now would put
            // the accepted text after it ("he llo"). The key stays where it went; the accept is dropped.
            if lastPulse > swallowed {
                note("accept", [:], "overtaken")
                hide()
                return
            }
            // Taken after the wait: a suggestion hidden meanwhile (a click) never comes back.
            guard let current = shown, let reading, let typedNow = CompletionText.typedSince(current.shownAfter, now: reading.before) else {
                // The field changed under the suggestion (another field, a selection, rewritten text):
                // it stopped fitting (Q2), so the key goes to the app.
                hide()
                if replays { await replaySwallowed(all ? .acceptAll : .acceptWord) }
                return
            }
            var updated = current
            // A previous accept still landing (optimistic) wins over a reading that's behind it.
            if !(current.typed.hasPrefix(typedNow) && typedNow.count < current.typed.count && clock() < current.optimisticUntil) {
                updated.typed = typedNow
                updated.anchored = typedNow
            }
            shown = updated
        }
        guard var current = shown, let visible = visibleText(), let context else {
            // The suggestion stopped fitting what's typed: the key goes to the app after all (R2).
            hide()
            if replays { await replaySwallowed(all ? .acceptAll : .acceptWord) }
            return
        }
        let punctuation = settings.shortcuts.punctuation
        let chunk = all
            ? SuggestionText.all(of: visible, punctuation: punctuation)
            : SuggestionText.nextWord(of: visible, punctuation: punctuation, addSpace: settings.shortcuts.wordAddsSpace)
        guard !chunk.isEmpty else {
            if replays { await replaySwallowed(all ? .acceptAll : .acceptWord) }
            return
        }
        // Shown at once; the next reading confirms it.
        current.typed += chunk
        current.optimisticUntil = clock() + 1
        let firstTake = !current.taken
        current.taken = true
        shown = current
        showCurrent()
        // When it runs out, the next suggestion follows on.
        typingDetected = true
        status.accepted += 1
        visit?.accepted = true
        // Taken text reaches the word counts only through the field's recording, which follows
        // `RecordingRules` (review fix: no learning at Tab, so nothing is counted twice and an app
        // that's never recorded can't feed suggestions elsewhere).
        let words = SuggestionText.wordCount(chunk)
        expect { $0 += chunk }
        let inserted = await insert(chunk, into: context)
        note("accept", ["length": Double(chunk.count), "behind": context.behind ? 1 : 0, "inserted": inserted ? 1 : 0],
             all ? "all" : "word")
        if !inserted {
            forgetExpected()
            hide()
            // Nothing was typed: the key goes to the app after all (review fix).
            if replays { await replaySwallowed(all ? .acceptAll : .acceptWord) }
            return
        }
        // Counted once it's in (M3.7 review fix: a failed insert used to count as taken).
        count(context.bundleID) {
            $0.accepted += 1
            $0.words += words
            $0.characters += chunk.count
            if firstTake { $0.taken += 1 }
        }
        if firstTake { noteTaken(context, chunk: chunk, model: status.model, at: clock()) }
        await parts.presenter.accepted(all: all)
        lastInsert = clock()
        // A reading soon, to confirm (Mindora's own keys don't reach the listen-only tap).
        if let watcher {
            selfPulses += 1
            // Reported even if it reads as before (an app drawing late shows the old text a while).
            await watcher.refresh()
            await watcher.trigger(.text)
        }
    }

    private func insert(_ text: String, into context: TextContext) async -> Bool {
        let bundleID = context.bundleID
        let target = InsertionTarget(
            bundleID: bundleID, appName: context.appName, isSecure: context.isSecure, textBeforeCaret: String(context.before.suffix(3)),
            hasSelection: false, isEditable: context.isEditable)
        // Behind, only keys: an Accessibility write's read-back can't be trusted then, and a "failed"
        // read-back would type the words a second time.
        let order = context.behind ? [.keystrokes] : InsertionPlanner.autocompleteOrder(for: bundleID, remembered: bundleID.flatMap { methods[$0] })
        for method in order {
            switch await parts.inserter.insert(text, using: method, into: target) {
            case .inserted(let used, _):
                if let bundleID, !context.behind { methods[bundleID] = used }
                return true
            case .failed(let reason):
                log.debug("Autocomplete insertion fell through", metadata: ["method": "\(method.rawValue)", "reason": "\(reason)"])
            }
        }
        return false
    }

    // MARK: - Shortcuts and the accessory menu

    func handle(_ shortcut: AutocompleteShortcut) async {
        switch shortcut {
        case .force: await forceActivate()
        case .appToggle: await toggleCurrentApp()
        case .globalToggle: await toggleEverywhere()
        }
    }

    /// Completes now: reads the field and asks, without waiting for typing, and past a pause, the
    /// inside-text rule and the typo guard. Deny rules and secure fields still hold.
    public func forceActivate() async {
        var policy = policy()
        policy.onlyListed = false
        let context = await parts.reader.read(readRequest(policy: policy))
        self.context = context
        hide()
        pending?.cancel()
        guard context.canComplete else { return }
        if watcher == nil, let bundleID = context.bundleID {
            // Nothing watches here: watch this app a short while, or the suggestion couldn't hide.
            forcedWatch = (bundleID, clock() + Self.forcedWatchSeconds)
            await updateWatching()
        }
        await request(force: true)
    }

    static let forcedWatchSeconds = 30.0

    /// Off in the frontmost app for a few minutes if it completes there; otherwise on for as long.
    public func toggleCurrentApp() async {
        var bundleID = context?.bundleID
        if bundleID == nil {
            bundleID = await parts.reader.read(readRequest()).bundleID
        }
        guard let bundleID else { return }
        let now = clock()
        if let override = overrides[bundleID], override.until > now {
            overrides[bundleID] = nil
        } else {
            // Judged on the page you're on (review fix): a website rule can decide it.
            let host = context?.bundleID == bundleID ? context?.host : nil
            let completing = policy().denial(bundleID: bundleID, host: host, secure: false) == nil
            overrides[bundleID] = Override(enabled: !completing, until: now + Double(settings.shortcuts.appToggleMinutes) * 60)
        }
        hide()
        endSelection()
        await updateWatching()
    }

    /// Flips `autocomplete.enabled`.
    public func toggleEverywhere() async {
        _ = try? await config.update { $0.autocomplete.enabled.toggle() }
    }

    public func pauseApp(_ bundleID: String) async {
        overrides[bundleID] = Override(enabled: false, until: clock() + Double(settings.shortcuts.appToggleMinutes) * 60)
        hide()
        endSelection()
        await updateWatching()
    }

    public func resumeApp(_ bundleID: String) async {
        overrides[bundleID] = nil
        await updateWatching()
    }

    /// Paused everywhere until resumed (this session only).
    public func setPausedEverywhere(_ paused: Bool) {
        setPausedEverywhere(paused, snooze: nil)
    }

    private func setPausedEverywhere(_ paused: Bool, snooze timed: Snooze?) {
        // Any pause or resume from a menu ends a timed one: a pause stays until resumed, a resume
        // brings suggestions back now (review fix). A timed pause brings its own.
        snooze = paused ? timed : nil
        pausedEverywhere = paused
        if !paused { pausedUntil = -1 }
        if paused {
            hide()
            endSelection()
        }
        if let context { updateAccessory(context) }
        for watcher in pauseWatchers.values { watcher.yield(paused) }
    }

    private var pauseWatchers: [UUID: AsyncStream<Bool>.Continuation] = [:]

    /// Whether autocomplete is paused everywhere, now and after each change, from any surface (the
    /// accessory's menu, the menu bar).
    public func pauseChanges() -> AsyncStream<Bool> {
        let (stream, continuation) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingNewest(1))
        let key = UUID()
        pauseWatchers[key] = continuation
        continuation.yield(pausedEverywhere)
        continuation.onTermination = { _ in Task { await self.dropPauseWatcher(key) } }
        return stream
    }

    private func dropPauseWatcher(_ key: UUID) { pauseWatchers[key] = nil }

    /// Seconds until a timed pause ("Turn off for 5 min") ends by itself; nil when there's none, or
    /// the pause lasts until resumed (the menu bar shows the time left, B16).
    public func pauseSecondsLeft() -> Double? {
        guard pausedEverywhere, let snooze else { return nil }
        let left = snooze.until - clock()
        return left > 0 ? left : nil
    }

    /// Settings → Shortcuts records a key: shortcuts off meanwhile.
    public func suspendShortcuts(_ suspended: Bool) async {
        await parts.shortcuts.suspend(suspended)
    }

    /// For the settings pane's "Settings…" menu item: set by the app.
    private var openSettings: (@Sendable () async -> Void)?

    public func setOpenSettings(_ open: @escaping @Sendable () async -> Void) {
        openSettings = open
    }

    func handle(_ event: PresenterEvent) async {
        switch event {
        case .appChanged:
            // The overlay hid the accessory panel too: forget it, so it's drawn again on return (review fix).
            accessory = nil
            finishVisit()
            hide()
            endSelection()
            pending?.cancel()
            typingDetected = false
            // The same field read again must still be handled (the accessory drawn again, a new visit).
            context = nil
            await watcher?.refresh()
        case .pauseApp(let bundleID): await pauseApp(bundleID)
        case .resumeApp(let bundleID): await resumeApp(bundleID)
        case .pauseEverywhere: setPausedEverywhere(true)
        case .resumeEverywhere: setPausedEverywhere(false)
        case .openSettings: await openSettings?()
        case .neverInApp(let bundleID):
            hide()
            // Nothing asked for before it may show after it (review fix).
            pending?.cancel()
            endSelection()
            // A temporary turn-on would win over the rule until it ran out (review fix).
            overrides[bundleID] = nil
            // For good, over your website rules too (M3.13: "won't ever suggest again"), until it's
            // turned back on in Context → Apps.
            let updated = try? await config.update {
                $0.autocomplete.apps[bundleID, default: .init()].enabled = false
                $0.autocomplete.apps[bundleID, default: .init()].overSites = true
            }
            // The rule in force now, not when the settings stream next catches up (review fix): a
            // reply landing meanwhile is refused, and the field is read again under it.
            if let updated { await apply(updated.autocomplete) }
            hide()
            context = nil
            await updateWatching()
            await watcher?.refresh()
            if let context { updateAccessory(context) }
        case .learnSpelling(let word): await learnSpelling(word)
        case .selectionAction(let action): await runSelectionAction(action)
        case .selectionPick(let word): await replaceSelection(with: word, noting: "synonym", keepPunctuation: true)
        case .selectionAccept: await acceptSelection()
        case .selectionDismiss: closeSelection()
        case .pauseFor(let minutes): pause(minutes: minutes)
        }
    }

    /// No suggestions or selection toolbar anywhere for a few minutes ("Turn off for 5 min" on the
    /// overlay's mark), then back on their own: the next reading after it runs out completes again.
    ///
    /// It's a pause everywhere that ends by itself (review fix): the menu bar, the Autocomplete
    /// section and the accessory show it as paused, and Resume there ends it at once.
    func pause(minutes: Int) {
        let seconds = Double(max(minutes, 0)) * 60
        pending?.cancel()
        let token = UUID()
        // The end is set before watchers hear of the pause, so the menu bar can show the time left (B16).
        setPausedEverywhere(true, snooze: Snooze(token: token, until: clock() + seconds))
        note("pause", ["minutes": Double(minutes)])
        // Ends on time even when nothing is typed; a reading after the time ends it too.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            await self?.endSnooze(token)
        }
    }

    /// A timed pause ("Turn off for 5 min"): which one, and when it ends on `clock()`.
    private struct Snooze {
        var token: UUID
        var until: Double
    }

    private var snooze: Snooze?

    /// The timed pause ends, if it's still the one running.
    private func endSnooze(_ token: UUID) {
        guard snooze?.token == token else { return }
        setPausedEverywhere(false)
    }

    /// A timed pause past its time is over (checked as readings come, so a slept Mac resumes).
    private func expireSnooze() {
        if let snooze, clock() >= snooze.until { endSnooze(snooze.token) }
    }

    // MARK: - Personalization (M3.4)

    /// A key that types in the current field: it's worth recording once you pause.
    private func noteTyping() {
        guard visit != nil, parts.history != nil, settings.personalization.record else { return }
        visit?.typed = true
        recordTimer?.cancel()
        recordTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.recordPause))
            guard !Task.isCancelled else { return }
            await self?.recordVisit(ending: false)
        }
    }

    /// Records the current field if the rules allow it (`RecordingRules`), replacing this visit's
    /// earlier recording. `ending`: focus left, so the next visit starts a new entry.
    private func recordVisit(ending: Bool) {
        guard let current = visit, let history = parts.history else { return }
        // In the order they were asked for (review fix): a pause's recording can't land after the
        // one made when focus left.
        let previous = recordChain
        let settings = settings
        let shouldRecord = current.typed
            && RecordingRules.shouldRecord(current.latest, settings: settings, acceptedInField: current.accepted)
        let text = RecordingRules.text(of: current.latest)
        let bundleID = current.latest.bundleID ?? ""
        let appName = current.latest.appName
        recordChain = Task {
            await previous?.value
            if shouldRecord {
                await history.record(text, bundleID: bundleID, appName: appName, field: current.field, accepted: current.accepted)
            }
            if ending { await history.endVisit(current.field) }
        }
    }

    /// Focus left the field (or the app): record it one last time and close the visit.
    private func finishVisit() {
        recordTimer?.cancel()
        recordTimer = nil
        recordVisit(ending: true)
        visit = nil
    }

    /// Rebuilds the word counts when what they're built from changes: at start, and when the vault
    /// toggle or the vault itself changes.
    func applyPersonalization(_ config: MindoraConfig) async {
        guard let history = parts.history else { return }
        let personal = config.autocomplete.personalization
        let vault = personal.learnFromVault ? config.vault.path : nil
        let source = (vault: vault, learn: personal.learnFromVault)
        if let countsSource, countsSource.vault == source.vault, countsSource.learn == source.learn { return }
        countsSource = source
        var texts: [String] = []
        if let vault, !vault.isEmpty {
            texts = await parts.vaultTexts(URL(filePath: vault, directoryHint: .isDirectory), [config.vault.mainFolder])
        }
        await history.rebuildCounts(vault: texts)
    }

    /// Applies the history's retention settings.
    /// Not before the real settings are in (review fix): the defaults could delete history you chose to keep.
    func pruneHistory() async {
        guard appliedOnce else { return }
        await parts.history?.prune(settings.personalization)
    }

    // MARK: - Statistics

    private func count(_ bundleID: String?, _ change: (inout AutocompleteStatsDelta) -> Void) {
        let day = AutocompleteStatsDelta.day(of: Date())
        let key = "\(day)|\(bundleID ?? "")"
        var delta = statBuffer[key] ?? AutocompleteStatsDelta(day: day, bundleID: bundleID ?? "")
        change(&delta)
        statBuffer[key] = delta
    }

    /// Writes buffered counts (every 5 s, and on stop).
    public func flushStats() async {
        guard !statBuffer.isEmpty, let stats = parts.stats else { return }
        let deltas = Array(statBuffer.values)
        statBuffer = [:]
        do {
            try await stats.recordAutocomplete(deltas)
        } catch {
            log.error("Autocomplete statistics couldn't be saved", metadata: ["error": "\(error)"])
        }
    }
}
