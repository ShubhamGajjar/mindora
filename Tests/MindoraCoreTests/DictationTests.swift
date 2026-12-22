import Foundation
import Synchronization
import Testing
@testable import MindoraCore

// MARK: - Fakes

/// A hotkey monitor the test presses keys on.
final class FakeHotkeyMonitor: HotkeyMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<HotkeyEvent>.Continuation?
    private(set) var hotkey: Hotkey?
    private(set) var escapeCapture = false
    let fails: Bool

    init(fails: Bool = false) { self.fails = fails }

    func start(_ hotkey: Hotkey) throws -> AsyncStream<HotkeyEvent> {
        if fails { throw MCPToolError("no accessibility") }
        let (stream, continuation) = AsyncStream.makeStream(of: HotkeyEvent.self)
        lock.withLock {
            self.hotkey = hotkey
            self.continuation = continuation
        }
        return stream
    }

    func setEscapeCapture(_ on: Bool) { lock.withLock { escapeCapture = on } }

    func stop() { lock.withLock { continuation?.finish() } }

    func send(_ event: HotkeyEvent) { _ = lock.withLock { continuation?.yield(event) } }
}

/// A microphone the test feeds chunks into; stop ends its stream.
final class FakeDictationMicrophone: AudioSource, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<AudioChunk>.Continuation?
    private(set) var stopped = false
    private(set) var recording: URL?

    func start(recording: URL?) throws -> AsyncStream<AudioChunk> {
        let (stream, continuation) = AsyncStream.makeStream(of: AudioChunk.self)
        lock.withLock {
            self.continuation = continuation
            self.recording = recording
        }
        return stream
    }

    func stop() {
        lock.withLock {
            stopped = true
            continuation?.finish()
        }
    }

    func send(seconds: Double = 0.5, loudness: Float = 0.1) {
        let chunk = AudioChunk(samples: Array(repeating: loudness, count: Int(16_000 * seconds)), hostTime: 0)
        _ = lock.withLock { continuation?.yield(chunk) }
    }
}

/// Yields "w1", "w1 w2"… per chunk, then a final text.
struct FakeRecognizer: DictationRecognizing {
    var final: String = "Hello world."

    func prepare(language: String, customWords: [String]) async throws {}

    func recognize(_ audio: AsyncStream<AudioChunk>, language: String, customWords: [String]) -> AsyncStream<DictationText> {
        let final = final
        return AsyncStream { continuation in
            Task {
                var words: [String] = []
                for await _ in audio {
                    words.append("w\(words.count + 1)")
                    continuation.yield(DictationText(text: words.joined(separator: " "), isFinal: false))
                }
                continuation.yield(DictationText(text: final, isFinal: true))
                continuation.finish()
            }
        }
    }
}

/// An app's text field: scripted per method, recording what was typed.
final class FakeInserter: TextInserting, @unchecked Sendable {
    private let lock = NSLock()
    var focused: InsertionTarget
    var works: Set<InsertionMethod>
    private(set) var attempts: [(InsertionMethod, String)] = []
    private(set) var clipboard: String?

    init(target: InsertionTarget, works: Set<InsertionMethod> = Set(InsertionMethod.allCases)) {
        focused = target
        self.works = works
    }

    func target() async -> InsertionTarget { lock.withLock { focused } }

    func insert(_ text: String, using method: InsertionMethod, into target: InsertionTarget) async -> InsertionOutcome {
        lock.withLock {
            attempts.append((method, text))
            return works.contains(method) ? .inserted(method, verified: true) : .failed("not here")
        }
    }

    private(set) var concealed = false

    func copyToClipboard(_ text: String) async { lock.withLock { clipboard = text } }

    func copyToClipboard(_ text: String, concealed: Bool) async {
        lock.withLock {
            clipboard = text
            self.concealed = concealed
        }
    }

    var typed: [String] { lock.withLock { attempts.filter { works.contains($0.0) }.map(\.1) } }
    var methodsTried: [InsertionMethod] { lock.withLock { attempts.map(\.0) } }
}

struct UppercaseProcessor: DictationProcessing {
    var delay: Duration = .zero

    func process(_ raw: String, context: DictationContext) async -> String {
        try? await Task.sleep(for: delay)
        return raw.uppercased()
    }

    func command(_ instruction: String, selection: String?, context: DictationContext) async throws -> String {
        "[\(instruction)] \(selection ?? "draft")"
    }
}

final class FakeVoiceNotes: VoiceNoteSaving, @unchecked Sendable {
    private(set) var saved: [(String, URL?)] = []
    var fails = false
    func save(text: String, recording: URL?, at date: Date) async throws -> (note: URL, place: String) {
        if fails { throw MCPToolError("no vault") }
        saved.append((text, recording))
        return (URL(fileURLWithPath: "/tmp/note.md"), "Inbox")
    }
}

/// A list shared between the rig and the controller's factories.
final class Registry<Item>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Item] = []
    func add(_ item: Item) { lock.withLock { items.append(item) } }
    var all: [Item] { lock.withLock { items } }
}

/// The controller with fakes, and helpers to drive it.
struct DictationRig {
    let controller: DictationController
    let monitors: Registry<FakeHotkeyMonitor>
    let microphones: Registry<FakeDictationMicrophone>
    let inserter: FakeInserter
    let store: Store
    let memory: InsertionMemory
    let folder: URL
    let config: ConfigStore
    let sounds: Registry<DictationController.Sound>

    init(
        settings: MindoraConfig.Dictation = MindoraConfig.Dictation(mode: .toggle), target: InsertionTarget, works: Set<InsertionMethod> = Set(InsertionMethod.allCases),
        recognizer: FakeRecognizer = FakeRecognizer(), processor: (any DictationProcessing)? = nil, voiceNotes: (any VoiceNoteSaving)? = nil,
        monitorFails: Bool = false, cleanupBudget: Duration = .seconds(3), assistant: VoiceAssistant? = nil
    ) async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "mindora-dictation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        config = try ConfigStore(url: folder.appending(path: "config.json"))
        try await config.update { [settings] in $0.dictation = settings }
        store = try Store.inMemory()
        memory = InsertionMemory(file: folder.appending(path: "insertion.json"))
        inserter = FakeInserter(target: target, works: works)
        let monitors = Registry<FakeHotkeyMonitor>()
        let microphones = Registry<FakeDictationMicrophone>()
        let sounds = Registry<DictationController.Sound>()
        self.sounds = sounds
        self.monitors = monitors
        self.microphones = microphones
        controller = DictationController(
            monitors: {
                let monitor = FakeHotkeyMonitor(fails: monitorFails)
                monitors.add(monitor)
                return monitor
            },
            inserter: inserter, recognizer: recognizer,
            microphone: {
                let microphone = FakeDictationMicrophone()
                microphones.add(microphone)
                return microphone
            },
            store: store, memory: memory, config: config, processor: processor, voiceNotes: voiceNotes, assistant: assistant, recordings: folder.appending(path: "rec"),
            play: { sounds.add($0) }, settle: .seconds(60), cleanupBudget: cleanupBudget)
        await controller.start()
    }

    func monitor(for hotkey: Hotkey) -> FakeHotkeyMonitor? { monitors.all.last { $0.hotkey == hotkey } }
    var microphone: FakeDictationMicrophone? { microphones.all.last }

    func cleanUp() { try? FileManager.default.removeItem(at: folder) }

    /// Waits until the controller's phase matches.
    @discardableResult
    func waitFor(_ timeout: Duration = .seconds(3), _ matches: @escaping @Sendable (DictationPhase) -> Bool) async -> DictationPhase? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let phase = await controller.phase
            if matches(phase) { return phase }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    /// Toggle mode: tap to start, speak `chunks` chunks, tap to stop.
    func dictate(on hotkey: Hotkey = .rightOption, chunks: Int = 2) async {
        let monitor = monitor(for: hotkey)
        monitor?.send(.pressed(at: 0))
        monitor?.send(.released(at: 0.1))
        _ = await waitFor { if case .listening = $0 { true } else { false } }
        for _ in 0..<chunks { microphone?.send() }
        _ = await waitFor { if case .listening(let live) = $0 { live.text == (1...max(1, chunks)).map { "w\($0)" }.joined(separator: " ") } else { false } }
        monitor?.send(.pressed(at: 1))
        monitor?.send(.released(at: 1.1))
    }
}

func isListening(_ phase: DictationPhase) -> Bool { if case .listening = phase { true } else { false } }

// MARK: - Gesture

@Suite struct HotkeyGestureTests {
    @Test func autoTapTogglesAndHoldIsPushToTalk() {
        var gesture = HotkeyGesture(mode: .auto, isModifier: true)
        #expect(gesture.handle(.pressed(at: 0)) == [.begin])
        #expect(gesture.handle(.released(at: 0.1)) == [.confirm])  // A tap: latched.
        #expect(gesture.handle(.pressed(at: 2)) == [.finish])
        #expect(gesture.handle(.released(at: 2.05)) == [])
        #expect(!gesture.isActive)

        #expect(gesture.handle(.pressed(at: 5)) == [.begin])
        #expect(gesture.tick(now: 5.2) == [])  // Not yet a hold.
        #expect(gesture.tick(now: 5.31) == [.confirm])
        #expect(gesture.isHolding)
        #expect(gesture.handle(.released(at: 8)) == [.finish])
    }

    @Test func holdModeDropsQuickTaps() {
        var gesture = HotkeyGesture(mode: .hold, isModifier: true)
        #expect(gesture.handle(.pressed(at: 0)) == [.begin])
        #expect(gesture.handle(.released(at: 0.1)) == [.cancel])
        #expect(gesture.handle(.pressed(at: 1)) == [.begin])
        #expect(gesture.tick(now: 1.4) == [.confirm])
        #expect(gesture.handle(.released(at: 3)) == [.finish])
    }

    @Test func anotherKeyDuringAModifierIsAShortcut() {
        var gesture = HotkeyGesture(mode: .auto, isModifier: true)
        _ = gesture.handle(.pressed(at: 0))
        #expect(gesture.handle(.otherInput(at: 0.05)) == [.cancel])
        #expect(!gesture.isActive)
        // Even a slow ⌥ + key after the hold began.
        _ = gesture.handle(.pressed(at: 1))
        _ = gesture.tick(now: 1.5)
        #expect(gesture.handle(.otherInput(at: 1.6)) == [.cancel])
        // Typing during a latched dictation is fine.
        _ = gesture.handle(.pressed(at: 3))
        _ = gesture.handle(.released(at: 3.1))
        #expect(gesture.handle(.otherInput(at: 3.5)) == [])
        #expect(gesture.isActive)
    }

    @Test func escapeAbortsAndChordsConfirmAtOnce() {
        var gesture = HotkeyGesture(mode: .hold, isModifier: false)
        #expect(gesture.handle(.pressed(at: 0)) == [.begin, .confirm])  // A chord can't be a shortcut.
        #expect(gesture.handle(.pressed(at: 0.2)) == [])  // A repeat.
        #expect(gesture.handle(.escape(at: 0.5)) == [.abort])
        #expect(gesture.handle(.escape(at: 0.6)) == [])  // Nothing to cancel.

        var toggle = HotkeyGesture(mode: .toggle, isModifier: false)
        #expect(toggle.handle(.pressed(at: 0)) == [.begin, .confirm])
        #expect(toggle.handle(.released(at: 0.1)) == [])
        #expect(toggle.handle(.pressed(at: 2)) == [.finish])
    }

    @Test func autoHeldPastTheLimitWithoutATickStillFinishes() {
        var gesture = HotkeyGesture(mode: .auto, isModifier: true)
        _ = gesture.handle(.pressed(at: 0))
        #expect(gesture.handle(.released(at: 1)) == [.confirm, .finish])
    }

    @Test func hotkeyLabels() {
        #expect(Hotkey.rightOption.label == "Right ⌥")
        #expect(Hotkey(kind: .key, code: 49, modifiers: [.control, .option]).label == "⌃⌥Space")
        #expect(Hotkey(kind: .mouse, code: 3).label == "Mouse button 4")
        #expect(Hotkey(kind: .modifier, code: 63).label == "Fn")
    }
}

// MARK: - Planning and spacing

@Suite struct InsertionPlanningTests {
    @Test func rememberedFirstThenTheUsualOrder() {
        #expect(InsertionPlanner.order(for: "com.apple.TextEdit", remembered: nil) == [.accessibility, .paste, .keystrokes])
        #expect(InsertionPlanner.order(for: "com.google.Chrome", remembered: nil) == [.paste, .accessibility, .keystrokes])
        #expect(InsertionPlanner.order(for: "com.mitchellh.ghostty", remembered: nil).first == .paste)
        #expect(InsertionPlanner.order(for: "company.thebrowser.dia", remembered: nil).first == .paste)
        #expect(InsertionPlanner.order(for: "com.apple.TextEdit", remembered: .keystrokes) == [.keystrokes, .accessibility, .paste])
        #expect(InsertionPlanner.order(for: nil, remembered: nil) == [.accessibility, .paste, .keystrokes])
        // A field that doesn't share its text can't confirm an Accessibility write: paste first.
        #expect(InsertionPlanner.order(for: "com.example.app", remembered: nil, readable: false) == [.paste, .accessibility, .keystrokes])
    }

    @Test func memoryKeepsWhatWorked() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "mindora-insertion-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let memory = InsertionMemory(file: file)
        await memory.remember(.paste, for: "com.tinyspeck.slackmacgap")
        #expect(await InsertionMemory(file: file).method(for: "com.tinyspeck.slackmacgap") == .paste)
        await memory.forget("com.tinyspeck.slackmacgap")
        #expect(await memory.method(for: "com.tinyspeck.slackmacgap") == nil)
    }

    @Test func spacingBetweenDictations() {
        #expect(DictationSpacing.apply("world", after: "Hello") == " world")
        #expect(DictationSpacing.apply("world", after: "Hello.") == " world")
        #expect(DictationSpacing.apply("world", after: "Hello ") == "world")
        #expect(DictationSpacing.apply("world", after: "line\n") == "world")
        #expect(DictationSpacing.apply(", and more", after: "this") == ", and more")
        #expect(DictationSpacing.apply("quoted", after: "say \"") == "quoted")
        #expect(DictationSpacing.apply("start", after: nil) == "start")
        #expect(DictationSpacing.apply("start", after: "") == "start")
    }

    @Test func dictionaryReplacesWholeWordsIgnoringCase() {
        let entries = [DictionaryEntry(heard: "mind ora", write: "Mindora"), DictionaryEntry(heard: "priya", write: "Priya"), DictionaryEntry(heard: "", write: "x")]
        #expect(DictationDictionary.apply("ask priya about mind ora today", entries: entries) == "ask Priya about Mindora today")
        #expect(DictationDictionary.apply("priyanka stays", entries: entries) == "priyanka stays")
        #expect(DictationDictionary.apply("Cost is $5", entries: [DictionaryEntry(heard: "cost", write: "Cost ($)")]) == "Cost ($) is $5")
    }

    @Test func languagePills() {
        var settings = MindoraConfig.Dictation()
        settings.language = "en"  // A new install starts on Mixed (2026-12-20).
        #expect(settings.languageLabel == "English")
        settings.language = "hi"
        #expect(settings.languageLabel == "Hinglish")
        settings.script = .native
        #expect(settings.languageLabel == "Hindi")
        settings.language = "gu"
        #expect(settings.languageLabel == "Gujarati")
    }

    @Test func settingsRoundTripIncludingCommandOff() throws {
        var settings = MindoraConfig.Dictation()
        settings.commandHotkey = nil
        settings.voiceNoteHotkey = Hotkey(kind: .key, code: 45, modifiers: [.control, .option])
        settings.dictionary = [DictionaryEntry(heard: "a", write: "A", learned: true)]
        let data = try JSONEncoder().encode(settings)
        let back = try JSONDecoder().decode(MindoraConfig.Dictation.self, from: data)
        #expect(back == settings)
        #expect(back.commandHotkey == nil)
        // A config without the key keeps the default (Right ⌘).
        #expect(try JSONDecoder().decode(MindoraConfig.Dictation.self, from: Data("{}".utf8)).commandHotkey == Hotkey(kind: .modifier, code: 54))
    }
}

// MARK: - The controller

@Suite struct DictationControllerTests {
    @Test func tapSpeakTapTypesTheWords() async throws {
        let rig = try await DictationRig(target: InsertionTarget(bundleID: "com.apple.TextEdit", appName: "TextEdit", textBeforeCaret: "Hi"))
        defer { rig.cleanUp() }
        await rig.dictate()
        let done = await rig.waitFor { if case .typed = $0 { true } else { false } }
        #expect(done == .typed(text: "Hello world.", app: "TextEdit"))
        #expect(rig.inserter.typed == [" Hello world."])  // Spaced after "Hi".
        #expect(rig.microphone?.stopped == true)
        #expect(await rig.memory.method(for: "com.apple.TextEdit") == .accessibility)
        let history = try await rig.store.recentDictations()
        #expect(history.first?.text == "Hello world." && history.first?.method == .accessibility && history.first?.latency != nil)
        #expect(rig.monitor(for: .rightOption)?.escapeCapture == false)
    }

    @Test func aShortcutIsDroppedSilently() async throws {
        let rig = try await DictationRig(settings: MindoraConfig.Dictation(mode: .auto), target: InsertionTarget(bundleID: "com.apple.TextEdit"))
        defer { rig.cleanUp() }
        let monitor = rig.monitor(for: .rightOption)
        monitor?.send(.pressed(at: 0))
        monitor?.send(.otherInput(at: 0.05))
        try await Task.sleep(for: .milliseconds(150))
        #expect(await rig.controller.phase == .idle)
        #expect(rig.microphone?.stopped == true)
        #expect(rig.inserter.methodsTried.isEmpty)
    }

    @Test func escapeCancels() async throws {
        let rig = try await DictationRig(target: InsertionTarget(bundleID: "com.apple.TextEdit"))
        defer { rig.cleanUp() }
        let monitor = rig.monitor(for: .rightOption)
        monitor?.send(.pressed(at: 0))
        monitor?.send(.released(at: 0.1))
        await rig.waitFor { isListening($0) }
        #expect(monitor?.escapeCapture == true)
        monitor?.send(.escape(at: 0.5))
        #expect(await rig.waitFor { $0 == .cancelled("Cancelled") } != nil)
        #expect(rig.inserter.methodsTried.isEmpty)
        #expect(monitor?.escapeCapture == false)
    }

    @Test func fallsBackThroughTheMethodsAndLearns() async throws {
        let rig = try await DictationRig(target: InsertionTarget(bundleID: "com.google.Chrome", appName: "Chrome"), works: [.keystrokes])
        defer { rig.cleanUp() }
        await rig.dictate()
        await rig.waitFor { if case .typed = $0 { true } else { false } }
        #expect(rig.inserter.methodsTried == [.paste, .accessibility, .keystrokes])
        #expect(await rig.memory.method(for: "com.google.Chrome") == .keystrokes)
    }

    @Test func whenNothingWorksItGoesOnTheClipboard() async throws {
        let rig = try await DictationRig(target: InsertionTarget(bundleID: "com.example.app"), works: [])
        defer { rig.cleanUp() }
        await rig.dictate()
        let done = await rig.waitFor { if case .copied = $0 { true } else { false } }
        #expect(done != nil)
        #expect(rig.inserter.clipboard == "Hello world.")
        #expect(try await rig.store.recentDictations().first?.method == nil)
    }

    @Test func passwordFieldsAreNeverTypedKeptOrShown() async throws {
        let rig = try await DictationRig(target: InsertionTarget(bundleID: "com.apple.Safari", isSecure: true))
        defer { rig.cleanUp() }
        await rig.dictate()
        let phase = await rig.waitFor { if case .copied = $0 { true } else { false } }
        #expect(rig.inserter.methodsTried.isEmpty)
        #expect(rig.inserter.clipboard == "Hello world." && rig.inserter.concealed)
        if case .copied(let text, _)? = phase { #expect(text.isEmpty) }  // Not shown in the notch.
        #expect(try await rig.store.recentDictations().first?.text == "••••••")  // Not kept.
    }

    @Test func nothingEditableGoesToTheClipboard() async throws {
        let rig = try await DictationRig(target: InsertionTarget(bundleID: "com.apple.finder", isEditable: false))
        defer { rig.cleanUp() }
        await rig.dictate()
        await rig.waitFor { if case .copied = $0 { true } else { false } }
        #expect(rig.inserter.methodsTried.isEmpty)
        #expect(await rig.memory.method(for: "com.apple.finder") == nil)
    }

    @Test func keysWhileTidyingDontThrowTheDictationAway() async throws {
        let rig = try await DictationRig(
            settings: MindoraConfig.Dictation(mode: .auto), target: InsertionTarget(bundleID: "com.apple.TextEdit"),
            processor: UppercaseProcessor(delay: .milliseconds(400)))
        defer { rig.cleanUp() }
        let monitor = rig.monitor(for: .rightOption)
        monitor?.send(.pressed(at: 0))
        monitor?.send(.released(at: 0.1))  // A tap: latched.
        await rig.waitFor { isListening($0) }
        rig.microphone?.send()
        monitor?.send(.pressed(at: 1))
        monitor?.send(.released(at: 1.05))
        await rig.waitFor { if case .finishing = $0 { true } else { false } }
        monitor?.send(.pressed(at: 1.2))  // ⌥← to move the caret while it's being tidied.
        monitor?.send(.otherInput(at: 1.25))
        monitor?.send(.released(at: 1.3))
        #expect(await rig.waitFor { if case .typed = $0 { true } else { false } } != nil)
        #expect(rig.inserter.typed == ["HELLO WORLD."])
    }

    @Test func soundsFollowTheSetting() async throws {
        let rig = try await DictationRig(target: InsertionTarget(bundleID: "com.apple.TextEdit"))
        defer { rig.cleanUp() }
        await rig.dictate()
        await rig.waitFor { if case .typed = $0 { true } else { false } }
        #expect(rig.sounds.all == [.start, .stop])
        var quiet = MindoraConfig.Dictation(mode: .toggle)
        quiet.sounds = false
        let silent = try await DictationRig(settings: quiet, target: InsertionTarget(bundleID: "com.apple.TextEdit"))
        defer { silent.cleanUp() }
        await silent.dictate()
        await silent.waitFor { if case .typed = $0 { true } else { false } }
        #expect(silent.sounds.all.isEmpty)
    }

    @Test func cleanupIsUsedAndASlowOneIsSkipped() async throws {
        let rig = try await DictationRig(target: InsertionTarget(bundleID: "com.apple.TextEdit"), processor: UppercaseProcessor())
        defer { rig.cleanUp() }
        await rig.dictate()
        await rig.waitFor { if case .typed = $0 { true } else { false } }
        #expect(rig.inserter.typed == ["HELLO WORLD."])

        let slow = try await DictationRig(
            target: InsertionTarget(bundleID: "com.apple.TextEdit"), processor: UppercaseProcessor(delay: .seconds(5)),
            cleanupBudget: .milliseconds(200))
        defer { slow.cleanUp() }
        await slow.dictate()
        await slow.waitFor { if case .typed = $0 { true } else { false } }
        #expect(slow.inserter.typed == ["Hello world."])  // As heard: tidying took too long.
    }

    @Test func nothingHeardIsSaidSo() async throws {
        let rig = try await DictationRig(target: InsertionTarget(bundleID: "com.apple.TextEdit"), recognizer: FakeRecognizer(final: ""))
        defer { rig.cleanUp() }
        let monitor = rig.monitor(for: .rightOption)
        monitor?.send(.pressed(at: 0))
        monitor?.send(.released(at: 0.1))
        await rig.waitFor { isListening($0) }
        monitor?.send(.pressed(at: 1))
        #expect(await rig.waitFor { $0 == .cancelled("Didn't catch anything") } != nil)
    }

    @Test func commandModeRewritesTheSelection() async throws {
        let command = Hotkey(kind: .modifier, code: 54)
        let rig = try await DictationRig(
            target: InsertionTarget(bundleID: "com.apple.TextEdit", textBeforeCaret: "x", hasSelection: true, selectedText: "hi there"),
            recognizer: FakeRecognizer(final: "make it polite"), processor: UppercaseProcessor())
        defer { rig.cleanUp() }
        await rig.dictate(on: command)
        await rig.waitFor { if case .typed = $0 { true } else { false } }
        #expect(rig.inserter.typed == ["[make it polite] hi there"])  // Replaces the selection, no spacing.
    }

    @Test func anUnreadableSelectionIsntReplaced() async throws {
        let command = Hotkey(kind: .modifier, code: 54)
        let rig = try await DictationRig(
            target: InsertionTarget(bundleID: "com.apple.TextEdit", hasSelection: true, selectedText: nil),
            recognizer: FakeRecognizer(final: "make it polite"), processor: UppercaseProcessor())
        defer { rig.cleanUp() }
        await rig.dictate(on: command)
        #expect(await rig.waitFor { if case .cancelled(let reason) = $0 { reason.contains("selection") } else { false } } != nil)
        #expect(rig.inserter.methodsTried.isEmpty)
    }

    @Test func voiceNotesAreSaved() async throws {
        let notes = FakeVoiceNotes()
        var settings = MindoraConfig.Dictation(mode: .toggle)
        let noteKey = Hotkey(kind: .key, code: 45, modifiers: [.control, .option])
        settings.voiceNoteHotkey = noteKey
        let rig = try await DictationRig(settings: settings, target: InsertionTarget(bundleID: "com.apple.TextEdit"), voiceNotes: notes)
        defer { rig.cleanUp() }
        let monitor = rig.monitor(for: noteKey)
        monitor?.send(.pressed(at: 0))  // A chord in Toggle mode starts at once.
        await rig.waitFor { isListening($0) }
        rig.microphone?.send()
        monitor?.send(.pressed(at: 1))
        let done = await rig.waitFor { if case .saved = $0 { true } else { false } }
        #expect(done == .saved(text: "Hello world.", place: "Inbox"))
        #expect(notes.saved.first?.1?.lastPathComponent.hasPrefix("voice-") == true)  // The recording went along.
        #expect(rig.inserter.methodsTried.isEmpty)
    }

    @Test func anUnsavedVoiceNoteLeavesNoRecording() async throws {
        let notes = FakeVoiceNotes()
        notes.fails = true
        var settings = MindoraConfig.Dictation(mode: .toggle)
        let noteKey = Hotkey(kind: .key, code: 45, modifiers: [.control, .option])
        settings.voiceNoteHotkey = noteKey
        let rig = try await DictationRig(settings: settings, target: InsertionTarget(), voiceNotes: notes)
        defer { rig.cleanUp() }
        let monitor = rig.monitor(for: noteKey)
        monitor?.send(.pressed(at: 0))
        await rig.waitFor { isListening($0) }
        let recording = try #require(rig.microphone?.recording)
        try Data("audio".utf8).write(to: recording)  // As the microphone would have.
        rig.microphone?.send()
        monitor?.send(.pressed(at: 1))
        await rig.waitFor { if case .copied = $0 { true } else { false } }
        #expect(!FileManager.default.fileExists(atPath: recording.path))
    }

    @Test func withoutAccessibilityItSaysWhy() async throws {
        let rig = try await DictationRig(target: InsertionTarget(), monitorFails: true)
        defer { rig.cleanUp() }
        let status = await rig.controller.status
        #expect(!status.active)
        #expect(status.problem?.contains("Accessibility") == true)
    }

    @Test func meterLevels() {
        #expect(DictationController.level([]) == 0)
        #expect(DictationController.level(Array(repeating: 0, count: 100)) == 0)
        #expect(DictationController.level(Array(repeating: 1, count: 100)) == 1)
        #expect(abs(DictationController.level(Array(repeating: 0.03, count: 100)) - 0.5) < 0.02)
    }
}
