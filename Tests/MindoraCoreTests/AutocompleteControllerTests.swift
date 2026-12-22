import Foundation
import GRDB
import Synchronization
import Testing
@testable import MindoraCore

// MARK: - Fakes

/// A pretend focused field. Applies the request's policy the way the reader does: a denied app's
/// text is never handed out.
final class FakeFieldReader: TextContextReading {
    let field = Mutex(TextContext())
    let policies = Mutex<[AutocompletePolicy]>([])
    let reads = Mutex(0)
    /// How long a reading takes (R2's tests: a key pressed while the field is read).
    let delay = Mutex(Duration.zero)

    func set(_ change: (inout TextContext) -> Void) { field.withLock { change(&$0) } }

    /// Readings that asked for the conversation above the field (R5b).
    let conversationReads = Mutex(0)

    func read(_ request: ContextReadRequest) async -> TextContext {
        let wait = delay.withLock { $0 }
        if wait > .zero { try? await Task.sleep(for: wait) }
        reads.withLock { $0 += 1 }
        policies.withLock { $0.append(request.policy) }
        var context = field.withLock { $0 }
        if request.includeConversation { conversationReads.withLock { $0 += 1 } } else { context.conversation = nil }
        context.denied = context.isSecure ? .secureField : request.policy.denial(bundleID: context.bundleID, secure: false)
        if context.denied != nil {
            context.before = ""
            context.after = ""
        }
        return context
    }
}

final class ACPulses: KeystrokeMonitoring {
    let continuation = Mutex<AsyncStream<KeystrokePulse>.Continuation?>(nil)

    func start() throws -> AsyncStream<KeystrokePulse> {
        let (stream, continuation) = AsyncStream.makeStream(of: KeystrokePulse.self)
        self.continuation.withLock { $0 = continuation }
        return stream
    }

    func stop() { continuation.withLock { $0?.finish() } }

    func press(_ kind: KeystrokePulse.Kind, characters: String? = nil) {
        continuation.withLock { $0 }?.yield(KeystrokePulse(kind, time: ProcessInfo.processInfo.systemUptime, characters: characters))
    }
}

final class FakeAcceptTap: SuggestionKeyCapturing {
    let armed = Mutex<AcceptKeyMap?>(nil)
    let arms = Mutex(0)
    let continuation = Mutex<AsyncStream<SuggestionKey>.Continuation?>(nil)
    let failing: Mutex<Bool>

    init(fails: Bool = false) { self.failing = Mutex(fails) }

    /// Accessibility granted later: the next start works.
    func grant() { failing.withLock { $0 = false } }

    func start() throws -> AsyncStream<SuggestionKey> {
        struct NoAccess: Error {}
        if failing.withLock({ $0 }) { throw NoAccess() }
        let (stream, continuation) = AsyncStream.makeStream(of: SuggestionKey.self)
        self.continuation.withLock { $0 = continuation }
        return stream
    }

    func arm(_ map: AcceptKeyMap?) {
        armed.withLock { $0 = map }
        if map != nil { arms.withLock { $0 += 1 } }
    }

    func stop() { continuation.withLock { $0?.finish() } }

    func send(_ key: SuggestionKey) { continuation.withLock { $0 }?.yield(key) }
    var isArmed: Bool { armed.withLock { $0 != nil } }

    /// Keys pressed again for the app (R2).
    let replays = Mutex<[Hotkey]>([])
    func replay(_ key: Hotkey) { replays.withLock { $0.append(key) } }
}

final class ACPresenter: SuggestionPresenting {
    let shown = Mutex<[SuggestionDisplay]>([])
    let visible = Mutex(false)
    /// Times the overlay was hidden.
    let hides = Mutex(0)
    let accessories = Mutex<[AccessoryDisplay?]>([])
    let continuation = Mutex<AsyncStream<PresenterEvent>.Continuation?>(nil)

    func show(_ display: SuggestionDisplay) async {
        shown.withLock { $0.append(display) }
        visible.withLock { $0 = true }
    }

    func hide() async {
        visible.withLock { $0 = false }
        hides.withLock { $0 += 1 }
    }
    func showAccessory(_ accessory: AccessoryDisplay?) async { accessories.withLock { $0.append(accessory) } }
    /// The selection toolbar's drawings (M3.12), nil for each hide.
    let selections = Mutex<[SelectionToolbarDisplay?]>([])
    func showSelection(_ display: SelectionToolbarDisplay?) async { selections.withLock { $0.append(display) } }
    /// The toolbar on screen now, if any.
    var toolbar: SelectionToolbarDisplay? { selections.withLock { $0.last ?? nil } }

    func events() -> AsyncStream<PresenterEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: PresenterEvent.self)
        self.continuation.withLock { $0 = continuation }
        return stream
    }

    var last: SuggestionDisplay? { shown.withLock { $0.last } }
    var isVisible: Bool { visible.withLock { $0 } }
    func send(_ event: PresenterEvent) { continuation.withLock { $0 }?.yield(event) }
}

final class ACShortcuts: GlobalShortcutRegistering {
    let registered = Mutex<[AutocompleteShortcut: Hotkey]>([:])
    let continuation = Mutex<AsyncStream<AutocompleteShortcut>.Continuation?>(nil)

    func register(_ keys: [AutocompleteShortcut: Hotkey]) async -> AsyncStream<AutocompleteShortcut> {
        registered.withLock { $0 = keys }
        let (stream, continuation) = AsyncStream.makeStream(of: AutocompleteShortcut.self)
        self.continuation.withLock { $0 = continuation }
        return stream
    }

    func suspend(_ suspended: Bool) async {}
    func press(_ shortcut: AutocompleteShortcut) { continuation.withLock { $0 }?.yield(shortcut) }
}

/// Continues every text with `suggest(text)`; records requests (lengths only matter to tests).
actor FakeSuggestionEngine: SuggestionEngine {
    struct Call: Equatable {
        var session: String
        var before: String
        var maxTokens: Int
        var preamble: String? = nil
        var bias: [CompletionBias] = []
    }

    var calls: [Call] = []
    var loads: [String] = []
    var failLoad = false
    var delay: Duration = .zero
    let suggest: @Sendable (String) -> String
    let alternatives: @Sendable (String) -> [String]

    init(
        suggest: @escaping @Sendable (String) -> String = { _ in " the meeting notes" },
        alternatives: @escaping @Sendable (String) -> [String] = { _ in [] }
    ) {
        self.suggest = suggest
        self.alternatives = alternatives
    }

    func setDelay(_ delay: Duration) { self.delay = delay }
    func setFailLoad(_ fail: Bool) { failLoad = fail }

    func load(_ model: CompletionModelLoad) async throws -> CompletionModelInfo {
        struct LoadFailed: Error {}
        loads.append(model.path)
        if failLoad { throw LoadFailed() }
        return CompletionModelInfo(
            path: model.path, description: "fake", sizeBytes: 1, parameters: 1, trainedContextTokens: 1024, contextTokens: 1024,
            gpuOffload: false, recurrent: false, loadMilliseconds: 0, alreadyLoaded: false)
    }

    func complete(
        session: String, textBeforeCaret: String, textAfterCaret: String?, maxTokens: Int, stop: CompletionStopRules, preamble: String?,
        bias: [CompletionBias]
    ) async throws -> CompletionReply {
        calls.append(Call(session: session, before: textBeforeCaret, maxTokens: maxTokens, preamble: preamble, bias: bias))
        if delay > .zero { try? await Task.sleep(for: delay) }
        return CompletionReply(
            requestID: 1, sessionID: session, text: suggest(textBeforeCaret), stopReason: .maxTokens, timings: CompletionTimings(),
            alternatives: alternatives(textBeforeCaret))
    }

    func cancelAll() async {}

    /// Real requests, not warm-ups.
    var suggestions: [Call] { calls.filter { $0.maxTokens > 1 } }
    var warmups: [Call] { calls.filter { $0.maxTokens == 1 } }
}

final class ACInserter: TextInserting {
    let inserted = Mutex<[(String, InsertionMethod)]>([])
    let refuses: Set<InsertionMethod>

    init(refuses: Set<InsertionMethod> = []) { self.refuses = refuses }

    func target() async -> InsertionTarget { InsertionTarget() }

    func insert(_ text: String, using method: InsertionMethod, into target: InsertionTarget) async -> InsertionOutcome {
        if refuses.contains(method) { return .failed("refused") }
        inserted.withLock { $0.append((text, method)) }
        return .inserted(method, verified: true)
    }

    func copyToClipboard(_ text: String) async {}
    var texts: [String] { inserted.withLock { $0.map(\.0) } }
    var methods: [InsertionMethod] { inserted.withLock { $0.map(\.1) } }
}

struct ACSpelling: SpellChecking {
    var misspelled: Set<String> = []
    func looksMisspelled(_ word: String, partial: Bool) async -> Bool { misspelled.contains(word.lowercased()) }
}

final class ACStats: AutocompleteStatsRecording {
    let deltas = Mutex<[AutocompleteStatsDelta]>([])
    func recordAutocomplete(_ deltas: [AutocompleteStatsDelta]) async throws { self.deltas.withLock { $0 += deltas } }
}

/// Polls until `condition` holds, up to `seconds`.
func acEventually(_ seconds: Double = 2, _ condition: @Sendable () async -> Bool) async -> Bool {
    let end = ProcessInfo.processInfo.systemUptime + seconds
    while ProcessInfo.processInfo.systemUptime < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// A controller on fakes, in TextEdit with a trusted caret.
struct ACHarness {
    let reader = FakeFieldReader()
    let pulses = ACPulses()
    let tap: FakeAcceptTap
    let presenter = ACPresenter()
    let shortcuts = ACShortcuts()
    let engine: FakeSuggestionEngine
    let inserter: ACInserter
    let stats = ACStats()
    let config: ConfigStore
    let controller: AutocompleteController

    init(
        settings: (inout MindoraConfig.Autocomplete) -> Void = { _ in }, engine: FakeSuggestionEngine = FakeSuggestionEngine(),
        inserter: ACInserter = ACInserter(), tap: FakeAcceptTap = FakeAcceptTap(), spelling: ACSpelling = ACSpelling(),
        installed: [InstalledCompletionModel] = [InstalledCompletionModel(name: "llama3.2:3b", path: "/m/llama.gguf", bytes: 2 << 30, source: "Ollama", plainTransformer: true)],
        installedModels: (@Sendable () async -> [InstalledCompletionModel])? = nil, history: TypingHistory? = nil,
        vaultTexts: (@Sendable (URL, [String]) async -> [String])? = nil, spellingSpy: (any SpellChecking)? = nil,
        replacer: (any WordReplacing)? = nil, clock: (@Sendable () -> Double)? = nil, screenText: (any ScreenTextReading)? = nil,
        onBattery: @escaping @Sendable () -> Bool = { false },
        rewrite: (@Sendable (String, String, String?) async throws -> String)? = nil
    ) throws {
        self.engine = engine
        self.inserter = inserter
        self.tap = tap
        let url = FileManager.default.temporaryDirectory.appending(path: "mindora-ac3-\(UUID().uuidString)/config.json")
        var initial = MindoraConfig()
        settings(&initial.autocomplete)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(initial).write(to: url)
        config = try ConfigStore(url: url)
        let pulses = pulses
        let parts = AutocompleteControllerParts(
            reader: reader, keystrokes: { pulses }, keys: tap, presenter: presenter, shortcuts: shortcuts, engine: engine,
            inserter: inserter, spelling: spellingSpy ?? spelling, stats: stats, installedModels: installedModels ?? { installed },
            fileExists: { _ in true }, history: history, vaultTexts: vaultTexts ?? { _, _ in [] }, replacer: replacer, screenText: screenText,
            onBattery: onBattery, rewrite: rewrite)
        let config = config
        if let clock {
            controller = AutocompleteController(parts: parts, config: config, clock: clock)
        } else {
            controller = AutocompleteController(parts: parts, config: config)
        }
        reader.set { field in
            field = TextContext(
                bundleID: "com.apple.TextEdit", appName: "TextEdit", adapterID: "generic", role: "AXTextArea", fieldID: "field-1",
                isEditable: true, before: "", caretLocation: 0, caret: ScreenRect(x: 100, y: 200, width: 1, height: 16),
                caretMethod: .native, trust: CaretTrust(score: 0.95, placement: .inline),
                fieldFrame: ScreenRect(x: 50, y: 150, width: 600, height: 400), font: FieldFont(name: "Helvetica", size: 12))
        }
    }

    func start() async {
        await controller.start()
        // The watcher's first reading, and the tap's.
        _ = await acEventually { reader.reads.withLock { $0 } > 0 }
    }

    /// Types: the field's text becomes `text`, with a key pulse.
    func type(_ text: String, kind: KeystrokePulse.Kind = .text) {
        reader.set {
            $0.before = text
            $0.caretLocation = text.utf16.count
            $0.caret = ScreenRect(x: 100 + Double(text.count) * 6, y: 200, width: 1, height: 16)
        }
        pulses.press(kind)
    }

    func waitForSuggestion() async -> Bool {
        await acEventually { presenter.isVisible }
    }
}

// MARK: - Pure rules

@Suite struct SuggestionTextTests {
    @Test func nextWordTakesLeadingSpaceAndWord() {
        #expect(SuggestionText.nextWord(of: " the meeting", punctuation: .withFull, addSpace: false) == " the")
        #expect(SuggestionText.nextWord(of: "ing notes", punctuation: .withFull, addSpace: false) == "ing")
    }

    @Test func nextWordPunctuationAndSpace() {
        #expect(SuggestionText.nextWord(of: " notes, please", punctuation: .withFull, addSpace: true) == " notes")
        #expect(SuggestionText.nextWord(of: " notes, please", punctuation: .always, addSpace: true) == " notes, ")
        #expect(SuggestionText.nextWord(of: " notes please", punctuation: .never, addSpace: true) == " notes ")
        #expect(SuggestionText.nextWord(of: "…", punctuation: .never, addSpace: false) == "…")
    }

    @Test func allKeepsPunctuationBehindOnlyWithNever() {
        #expect(SuggestionText.all(of: " by Thursday.", punctuation: .withFull) == " by Thursday.")
        #expect(SuggestionText.all(of: " by Thursday.", punctuation: .never) == " by Thursday")
        #expect(SuggestionText.all(of: ".", punctuation: .never) == ".")
    }

    @Test func insideTextLooksAtTheSameLineOnly() {
        #expect(SuggestionText.blocksInsideText(after: " more text"))
        #expect(!SuggestionText.blocksInsideText(after: "  \nnext line"))
        #expect(!SuggestionText.blocksInsideText(after: ""))
    }

    @Test func wordToCheckSkipsShortDigitsAndCaps() {
        #expect(SuggestionText.wordToCheck(before: "I wrot")! == ("wrot", true))
        #expect(SuggestionText.wordToCheck(before: "I wrote, ")! == ("wrote", false))
        #expect(SuggestionText.wordToCheck(before: "an ok") == nil)
        #expect(SuggestionText.wordToCheck(before: "see M3B2") == nil)
        #expect(SuggestionText.wordToCheck(before: "ping NASA") == nil)
        #expect(SuggestionText.wordToCheck(before: "line\n") == nil)
    }

    @Test func countsWords() {
        #expect(SuggestionText.wordCount(" the meeting, ok?") == 3)
        #expect(SuggestionText.wordCount(" — ") == 0)
    }
}

@Suite struct CompletionLengthTests {
    @Test func mapsToTokenLimits() {
        #expect(CompletionLength.allCases.map(\.maxTokens) == [4, 6, 10, 24])
        #expect(CompletionLength.long.stopRules.maxCharacters == 140)
    }

    @Test func capsWordsAndLeavesTheCurrentWordFree() {
        #expect(CompletionLength.word.trim("ing the notes", midWord: true) == "ing")
        #expect(CompletionLength.word.trim(" the notes", midWord: false) == " the")
        #expect(CompletionLength.short.trim("ing the notes today", midWord: true) == "ing the notes")
        #expect(CompletionLength.medium.trim(" one two three four five", midWord: false) == " one two three four")
        #expect(CompletionLength.long.trim(" one two three four five", midWord: false) == " one two three four five")
    }
}

@Suite struct AdaptiveDebounceTests {
    @Test func noHistoryWaitsALittle() {
        #expect(AdaptiveDebounce().delay == 0.04)
    }

    @Test func fastTypingWaitsSlowTypingAsksAtOnce() {
        var fast = AdaptiveDebounce()
        for index in 0..<10 { fast.keystroke(at: Double(index) * 0.08) }
        #expect(abs(fast.delay - 0.06) < 0.0001)
        var slow = AdaptiveDebounce()
        for index in 0..<10 { slow.keystroke(at: Double(index) * 0.4) }
        #expect(slow.delay == 0.02)
    }

    @Test func longPausesDontCount() {
        var debounce = AdaptiveDebounce()
        debounce.keystroke(at: 0)
        debounce.keystroke(at: 5)
        #expect(debounce.gaps.isEmpty)
    }
}

@Suite struct AutocompleteSettingsTests {
    func decode(_ json: String) throws -> MindoraConfig.Autocomplete {
        try JSONDecoder().decode(MindoraConfig.self, from: Data(json.utf8)).autocomplete
    }

    @Test func newDefaults() throws {
        let settings = try decode("{}")
        #expect(settings.enabled)
        #expect(!settings.insideText)
        #expect(settings.length == .medium)
        #expect(settings.typoGuard)
        #expect(settings.model == nil)
        #expect(!settings.accessoryButton)
        #expect(settings.shortcuts.acceptWord == .tab)
        #expect(settings.shortcuts.acceptAll == .keyAboveTab)
        #expect(settings.shortcuts.punctuation == .withFull)
        #expect(settings.shortcuts.escape == .pause)
        #expect(settings.shortcuts.force == AutocompleteShortcuts.defaultForce)
        #expect(settings.shortcuts.appToggle == AutocompleteShortcuts.defaultAppToggle)
        #expect(settings.shortcuts.globalToggle == nil)
    }

    @Test func badValuesFallBack() throws {
        let settings = try decode(
            #"{"autocomplete": {"length": "huge", "typoGuard": "yes", "model": "  ", "shortcuts": {"pauseSeconds": 9000, "punctuation": 3, "acceptWord": {"kind": "modifier", "code": 61, "modifiers": 0}}}}"#)
        #expect(settings.length == .medium)
        #expect(settings.typoGuard)
        #expect(settings.model == nil)
        #expect(settings.shortcuts.pauseSeconds == 120)
        #expect(settings.shortcuts.punctuation == .withFull)
        #expect(settings.shortcuts.acceptWord == .tab)
    }

    @Test func nullTurnsAShortcutOffMissingKeepsTheDefault() throws {
        let settings = try decode(#"{"autocomplete": {"shortcuts": {"force": null, "globalToggle": {"kind": "key", "code": 1, "modifiers": 1572864}}}}"#)
        #expect(settings.shortcuts.force == nil)
        #expect(settings.shortcuts.appToggle == AutocompleteShortcuts.defaultAppToggle)
        #expect(settings.shortcuts.globalToggle == Hotkey(kind: .key, code: 1, modifiers: [.command, .option]))
    }

    @Test func aBrokenShortcutsObjectCostsOnlyItself() throws {
        let settings = try decode(#"{"autocomplete": {"insideText": true, "shortcuts": "nope"}}"#)
        #expect(settings.insideText)
        #expect(settings.shortcuts == AutocompleteShortcuts())
    }

    @Test func roundTripsAndKeepsAnOffShortcutOff() throws {
        var config = MindoraConfig()
        config.autocomplete.shortcuts.force = nil
        config.autocomplete.length = .long
        config.autocomplete.model = "/m/x.gguf"
        let data = try JSONEncoder().encode(config)
        #expect(String(decoding: data, as: UTF8.self).contains(#""force":null"#))
        let back = try JSONDecoder().decode(MindoraConfig.self, from: data)
        #expect(back.autocomplete == config.autocomplete)
    }

    @Test func onlyListedDeniesUnlistedApps() {
        let policy = AutocompletePolicy(rules: ["com.apple.Notes": .init(enabled: true)], onlyListed: true)
        #expect(policy.denial(bundleID: "com.apple.Notes", secure: false) == nil)
        #expect(policy.denial(bundleID: "com.apple.TextEdit", secure: false) == .userDisabled)
        #expect(policy.denial(bundleID: "com.apple.Notes", secure: true) == .secureField)
    }

    @Test func theKeyAboveTabResolvesAndLabels() {
        #expect(Hotkey.keyAboveTab.resolvingKeyAboveTab(to: 10).code == 10)
        #expect(Hotkey.tab.resolvingKeyAboveTab(to: 10) == .tab)
        #expect(AutocompleteShortcuts.defaultForce.label(keyAboveTab: "§") == "⌃§")
    }
}

@Suite struct AutocompleteModelsTests {
    func discovered(_ name: String, path: String, source: String, gb: Double, format: DiscoveredModel.Format = .gguf) -> DiscoveredModel {
        DiscoveredModel(
            name: name, source: source, path: path, format: format, role: .chat, quantization: nil, bytes: Int64(gb * 1_073_741_824),
            headroomBytes: 0, duplicateOf: nil)
    }

    @Test func recommendsByMemory() {
        #expect(AutocompleteModels.recommendation(memoryBytes: 64 << 30).id == "gemma-4-e2b")
        #expect(AutocompleteModels.recommendation(memoryBytes: 8 << 30).id == "gemma-3-1b")
    }

    @Test func marksHybrids() {
        #expect(!AutocompleteModels.isPlainTransformer("Qwen3.5-0.8B-Base-Q4_0"))
        #expect(AutocompleteModels.isPlainTransformer("Qwen3-4B-Q4_K_M"))
        #expect(AutocompleteModels.isPlainTransformer("gemma-4-E2B-it-Q4_0"))
    }

    @Test func installedKeepsLoadableChatGGUFs() {
        let report = DiscoveryReport(memoryBytes: 64 << 30, models: [
            discovered("Qwen3.5-0.8B-Base-Q4_0", path: "/a/Qwen3.5-0.8B-Base-Q4_0.gguf", source: "Mindora", gb: 0.55),
            discovered("llama3.2:3b", path: "/o/blob", source: "Ollama", gb: 2),
            discovered("gemma4:26b", path: "/o/big", source: "Ollama", gb: 17),
            discovered("whisper", path: "/w", source: "Mindora", gb: 1, format: .coreML),
        ])
        let installed = AutocompleteModels.installed(from: report)
        #expect(installed.map(\.path) == ["/a/Qwen3.5-0.8B-Base-Q4_0.gguf", "/o/blob"])
        #expect(installed[0].plainTransformer == false)
    }

    @Test func automaticPrefersLlama32ThenRecommendedThenSmallestPlain() {
        let llama = InstalledCompletionModel(name: "llama3.2:3b", path: "/o/blob", bytes: 2, source: "Ollama", plainTransformer: true)
        let gemma = InstalledCompletionModel(name: "Gemma 4 E2B", path: "/g", bytes: 3, source: "Mindora", plainTransformer: true, specID: "gemma-4-e2b")
        let qwen35 = InstalledCompletionModel(name: "Qwen3.5", path: "/q", bytes: 1, source: "Mindora", plainTransformer: false)
        let other = InstalledCompletionModel(name: "phi", path: "/p", bytes: 4, source: "LM Studio", plainTransformer: true)
        #expect(AutocompleteModels.automatic([qwen35, gemma, llama])?.path == "/o/blob")
        #expect(AutocompleteModels.automatic([qwen35, other, gemma])?.path == "/g")
        #expect(AutocompleteModels.automatic([qwen35, other])?.path == "/p")
        #expect(AutocompleteModels.automatic([qwen35])?.path == "/q")
    }

    @Test func aChoiceOnDiskWins() {
        let llama = InstalledCompletionModel(name: "llama3.2:3b", path: "/o/blob", bytes: 2, source: "Ollama", plainTransformer: true)
        #expect(AutocompleteModels.resolve(choice: "/mine.gguf", installed: [llama], fileExists: { _ in true }) == "/mine.gguf")
        #expect(AutocompleteModels.resolve(choice: "/gone.gguf", installed: [llama], fileExists: { _ in false }) == "/o/blob")
    }
}

@Suite struct AutocompleteStatsStoreTests {
    @Test func upsertsAddUpPerDayAndApp() async throws {
        let store = try Store.inMemory()
        try await store.recordAutocomplete([AutocompleteStatsDelta(day: "2026-12-17", bundleID: "com.apple.TextEdit", shown: 2, accepted: 1, words: 1, characters: 4)])
        try await store.recordAutocomplete([
            AutocompleteStatsDelta(day: "2026-12-17", bundleID: "com.apple.TextEdit", shown: 1, accepted: 1, words: 2, characters: 9),
            AutocompleteStatsDelta(day: "2026-12-17", bundleID: "com.apple.Notes", shown: 1),
            AutocompleteStatsDelta(day: "2026-12-01", bundleID: "com.apple.Notes", shown: 5),
        ])
        let now = ISO8601DateFormatter().date(from: "2026-12-17T12:00:00Z")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let rows = try await store.autocompleteStats(days: 7, now: now, calendar: calendar)
        #expect(rows.count == 2)
        let edit = rows.first { $0.bundleID == "com.apple.TextEdit" }
        #expect(edit?.shown == 3)
        #expect(edit?.accepted == 2)
        #expect(edit?.words == 3)
        #expect(edit?.characters == 13)
        #expect(try await store.autocompleteStats(days: 30, now: now, calendar: calendar).count == 3)
    }

    @Test func theTableHasNoTextColumns() async throws {
        let store = try Store.inMemory()
        let columns = try await store.writer.read { db in try db.columns(in: "autocomplete_stats").map(\.name) }
        #expect(Set(columns) == ["day", "bundleID", "shown", "accepted", "words", "characters", "fixesOffered", "fixesAccepted", "taken"])
    }
}

@Suite struct AutocompleteInsertionTests {
    @Test func neverTheClipboardAndKeystrokesForChromium() {
        #expect(InsertionPlanner.autocompleteOrder(for: "com.apple.TextEdit", remembered: nil) == [.accessibility, .keystrokes])
        #expect(InsertionPlanner.autocompleteOrder(for: "com.google.Chrome", remembered: nil) == [.keystrokes])
        #expect(InsertionPlanner.autocompleteOrder(for: "com.apple.TextEdit", remembered: .keystrokes) == [.keystrokes, .accessibility])
        #expect(InsertionPlanner.autocompleteOrder(for: "com.apple.TextEdit", remembered: .paste) == [.accessibility, .keystrokes])
    }
}

// MARK: - The controller

@Suite(.serialized) struct AutocompleteControllerTests {
    @Test func typingShowsASuggestionAtTheCaret() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        let display = try #require(h.presenter.last)
        #expect(display.text == " the meeting notes")
        #expect(display.placement == .inline)
        #expect(display.font?.name == "Helvetica")
        #expect(h.tap.isArmed)
        #expect(h.tap.armed.withLock { $0?.bundleID } == "com.apple.TextEdit")
        #expect(await h.engine.loads == ["/m/llama.gguf"])
        await h.controller.stop()
    }

    @Test func aDoubtfulCaretGetsAMirror() async throws {
        let h = try ACHarness()
        h.reader.set { $0.trust = CaretTrust(score: 0.3, placement: .mirror) }
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        #expect(h.presenter.last?.placement == .mirror)
        await h.controller.stop()
    }

    @Test func focusWarmsTheFieldOnceAndNothingIsAskedWithoutTyping() async throws {
        let h = try ACHarness()
        h.reader.set { $0.before = "Dear Priya," }
        await h.start()
        #expect(await acEventually { await h.engine.warmups.count == 1 })
        try await Task.sleep(for: .milliseconds(150))
        #expect(await h.engine.suggestions.isEmpty)
        #expect(!h.presenter.isVisible)
        #expect(await h.engine.warmups.count == 1)
        await h.controller.stop()
    }

    @Test func aFieldIdleForThreeMinutesIsWarmedAgainOnTheNextKey() async throws {
        let skipped = Mutex(0.0)
        let h = try ACHarness(clock: { ProcessInfo.processInfo.systemUptime + skipped.withLock { $0 } })
        h.reader.set { $0.before = "Dear Priya," }
        await h.start()
        #expect(await acEventually { await h.engine.warmups.count == 1 })
        h.type("Dear Priya, t")
        try await Task.sleep(for: .milliseconds(150))
        #expect(await h.engine.warmups.count == 1)
        skipped.withLock { $0 = AutocompleteController.idleWarmAfter + 1 }
        h.type("Dear Priya, th")
        #expect(await acEventually { await h.engine.warmups.count == 2 })
        await h.controller.stop()
    }

    @Test func typedAheadIsServedWithoutTheModelAndAMismatchHides() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        let asked = await h.engine.suggestions.count
        h.type("Thanks for the m")
        #expect(await acEventually { h.presenter.last?.text == "eeting notes" })
        #expect(await h.engine.suggestions.count == asked)
        h.type("Thanks for the mx")
        #expect(await acEventually { !h.presenter.isVisible || h.presenter.last?.text != "eeting notes" })
        await h.controller.stop()
    }

    @Test func aLetterTheSuggestionLacksSwitchesToAnAlternativeAtOnce() async throws {
        let engine = FakeSuggestionEngine(alternatives: { $0 == "Thanks for" ? [" the minutes", " a draft"] : [] })
        let h = try ACHarness(engine: engine)
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        let asked = await engine.suggestions.count
        await engine.setDelay(.seconds(2))
        h.type("Thanks for the mi")
        // Shown from the alternative, before the model (slowed down here) could answer.
        #expect(await acEventually { h.presenter.last?.text == "nutes" })
        #expect(h.presenter.hides.withLock { $0 } == 0)
        // And the model is asked again at once for a fuller suggestion.
        #expect(await acEventually { await engine.suggestions.count > asked })
        await h.controller.stop()
    }

    @Test func aMismatchKeepsTheOverlayUntilTheNewSuggestionReplacesIt() async throws {
        let engine = FakeSuggestionEngine(suggest: { $0.hasSuffix("mx") ? "pected" : " the meeting notes" })
        let h = try ACHarness(engine: engine)
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        await engine.setDelay(.milliseconds(60))
        h.type("Thanks for the mx")
        // Never hidden in between: the new suggestion is drawn over the old one.
        #expect(await acEventually { h.presenter.last?.text == "pected" })
        #expect(h.presenter.hides.withLock { $0 } == 0)
        await h.controller.stop()
    }

    @Test func aHeldOverlayGoesWhenNoReplacementComes() async throws {
        let engine = FakeSuggestionEngine(suggest: { $0.hasSuffix("mx") ? "" : " the meeting notes" })
        let h = try ACHarness(engine: engine)
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        h.type("Thanks for the mx")
        #expect(await acEventually { !h.presenter.isVisible })
        // Tab takes nothing meanwhile: the old suggestion is gone.
        #expect(h.tap.armed.withLock { $0 } == nil)
        await h.controller.stop()
    }

    @Test func runningOutOfSuggestionKeepsTheCardUpEmptyUntilTheNextOne() async throws {
        // The model has nothing right after "notes", then something again.
        let engine = FakeSuggestionEngine(suggest: { before in
            before.hasSuffix("notes") ? "" : before.hasSuffix("notes w") ? "ill follow" : " the meeting notes"
        })
        let h = try ACHarness(engine: engine)
        h.reader.set { $0.trust = CaretTrust(score: 0.3, placement: .mirror) }
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        h.type("Thanks for the meeting notes")
        // Typed to its end and the model had nothing: still up, with no suggestion in it.
        #expect(await acEventually { h.presenter.last?.text == "" })
        #expect(h.presenter.isVisible && h.presenter.hides.withLock { $0 } == 0)
        #expect(h.tap.armed.withLock { $0 } == nil)
        h.type("Thanks for the meeting notes w")
        #expect(await acEventually { h.presenter.last?.text == "ill follow" })
        #expect(h.presenter.hides.withLock { $0 } == 0)
        await h.controller.stop()
    }

    @Test func aFieldThatNeededTheCardKeepsIt() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        #expect(h.presenter.last?.placement == .inline)
        // The caret is lost once: the card.
        h.reader.set { $0.caret = nil; $0.trust = CaretTrust(score: 0.2, placement: .mirror) }
        h.tap.send(.typed(" "))
        h.reader.set { $0.before = "Thanks for "; $0.caretLocation = 11 }
        #expect(await acEventually { h.presenter.last?.placement == .mirror })
        // Found again: still the card in this field, not back to ghost text.
        h.reader.set { $0.caret = ScreenRect(x: 180, y: 200, width: 1, height: 16); $0.trust = CaretTrust(score: 0.95, placement: .inline) }
        h.type("Thanks for t")
        try await Task.sleep(for: .milliseconds(200))
        #expect(h.presenter.last?.placement == .mirror)
        await h.controller.stop()
    }

    @Test func aPrivateWindowsWebsiteIsNeverKeptEvenWhenRefusedForAnotherReason() async throws {
        let h = try ACHarness(settings: { $0.apps = ["com.google.chrome": .init(enabled: false)] })
        h.reader.set { $0.bundleID = "com.google.Chrome"; $0.host = "secret.example"; $0.isPrivateWindow = true }
        await h.start()
        h.type("hello")
        try await Task.sleep(for: .milliseconds(150))
        #expect(await h.controller.recentSites().isEmpty)
        h.reader.set { $0.host = "public.example"; $0.isPrivateWindow = false }
        h.type("hello t")
        #expect(await acEventually { await h.controller.recentSites() == ["public.example"] })
        await h.controller.stop()
    }

    @Test func onBatteryOnDemandOnlyAsksNothingUntilForced() async throws {
        let h = try ACHarness(settings: { $0.battery.onDemandOnly = true }, onBattery: { true })
        await h.start()
        h.type("Thanks for")
        try await Task.sleep(for: .milliseconds(250))
        #expect(await h.engine.suggestions.isEmpty)
        #expect(await h.engine.warmups.isEmpty)
        await h.controller.forceActivate()
        #expect(await acEventually { await h.engine.suggestions.count == 1 })
        await h.controller.stop()
    }

    @Test func onBatteryShorterAndSmallerWhenTurnedOn() async throws {
        let power = Mutex(true)
        let models = [
            InstalledCompletionModel(name: "big", path: "/m/big.gguf", bytes: 3 << 30, source: "Mindora", plainTransformer: true),
            InstalledCompletionModel(name: "small", path: "/m/small.gguf", bytes: 1 << 30, source: "Mindora", plainTransformer: true),
        ]
        let h = try ACHarness(
            settings: { $0.battery.shorter = true; $0.battery.smallerModel = true; $0.model = "/m/big.gguf"; $0.length = .medium },
            installed: models, onBattery: { power.withLock { $0 } })
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        #expect(await h.engine.suggestions.last?.maxTokens == CompletionLength.short.maxTokens)
        #expect(await h.engine.loads.last == "/m/small.gguf")
        await h.controller.stop()
        #expect(AutocompleteModels.smaller(than: "/m/small.gguf", in: models) == nil)
    }

    @Test func labsListsAlternativesAndPicksOneWithANumber() async throws {
        let engine = FakeSuggestionEngine(alternatives: { $0 == "Thanks for" ? [" the minutes", " a draft"] : [] })
        let h = try ACHarness(settings: { $0.labs.alternatives = true }, engine: engine, inserter: ACInserter())
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        #expect(h.presenter.last?.choices == [" the minutes", " a draft"])
        #expect(h.tap.armed.withLock { $0 }?.picks == 2)
        h.tap.send(.pick(2))
        #expect(await acEventually { h.inserter.inserted.withLock { $0 }.map(\.0).joined() == " a draft" })
        await h.controller.stop()
    }

    @Test func aTypedLetterTheSuggestionLacksSwitchesToAnAlternativeWithoutHiding() async throws {
        let engine = FakeSuggestionEngine(alternatives: { $0 == "Thanks for" ? [" the minutes"] : [] })
        let h = try ACHarness(engine: engine)
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        await engine.setDelay(.seconds(2))
        for letter in [" ", "t", "h", "e", " ", "m", "i"] { h.tap.send(.typed(letter)) }
        #expect(await acEventually { h.presenter.last?.text == "nutes" })
        #expect(h.presenter.hides.withLock { $0 } == 0)
        await h.controller.stop()
    }

    // MARK: Selection toolbar (M3.12)

    static func synonymEngine() -> FakeSuggestionEngine { FakeSuggestionEngine(suggest: { $0.hasPrefix("Synonyms for") ? " fast, rapid, speedy, quick\nSynonyms" : " the meeting notes" }) }

    /// Selects `text` in the harness's field and makes a reading follow.
    static func select(_ h: ACHarness, _ text: String, before: String = "a ", after: String = " reply") {
        h.reader.set { $0.before = before; $0.selectionLength = text.utf16.count; $0.selectedText = text; $0.after = after }
        h.tap.send(.typed("x"))  // any key: a reading follows
        h.reader.set { $0.readAt += 1 }
    }

    @Test func aSelectedWordShowsItsSynonymsAndAPickReplacesIt() async throws {
        let h = try ACHarness(engine: Self.synonymEngine(), inserter: ACInserter())
        await h.start()
        Self.select(h, "quick")
        #expect(await acEventually { h.presenter.toolbar?.synonyms == ["fast", "rapid", "speedy"] }, "got \(String(describing: h.presenter.toolbar))")
        #expect(h.presenter.toolbar?.actions == [])
        #expect(h.presenter.toolbar?.kind == .word)
        h.tap.send(.pick(2))
        #expect(await acEventually { h.inserter.inserted.withLock { $0 }.map(\.0) == ["rapid"] })
        #expect(await acEventually { h.presenter.toolbar == nil })
        await h.controller.stop()
    }

    @Test func aSynonymChipKeepsTheSpaceTheSelectionTook() async throws {
        let h = try ACHarness(engine: Self.synonymEngine(), inserter: ACInserter())
        await h.start()
        Self.select(h, "quick ", after: "reply")
        #expect(await acEventually { h.presenter.toolbar?.synonyms.isEmpty == false })
        h.presenter.send(.selectionPick("rapid"))
        #expect(await acEventually { h.inserter.inserted.withLock { $0 }.map(\.0) == ["rapid "] })
        await h.controller.stop()
    }

    @Test func synonymsAreAskedOncePerSelectionAndNeedItStillSelected() async throws {
        let engine = Self.synonymEngine()
        let h = try ACHarness(engine: engine, inserter: ACInserter())
        await h.start()
        for _ in 0..<4 {
            Self.select(h, "quick")
            try await Task.sleep(for: .milliseconds(60))
        }
        #expect(await acEventually { h.presenter.toolbar?.synonyms.isEmpty == false })
        #expect(await engine.calls.filter { $0.before.hasPrefix("Synonyms for") }.count == 1)
        // The selection collapsed before the pick arrived: nothing is typed beside the word.
        h.reader.set { $0.selectionLength = 0; $0.selectedText = nil }
        h.presenter.send(.selectionPick("fast"))
        try await Task.sleep(for: .milliseconds(150))
        #expect(h.inserter.inserted.withLock { $0 }.isEmpty)
        #expect(h.presenter.toolbar == nil)
        await h.controller.stop()
    }

    @Test func aSentenceIsRewrittenAndAcceptTypesTheAnswerOverIt() async throws {
        let asked = Mutex<[(String, String)]>([])
        let h = try ACHarness(inserter: ACInserter(), rewrite: { instruction, selection, _ in
            asked.withLock { $0.append((instruction, selection)) }
            return "Could we move the review to Thursday afternoon?\n"
        })
        await h.start()
        Self.select(h, "can we move review to thursday afternoon", before: "", after: "")
        #expect(await acEventually { h.presenter.toolbar?.actions == [.rewrite, .casual, .formal, .shorter, .fix] })
        #expect(h.presenter.toolbar?.synonyms.isEmpty == true)
        h.presenter.send(.selectionAction(.formal))
        #expect(await acEventually { h.presenter.toolbar?.state == .result(.formal, "Could we move the review to Thursday afternoon?") })
        #expect(asked.withLock { $0.map(\.1) } == ["can we move review to thursday afternoon"])
        #expect(asked.withLock { $0.first?.0 } == SelectionAction.formal.instruction)
        h.tap.send(.acceptWord)
        #expect(await acEventually { h.inserter.inserted.withLock { $0 }.map(\.0) == ["Could we move the review to Thursday afternoon?"] })
        #expect(await acEventually { h.presenter.toolbar == nil })
        await h.controller.stop()
    }

    @Test func escapeDropsTheAnswerAndTypesNothing() async throws {
        let h = try ACHarness(inserter: ACInserter(), rewrite: { _, _, _ in "Shorter text." })
        await h.start()
        Self.select(h, "some much longer text here", before: "", after: "")
        #expect(await acEventually { h.presenter.toolbar != nil })
        h.presenter.send(.selectionAction(.shorter))
        #expect(await acEventually { h.presenter.toolbar?.state == .result(.shorter, "Shorter text.") })
        h.tap.send(.dismiss)
        #expect(await acEventually { h.presenter.toolbar == nil })
        try await Task.sleep(for: .milliseconds(100))
        #expect(h.inserter.inserted.withLock { $0 }.isEmpty)
        await h.controller.stop()
    }

    @Test func aSelectionThatChangedBeforeAcceptTypesNothing() async throws {
        let h = try ACHarness(inserter: ACInserter(), rewrite: { _, _, _ in "A better sentence." })
        await h.start()
        Self.select(h, "a worse sentence here", before: "", after: "")
        #expect(await acEventually { h.presenter.toolbar != nil })
        h.presenter.send(.selectionAction(.rewrite))
        #expect(await acEventually { if case .result = h.presenter.toolbar?.state { true } else { false } })
        h.reader.set { $0.selectionLength = 4; $0.selectedText = "a wo" }
        h.presenter.send(.selectionAccept)
        try await Task.sleep(for: .milliseconds(150))
        #expect(h.inserter.inserted.withLock { $0 }.isEmpty)
        await h.controller.stop()
    }

    @Test func aFailedRewriteSaysSo() async throws {
        struct NoModel: LocalizedError { var errorDescription: String? { "no local model answered" } }
        let h = try ACHarness(inserter: ACInserter(), rewrite: { _, _, _ in throw NoModel() })
        await h.start()
        Self.select(h, "please fix this sentence", before: "", after: "")
        #expect(await acEventually { h.presenter.toolbar != nil })
        h.presenter.send(.selectionAction(.fix))
        #expect(await acEventually { h.presenter.toolbar?.state == .failed("Couldn't rewrite: no local model answered") })
        await h.controller.stop()
    }

    @Test func noToolbarWhenOffInASecureFieldOrWithoutARewriteModel() async throws {
        let off = try ACHarness(settings: { $0.selectionActions = false }, engine: Self.synonymEngine(), rewrite: { _, _, _ in "x" })
        await off.start()
        Self.select(off, "quick")
        try await Task.sleep(for: .milliseconds(600))
        #expect(off.presenter.selections.withLock { $0 }.isEmpty)
        await off.controller.stop()

        let secure = try ACHarness(engine: Self.synonymEngine(), rewrite: { _, _, _ in "x" })
        secure.reader.set { $0.isSecure = true }
        await secure.start()
        Self.select(secure, "quick")
        try await Task.sleep(for: .milliseconds(600))
        #expect(secure.presenter.selections.withLock { $0 }.isEmpty)
        await secure.controller.stop()

        // Long text and no rewrite model: nothing to offer.
        let none = try ACHarness(engine: Self.synonymEngine())
        await none.start()
        Self.select(none, "a whole sentence with many words in it", before: "", after: "")
        try await Task.sleep(for: .milliseconds(600))
        #expect(none.presenter.selections.withLock { $0 }.isEmpty)
        await none.controller.stop()
    }

    @Test func typingWithNothingSelectedNeverShowsTheToolbar() async throws {
        let h = try ACHarness(rewrite: { _, _, _ in "x" })
        await h.start()
        h.type("Thanks for the")
        #expect(await h.waitForSuggestion())
        #expect(h.presenter.selections.withLock { $0 }.isEmpty)
        await h.controller.stop()
    }

    @Test func theMarksTurnOffInThisAppClosesTheToolbarForGood() async throws {
        let h = try ACHarness(engine: Self.synonymEngine())
        await h.start()
        Self.select(h, "quick")
        // The toolbar knows its app, for the mark's "Turn off in TextEdit".
        #expect(await acEventually { h.presenter.toolbar?.bundleID == "com.apple.TextEdit" })
        #expect(h.presenter.toolbar?.appName == "TextEdit")
        h.presenter.send(.neverInApp("com.apple.TextEdit"))
        #expect(await acEventually { h.presenter.toolbar == nil })
        #expect(await acEventually { await h.config.config.autocomplete.apps["com.apple.TextEdit"]?.enabled == false })
        Self.select(h, "reply")
        try await Task.sleep(for: .milliseconds(600))
        #expect(h.presenter.toolbar == nil)
        await h.controller.stop()
    }

    @Test func escapeClosesTheToolbarAndTheSameSelectionStaysClosed() async throws {
        let h = try ACHarness(engine: Self.synonymEngine())
        await h.start()
        Self.select(h, "quick")
        #expect(await acEventually { h.presenter.toolbar != nil })
        h.tap.send(.dismiss)
        #expect(await acEventually { h.presenter.toolbar == nil })
        // More readings of the same selection: it stays closed.
        Self.select(h, "quick")
        try await Task.sleep(for: .milliseconds(600))
        #expect(h.presenter.toolbar == nil)
        // A new selection brings it back.
        Self.select(h, "reply")
        #expect(await acEventually { h.presenter.toolbar?.selected == "reply" })
        await h.controller.stop()
    }

    @Test func acceptClickedAndTabPressedTogetherTypeItOnce() async throws {
        let h = try ACHarness(inserter: ACInserter(), rewrite: { _, _, _ in "A better sentence." })
        await h.start()
        Self.select(h, "a worse sentence here", before: "", after: "")
        #expect(await acEventually { h.presenter.toolbar != nil })
        h.presenter.send(.selectionAction(.rewrite))
        #expect(await acEventually { if case .result = h.presenter.toolbar?.state { true } else { false } })
        h.presenter.send(.selectionAccept)
        h.tap.send(.acceptWord)
        try await Task.sleep(for: .milliseconds(250))
        #expect(h.inserter.inserted.withLock { $0 }.map(\.0) == ["A better sentence."])
        await h.controller.stop()
    }

    @Test func aSynonymForADraggedWordKeepsItsPunctuation() async throws {
        let h = try ACHarness(engine: Self.synonymEngine(), inserter: ACInserter())
        await h.start()
        Self.select(h, "quick.", after: "")
        #expect(await acEventually { h.presenter.toolbar?.synonyms == ["fast", "rapid", "speedy"] })
        #expect(h.presenter.toolbar?.selected == "quick")
        h.presenter.send(.selectionPick("fast"))
        #expect(await acEventually { h.inserter.inserted.withLock { $0 }.map(\.0) == ["fast."] })
        await h.controller.stop()
    }

    @Test func noSynonymsLeavesAnAnswerOnScreen() async throws {
        let engine = FakeSuggestionEngine(suggest: { $0.hasPrefix("Synonyms for") ? "\n" : " the meeting notes" })
        let h = try ACHarness(engine: engine, rewrite: { _, _, _ in "really fast reply" })
        await h.start()
        Self.select(h, "very quick reply")
        #expect(await acEventually { h.presenter.toolbar?.kind == .phrase })
        h.presenter.send(.selectionAction(.casual))
        #expect(await acEventually { h.presenter.toolbar?.state == .result(.casual, "really fast reply") })
        h.presenter.send(.selectionAction(.synonyms))
        try await Task.sleep(for: .milliseconds(300))
        #expect(h.presenter.toolbar?.state == .result(.casual, "really fast reply"))
        await h.controller.stop()
    }

    @Test func aRewriteThatIgnoresCancellingStillTimesOut() async throws {
        let started = ContinuousClock.now
        do {
            _ = try await AutocompleteController.firstOf(.milliseconds(100)) { () async throws -> String in
                // Ignores cancellation: a plain wait that runs its full length.
                let end = ContinuousClock.now + .seconds(3)
                while ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(50)) }
                return "late"
            }
            Issue.record("expected a timeout")
        } catch {
            #expect(error is AutocompleteController.RewriteTimedOut)
        }
        #expect(ContinuousClock.now - started < .seconds(1))
        #expect(try await AutocompleteController.firstOf(.seconds(2)) { "quick" } == "quick")
    }

    @Test func onBatteryOnDemandAWordsSynonymsWaitForTheChip() async throws {
        let engine = Self.synonymEngine()
        let h = try ACHarness(settings: { $0.battery.onDemandOnly = true }, engine: engine, onBattery: { true })
        await h.start()
        Self.select(h, "quick")
        #expect(await acEventually { h.presenter.toolbar?.actions == [.synonyms] })
        #expect(await engine.calls.isEmpty)
        h.presenter.send(.selectionAction(.synonyms))
        #expect(await acEventually { h.presenter.toolbar?.synonyms == ["fast", "rapid", "speedy"] })
        await h.controller.stop()
    }

    @Test func onDemandOnlyReadsNoConversationAtFocus() async throws {
        let h = try ACHarness(settings: { $0.battery.onDemandOnly = true }, onBattery: { true })
        h.reader.set { $0.conversation = "Priya: Can you send the deck before the Friday review?" }
        await h.start()
        h.type("Sure, I")
        try await Task.sleep(for: .milliseconds(250))
        #expect(h.reader.conversationReads.withLock { $0 } == 0)
        await h.controller.stop()
    }

    @Test func theConversationAboveAShortFieldGoesInThePreamble() async throws {
        let h = try ACHarness()
        h.reader.set { $0.conversation = "Priya: Can you send the deck before Friday?" }
        await h.start()
        h.type("Sure, I")
        #expect(await h.waitForSuggestion())
        #expect(h.reader.conversationReads.withLock { $0 } >= 1)
        let preamble = await h.engine.suggestions.last?.preamble
        #expect(preamble?.contains("Priya: Can you send the deck before Friday?") == true)
        #expect(preamble?.hasSuffix("My reply:\n\n") == true)
        await h.controller.stop()
    }

    @Test func theScreenIsReadOnlyWhenAccessibilityHasNoConversation() async throws {
        final class FakeScreen: ScreenTextReading {
            let regions = Mutex<[ScreenRect]>([])
            func lines(in region: ScreenRect, window: ScreenRect, bundleID: String?) async -> [String] {
                regions.withLock { $0.append(region) }
                return ["Priya", "Can you send the deck before Friday?"]
            }
        }
        let screen = FakeScreen()
        let h = try ACHarness(screenText: screen)
        h.reader.set {
            $0.conversation = nil
            $0.fieldFrame = ScreenRect(x: 150, y: 700, width: 600, height: 40)
            $0.windowFrame = ScreenRect(x: 100, y: 100, width: 800, height: 700)
        }
        await h.start()
        h.type("Sure, I")
        #expect(await h.waitForSuggestion())
        #expect(await acEventually { await h.engine.suggestions.last?.preamble?.contains("Can you send the deck before Friday?") == true })
        #expect(screen.regions.withLock { $0.first } == ScreenRect(x: 110, y: 100, width: 680, height: 600))
        await h.controller.stop()

        // Accessibility had it: the screen isn't read.
        let unused = FakeScreen()
        let ax = try ACHarness(screenText: unused)
        ax.reader.set {
            $0.conversation = "Priya: Can you send the deck before the Friday review?"
            $0.fieldFrame = ScreenRect(x: 150, y: 700, width: 600, height: 40)
            $0.windowFrame = ScreenRect(x: 100, y: 100, width: 800, height: 700)
        }
        await ax.start()
        ax.type("Sure, I")
        #expect(await ax.waitForSuggestion())
        #expect(unused.regions.withLock { $0.isEmpty })
        await ax.controller.stop()
    }

    @Test func noConversationIsReadWhenItsOffOrTheFieldIsLong() async throws {
        let off = try ACHarness(settings: { $0.conversationContext = false })
        off.reader.set { $0.conversation = "Priya: hello" }
        await off.start()
        off.type("Sure, I")
        #expect(await off.waitForSuggestion())
        #expect(off.reader.conversationReads.withLock { $0 } == 0)
        #expect(await off.engine.suggestions.last?.preamble == nil)
        await off.controller.stop()

        let long = try ACHarness()
        long.reader.set { $0.conversation = "Priya: hello"; $0.fieldLength = 5_000 }
        await long.start()
        long.type("Sure, I")
        #expect(await long.waitForSuggestion())
        #expect(long.reader.conversationReads.withLock { $0 } == 0)
        await long.controller.stop()
    }

    @Test func typedCharactersAdvanceTheGhostAtOnce() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        h.tap.send(.typed(" "))
        #expect(await acEventually { h.presenter.last?.text == "the meeting notes" && h.presenter.last?.typedAhead == " " })
        await h.controller.stop()
    }

    @Test func tabTakesTheNextWordAndTheRestStays() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        h.tap.send(.acceptWord)
        #expect(await acEventually { h.inserter.texts == [" the"] })
        #expect(h.inserter.methods == [.accessibility])
        #expect(await acEventually { h.presenter.last?.text == " meeting notes" })
        #expect(h.tap.isArmed)
        await h.controller.stop()
    }

    @Test func theFullKeyTakesEverythingAndPunctuationFollowsTheRule() async throws {
        let h = try ACHarness(settings: { $0.shortcuts.punctuation = .never }, engine: FakeSuggestionEngine { _ in " by Thursday." })
        await h.start()
        h.type("I will send it")
        #expect(await h.waitForSuggestion())
        h.tap.send(.acceptAll)
        #expect(await acEventually { h.inserter.texts == [" by Thursday"] })
        #expect(await acEventually { h.presenter.last?.text == "." })
        await h.controller.stop()
    }

    @Test func keystrokesWhenAccessibilityRefusesAndAtOnceInChromium() async throws {
        let h = try ACHarness(inserter: ACInserter(refuses: [.accessibility]))
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        h.tap.send(.acceptWord)
        #expect(await acEventually { h.inserter.methods == [.keystrokes] })
        await h.controller.stop()

        let chrome = try ACHarness()
        chrome.reader.set { $0.bundleID = "com.google.Chrome" }
        await chrome.start()
        chrome.type("Thanks for")
        #expect(await chrome.waitForSuggestion())
        chrome.tap.send(.acceptWord)
        #expect(await acEventually { chrome.inserter.methods == [.keystrokes] })
        await chrome.controller.stop()
    }

    @Test func escapePausesThenNothingIsAsked() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        h.tap.send(.dismiss)
        #expect(await acEventually { !h.presenter.isVisible && !h.tap.isArmed })
        let asked = await h.engine.suggestions.count
        h.type("Thanks for the")
        try await Task.sleep(for: .milliseconds(200))
        #expect(await h.engine.suggestions.count == asked)
        #expect(await h.controller.currentStatus.paused)
        await h.controller.stop()
    }

    @Test func escapeCanHideOnlyThisSuggestion() async throws {
        let h = try ACHarness(settings: { $0.shortcuts.escape = .hide })
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        h.tap.send(.dismiss)
        #expect(await acEventually { !h.presenter.isVisible })
        h.type("Thanks for the")
        #expect(await acEventually { h.presenter.isVisible })
        await h.controller.stop()
    }

    @Test func secureFieldsAndDeniedAppsShowNothing() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        h.reader.set { $0.isSecure = true }
        h.pulses.press(.text)
        #expect(await acEventually { !h.presenter.isVisible && !h.tap.isArmed })
        h.reader.set {
            $0.isSecure = false
            $0.bundleID = "com.mitchellh.ghostty"
            $0.fieldID = "term"
        }
        let asked = await h.engine.suggestions.count
        h.type("ls -la and")
        try await Task.sleep(for: .milliseconds(200))
        #expect(await h.engine.suggestions.count == asked)
        #expect(!h.presenter.isVisible)
        await h.controller.stop()
    }

    @Test func textAfterTheCaretBlocksUnlessInsideTextIsOn() async throws {
        let h = try ACHarness()
        h.reader.set { $0.after = " rest of the line" }
        await h.start()
        h.type("Thanks for")
        try await Task.sleep(for: .milliseconds(200))
        #expect(await h.engine.suggestions.isEmpty)
        await h.controller.stop()

        let inside = try ACHarness(settings: { $0.insideText = true })
        inside.reader.set { $0.after = " rest of the line" }
        await inside.start()
        inside.type("Thanks for")
        #expect(await inside.waitForSuggestion())
        #expect(inside.presenter.last?.textAfterOnLine == true)
        await inside.controller.stop()
    }

    @Test func theTypoGuardHoldsBackSuggestions() async throws {
        let h = try ACHarness(spelling: ACSpelling(misspelled: ["thnaks"]))
        await h.start()
        h.type("thnaks")
        try await Task.sleep(for: .milliseconds(200))
        // R2: the model may be asked alongside the check, but the guard's wait wins: nothing shows.
        #expect(h.presenter.shown.withLock { $0.isEmpty })
        #expect(!h.tap.isArmed)
        await h.controller.stop()
    }

    @Test func forceCompletesWithoutTypingAndInsideText() async throws {
        let h = try ACHarness()
        h.reader.set {
            $0.before = "Dear Priya, thanks for"
            $0.after = " and more"
        }
        await h.start()
        h.shortcuts.press(.force)
        #expect(await h.waitForSuggestion())
        await h.controller.stop()
    }

    @Test func theAppToggleTurnsTheAppOffAndOn() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        h.shortcuts.press(.appToggle)
        #expect(await acEventually { await h.controller.currentStatus.appsOff == ["com.apple.TextEdit"] })
        #expect(await acEventually { h.reader.policies.withLock { $0.last?.denial(bundleID: "com.apple.TextEdit", secure: false) } == .userDisabled })
        #expect(!h.presenter.isVisible)
        h.shortcuts.press(.appToggle)
        #expect(await acEventually { await h.controller.currentStatus.appsOff.isEmpty })
        // A denied app can be turned on for a while.
        h.reader.set { $0.bundleID = "com.mitchellh.ghostty" }
        h.pulses.press(.click)
        _ = await acEventually { await h.controller.currentStatus.frontmost == "com.mitchellh.ghostty" }
        h.shortcuts.press(.appToggle)
        #expect(await acEventually { await h.controller.currentStatus.appsOn == ["com.mitchellh.ghostty"] })
        await h.controller.stop()
    }

    /// Context › Now with Mindora in front shows the app you left, not Mindora (B10–B12 review).
    @Test func nowKeepsTheLastAppWhileMindoraIsInFront() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks for")
        #expect(await acEventually { await h.controller.currentStatus.frontmost == "com.apple.TextEdit" })
        h.reader.set {
            $0.bundleID = "dev.shubhamgajjar.Mindora"
            $0.denied = .mindora
        }
        h.pulses.press(.click)
        try await Task.sleep(for: .milliseconds(300))
        let status = await h.controller.currentStatus
        #expect(status.frontmost == "com.apple.TextEdit")
        #expect(status.frontmostVerdict == "allow")
        await h.controller.stop()
    }

    @Test func aClickOrAppSwitchHides() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        h.pulses.press(.click)
        #expect(await acEventually { !h.presenter.isVisible && !h.tap.isArmed })
        h.type("Thanks for the")
        #expect(await h.waitForSuggestion())
        h.presenter.send(.appChanged)
        #expect(await acEventually { !h.tap.isArmed })
        await h.controller.stop()
    }

    @Test func aLateReplyIsUsedWhenTypingRunsIntoIt() async throws {
        let engine = FakeSuggestionEngine { _ in " the meeting notes" }
        await engine.setDelay(.milliseconds(150))
        let h = try ACHarness(engine: engine)
        await h.start()
        h.type("Thanks for")
        try await Task.sleep(for: .milliseconds(80))
        h.type("Thanks for the m")
        #expect(await h.waitForSuggestion())
        let calls = await h.engine.calls.map(\.before)
        let texts = h.presenter.shown.withLock { $0.map(\.text) }
        #expect(texts.first == "eeting notes", "\(texts) \(calls)")
        await h.controller.stop()
    }

    @Test func theModelLoadsOnceAndAFailedLoadShowsAProblem() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        h.type("Thanks for the meeting notes and")
        try await Task.sleep(for: .milliseconds(150))
        #expect(await h.engine.loads.count == 1)
        await h.controller.stop()

        let engine = FakeSuggestionEngine()
        await engine.setFailLoad(true)
        let failing = try ACHarness(engine: engine)
        await failing.start()
        failing.type("Thanks for")
        #expect(await acEventually { await failing.controller.currentStatus.modelState == "failed" })
        #expect(await failing.controller.currentStatus.problem?.contains("couldn't load") == true)
        #expect(!failing.presenter.isVisible)
        await failing.controller.stop()

        let none = try ACHarness(installed: [])
        await none.start()
        none.type("Thanks for")
        #expect(await acEventually { await none.controller.currentStatus.problem?.contains("No autocomplete model") == true })
        await none.controller.stop()
    }

    @Test func statisticsCountWithoutText() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        h.tap.send(.acceptWord)
        #expect(await acEventually { h.inserter.texts.count == 1 })
        await h.controller.flushStats()
        let deltas = h.stats.deltas.withLock { $0 }
        #expect(deltas.reduce(0) { $0 + $1.shown } == 1)
        #expect(deltas.reduce(0) { $0 + $1.accepted } == 1)
        #expect(deltas.reduce(0) { $0 + $1.words } == 1)
        #expect(deltas.reduce(0) { $0 + $1.characters } == 4)
        #expect(deltas.allSatisfy { $0.bundleID == "com.apple.TextEdit" })
        await h.controller.stop()
    }

    @Test func offWithNoListedAppsDoesntWatch() async throws {
        let h = try ACHarness(settings: { $0.enabled = false })
        await h.controller.start()
        try await Task.sleep(for: .milliseconds(150))
        #expect(h.reader.reads.withLock { $0 } == 0)
        // Listing an app starts watching, reading only that app.
        _ = try await h.config.update { $0.autocomplete.apps = ["com.apple.TextEdit": .init(enabled: true)] }
        #expect(await acEventually { h.reader.reads.withLock { $0 } > 0 })
        #expect(h.reader.policies.withLock { $0.last?.onlyListed } == true)
        await h.controller.stop()
    }

    @Test func withoutTheConsumingTapNothingIsShown() async throws {
        let h = try ACHarness(tap: FakeAcceptTap(fails: true))
        await h.start()
        h.type("Thanks for")
        try await Task.sleep(for: .milliseconds(200))
        #expect(!h.presenter.isVisible)
        #expect(await h.controller.currentStatus.problem?.contains("Accessibility") == true)
        await h.controller.stop()
    }

    @Test func theShortcutsAreRegisteredFromSettings() async throws {
        let h = try ACHarness(settings: { $0.shortcuts.globalToggle = Hotkey(kind: .key, code: 1, modifiers: [.command, .option]) })
        await h.start()
        #expect(await acEventually { h.shortcuts.registered.withLock { $0.count } == 3 })
        h.shortcuts.press(.globalToggle)
        #expect(await acEventually { await h.config.config.autocomplete.enabled == false })
        await h.controller.stop()
    }

    @Test func theAccessoryButtonShowsByTheField() async throws {
        let h = try ACHarness(settings: { $0.accessoryButton = true })
        await h.start()
        #expect(await acEventually { h.presenter.accessories.withLock { $0.last??.bundleID } == "com.apple.TextEdit" })
        h.presenter.send(.pauseApp("com.apple.TextEdit"))
        #expect(await acEventually { await h.controller.currentStatus.appsOff == ["com.apple.TextEdit"] })
        // "Never in TextEdit…" (UI6): your rule, for good.
        h.presenter.send(.neverInApp("com.apple.TextEdit"))
        #expect(await acEventually { await h.config.config.autocomplete.apps["com.apple.TextEdit"]?.enabled == false })
        #expect(await h.controller.allows("com.apple.TextEdit") == false)
        // Its pause and its verdict follow the menu bar's question too.
        #expect(await h.controller.allows("com.apple.Notes"))
        await h.controller.stop()
    }

    @Test func theMarksFiveMinutePauseStopsSuggestionsThenEndsByItself() async throws {
        let skipped = Mutex(0.0)
        let h = try ACHarness(clock: { ProcessInfo.processInfo.systemUptime + skipped.withLock { $0 } })
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        // The card knows its app, for the mark's "Turn off in TextEdit".
        #expect(h.presenter.last?.bundleID == "com.apple.TextEdit")
        #expect(h.presenter.last?.appName == "TextEdit")
        var changes = await h.controller.pauseChanges().makeAsyncIterator()
        #expect(await changes.next() == false)
        h.presenter.send(.pauseFor(minutes: 5))
        #expect(await acEventually { !h.presenter.isVisible })
        // Shown as paused everywhere, so the menu bar and the section say so.
        #expect(await changes.next() == true)
        #expect(await h.controller.currentStatus.pausedEverywhere)
        // B16: the menu bar shows the time left.
        let left = await h.controller.pauseSecondsLeft()
        #expect(left != nil && left! > 290 && left! <= 300)
        let asked = await h.engine.suggestions.count
        h.type("Thanks for the")
        try await Task.sleep(for: .milliseconds(250))
        #expect(!h.presenter.isVisible)
        #expect(await h.engine.suggestions.count == asked)
        // Nothing for good: the app's rule is untouched.
        #expect(await h.config.config.autocomplete.apps["com.apple.TextEdit"] == nil)
        // Five minutes on, suggestions come back on their own.
        skipped.withLock { $0 = 5 * 60 + 1 }
        h.type("Thanks for the m")
        #expect(await h.waitForSuggestion())
        #expect(await h.controller.currentStatus.pausedEverywhere == false)
        #expect(await changes.next() == false)
        await h.controller.stop()
    }

    @Test func resumeEndsTheFiveMinutePauseAtOnce() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        h.presenter.send(.pauseFor(minutes: 5))
        #expect(await acEventually { await h.controller.currentStatus.pausedEverywhere })
        // The menu bar's Resume (or the section's).
        await h.controller.setPausedEverywhere(false)
        h.type("Thanks for the m")
        #expect(await h.waitForSuggestion())
        await h.controller.stop()
    }

    @Test func pauseChangesReachEveryWatcher() async throws {
        let h = try ACHarness()
        var changes = await h.controller.pauseChanges().makeAsyncIterator()
        #expect(await changes.next() == false)
        await h.controller.setPausedEverywhere(true)
        #expect(await changes.next() == true)
        // Paused until resumed: no time left to show.
        #expect(await h.controller.pauseSecondsLeft() == nil)
    }
}

@Suite struct AutocompleteExclusiveToolTests {
    @Test func cotypistIsTheExclusiveConflict() {
        #expect(ConflictDetector.exclusive.contains("Cotypist"))
        #expect(!ConflictDetector.exclusive.contains("Grammarly"))
    }

    @Test func theQuitButtonFindsTheToolAsDetectionDoes() {
        #expect(ConflictDetector.isTool("Cotypist", bundleID: "app.cotypist.beta", name: "Cotypist Beta"))
        #expect(ConflictDetector.isTool("Cotypist", bundleID: nil, name: "Cotypist Helper"))
        #expect(!ConflictDetector.isTool("Cotypist", bundleID: "com.apple.Notes", name: "Notes"))
    }
}

@Suite struct RepeatedLettersTests {
    static let words: Set<String> = ["tomorrow", "really", "attached", "appreciate"]
    func misspelled(_ word: String) async -> Bool { !Self.words.contains(word.lowercased()) }

    @Test func dropsLettersThatRepeatTheWordBeingTyped() async {
        #expect(await SuggestionText.repeatedLetters(in: "rrow.", after: "see you tomor", isMisspelled: misspelled) == 1)
        #expect(await SuggestionText.repeatedLetters(in: "orrow", after: "see you tomo", isMisspelled: misspelled) == 1)
        // The whole word again (a stale prompt with no partial word): all of it goes.
        #expect(await SuggestionText.repeatedLetters(in: "tomorrow at noon", after: "see you tomor", isMisspelled: misspelled) == 5)
        #expect(await SuggestionText.repeatedLetters(in: "lly", after: "I rea", isMisspelled: misspelled) == 0)  // "really": fine as is.
        #expect(await SuggestionText.repeatedLetters(in: " the", after: "tomorrow", isMisspelled: misspelled) == 0)  // Not mid-word.
        #expect(await SuggestionText.repeatedLetters(in: "xyz", after: "see you tomor", isMisspelled: misspelled) == 0)  // No overlap.
    }
}

/// The live bug: in Obsidian "summary" got "ary of the event." because the field was read before
/// the app drew the last keys. The letters typed since are added back, so the request and the
/// suggestion follow the real text.
@Suite(.serialized) struct LaggingFieldTests {
    @Test func lettersTheAppHasntDrawnAreAddedBack() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks")
        #expect(await h.waitForSuggestion())
        // Four keys, but the app still shows "Thanks": the request must be for "Thanks for".
        for character in [" ", "f", "o", "r"] { h.pulses.press(.text, characters: character) }
        let asked = await acEventually { await h.engine.calls.last?.before == "Thanks for" }
        #expect(asked)
        // Still inline, moved right past the letters the app hasn't drawn (its caret is stale too).
        #expect(await acEventually { h.presenter.last?.typedAhead.hasPrefix(" for") == true })
        #expect(h.presenter.last?.placement == .inline)
        await h.controller.stop()
    }

    @Test func aReadingThatWentItsOwnWayIsTakenAsItIs() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks")
        #expect(await h.waitForSuggestion())
        // The app's autocorrect changed the text: it isn't treated as late.
        h.pulses.press(.text, characters: "x")
        h.type("Thank you")
        #expect(await acEventually { await h.engine.calls.last?.before == "Thank you" })
        await h.controller.stop()
    }
}

/// Any app may draw late (Electron and Chromium ones by hundreds of milliseconds): what was typed,
/// inserted or fixed since the last reading taken counts, and a reading showing a state the field
/// passed through is the app behind, not a change of its own.
@Suite(.serialized) struct LagModelTests {
    /// Keys the app hasn't drawn yet: key pulses with their characters, the field unchanged.
    func typeUnseen(_ h: ACHarness, _ text: String) {
        for character in text { h.pulses.press(.text, characters: String(character)) }
    }

    @Test func completionsInAFieldDrawingLateGoInAsKeys() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks")
        #expect(await h.waitForSuggestion())
        typeUnseen(h, " for")
        #expect(await acEventually { await h.engine.suggestions.last?.before == "Thanks for" })
        // The suggestion after "Thanks for" drawn (the one after "Thanks" had the same text): a
        // "show" after the "ask" for 10 characters.
        #expect(await acEventually {
            let trace = await h.controller.trace
            guard let ask = trace.lastIndex(where: { $0.kind == "ask" && $0.numbers["length"] == 10 }) else { return false }
            return trace[ask...].contains { $0.kind == "show" } && h.tap.isArmed
        })
        h.tap.send(.acceptWord)
        // Keys at the real caret: an Accessibility write's read-back can't be trusted while it's behind.
        #expect(await acEventually { h.inserter.inserted.withLock { $0.count } == 1 })
        #expect(h.inserter.texts == [" the"])
        #expect(h.inserter.methods == [.keystrokes])
        await h.controller.stop()
    }

    @Test func wordsMindoraInsertedButNotYetDrawnCountAsTyped() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        h.tap.send(.acceptWord)
        #expect(await acEventually { h.inserter.texts == [" the"] })
        // The app hasn't drawn " the" when the next key comes: the suggestion carries on after both.
        typeUnseen(h, " ")
        #expect(await acEventually { h.presenter.last?.text == "meeting notes" })
        #expect(h.presenter.last?.typedAhead == " the ")
        await h.controller.stop()
    }

    @Test func aFixInAFieldDrawingLateIsTypedAtTheRealCaret() async throws {
        let replacer = FakeReplacer()
        let h = try ACHarness(spellingSpy: FakeSpelling(), replacer: replacer)
        await h.start()
        h.type("I will reci")
        #expect(await h.waitForSuggestion())  // Read and taken as the base first.
        typeUnseen(h, "eve ")
        // Offered against what was typed, though the app still shows "reci".
        let offered = await acEventually { h.presenter.last?.spelling == SpellingDisplay(word: "recieve", fix: "receive") }
        if !offered { for event in await h.controller.trace { print("TRACE", event.kind, event.word ?? "", event.numbers) } }
        #expect(offered)
        h.tap.send(.acceptWord)
        #expect(await acEventually { replacer.replaced == [SpellingReplacement(word: "recieve", suffix: " ", fix: "receive")] })
        // Only keys, and the replacer is told not to look for the word in the app's stale text.
        #expect(replacer.methods == [.keystrokes])
        #expect(replacer.behind.withLock { $0 } == [true])
        // The app still shows the old word: the fix isn't offered again, and completion goes on from the fixed text.
        let resumed = await acEventually { await h.engine.suggestions.last?.before == "I will receive " }
        if !resumed { for event in await h.controller.trace.suffix(25) { print("TRACE", event.kind, event.word ?? "", event.numbers) } }
        #expect(resumed)
        #expect(replacer.calls.withLock { $0.count } == 1)
        await h.controller.stop()
    }

    @Test func aFixWhenTheFieldIsCaughtUpStillChecksTheField() async throws {
        let replacer = FakeReplacer()
        let h = try ACHarness(spellingSpy: FakeSpelling(), replacer: replacer)
        await h.start()
        h.type("I will recieve ")
        #expect(await acEventually { h.presenter.last?.spelling != nil })
        h.tap.send(.acceptWord)
        #expect(await acEventually { !replacer.replaced.isEmpty })
        #expect(replacer.behind.withLock { $0 } == [false])
        #expect(replacer.methods == [.accessibility])
        await h.controller.stop()
    }

    @Test func theTraceHoldsNoText() async throws {
        let replacer = FakeReplacer()
        let h = try ACHarness(spellingSpy: FakeSpelling(), replacer: replacer)
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        h.tap.send(.acceptWord)
        #expect(await acEventually { !h.inserter.texts.isEmpty })
        h.type("I will recieve ")
        #expect(await acEventually { h.presenter.last?.spelling != nil })
        h.tap.send(.acceptWord)
        #expect(await acEventually { !replacer.replaced.isEmpty })
        let trace = await h.controller.trace
        #expect(trace.contains { $0.kind == "accept" })
        #expect(trace.contains { $0.kind == "fix" })
        let json = String(decoding: try JSONEncoder().encode(trace), as: UTF8.self)
        for text in ["Thanks", "meeting", "recieve", "receive", "the meeting"] { #expect(!json.contains(text)) }
        await h.controller.stop()
    }

    @Test func lettersTypedRightAfterAClickAreKept() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("see you ")
        #expect(await h.waitForSuggestion())
        // A click makes the text unknown; keys typed before the next reading mustn't be lost when
        // the app (drawing late) still shows the old text.
        h.pulses.press(.click)
        typeUnseen(h, "tomor")
        #expect(await acEventually { await h.engine.suggestions.last?.before == "see you tomor" })
        await h.controller.stop()
    }

    @Test func longWindowsAreMatchedByTheirEnds() {
        let body = String(repeating: "word ", count: 200)  // 1,000 characters
        let earlier = "Intro. " + body + "tail"
        let slid = String(earlier.dropFirst(7))  // The reader's window started later.
        #expect(AutocompleteController.sameEnd(earlier, slid))
        #expect(!AutocompleteController.sameEnd(earlier, slid + "x"))
        #expect(!AutocompleteController.sameEnd("short a", "short b"))
        #expect(AutocompleteController.commonPrefixCount("I will recieve ", "I will receive ") == 10)
    }
}

/// D7: Autocomplete's own preview field asks the same model, and leaves nothing behind.
@Suite struct AutocompletePreviewTests {
    @Test func aPreviewUsesTheModelAndShowsNothingAtACaret() async throws {
        let h = try ACHarness()
        await h.start()
        #expect(await h.controller.preview("Thanks for") == " the meeting notes")
        #expect(await h.controller.preview("   ") == nil, "nothing typed, nothing asked")
        let calls = await h.engine.calls
        #expect(calls.map(\.session) == ["mindora-preview"])
        #expect(calls.first?.before == "Thanks for")
        #expect(h.presenter.last == nil, "never drawn at a caret")
        await h.controller.stop()
    }

    @Test func noModelNoPreview() async throws {
        let h = try ACHarness(installed: [])
        await h.start()
        #expect(await h.controller.preview("Thanks for") == nil)
        await h.controller.stop()
    }
}
