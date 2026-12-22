import Foundation
import Logging

/// A dictation in progress, as the HUD shows it.
public struct DictationLive: Sendable, Equatable {
    public var kind: DictationKind
    /// The text so far.
    public var text: String
    /// The microphone level, 0…1.
    public var level: Double
    public var since: Date
    /// "Hinglish", "English"…, for the notch's pill.
    public var language: String
    /// "Right ⌥ to stop · Esc to cancel".
    public var hint: String

    public init(kind: DictationKind, text: String, level: Double, since: Date, language: String, hint: String) {
        self.kind = kind
        self.text = text
        self.level = level
        self.since = since
        self.language = language
        self.hint = hint
    }
}

/// What dictation is doing, for the HUD and the settings (M2.1–M2.3).
public enum DictationPhase: Sendable, Equatable {
    case idle
    /// Confirmed and listening.
    case listening(DictationLive)
    /// The key was let go: the last words are decoded, then tidied or carried out.
    case finishing(DictationLive)
    /// Typed into the app.
    case typed(text: String, app: String?)
    /// A voice note saved (`place`: "Inbox").
    case saved(text: String, place: String)
    /// Put on the clipboard instead, and why.
    case copied(text: String, reason: String)
    /// Dropped: "Cancelled", "Didn't catch anything"…
    case cancelled(String)

    /// Showing something (the HUD is up).
    public var isVisible: Bool { self != .idle }
}

/// Dictation's state for Settings and the local API.
public struct DictationStatus: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var hotkey: String
    public var mode: DictationMode
    public var language: String
    public var commandHotkey: String?
    public var voiceNoteHotkey: String?
    /// Watching the hotkeys now.
    public var active: Bool
    /// Why it isn't, when it should be: no Accessibility, the model failed…
    public var problem: String?
}

/// The dictation session (M2.1–M2.3). A hotkey's gestures start the microphone and the recognizer;
/// letting go turns the last words into text, tidies it (`DictationProcessing`), and types it
/// where you are, trying each insertion method in turn and remembering what worked; the clipboard
/// catches anything that couldn't go in. The command key carries out what you say on the
/// selection; the voice-note key saves it to the vault.
public actor DictationController {
    public enum Sound: Sendable { case start, stop, cancel }

    struct Session {
        let id: Int
        let kind: DictationKind
        let microphone: any AudioSource
        let recording: URL?
        var confirmed = false
        var text = ""
        var final: String?
        var level = 0.0
        var speech = 0.0
        var since = Date()
        var released: Double?
        /// The field the text will go into, read as soon as the key is let go, while the recognizer
        /// is still finishing (speed: the read used to wait for the final text).
        var target: Task<InsertionTarget, Never>?
    }

    /// One watched hotkey and its gesture.
    struct Watch {
        let hotkey: Hotkey
        let monitor: any HotkeyMonitoring
        var gesture: HotkeyGesture
        let task: Task<Void, Never>
    }

    private let makeMonitor: @Sendable () -> any HotkeyMonitoring
    private let inserter: any TextInserting
    private let recognizer: any DictationRecognizing
    private let makeMicrophone: @Sendable () -> any AudioSource
    private let store: Store?
    private let memory: InsertionMemory
    private let config: ConfigStore
    private let processor: (any DictationProcessing)?
    private let learner: (any DictationLearning)?
    private let voiceNotes: (any VoiceNoteSaving)?
    /// The voice assistant, which answers `.assistant` dictations aloud (M5.1).
    private let assistant: VoiceAssistant?
    /// Where voice notes' recordings are made before they're saved.
    private let recordings: URL?
    private let clock: @Sendable () -> Double
    private let play: @Sendable (Sound) -> Void
    private let settle: Duration
    /// A latched dictation stops on its own after this long, in case it was forgotten.
    private let longest: Duration
    /// How long tidying may take before the text goes in as heard.
    private let cleanupBudget: Duration
    /// How long a command may take.
    private let commandBudget: Duration

    public private(set) var phase = DictationPhase.idle
    private var settings = MindoraConfig.Dictation()
    private var customWords: [String] = []
    private var watches: [DictationKind: Watch] = [:]
    /// The assistant's modifier key went down while it was busy: a stop, unless another key joins it.
    private var bargeArmed = false
    private var session: Session?
    /// The recognizer warm-up for the current settings (Q4).
    private var preparing: Task<Void, Never>?
    private var nextID = 0
    private var started = false
    /// Paused while Settings records a new hotkey, so pressing it doesn't start a dictation.
    private var suspended = false
    private var active = false
    private var problem: String?
    private var watchers: [UUID: AsyncStream<DictationPhase>.Continuation] = [:]
    /// Watches what you do with each dictation right after it's typed (MQ1, MQ5).
    private var editObserver: (any DictationEditObserving)?
    /// A word list of its own for each dictation (MQ2, `quality.contextualWords`).
    private var contextualWords = true
    private let log = Logger(label: "dictation")

    public init(
        monitors: @escaping @Sendable () -> any HotkeyMonitoring, inserter: any TextInserting, recognizer: any DictationRecognizing,
        microphone: @escaping @Sendable () -> any AudioSource, store: Store?, memory: InsertionMemory, config: ConfigStore,
        processor: (any DictationProcessing)? = nil, learner: (any DictationLearning)? = nil, voiceNotes: (any VoiceNoteSaving)? = nil,
        assistant: VoiceAssistant? = nil, recordings: URL? = nil,
        clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
        play: @escaping @Sendable (Sound) -> Void = { _ in }, settle: Duration = .seconds(1.6), longest: Duration = .seconds(600),
        cleanupBudget: Duration = .seconds(3), commandBudget: Duration = .seconds(30)
    ) {
        makeMonitor = monitors
        self.inserter = inserter
        self.recognizer = recognizer
        makeMicrophone = microphone
        self.store = store
        self.memory = memory
        self.config = config
        self.processor = processor
        self.learner = learner
        self.voiceNotes = voiceNotes
        self.assistant = assistant
        self.recordings = recordings
        self.clock = clock
        self.play = play
        self.settle = settle
        self.longest = longest
        self.cleanupBudget = cleanupBudget
        self.commandBudget = commandBudget
    }

    // MARK: Running

    /// Starts watching the hotkeys, and follows settings changes from then on.
    public func start() async {
        guard !started else { return }
        started = true
        let config = config
        apply(await config.config, force: true)
        Task { [weak self] in
            for await settings in await config.changes() {
                await self?.apply(settings, force: false)
            }
        }
        // While the hotkeys can't be watched (Accessibility not granted yet), try again now and then.
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                await self?.retryIfNeeded()
            }
        }
        if let store { _ = try? await store.purgeDictations() }
    }

    /// The readback for the post-edit rate and the kept text (MQ1, MQ5).
    public func observeEdits(with observer: any DictationEditObserving) {
        editObserver = observer
    }

    public var status: DictationStatus {
        DictationStatus(
            enabled: settings.enabled, hotkey: settings.hotkey.label, mode: settings.mode, language: settings.languageLabel,
            commandHotkey: settings.commandHotkey?.label, voiceNoteHotkey: settings.voiceNoteHotkey?.label, active: active, problem: problem)
    }

    /// The phase now, then every change.
    public func phases() -> AsyncStream<DictationPhase> {
        let (stream, continuation) = AsyncStream.makeStream(of: DictationPhase.self, bufferingPolicy: .bufferingNewest(16))
        let id = UUID()
        continuation.yield(phase)
        watchers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeWatcher(id) }
        }
        return stream
    }

    private func removeWatcher(_ id: UUID) { watchers[id] = nil }

    private func set(_ phase: DictationPhase) {
        guard phase != self.phase else { return }
        self.phase = phase
        for watcher in watchers.values { watcher.yield(phase) }
    }

    func apply(_ config: MindoraConfig, force: Bool) {
        let changed = force || config.dictation != settings
        let wordsChanged = config.meetings.customWords != customWords
        let hotkeysChanged = force || config.dictation.enabled != settings.enabled || config.dictation.hotkey != settings.hotkey
            || config.dictation.mode != settings.mode || config.dictation.commandHotkey != settings.commandHotkey
            || config.dictation.voiceNoteHotkey != settings.voiceNoteHotkey
            || config.dictation.assistantHotkey != settings.assistantHotkey
        settings = config.dictation
        customWords = config.meetings.customWords
        contextualWords = config.quality.contextualWords
        if hotkeysChanged { restartWatching() }
        if changed || wordsChanged, settings.enabled {
            let (recognizer, language, words) = (recognizer, settings.recognizerLanguage, recognitionWords)
            // One warm-up at a time (Q4): a newer setting replaces the one still waiting.
            preparing?.cancel()
            preparing = Task { try? await recognizer.prepare(language: language, customWords: words) }
        }
    }

    /// The custom words the recognizer spells right. Your dictionary isn't added: it's applied
    /// to the text afterwards on its "heard" words, and the recognizer's custom-word rules would
    /// re-spell every match of a "write" (and read a ":" in it as aliases).
    private var recognitionWords: [String] { Self.recognitionWords(customWords) }

    /// The words the recognizer is told to expect: your custom words and "Mindora". The wake
    /// listener uses the same list, so the two share one warm recognizer instead of rebuilding it
    /// for each other (M5.2 review fix).
    public static func recognitionWords(_ custom: [String]) -> [String] {
        custom.contains { $0.lowercased() == "mindora" } ? custom : custom + ["Mindora"]
    }

    /// This dictation's own word list (MQ2), asked for as the recognizer starts: names in the
    /// window's title and in what was just copied, your dictionary's spellings, then your custom
    /// words, at most 20. In memory only; empty with contextual words off.
    private func dictationWords() -> @Sendable () async -> [String] {
        guard contextualWords else { return { [] } }
        let (inserter, dictionary, custom) = (inserter, settings.dictionary, recognitionWords)
        return {
            let target = await inserter.target()
            let clipboard = await inserter.recentClipboard(within: 5)
            return ContextualVocabulary.dictation(windowTitle: target.windowTitle, clipboard: clipboard, dictionary: dictionary, customWords: custom).map(\.text)
        }
    }

    /// Plays a sound, when sounds are on.
    private func sound(_ sound: Sound) {
        if settings.sounds { play(sound) }
    }

    private func retryIfNeeded() {
        if settings.enabled, !active, !suspended { restartWatching() }
    }

    /// Stops watching the hotkeys while `on` (Settings is recording a new key), then resumes.
    public func suspend(_ on: Bool) {
        guard suspended != on else { return }
        suspended = on
        restartWatching()
    }

    private func restartWatching() {
        for watch in watches.values {
            watch.task.cancel()
            watch.monitor.stop()
        }
        watches = [:]
        active = false
        if session != nil {
            // One still finishing (the key is up, its text on the way) lands as usual (Q2): a new
            // hotkey or Settings recording one mustn't throw the words away, or delete a voice note.
            if case .finishing = phase {} else { endSession(cancelled: nil) }
        }
        guard settings.enabled, !suspended else {
            problem = nil
            return
        }
        var wanted: [(DictationKind, Hotkey)] = [(.dictate, settings.hotkey)]
        if let command = settings.commandHotkey, command != settings.hotkey { wanted.append((.command, command)) }
        if let note = settings.voiceNoteHotkey, note != settings.hotkey, note != settings.commandHotkey { wanted.append((.voiceNote, note)) }
        if assistant != nil, let ask = settings.assistantHotkey, ![settings.hotkey, settings.commandHotkey, settings.voiceNoteHotkey].contains(ask) {
            wanted.append((.assistant, ask))
        }
        do {
            for (kind, hotkey) in wanted {
                let monitor = makeMonitor()
                let events = try monitor.start(hotkey)
                let task = Task { [weak self] in
                    for await event in events {
                        await self?.handle(event, from: kind)
                    }
                }
                watches[kind] = Watch(
                    hotkey: hotkey, monitor: monitor, gesture: HotkeyGesture(mode: settings.mode, isModifier: hotkey.kind == .modifier),
                    task: task)
            }
            active = true
            problem = nil
        } catch {
            for watch in watches.values {
                watch.task.cancel()
                watch.monitor.stop()
            }
            watches = [:]
            problem = "Mindora can't watch \(settings.hotkey.label) yet: allow Accessibility in System Settings → Privacy & Security."
            log.notice("Dictation hotkeys unavailable", metadata: ["error": "\(error)"])
        }
    }

    // MARK: Gestures

    func handle(_ event: HotkeyEvent, from kind: DictationKind) async {
        guard watches[kind] != nil else { return }
        // The assistant's key while it thinks or speaks only stops it (M5.1), and only on a real
        // press (review fix): a key chord or mouse button at once; a modifier once it's released
        // with nothing pressed alongside (Right ⌘+C is a copy, not a stop). Its other events, such
        // as the release of the tap that asked, are ignored. Press again to ask something new.
        if kind == .assistant, session == nil, let assistant, await assistant.isBusy {
            // Read after the wait: a tick or a settings change may have changed it (review fix).
            guard var watch = watches[kind] else { return }
            watch.gesture.reset()
            watches[kind] = watch  // Written before the stop's wait, never after it.
            var stops = false
            switch event {
            case .pressed:
                if watch.hotkey.kind == .modifier { bargeArmed = true } else { stops = true }
            case .released:
                stops = bargeArmed
                bargeArmed = false
            case .otherInput, .escape:
                bargeArmed = false
            }
            if stops { await assistant.interrupt() }
            return
        }
        if kind == .assistant { bargeArmed = false }
        guard var watch = watches[kind] else { return }
        // While the words are being tidied or carried out, Esc drops them; every other key is
        // ignored (⌥← to move the caret mustn't throw the dictation away).
        if let session, session.released != nil {
            if case .escape = event {
                sound(.cancel)
                endSession(cancelled: "Cancelled")
            }
            return
        }
        // While another key's dictation runs, this key is ignored (Esc still cancels it).
        if let session, session.kind != kind {
            if case .escape = event { await perform(.abort, kind: session.kind) }
            return
        }
        let actions = watch.gesture.handle(event)
        watches[kind] = watch
        for action in actions { await perform(action, kind: kind) }
    }

    private func perform(_ action: HotkeyGesture.Action, kind: DictationKind) async {
        switch action {
        case .begin: begin(kind)
        case .confirm: confirm()
        case .finish: finish()
        case .cancel: endSession(cancelled: nil)
        case .abort:
            sound(.cancel)
            endSession(cancelled: "Cancelled")
        }
    }

    private func resetGestures() {
        for kind in watches.keys { watches[kind]?.gesture.reset() }
    }

    private func setEscapeCapture(_ on: Bool, for kind: DictationKind?) {
        for (watchKind, watch) in watches {
            watch.monitor.setEscapeCapture(on && watchKind == kind)
        }
    }

    private func begin(_ kind: DictationKind) {
        guard session == nil else { return }
        let microphone = makeMicrophone()
        var recording: URL?
        if kind == .voiceNote, let recordings {
            try? FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
            recording = recordings.appending(path: "voice-\(UUID().uuidString).caf")
        }
        let chunks: AsyncStream<AudioChunk>
        do {
            chunks = try microphone.start(recording: recording)
        } catch {
            resetGestures()
            set(.cancelled("The microphone isn't available"))
            settleLater()
            return
        }
        nextID += 1
        let id = nextID
        session = Session(id: id, kind: kind, microphone: microphone, recording: recording)
        // The model loads while you speak (about 1.5 s from cold), not after you let go.
        keepWarm?.cancel()
        if let processor { Task { await processor.warmUp() } }
        let (audio, relay) = AsyncStream.makeStream(of: AudioChunk.self)
        Task { [weak self] in
            for await chunk in chunks {
                relay.yield(chunk)
                await self?.heard(chunk, session: id)
            }
            relay.finish()
        }
        let texts = recognizer.recognize(audio, language: settings.recognizerLanguage, customWords: recognitionWords, words: dictationWords())
        Task { [weak self] in
            for await text in texts {
                await self?.recognized(text, session: id)
            }
        }
        // A hold past the tap limit is push-to-talk: check once the limit has passed.
        let limit = watches[kind]?.gesture.tapLimit ?? 0.3
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(limit + 0.02))
            await self?.tick(kind)
        }
    }

    func tick(_ kind: DictationKind) async {
        guard var watch = watches[kind] else { return }
        let actions = watch.gesture.tick(now: clock())
        watches[kind] = watch
        for action in actions { await perform(action, kind: kind) }
    }

    private func live(_ current: Session) -> DictationLive {
        let key = watches[current.kind]?.hotkey.label ?? settings.hotkey.label
        let held = watches[current.kind].map { $0.gesture.isHolding } ?? false
        let hint = current.released != nil
            ? (current.kind == .command ? "Working on it…" : "One moment…")
            : (held ? "Let go of \(key) to finish · Esc to cancel" : "\(key) to stop · Esc to cancel")
        let language = switch current.kind {
        case .dictate: settings.languageLabel
        case .command: "Command"
        case .voiceNote: "Voice note"
        case .assistant: "Ask Mindora"
        }
        return DictationLive(kind: current.kind, text: current.text, level: current.level, since: current.since, language: language, hint: hint)
    }

    private func confirm() {
        guard var current = session, !current.confirmed else { return }
        current.confirmed = true
        current.since = Date()
        session = current
        setEscapeCapture(true, for: current.kind)
        sound(.start)
        set(.listening(live(current)))
        let id = current.id
        let longest = longest
        Task { [weak self] in
            try? await Task.sleep(for: longest)
            await self?.timeUp(session: id)
        }
    }

    private func timeUp(session id: Int) async {
        guard let current = session, current.id == id, current.released == nil else { return }
        resetGestures()
        finish()
    }

    private func finish() {
        guard var current = session, current.released == nil else { return }
        current.released = clock()
        if current.kind != .voiceNote, current.kind != .assistant {
            let inserter = inserter
            current.target = Task { await inserter.target() }
        }
        session = current
        sound(.stop)
        current.microphone.stop()  // Ends the audio; the recognizer then gives its final text.
        set(.finishing(live(current)))
        // If the final text never comes (the model stalled), the text so far is used.
        let id = current.id
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            await self?.finalTimedOut(session: id)
        }
    }

    // MARK: Audio and text

    private func heard(_ chunk: AudioChunk, session id: Int) {
        guard var current = session, current.id == id else { return }
        current.speech += chunk.duration
        current.level = Self.level(chunk.samples)
        session = current
        if current.confirmed, current.released == nil { set(.listening(live(current))) }
    }

    /// RMS as 0…1 on a -60…0 dBFS scale, for the meter.
    static func level(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0 }
        let rms = (samples.reduce(0) { $0 + Double($1) * Double($1) } / Double(samples.count)).squareRoot()
        let db = 20 * log10(max(rms, 1e-6))
        return min(1, max(0, (db + 60) / 60))
    }

    private func recognized(_ text: DictationText, session id: Int) async {
        guard var current = session, current.id == id else { return }
        if text.isFinal {
            current.final = text.text
            session = current
            if current.released != nil { await complete() }
            return
        }
        current.text = text.text
        session = current
        if current.confirmed, current.released == nil {
            set(.listening(live(current)))
        } else if current.released != nil {
            set(.finishing(live(current)))
        }
    }

    /// The field read when the key was let go, or now.
    private func readTarget(session id: Int) async -> InsertionTarget {
        if let current = session, current.id == id, let read = current.target { return await read.value }
        return await inserter.target()
    }

    /// Keeps the cleanup model loaded for half an hour after a dictation: a one-token request every
    /// 4 minutes, inside the servers' unload timeouts (Ollama's is 5), so the next dictation never
    /// waits seconds for a reload that the warm-up at its start can't finish in time.
    private var keepWarm: Task<Void, Never>?
    private func keepModelWarm() {
        keepWarm?.cancel()
        guard let processor else { return }
        keepWarm = Task {
            for _ in 0..<7 {
                try? await Task.sleep(for: .seconds(240))
                guard !Task.isCancelled else { return }
                await processor.warmUp()
            }
        }
    }

    private func finalTimedOut(session id: Int) async {
        guard var current = session, current.id == id, current.final == nil else { return }
        log.notice("Dictation's final text didn't come; using the text so far")
        current.final = current.text
        session = current
        await complete()
    }

    // MARK: Finishing

    private func complete() async {
        guard let current = session, let released = current.released else { return }
        // Still showing "finishing" while it's tidied; a new dictation can't start until it's in.
        let final = (current.final ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = final.isEmpty ? current.text.trimmingCharacters(in: .whitespacesAndNewlines) : final
        guard current.confirmed, !raw.isEmpty else {
            session = nil
            resetGestures()
            setEscapeCapture(false, for: nil)
            if let recording = current.recording { try? FileManager.default.removeItem(at: recording) }
            set(.cancelled("Didn't catch anything"))
            settleLater()
            return
        }
        switch current.kind {
        case .dictate:
            await deliver(raw, kind: .dictate, speech: current.speech, released: released, session: current.id)
        case .command:
            await carryOut(raw, speech: current.speech, released: released, session: current.id)
        case .voiceNote:
            await saveNote(raw, recording: current.recording, speech: current.speech, session: current.id)
        case .assistant:
            // The assistant answers aloud; dictation's part ends here.
            endFinishing(current.id)
            await assistant?.respond(to: raw, language: settings.recognizerLanguage == "en" ? "en" : nil)
            set(.idle)
        }
        keepModelWarm()
    }

    /// Whether the session is still the one being finished (Esc may have dropped it meanwhile).
    private func stillCurrent(_ id: Int) -> Bool { session?.id == id }

    private func endFinishing(_ id: Int) {
        guard stillCurrent(id) else { return }
        session = nil
        resetGestures()
        setEscapeCapture(false, for: nil)
    }

    /// What tidying sees. The page's address is cut to its host (an address can carry tokens),
    /// and "copied just now" counts back from when you started speaking, not from now.
    private func context(_ kind: DictationKind, target: InsertionTarget, speech: Double = 0) async -> DictationContext {
        var target = target
        target.url = target.url.flatMap { URL(string: $0) }.flatMap { url in url.host.map { "\(url.scheme ?? "https")://\($0)" } }
        return DictationContext(
            kind: kind, target: target, language: settings.recognizerLanguage, script: settings.script,
            clipboard: await inserter.recentClipboard(within: 3 + speech))
    }

    /// How long tidying may take: longer when it romanizes (Hindi or Gujarati heard, Roman letters
    /// wanted), so the processor's own longer wait for the model isn't cut short here. English heard
    /// in Mixed waits no longer than before.
    private func budget(for context: DictationContext, raw: String) -> Duration {
        context.script == .roman && context.language != "en" && Romanizer.needsRomanizing(raw)
            ? max(cleanupBudget, LocalDictationProcessor.romanizeBudget + .seconds(1)) : cleanupBudget
    }

    /// What's typed when tidying gave up: the words as heard, in Latin letters when Roman is wanted.
    static func fallback(_ raw: String, context: DictationContext) -> String {
        context.script == .roman && context.language != "en" && Romanizer.needsRomanizing(raw) ? Romanizer.transliterated(raw) : raw
    }

    /// Runs `work`, or gives up after `budget` with nil.
    /// The processor's timer, for work that can fail (Q5: two copies of it had drifted apart).
    private static func within<T: Sendable>(_ budget: Duration, _ work: @escaping @Sendable () async throws -> T) async -> T? {
        await LocalDictationProcessor.within(budget) { try? await work() } ?? nil
    }

    private func deliver(_ raw: String, kind: DictationKind, speech: Double, released: Double, session id: Int) async {
        let target = await readTarget(session: id)
        var text = raw
        // Always through the processor: with cleanup off it still applies your dictionary, removes
        // fillers and obeys "new line", without a model.
        if let processor {
            let context = await context(kind, target: target, speech: speech)
            text = await Self.within(budget(for: context, raw: raw)) { await processor.process(raw, context: context) } ?? Self.fallback(raw, context: context)
        }
        guard stillCurrent(id) else { return }
        endFinishing(id)
        await type(text, raw: raw, into: target, speech: speech, released: released, counting: kind == .dictate)
    }

    private func carryOut(_ instruction: String, speech: Double, released: Double, session id: Int) async {
        let target = await readTarget(session: id)
        guard let processor else {
            // No model to carry it out: type the words, as a dictation would be.
            endFinishing(id)
            await type(instruction, raw: instruction, into: target, speech: speech, released: released)
            return
        }
        // A selection that can't be read (too long, or the app won't share it) would be replaced
        // by text written without it: refuse rather than lose it.
        if target.hasSelection, target.selectedText == nil {
            endFinishing(id)
            set(.cancelled("Can't read that selection: select less and try again"))
            settleLater()
            return
        }
        let context = await context(.command, target: target, speech: speech)
        let selection = target.hasSelection ? target.selectedText : nil
        let result = await Self.within(commandBudget) { try await processor.command(instruction, selection: selection, context: context) }
        guard stillCurrent(id) else { return }
        endFinishing(id)
        guard let result, !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            set(.cancelled("Couldn't do that: is a local model running?"))
            settleLater()
            return
        }
        await type(result, raw: instruction, into: target, speech: speech, released: released, spacing: selection == nil)
    }

    private func saveNote(_ raw: String, recording: URL?, speech: Double, session id: Int) async {
        var text = raw
        if let processor {
            let context = await context(.voiceNote, target: InsertionTarget())
            text = await Self.within(budget(for: context, raw: raw)) { await processor.process(raw, context: context) } ?? Self.fallback(raw, context: context)
        }
        guard stillCurrent(id) else { return }
        endFinishing(id)
        guard let voiceNotes else {
            if let recording { try? FileManager.default.removeItem(at: recording) }
            await inserter.copyToClipboard(text)
            set(.copied(text: text, reason: "Voice notes need a vault: copied instead."))
            settleLater()
            return
        }
        do {
            let saved = try await voiceNotes.save(text: text, recording: recording, at: Date())
            if let store {
                // With its speaking time and language, so it counts like any dictation (B4 review).
                let record = StoredDictation(
                    appName: "Voice note", text: text, note: saved.note.path, speech: speech,
                    language: LanguageGuess.label(for: text, configured: settings.languageLabel, spoken: settings.spokenLanguages))
                _ = try? await store.saveDictation(record)
            }
            set(.saved(text: text, place: saved.place))
        } catch {
            // Not saved: the recording isn't kept either (the text is on the clipboard).
            if let recording { try? FileManager.default.removeItem(at: recording) }
            await inserter.copyToClipboard(text)
            set(.copied(text: text, reason: "The voice note couldn't be saved (\(error)): copied instead."))
        }
        settleLater()
    }

    /// Types `text` where you are: each method in turn, then the clipboard. Returns the phase it
    /// ended in. Also used by the local API (`dictation.insert`) to test insertion without speaking.
    @discardableResult
    /// - Parameter counting: spoken dictation counts toward Today › Statistics; command mode's
    ///   rewrites and the local API's test inserts (the default) don't (B4 review).
    public func type(
        _ text: String, raw: String? = nil, into given: InsertionTarget? = nil, speech: Double = 0, released: Double? = nil,
        spacing: Bool = true, counting: Bool = false, record recording: Bool = true
    ) async -> DictationPhase {
        var target = given ?? InsertionTarget()
        if given == nil { target = await inserter.target() }
        var record = StoredDictation(
            bundleID: target.bundleID, appName: target.appName, text: text, speech: speech,
            language: LanguageGuess.label(for: text, configured: settings.languageLabel, spoken: settings.spokenLanguages))
        let outcome: DictationPhase
        var typedText: String?
        if target.isSecure {
            // Never typed, kept or shown: on the clipboard, marked so clipboard managers skip it.
            await inserter.copyToClipboard(text, concealed: true)
            record.text = "••••••"
            record.note = "password field"
            outcome = .copied(text: "", reason: "A password field: copied instead, not shown or kept. Press ⌘V to paste it.")
        } else if target.isEditable == false {
            // Nothing to type into (the desktop, a list): paste would go nowhere and look done.
            await inserter.copyToClipboard(text)
            record.note = "nothing to type into"
            outcome = .copied(text: text, reason: "Nothing here takes text: copied. Press ⌘V where you want it.")
        } else {
            let spaced = target.hasSelection || !spacing ? text : DictationSpacing.apply(text, after: target.textBeforeCaret)
            let readable = target.textBeforeCaret != nil || target.selectedText != nil
            let order = InsertionPlanner.order(
                for: target.bundleID, remembered: await memory.method(for: target.bundleID), readable: readable)
            var typed: InsertionMethod?
            for method in order {
                let result = await inserter.insert(spaced, using: method, into: target)
                if case .inserted(let used, let verified) = result {
                    typed = used
                    // An unverified Accessibility write may have been ignored (Chromium), so it isn't learned.
                    if verified || used != .accessibility { await memory.remember(used, for: target.bundleID) }
                    break
                }
                if case .failed(let reason) = result {
                    log.info("Dictation: \(method.rawValue) didn't work", metadata: ["app": "\(target.bundleID ?? "?")", "reason": "\(reason)"])
                }
            }
            if let typed {
                record.method = typed
                typedText = spaced
                outcome = .typed(text: text, app: target.appName)
                // On the clipboard too, in case it went somewhere you didn't mean (2026-12-21). The
                // paste method has already put your old clipboard back by now, so this stays.
                if settings.copyAfterTyping, counting { await inserter.copyToClipboard(text) }
            } else {
                await inserter.copyToClipboard(text)
                record.note = "couldn't type here"
                outcome = .copied(text: text, reason: "Couldn't type it here: copied. Press ⌘V to paste it.")
            }
        }
        if let released { record.latency = Int(((clock() - released) * 1_000).rounded()) }
        // `recording` false: History's Insert again, already kept, and not new speech to learn from (B6 review).
        var savedID: Int64?
        if recording, let store { savedID = (try? await store.saveDictation(record, counting: counting))?.id }
        set(outcome)
        settleLater()
        // The post-edit rate and the kept text (MQ1, MQ5): spoken dictation that was kept as a new
        // record only (Insert again keeps no copy).
        if recording, counting, let typedText, let editObserver {
            let inserter = inserter
            let sample = DictationEditSample(
                dictationID: savedID, heard: raw ?? text, typed: typedText, bundleID: target.bundleID, url: target.url, language: record.language)
            // Read back only from the app it went into, never a secure field: whatever has focus
            // 8 or 30 s later may be a password manager or a terminal (MQ review fix).
            let expected = target.bundleID
            Task {
                await editObserver.observe(sample, fieldText: {
                    let now = await inserter.target()
                    guard now.bundleID == expected, !now.isSecure else { return nil }
                    return await inserter.fieldText()
                })
            }
        }
        // Learn from what you fix next (M2.3), in the background.
        if recording, let typedText, let learner, settings.learnCorrections {
            let inserter = inserter
            let raw = raw ?? text
            Task { await learner.observe(inserted: typedText, raw: raw, target: target, fieldText: { await inserter.fieldText() }) }
        }
        return outcome
    }

    // MARK: Ending

    /// Stops the microphone and drops the session: silently (`cancelled` nil, it was a shortcut)
    /// or saying why.
    private func endSession(cancelled reason: String?) {
        if let current = session {
            current.microphone.stop()
            if let recording = current.recording { try? FileManager.default.removeItem(at: recording) }
            session = nil
        }
        resetGestures()
        setEscapeCapture(false, for: nil)
        if let reason {
            set(.cancelled(reason))
            settleLater()
        } else {
            set(.idle)
        }
    }

    /// Back to idle a moment after a result, unless something new started.
    private func settleLater() {
        let shown = phase
        let settle = settle
        Task { [weak self] in
            try? await Task.sleep(for: settle)
            await self?.settleIfStill(shown)
        }
    }

    private func settleIfStill(_ shown: DictationPhase) {
        if phase == shown, session == nil { set(.idle) }
    }
}
