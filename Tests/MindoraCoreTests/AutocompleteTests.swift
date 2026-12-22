import Foundation
import Synchronization
import Testing
@testable import MindoraCore

// Autocomplete's context reader (M3.2) and the S2 spike's API, against pretend fields: windowing the
// text around the caret, adapter selection, deny rules, the caret trust score, debounce, settings,
// conflicts, and that nothing the API returns carries a field's text.

// MARK: - Windowing

@Suite struct TextWindowTests {
    @Test func keepsShortTextWhole() {
        let window = TextWindow.make(text: "Hello there, Priya", caret: 6, before: 100, after: 100)
        #expect(window.before == "Hello ")
        #expect(window.after == "there, Priya")
        #expect(!window.truncatedBefore && !window.truncatedAfter)
    }

    @Test func cutsLongTextAtWordBoundaries() {
        let text = "alpha bravo charlie delta echo foxtrot golf"
        // Caret after "echo " (31 units); 14 characters before lands inside "charlie".
        let window = TextWindow.make(text: text, caret: 31, before: 14, after: 9)
        #expect(window.before == "delta echo ")
        #expect(window.truncatedBefore)
        // 9 after: "foxtrot g" → the partial "g" is dropped.
        #expect(window.after == "foxtrot")
        #expect(window.truncatedAfter)
    }

    @Test func aCutOnABoundaryKeepsTheWholeWord() {
        // 11 characters before the caret start exactly at "delta".
        let window = TextWindow.make(text: "alpha bravo charlie delta echo ", caret: 31, before: 11, after: 10)
        #expect(window.before == "delta echo ")
    }

    @Test func aStretchFromMidFieldIsTruncatedAtBothEnds() {
        // The app was asked for units 100..<120 of a 500-unit field.
        let window = TextWindow.make(text: "xyz middle words abc", offset: 100, caret: 111, before: 50, after: 50, fieldLength: 500)
        #expect(window.truncatedBefore && window.truncatedAfter)
        #expect(window.before == "middle ")  // "xyz" may be half a word.
        #expect(window.after == "words")  // so may "abc".
    }

    @Test func skipsTheSelection() {
        let window = TextWindow.make(text: "keep THIS out please", caret: 5, selectionLength: 5, before: 100, after: 100)
        #expect(window.before == "keep ")
        #expect(window.after == "out please")
    }

    @Test func clampsACaretPastTheEnd() {
        let window = TextWindow.make(text: "short", caret: 99, before: 100, after: 100)
        #expect(window.before == "short")
        #expect(window.after.isEmpty)
    }

    @Test func dropsABrokenSurrogatePairAtTheCut() {
        // "😀" is two UTF-16 units; a stretch starting between them leaves half a pair.
        let full = "a😀 bc"
        let units = Array(full.utf16)
        let stretch = String(decoding: units[2...], as: UTF16.self)  // the pair's second half, " bc"
        let window = TextWindow.make(text: stretch, offset: 2, caret: 4, before: 100, after: 100, fieldLength: units.count)
        #expect(!window.before.contains("\u{FFFD}"))
        #expect(window.after == "bc")
    }

    @Test func countsCharactersNotUnits() {
        // Devanagari conjuncts and emoji with modifiers are one character each.
        let text = "नमस्ते 👍🏽 दोस्त"
        let window = TextWindow.make(text: text, caret: text.utf16.count, before: 5, after: 0)
        #expect(window.before.count <= 5)
        #expect(text.hasSuffix(window.before))
        let emoji = TextWindow.make(text: "ab 👍🏽", caret: "ab 👍🏽".utf16.count, before: 1, after: 0)
        #expect(emoji.before == "👍🏽")
    }
}

// MARK: - Adapters and policy

@Suite struct AutocompletePolicyTests {
    let policy = AutocompletePolicy()

    @Test func picksAppAdaptersByBundleIDWithoutCase() {
        #expect(policy.adapter(for: "com.apple.mail").id == "mail")
        #expect(policy.adapter(for: "com.apple.Mail").id == "mail")
        #expect(policy.adapter(for: "com.tinyspeck.slackmacgap").manualAccessibility)
        #expect(policy.adapter(for: "com.tinyspeck.slackmacgap").caret.first == .textMarker)
        #expect(policy.adapter(for: "com.apple.TextEdit").caret.first == .native)
    }

    @Test func prefixEntriesCoverFamilies() {
        #expect(policy.adapter(for: "com.jetbrains.intellij").id == "code-editors")
        #expect(policy.adapter(for: "dev.zed.Zed-Preview").id == "code-editors")
        #expect(policy.adapter(for: "com.google.Chrome.canary").id == "chromium-browser")
        // A prefix entry needs the dot: "com.jetbrainsx" isn't JetBrains.
        #expect(policy.adapter(for: "com.jetbrainsx.tool").id == "generic")
    }

    @Test func aSiteInABrowserWinsOverTheBrowser() {
        #expect(policy.adapter(for: "com.google.Chrome", host: "mail.google.com").id == "gmail")
        #expect(policy.adapter(for: "com.apple.Safari", host: "docs.google.com").id == "google-docs")
        #expect(policy.adapter(for: "com.apple.Safari", host: "docs.google.com").inline == false)
        #expect(policy.adapter(for: "com.apple.Safari", host: "example.com").id == "safari")
        #expect(policy.adapter(for: "com.google.Chrome", host: nil).id == "chromium-browser")
    }

    @Test func unknownAppsGetTheGenericAdapter() {
        #expect(policy.adapter(for: "com.example.Writer").id == "generic")
        #expect(policy.adapter(for: nil).id == "generic")
    }

    @Test func unknownChromiumAppsReadLikeBrowsers() {
        let app = policy.adapter(for: "com.example.ElectronNotes", chromiumInside: true)
        #expect(app.id == "chromium-app" && app.caret == [.textMarker, .native] && app.manualAccessibility)
        // An app with its own adapter keeps it, and your rule still applies on top.
        #expect(policy.adapter(for: "md.obsidian", chromiumInside: true).id == "obsidian")
        let custom = AutocompletePolicy(rules: ["com.example.electronnotes": .init(caret: .native)])
        #expect(custom.adapter(for: "com.example.ElectronNotes", chromiumInside: true).caret == [.native, .textMarker])
    }

    @Test func yourRuleReordersCaretMethodsAndTurnsInlineOff() {
        let custom = AutocompletePolicy(rules: ["com.tinyspeck.slackmacgap": .init(caret: .native, inline: false)])
        let slack = custom.adapter(for: "com.tinyspeck.slackmacgap")
        #expect(slack.caret == [.native, .textMarker])
        #expect(!slack.inline)
    }

    @Test func deniesTerminalsEditorsPasswordManagersBankingByDefault() {
        #expect(policy.denial(bundleID: "com.mitchellh.ghostty", secure: false) == .terminal)
        #expect(policy.denial(bundleID: "com.apple.Terminal", secure: false) == .terminal)
        #expect(policy.denial(bundleID: "com.googlecode.iterm2", secure: false) == .terminal)
        #expect(policy.denial(bundleID: "com.microsoft.VSCode", secure: false) == .codeEditor)
        #expect(policy.denial(bundleID: "com.1password.1password", secure: false) == .passwordManager)
        #expect(policy.denial(bundleID: "com.bitwarden.desktop", secure: false) == .passwordManager)
        #expect(policy.denial(bundleID: "com.apple.Passwords", secure: false) == .passwordManager)
        #expect(policy.denial(bundleID: "com.hdfcbank.mobilebanking", secure: false) == .banking)
        #expect(policy.denial(bundleID: "com.microsoft.rdc.macos", secure: false) == .remoteDesktop)
        #expect(policy.denial(bundleID: "dev.shubhamgajjar.Mindora", secure: false) == .mindora)
    }

    @Test func allowsEverydayApps() {
        for app in ["com.apple.Notes", "com.apple.mail", "com.apple.MobileSMS", "com.microsoft.Word", "com.tinyspeck.slackmacgap", "md.obsidian"] {
            #expect(policy.denial(bundleID: app, secure: false) == nil, "\(app)")
        }
    }

    @Test func secureFieldsAreDeniedWhateverYourRules() {
        let lenient = AutocompletePolicy(rules: ["com.apple.Safari": .init(enabled: true)])
        #expect(lenient.denial(bundleID: "com.apple.Safari", secure: true) == .secureField)
        #expect(policy.denial(bundleID: "com.apple.Notes", secure: true) == .secureField)
        #expect(policy.denial(bundleID: nil, secure: true) == .secureField)
    }

    @Test func yourRulesTurnAppsOnAndOff() {
        let custom = AutocompletePolicy(rules: ["com.mitchellh.ghostty": .init(enabled: true), "COM.APPLE.NOTES": .init(enabled: false)])
        #expect(custom.denial(bundleID: "com.mitchellh.ghostty", secure: false) == nil)
        #expect(custom.denial(bundleID: "com.apple.Notes", secure: false) == .userDisabled)
        // A rule without "enabled" leaves the default alone.
        let caretOnly = AutocompletePolicy(rules: ["com.apple.Terminal": .init(caret: .native)])
        #expect(caretOnly.denial(bundleID: "com.apple.Terminal", secure: false) == .terminal)
    }

    @Test func noAppIsDenied() {
        #expect(policy.denial(bundleID: nil, secure: false) == .noApp)
        #expect(policy.denial(bundleID: "", secure: false) == .noApp)
    }
}

@Suite struct ThreadTitleTests {
    @Test func readsSlackChannelsAndDMs() {
        #expect(ThreadTitle.hints(from: "general (Channel) - Acme - Slack", style: .slack) == [.init(.channel, "general"), .init(.workspace, "Acme")])
        #expect(ThreadTitle.hints(from: "* Priya Sharma (DM) - Acme - Slack", style: .slack).first == .init(.thread, "Priya Sharma"))
    }

    @Test func readsTeamsChats() {
        #expect(ThreadTitle.hints(from: "Chat | Priya Sharma | Microsoft Teams", style: .teams) == [.init(.thread, "Priya Sharma")])
        #expect(ThreadTitle.hints(from: "Microsoft Teams", style: .teams).isEmpty)
    }

    @Test func readsDiscordChannels() {
        #expect(ThreadTitle.hints(from: "(3) #general | Builders - Discord", style: .discord) == [.init(.channel, "general"), .init(.workspace, "Builders")])
    }
}

// MARK: - Caret trust

@Suite struct CaretTrustTests {
    let field = ScreenRect(x: 100, y: 200, width: 600, height: 300)
    let window = ScreenRect(x: 80, y: 120, width: 800, height: 600)
    let screen = ScreenRect(x: 0, y: 0, width: 1728, height: 1117)

    func evidence(_ method: CaretMethod, _ rect: ScreenRect?, reliability: Double = 1, inline: Bool = true, previous: ScreenRect? = nil)
        -> CaretEvidence
    {
        CaretEvidence(
            method: method, rect: rect, field: field, window: window, screens: [screen], reliability: reliability, previous: previous,
            inlineAllowed: inline)
    }

    let caret = ScreenRect(x: 240, y: 260, width: 1, height: 17)

    @Test func aNativeCaretInsideItsFieldGoesInline() {
        let trust = CaretTrust.evaluate(evidence(.native, caret))
        #expect(trust.placement == .inline)
        #expect(trust.score >= 0.9)
        #expect(trust.reasons.isEmpty)
    }

    @Test func methodsRankNativeThenMarkersThenNeighbours() {
        let scores = [CaretMethod.native, .textMarker, .nativeAdjacent, .textMarkerAdjacent].map { CaretTrust.evaluate(evidence($0, caret)).score }
        #expect(scores == scores.sorted(by: >))
        #expect(CaretTrust.evaluate(evidence(.textMarkerAdjacent, caret)).placement == .inline)
    }

    @Test func aZeroRectIsNoCaret() {
        let trust = CaretTrust.evaluate(evidence(.native, ScreenRect(x: 0, y: 0, width: 0, height: 0)))
        #expect(trust.score == 0)
        #expect(trust.placement == .mirror)  // the field is still there
        #expect(trust.reasons == ["zero-rect"])
        let bare = CaretTrust.evaluate(CaretEvidence(method: .native, rect: ScreenRect(x: 0, y: 0, width: 0, height: 0)))
        #expect(bare.placement == .hidden)
    }

    @Test func aCaretOutsideItsFieldGetsAMirror() {
        let trust = CaretTrust.evaluate(evidence(.native, ScreenRect(x: 900, y: 50, width: 1, height: 17)))
        #expect(trust.placement == .mirror)
        #expect(trust.reasons.contains("outside-field"))
        #expect(trust.reasons.contains("outside-window"))
    }

    @Test func anOffScreenCaretScoresNearZero() {
        let far = CaretEvidence(method: .native, rect: ScreenRect(x: 5000, y: 5000, width: 1, height: 17), screens: [screen])
        let trust = CaretTrust.evaluate(far)
        #expect(trust.score < 0.2)
        #expect(trust.reasons.contains("off-screen"))
    }

    @Test func aFieldFrameAloneIsAMirror() {
        let trust = CaretTrust.evaluate(evidence(.elementFrame, nil))
        #expect(trust.placement == .mirror)
        #expect(trust.score < CaretTrust.inlineThreshold)
        #expect(CaretTrust.evaluate(CaretEvidence(method: .none, rect: nil)) == .none)
    }

    @Test func aDoubtfulAppOrYourSettingKeepsItOffTheCaret() {
        let docs = CaretTrust.evaluate(evidence(.textMarker, caret, reliability: 0.6))
        #expect(docs.placement == .mirror)
        #expect(docs.reasons.contains("app"))
        let off = CaretTrust.evaluate(evidence(.native, caret, inline: false))
        #expect(off.placement == .mirror)
        #expect(off.score >= 0.9)
        #expect(off.reasons.contains("inline-off"))
    }

    @Test func aFieldSizedCaretIsNoCaret() {
        // S2: Chrome answers a contenteditable's whole frame as its collapsed caret.
        let frame = ScreenRect(x: 1574, y: -53, width: 538, height: 79)
        let trust = CaretTrust.evaluate(CaretEvidence(method: .textMarker, rect: frame, field: frame, screens: [screen]))
        #expect(trust.score == 0)
        #expect(trust.placement == .mirror)
        #expect(trust.reasons == ["not-a-caret"])
        #expect(!CaretTrust.isCaretShaped(frame, selectionLength: 0))
        #expect(CaretTrust.isCaretShaped(frame, selectionLength: 12))  // a selection's box may be wide
        #expect(CaretTrust.isCaretShaped(ScreenRect(x: 0, y: 0, width: 8.7, height: 14), selectionLength: 0))  // a character's box
    }

    @Test func oddShapesLowerTheScore() {
        let page = CaretTrust.evaluate(evidence(.native, ScreenRect(x: 100, y: 200, width: 600, height: 300)))
        #expect(page.score == 0)  // taller than a line can be
        let wide = CaretTrust.evaluate(evidence(.native, ScreenRect(x: 240, y: 260, width: 12, height: 17)))
        #expect(wide.reasons.contains("wide"))
        #expect(wide.placement == .inline)
        let jump = CaretTrust.evaluate(evidence(.native, caret, previous: ScreenRect(x: 240, y: 260, width: 1, height: 60)))
        #expect(jump.reasons.contains("height-jump"))
        #expect(jump.score < CaretTrust.evaluate(evidence(.native, caret)).score)
    }
}

// MARK: - Debounce and the watcher

@Suite struct ReadScheduleTests {
    @Test func readsAtOnceThenPolls() {
        var schedule = ReadSchedule(delay: 0.05, maxWait: 0.25, poll: 0.5)
        #expect(schedule.nextRead(now: 10) == 10)
        schedule.didRead(at: 10)
        #expect(schedule.nextRead(now: 10.1) == 10.5)
    }

    /// Q1: the quick poll lasts `activeFor` after the last activity, then slows to `idlePoll`;
    /// a key brings it back.
    @Test func backsOffWhenIdle() {
        var schedule = ReadSchedule(delay: 0.05, maxWait: 0.25, poll: 0.5, idlePoll: 3, activeFor: 5)
        schedule.didRead(at: 0)
        #expect(schedule.nextRead(now: 0.1) == 0.5)
        schedule.didRead(at: 4.5)
        #expect(schedule.nextRead(now: 4.6) == 5)  // Still within 5 s of the first reading.
        schedule.didRead(at: 6)
        #expect(schedule.nextRead(now: 6.1) == 9)  // Idle: every 3 s.
        schedule.trigger(at: 7)
        #expect(abs(schedule.nextRead(now: 7) - 7.05) < 1e-9)
        schedule.didRead(at: 7.05)
        #expect(abs(schedule.nextRead(now: 7.1) - 7.55) < 1e-9)  // Active again.
        #expect(ReadSchedule(poll: 60, idlePoll: 3).idlePoll == 60)  // Never quicker than `poll`.
    }

    @Test func waitsForTypingToSettle() {
        var schedule = ReadSchedule(delay: 0.05, maxWait: 0.25, poll: 0.5)
        schedule.didRead(at: 0)
        schedule.trigger(at: 1.00)
        #expect(abs(schedule.nextRead(now: 1.0) - 1.05) < 1e-9)
        schedule.trigger(at: 1.03)
        #expect(abs(schedule.nextRead(now: 1.03) - 1.08) < 1e-9)
    }

    @Test func steadyTypingStillReadsEveryMaxWait() {
        var schedule = ReadSchedule(delay: 0.05, maxWait: 0.25, poll: 0.5)
        schedule.didRead(at: 0)
        var time = 1.0
        while time < 1.3 {
            schedule.trigger(at: time)
            time += 0.03
        }
        // Keys every 30 ms never leave 50 ms of quiet: the reading is due 250 ms after the first.
        #expect(abs(schedule.nextRead(now: time) - 1.25) < 1e-9)
        schedule.didRead(at: 1.25)
        #expect(schedule.firstPending == nil)
        #expect(abs(schedule.nextRead(now: 1.26) - 1.75) < 1e-9)
    }
}

/// A pretend field: returns `context`, counting the readings.
private final class FakeReader: TextContextReading {
    let context: Mutex<TextContext>
    let count = Mutex(0)

    init(_ context: TextContext) { self.context = Mutex(context) }

    var reads: Int { count.withLock { $0 } }

    func read(_ request: ContextReadRequest) async -> TextContext {
        count.withLock { $0 += 1 }
        return context.withLock { $0 }
    }
}

/// A pretend key tap that the test drives.
private final class FakeKeys: KeystrokeMonitoring {
    let continuation = Mutex<AsyncStream<KeystrokePulse>.Continuation?>(nil)
    let fails: Bool

    init(fails: Bool = false) { self.fails = fails }

    func start() throws -> AsyncStream<KeystrokePulse> {
        if fails { throw CancellationError() }
        let (stream, continuation) = AsyncStream.makeStream(of: KeystrokePulse.self)
        self.continuation.withLock { $0 = continuation }
        return stream
    }

    func send(_ kind: KeystrokePulse.Kind) { _ = continuation.withLock { $0?.yield(KeystrokePulse(kind, time: 0)) } }

    func stop() { continuation.withLock { $0?.finish() } }
}

/// Waits up to `timeout` seconds for `condition`; timing tests stay steady on a busy machine.
private func eventually(_ timeout: Double = 3, _ condition: () async -> Bool) async throws -> Bool {
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    while ProcessInfo.processInfo.systemUptime < deadline {
        if await condition() { return true }
        try await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

@Suite struct ContextWatcherTests {
    static let field = TextContext(bundleID: "com.apple.TextEdit", role: "AXTextArea", fieldID: "1:2", before: "Hello", caretLocation: 5)

    @Test func aBurstOfKeysIsOneReading() async throws {
        let reader = FakeReader(Self.field)
        let keys = FakeKeys()
        let watcher = ContextWatcher(
            reader: reader, keystrokes: { keys }, request: ContextReadRequest(),
            schedule: ReadSchedule(delay: 0.15, maxWait: 2, poll: 60))
        let updates = await watcher.start()
        #expect(try await eventually { reader.reads == 1 })  // the first reading, at once
        for _ in 0..<10 {
            keys.send(.text)
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(try await eventually { reader.reads >= 2 })
        try await Task.sleep(for: .milliseconds(300))
        let reads = reader.reads
        #expect(reads == 2, "10 keys a few ms apart, then 150 ms of quiet: one more reading (got \(reads - 1))")
        #expect(await watcher.keyTapRunning)
        await watcher.stop()
        var typing = 0
        var contexts = 0
        for await update in updates {
            switch update {
            case .typing: typing += 1
            case .context: contexts += 1
            case .characters: break
            }
        }
        #expect(typing == 10)
        #expect(contexts == 1)  // the same reading isn't reported twice
    }

    @Test func reportsChangesAndPollsWithoutKeys() async throws {
        let reader = FakeReader(Self.field)
        let watcher = ContextWatcher(reader: reader, keystrokes: nil, request: ContextReadRequest(), schedule: ReadSchedule(poll: 0.02))
        let updates = await watcher.start()
        let seen = Mutex<[String]>([])
        let collector = Task {
            for await update in updates {
                if case .context(let context) = update { seen.withLock { $0.append(context.before) } }
            }
        }
        #expect(try await eventually { reader.reads >= 2 })  // polling, with no keys at all
        reader.context.withLock { $0.before = "Hello there" }
        #expect(try await eventually { seen.withLock { $0.count } >= 2 })
        #expect(await !watcher.keyTapRunning)
        await watcher.stop()
        await collector.value
        #expect(seen.withLock { $0 } == ["Hello", "Hello there"])
    }

    @Test func escapeDoesNotAskForAReading() async throws {
        let reader = FakeReader(Self.field)
        let keys = FakeKeys()
        let watcher = ContextWatcher(
            reader: reader, keystrokes: { keys }, request: ContextReadRequest(), schedule: ReadSchedule(delay: 0.01, maxWait: 0.05, poll: 60))
        // Dropping the stream would stop the watcher: it's kept until the end.
        let updates = await watcher.start()
        #expect(try await eventually { reader.reads == 1 })
        keys.send(.escape)
        try await Task.sleep(for: .milliseconds(100))
        #expect(reader.reads == 1)
        await watcher.stop()
        withExtendedLifetime(updates) {}
    }

    @Test func aFailedKeyTapFallsBackToPolling() async throws {
        let reader = FakeReader(Self.field)
        let watcher = ContextWatcher(
            reader: reader, keystrokes: { FakeKeys(fails: true) }, request: ContextReadRequest(), schedule: ReadSchedule(poll: 0.02))
        let updates = await watcher.start()
        #expect(try await eventually { reader.reads >= 3 })
        #expect(await !watcher.keyTapRunning)
        await watcher.stop()
        withExtendedLifetime(updates) {}
    }

    @Test func droppingTheStreamStopsWatching() async throws {
        let reader = FakeReader(Self.field)
        let watcher = ContextWatcher(reader: reader, keystrokes: nil, request: ContextReadRequest(), schedule: ReadSchedule(poll: 0.01))
        _ = await watcher.start()
        // Polling every 10 ms would keep counting; once stopped, two looks 60 ms apart agree.
        let settled = try await eventually {
            let before = reader.reads
            try? await Task.sleep(for: .milliseconds(60))
            return reader.reads == before
        }
        #expect(settled)
    }
}

@Suite struct KeystrokePulseTests {
    @Test func classifiesKeysWithoutKeepingThem() {
        let command = Hotkey.Modifiers.command.rawValue
        #expect(KeystrokePulse.kind(keyCode: 0, flags: 0) == .text)  // A
        #expect(KeystrokePulse.kind(keyCode: 49, flags: 0) == .text)  // Space
        #expect(KeystrokePulse.kind(keyCode: 51, flags: 0) == .delete)
        #expect(KeystrokePulse.kind(keyCode: 36, flags: 0) == .newline)
        #expect(KeystrokePulse.kind(keyCode: 48, flags: 0) == .tab)
        #expect(KeystrokePulse.kind(keyCode: 53, flags: 0) == .escape)
        #expect(KeystrokePulse.kind(keyCode: 123, flags: 0) == .navigation)
        #expect(KeystrokePulse.kind(keyCode: 9, flags: command) == .shortcut)  // ⌘V
        #expect(KeystrokePulse.kind(keyCode: 36, flags: command) == .shortcut)  // ⌘Return
        #expect(KeystrokePulse.kind(keyCode: 122, flags: 0) == .shortcut)  // F1
    }
}

// MARK: - Settings

@Suite struct AutocompleteConfigTests {
    func decode(_ json: String) throws -> MindoraConfig {
        try JSONDecoder().decode(MindoraConfig.self, from: Data(json.utf8))
    }

    @Test func defaultsWhenMissing() throws {
        let config = try decode("{}")
        #expect(config.autocomplete == MindoraConfig.Autocomplete())
        #expect(config.autocomplete.enabled)  // On by default since M3.3.
        #expect(config.autocomplete.before == 1500 && config.autocomplete.after == 300)
    }

    @Test func readsRulesAsBoolsOrObjectsAndDropsJunk() throws {
        let config = try decode(
            #"{"autocomplete": {"enabled": true, "before": 900, "after": "lots", "apps": {"com.mitchellh.ghostty": true, "com.apple.mail": {"enabled": false, "inline": false}, "com.tinyspeck.slackmacgap": {"caret": "native", "inline": "maybe"}, "com.bad.app": 7}}}"#)
        let settings = config.autocomplete
        #expect(settings.enabled)
        #expect(settings.before == 900)
        #expect(settings.after == 300)  // unreadable: the default
        #expect(settings.apps["com.mitchellh.ghostty"] == .init(enabled: true))
        #expect(settings.apps["com.apple.mail"] == .init(enabled: false, inline: false))
        #expect(settings.apps["com.tinyspeck.slackmacgap"] == .init(caret: .native))
        #expect(settings.apps["com.bad.app"] == nil)
    }

    @Test func clampsLimits() throws {
        let config = try decode(#"{"autocomplete": {"before": 999999, "after": -4}}"#)
        #expect(config.autocomplete.before == MindoraConfig.Autocomplete.beforeRange.upperBound)
        #expect(config.autocomplete.after == 0)
    }

    @Test func aBrokenSectionCostsOnlyItself() throws {
        let config = try decode(#"{"autocomplete": "nope", "dictation": {"sounds": false}}"#)
        #expect(config.autocomplete == MindoraConfig.Autocomplete())
        #expect(!config.dictation.sounds)
    }

    @Test func writesPlainOnOffRulesBack() throws {
        var config = MindoraConfig()
        config.autocomplete.apps = ["com.mitchellh.ghostty": .init(enabled: true), "com.apple.mail": .init(enabled: false, caret: .textMarker)]
        let data = try JSONEncoder().encode(config)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let apps = try #require((object["autocomplete"] as? [String: Any])?["apps"] as? [String: Any])
        #expect(apps["com.mitchellh.ghostty"] as? Bool == true)
        #expect((apps["com.apple.mail"] as? [String: Any])?["caret"] as? String == "textMarker")
        #expect(try JSONDecoder().decode(MindoraConfig.self, from: data).autocomplete == config.autocomplete)
    }
}

// MARK: - Conflicts

@Suite struct ConflictDetectorTests {
    @Test func findsKeyToolsByBundleIDOrProcessName() {
        let found = ConflictDetector.detect([
            RunningAppInfo(bundleID: "com.grammarly.ProjectLlama", name: "Grammarly Desktop"),
            RunningAppInfo(name: "karabiner_grabbe"),  // a daemon, its name cut to 16 characters
            RunningAppInfo(bundleID: "com.smileonmymac.textexpander", name: "TextExpander"),
            RunningAppInfo(bundleID: "com.smileonmymac.textexpander.helper", name: "TextExpander Helper"),
            RunningAppInfo(bundleID: "com.apple.Notes", name: "Notes"),
        ])
        #expect(found.map(\.tool) == ["Grammarly", "Karabiner-Elements", "TextExpander"])
        #expect(found.allSatisfy { !$0.warning.isEmpty })
    }

    @Test func nothingRunningNoWarning() {
        #expect(ConflictDetector.detect([RunningAppInfo(bundleID: "com.apple.finder", name: "Finder")]).isEmpty)
    }
}

// MARK: - Spike reports

@Suite struct TabTestReportTests {
    let field = FieldFingerprint(fieldID: "1:2", role: "AXTextArea", length: 10, selectionLocation: 10, selectionLength: 0)

    @Test func pressedTabsThatChangeNothingDidNotReachTheApp() {
        var report = TabTestReport(seconds: 1, pressed: true)
        report.caught = 3
        report.optionTabPassed = 1
        report.fieldBefore = field
        report.fieldAfterTabs = field
        var typed = field
        typed.length = 11
        typed.selectionLocation = 11
        report.fieldAfterOptionTab = typed
        report.evaluate()
        #expect(report.appReceivedTabs == false)
        #expect(report.optionTabReachedApp == true)
    }

    @Test func otherKeysMakeAManualTestInconclusive() {
        var report = TabTestReport(seconds: 10, pressed: false)
        report.caught = 2
        report.otherKeys = 1
        report.fieldBefore = field
        report.fieldAfterTabs = field
        report.evaluate()
        #expect(report.appReceivedTabs == nil)
        report.otherKeys = 0
        report.evaluate()
        #expect(report.appReceivedTabs == false)
    }

    @Test func nothingCaughtTellsNothing() {
        var report = TabTestReport(seconds: 10, pressed: false)
        report.evaluate()
        #expect(report.appReceivedTabs == nil)
    }
}

@Suite struct TextContextTests {
    @Test func theSummaryHasNoText() throws {
        let context = TextContext(
            bundleID: "com.apple.mail", windowTitle: "Re: salary review", role: "AXTextArea", before: "Dear Priya, my salary", after: "Thanks",
            caret: ScreenRect(x: 1, y: 2, width: 1, height: 17), hints: [ContextHint(.recipient, "priya@example.com")])
        let json = String(decoding: try JSONEncoder().encode(context.summary), as: UTF8.self)
        for secret in ["Priya", "salary", "Thanks", "example.com"] {
            #expect(!json.contains(secret))
        }
        #expect(context.summary.beforeLength == 21)
        #expect(context.summary.hints == [HintSummary(kind: .recipient, length: 17)])
    }

    @Test func sameReadingIgnoresWhenItWasRead() {
        let a = TextContext(before: "x", caret: ScreenRect(x: 10.1, y: 20, width: 1, height: 17), readAt: 1, readMilliseconds: 2)
        var b = a
        b.readAt = 9
        b.readMilliseconds = 7
        b.caret = ScreenRect(x: 10.2, y: 20, width: 1, height: 17)
        #expect(a.sameReading(as: b))
        b.before = "xy"
        #expect(!a.sameReading(as: b))
    }
}

// MARK: - Local API

private struct FakeProbe: CaretProbing {
    var report: CaretProbeReport
    var frontmost: String?

    func probe(_ request: ContextReadRequest) async -> CaretProbeReport { report }
    func fingerprint() async -> FieldFingerprint? { nil }
    func frontmostBundleID() async -> String? { frontmost }
}

/// Notes which app each probe was asked to read.
private final class RecordingProbe: CaretProbing {
    let apps = Mutex<[String?]>([])
    func probe(_ request: ContextReadRequest) async -> CaretProbeReport {
        apps.withLock { $0.append(request.app) }
        return CaretProbeReport(accessibilityTrusted: true)
    }
    func fingerprint() async -> FieldFingerprint? { nil }
    func frontmostBundleID() async -> String? { "com.apple.Safari" }
}

private final class FakeOverlay: GhostOverlaying {
    let shown = Mutex<[(String, ScreenRect)]>([])
    func show(_ text: String, at caret: ScreenRect, font: FieldFont?, seconds: Double) async { shown.withLock { $0.append((text, caret)) } }
    var count: Int { shown.withLock { $0.count } }
}

private struct FakeTabs: TabCaptureTesting {
    func run(seconds: Double, press: Bool) async -> TabTestReport {
        var report = TabTestReport(seconds: seconds, pressed: press)
        report.armed = true
        report.disarmed = true
        return report
    }
}

private struct FakeApps: RunningAppsListing {
    func running() async -> [RunningAppInfo] { [RunningAppInfo(bundleID: "com.grammarly.ProjectLlama")] }
}

@Suite struct AutocompleteAPITests {
    static let secret = "the quarterly numbers are bad"

    fileprivate func router(report: CaretProbeReport, frontmost: String? = "com.apple.TextEdit", overlay: FakeOverlay = FakeOverlay()) async throws
        -> JSONRPCRouter
    {
        let config = try ConfigStore(url: FileManager.default.temporaryDirectory.appending(path: "mindora-ac-\(UUID().uuidString)/config.json"))
        let reader = FakeReader(TextContext(bundleID: "com.apple.TextEdit", fieldID: "1:1", before: Self.secret, after: Self.secret))
        let parts = AutocompleteParts(
            reader: reader, probe: FakeProbe(report: report, frontmost: frontmost), overlay: overlay, tabs: FakeTabs(), keystrokes: nil,
            apps: FakeApps(), accessibilityTrusted: { true })
        let router = JSONRPCRouter()
        await router.installAutocompleteAPI(parts, config: config)
        await router.allowControl { true }  // These tests drive the control methods (Q5).
        return router
    }

    func call(_ router: JSONRPCRouter, _ line: String) async throws -> (json: String, object: [String: Any]) {
        let reply = try #require(await router.handle(line: Data(line.utf8)))
        return (String(decoding: reply, as: UTF8.self), try #require(try JSONSerialization.jsonObject(with: reply) as? [String: Any]))
    }

    static let caretReport = CaretProbeReport(
        accessibilityTrusted: true, bundleID: "com.apple.TextEdit", role: "AXTextArea", beforeLength: 29,
        caret: ScreenRect(x: 300, y: 400, width: 1, height: 17), caretMethod: .native,
        trust: CaretTrust(score: 0.95, placement: .inline), font: FieldFont(name: "Helvetica", size: 12))

    @Test func probeReturnsLengthsAndRects() async throws {
        let (_, reply) = try await call(try await router(report: Self.caretReport), #"{"jsonrpc":"2.0","id":1,"method":"autocomplete.probe"}"#)
        let result = try #require(reply["result"] as? [String: Any])
        #expect(result["caretMethod"] as? String == "native")
        #expect(result["beforeLength"] as? Int == 29)
    }

    @Test func overlayShowsAtTheCaretButNeverInASecureField() async throws {
        let overlay = FakeOverlay()
        let (_, shown) = try await call(
            try await router(report: Self.caretReport, overlay: overlay),
            #"{"jsonrpc":"2.0","id":1,"method":"autocomplete.overlay","params":{"text":"ghost text","seconds":2}}"#)
        #expect((shown["result"] as? [String: Any])?["shown"] as? Bool == true)
        #expect(overlay.count == 1)

        var secure = Self.caretReport
        secure.secure = true
        let hidden = FakeOverlay()
        let (_, refused) = try await call(
            try await router(report: secure, overlay: hidden), #"{"jsonrpc":"2.0","id":1,"method":"autocomplete.overlay","params":{"text":"x"}}"#)
        #expect((refused["result"] as? [String: Any])?["shown"] as? Bool == false)
        #expect(hidden.count == 0)

        let (_, empty) = try await call(
            try await router(report: Self.caretReport), #"{"jsonrpc":"2.0","id":1,"method":"autocomplete.overlay","params":{"text":"  "}}"#)
        #expect((empty["error"] as? [String: Any])?["code"] as? Int == -32_602)
    }

    @Test func tabTestPressesOnlyIntoTheNamedFrontmostApp() async throws {
        let api = try await router(report: Self.caretReport, frontmost: "com.apple.TextEdit")
        let (_, wrong) = try await call(
            api, #"{"jsonrpc":"2.0","id":1,"method":"autocomplete.tabtest","params":{"press":true,"bundleID":"com.apple.mail"}}"#)
        #expect((wrong["error"] as? [String: Any])?["code"] as? Int == -32_602)
        let (_, right) = try await call(
            api, #"{"jsonrpc":"2.0","id":2,"method":"autocomplete.tabtest","params":{"press":true,"bundleID":"com.apple.TextEdit","seconds":1}}"#)
        let result = try #require(right["result"] as? [String: Any])
        #expect(result["disarmed"] as? Bool == true)
        #expect(result["bundleID"] as? String == "com.apple.TextEdit")
    }

    @Test func probeReadsOnlyTheNamedApp() async throws {
        let config = try ConfigStore(url: FileManager.default.temporaryDirectory.appending(path: "mindora-ac-\(UUID().uuidString)/config.json"))
        let probe = RecordingProbe()
        let parts = AutocompleteParts(
            reader: FakeReader(TextContext()), probe: probe, overlay: FakeOverlay(), tabs: FakeTabs(), keystrokes: nil, apps: FakeApps(),
            accessibilityTrusted: { true })
        let api = JSONRPCRouter()
        await api.installAutocompleteAPI(parts, config: config)
        await api.allowControl { true }  // The probe is a control method (Q5).
        _ = try await call(api, #"{"jsonrpc":"2.0","id":1,"method":"autocomplete.probe","params":{"bundleID":"com.apple.TextEdit"}}"#)
        _ = try await call(api, #"{"jsonrpc":"2.0","id":2,"method":"autocomplete.probe"}"#)
        #expect(probe.apps.withLock { $0 } == ["com.apple.TextEdit", nil])
    }

    @Test func statusWarnsAboutConflicts() async throws {
        let (_, reply) = try await call(try await router(report: Self.caretReport), #"{"jsonrpc":"2.0","id":1,"method":"autocomplete.status"}"#)
        let result = try #require(reply["result"] as? [String: Any])
        #expect((result["conflicts"] as? [[String: Any]])?.first?["tool"] as? String == "Grammarly")
        #expect(result["frontmostPolicy"] as? String == "allow")
        #expect(result["adapter"] as? String == "textedit")
    }

    @Test func watchReportsLengthsNeverText() async throws {
        let (json, reply) = try await call(
            try await router(report: Self.caretReport), #"{"jsonrpc":"2.0","id":1,"method":"autocomplete.watch","params":{"seconds":1}}"#)
        let result = try #require(reply["result"] as? [String: Any])
        #expect((result["reads"] as? Int ?? 0) >= 1)
        #expect((result["contexts"] as? [[String: Any]])?.first?["beforeLength"] as? Int == Self.secret.count)
        #expect(!json.contains("quarterly"))
    }
}

/// A key tap that can't start the first few times (Input Monitoring not allowed yet), then can.
private final class LateKeys: KeystrokeMonitoring {
    let attempts = Mutex(0)
    let failures: Int
    let continuation = Mutex<AsyncStream<KeystrokePulse>.Continuation?>(nil)

    init(failures: Int) { self.failures = failures }

    func start() throws -> AsyncStream<KeystrokePulse> {
        let attempt = attempts.withLock { attempts -> Int in
            attempts += 1
            return attempts
        }
        if attempt <= failures { throw CancellationError() }
        let (stream, continuation) = AsyncStream.makeStream(of: KeystrokePulse.self)
        self.continuation.withLock { $0 = continuation }
        return stream
    }

    /// macOS takes the tap down: its stream ends.
    func end() { continuation.withLock { $0?.finish() } }
    func stop() { continuation.withLock { $0?.finish() } }
}

@Suite struct KeyTapRetryTests {
    static let field = TextContext(bundleID: "com.apple.TextEdit", fieldID: "f", isEditable: true, before: "Hi", caretLocation: 2)

    @Test func aKeyTapThatCantStartYetIsTriedAgain() async throws {
        let keys = LateKeys(failures: 2)
        let watcher = ContextWatcher(
            reader: FakeReader(Self.field), keystrokes: { keys }, request: ContextReadRequest(), schedule: ReadSchedule(poll: 0.05),
            keyRetrySeconds: 0.05)
        let updates = await watcher.start()
        #expect(try await eventually { await watcher.keyTapRunning })
        #expect(keys.attempts.withLock { $0 } == 3)
        await watcher.stop()
        withExtendedLifetime(updates) {}
    }

    @Test func aKeyTapMacOSTookDownIsStartedAgain() async throws {
        let keys = LateKeys(failures: 0)
        let watcher = ContextWatcher(
            reader: FakeReader(Self.field), keystrokes: { keys }, request: ContextReadRequest(), schedule: ReadSchedule(poll: 0.05),
            keyRetrySeconds: 0.05)
        let updates = await watcher.start()
        #expect(try await eventually { await watcher.keyTapRunning })
        keys.end()
        #expect(try await eventually { keys.attempts.withLock { $0 } == 2 })
        #expect(try await eventually { await watcher.keyTapRunning })
        await watcher.stop()
        withExtendedLifetime(updates) {}
    }
}

@Suite struct NoBreakSpaceTests {
    @Test func aTypedSpaceKeptAsNoBreakSpaceStillContinuesTheSuggestion() {
        // Chrome's contenteditable keeps a just-typed trailing space as U+00A0.
        let reading = TextContext(before: "See you\u{00A0}", after: "").withPlainSpaces()
        #expect(reading.before == "See you ")
        #expect(CompletionText.remainder(of: " tomorrow at noon", shownAfter: "See you", now: reading.before) == "tomorrow at noon")
        #expect(CompletionText.prompt(for: reading.before).droppedSpace)
        #expect(TextContext.plainSpaces("a\u{00A0}b").utf16.count == 3)
    }
}

@Suite struct PlacementAndGateTests {
    let policy = AutocompletePolicy()

    @Test func onlyObsidianOfTheChromiumAppsGetsTheCard() {
        #expect(!policy.adapter(for: "md.obsidian").inline)
        #expect(policy.adapter(for: "company.thebrowser.dia").inline)
        #expect(policy.adapter(for: "com.example.ElectronNotes", chromiumInside: true).inline)
        // Your rule still decides.
        #expect(AutocompletePolicy(rules: ["md.obsidian": .init(inline: true)]).adapter(for: "md.obsidian").inline)
    }

    @Test func onlyAnOpenStartIsGated() {
        for open in ["", "Notes\n", "Notes\n- ", "Notes\n  * ", "1. ", "- [ ] ", "## ", "> "] {
            #expect(CompletionText.atOpenStart(open), "\(open.debugDescription)")
        }
        // After a finished sentence too: you want the next one suggested.
        for inside in ["Can you help me write a", "make it ", "a list and a tup", "version 3.5", "e.g. th", "- buy mi", "Done.", "Done. ", "Hi Priya,"] {
            #expect(!CompletionText.atOpenStart(inside), "\(inside.debugDescription)")
        }
        #expect(AutocompleteController.stopRules(.medium, before: "make it ").minFirstProbability == nil)
        #expect(AutocompleteController.stopRules(.medium, before: "Notes\n- ").minFirstProbability == 0.2)
        #expect(AutocompleteController.stopRules(.medium, before: "make it ").minProbability == 0.05)
    }
}

@Suite struct PrivateBrowsingTests {
    @Test func privateWindowsAreKnownByTheirTitleOrToolbar() {
        // Chrome and Dia: the title, or the toolbar's Incognito button.
        #expect(PrivateBrowsing.isPrivate(title: "about:blank - Google Chrome (Incognito)", chromeLabels: []))
        #expect(PrivateBrowsing.isPrivate(title: "New Tab", chromeLabels: ["Back", "Incognito"]))
        // Edge, and a private window's empty tab.
        #expect(PrivateBrowsing.isPrivate(title: "Bing - Microsoft Edge (InPrivate)", chromeLabels: []))
        #expect(PrivateBrowsing.isPrivate(title: "Private Browsing", chromeLabels: []))
        // Ordinary windows, even with "private" in a page title or a bookmark folder named so.
        #expect(!PrivateBrowsing.isPrivate(title: "My private notes - Google Chrome", chromeLabels: ["New Private Window", "Back"]))
        #expect(!PrivateBrowsing.isPrivate(title: "How to use private browsing - YouTube - Google Chrome", chromeLabels: []))
        #expect(!PrivateBrowsing.isPrivate(title: "Docs (Private) - Google Chrome", chromeLabels: ["Private", "Work"]))
        #expect(!PrivateBrowsing.isPrivate(title: "Gmail", chromeLabels: []))
    }
}

@Suite struct PrivateWindowsSettingTests {
    @Test func privateWindowsAreOffUnlessTurnedOn() throws {
        #expect(!MindoraConfig.Autocomplete().privateWindows)
        let decoded = try JSONDecoder().decode(MindoraConfig.Autocomplete.self, from: Data(#"{"privateWindows": true}"#.utf8))
        #expect(decoded.privateWindows)
        let again = try JSONDecoder().decode(MindoraConfig.Autocomplete.self, from: JSONEncoder().encode(decoded))
        #expect(again.privateWindows)
        #expect(!AutocompletePolicy().readsPrivateWindows)
    }
}

@Suite struct ConversationContextTests {
    @Test func cleansAndBoundsTheTextAbove() {
        let text = ConversationContext.cleaned(["Priya", "  Can   you send\tthe deck?  ", "👍", "ok", "", "Me", "Sure"])
        #expect(text == "Priya\nCan you send the deck?\nSure")
        let long = (0..<400).map { "line number \($0)" }
        let kept = ConversationContext.cleaned(long)!
        #expect(kept.count <= ConversationContext.limit)
        #expect(kept.hasSuffix("line number 399"))
        #expect(kept.hasPrefix("line number"))  // cut at a line, not mid-word
        #expect(ConversationContext.cleaned(["", "ok"]) == nil)
    }

    @Test func theScreenIsReadOnlyAboveTheFieldInsideItsWindow() {
        let window = ScreenRect(x: 100, y: 100, width: 800, height: 700)
        let field = ScreenRect(x: 150, y: 700, width: 600, height: 40)
        // Up to 600 pt above, 40 pt wider each side, clipped to the window.
        #expect(ConversationContext.ocrRegion(field: field, window: window) == ScreenRect(x: 110, y: 100, width: 680, height: 600))
        let low = ScreenRect(x: 150, y: 120, width: 600, height: 40)
        #expect(ConversationContext.ocrRegion(field: low, window: window) == nil)  // nothing above it to read
        #expect(ConversationContext.ocrRegion(field: field, window: nil) == nil)
    }

    @Test func onlyShortFieldsWantIt() {
        #expect(ConversationContext.wanted(for: TextContext(before: "Sure, I", fieldLength: 7)))
        #expect(!ConversationContext.wanted(for: TextContext(before: "x", fieldLength: 5_000)))
    }

    @Test func theConversationLeadsIntoYourReply() {
        let both = WriterPreamble.text(instructions: "I'm Sam.", appName: "Slack", conversation: "Priya: lunch?")
        #expect(both == "Notes about the writer:\nI'm Sam.\n\nConversation in Slack:\nPriya: lunch?\n\nMy reply:\n\n")
        #expect(WriterPreamble.text(instructions: "", conversation: "Priya: lunch?") == "Conversation:\nPriya: lunch?\n\nMy reply:\n\n")
        #expect(WriterPreamble.text(instructions: "", appName: "Slack", conversation: "  ") == nil)
    }
}


@Suite struct AutocompleteEvalTests {
    @Test func scoresFirstWordOverlapAndEmpty() throws {
        let item = AutocompleteEval.Case(kind: "email", before: "I hope this email finds you", expect: [" well"])
        #expect(AutocompleteEval.score(" well.", for: item) == .init(firstWord: true, overlap: 1, empty: false))
        let wrong = AutocompleteEval.score(" safe and sound", for: item)
        #expect(!wrong.firstWord && !wrong.empty && wrong.overlap < 0.5)
        #expect(AutocompleteEval.score("  ", for: item).empty)
        // Mid-word: the rest of the word is what's compared.
        let mid = AutocompleteEval.Case(kind: "midword", before: "the summ", expect: ["ary"])
        #expect(AutocompleteEval.score("ary of the call", for: mid).firstWord)
        #expect(!AutocompleteEval.score("it", for: mid).firstWord)
        // Curly and straight apostrophes are the same.
        let reply = AutocompleteEval.Case(kind: "chat", before: "Sure,", expect: [" I'll send it"])
        #expect(AutocompleteEval.score(" I’ll send it", for: reply).overlap == 1)
    }

    @Test func theEvalSetParses() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "scripts/eval/autocomplete.jsonl")
        let cases = try AutocompleteEval.cases(jsonLines: String(contentsOf: url, encoding: .utf8))
        #expect(cases.count >= 30)
        #expect(cases.allSatisfy { !$0.expect.isEmpty && !$0.before.isEmpty })
        #expect(AutocompleteEval.Summary([.init(firstWord: true, overlap: 1, empty: false), .init(firstWord: false, overlap: 0, empty: true)]).emptyRate == 0.5)
    }
}

@Suite struct WebsiteRuleTests {
    typealias SiteRule = MindoraConfig.Autocomplete.SiteRule

    @Test func domainsAreKeptPlain() {
        #expect(SiteRule.domain("https://www.Docs.google.com/document/d/1?x=2") == "docs.google.com")
        #expect(SiteRule.domain("example.com:8080") == "example.com")
        #expect(SiteRule.domain(" WWW.Example.COM ") == "example.com")
        #expect(SiteRule.domain("not a domain") == nil)
        #expect(SiteRule.domain("localhost") == nil)
    }

    @Test func theMostSpecificSiteRuleWinsAndBeatsTheBrowser() {
        let policy = AutocompletePolicy(
            rules: ["com.google.chrome": .init(enabled: false)],
            sites: ["google.com": .init(enabled: false), "docs.google.com": .init(enabled: true)])
        #expect(policy.denial(bundleID: "com.google.Chrome", host: "mail.google.com", secure: false) == .userDisabled)
        // The subdomain's own rule is more specific, and beats the browser being off.
        #expect(policy.denial(bundleID: "com.google.Chrome", host: "docs.google.com", secure: false) == nil)
        // No site rule: the browser's rule.
        #expect(policy.denial(bundleID: "com.google.Chrome", host: "example.org", secure: false) == .userDisabled)
        // Never over a password field.
        #expect(policy.denial(bundleID: "com.google.Chrome", host: "docs.google.com", secure: true) == .secureField)
    }

    /// M3.13 review fix: "Turn off in Chrome" from the overlay is off on every website too, over a
    /// website rule that's on; a plain Off still lets that website through.
    @Test func turningAnAppOffFromTheOverlayBeatsWebsiteRules() throws {
        let sites: [String: SiteRule] = ["github.com": .init(enabled: true)]
        let overlay = AutocompletePolicy(rules: ["com.google.chrome": .init(enabled: false, overSites: true)], sites: sites)
        #expect(overlay.denial(bundleID: "com.google.Chrome", host: "github.com", secure: false) == .userDisabled)
        #expect(overlay.denial(bundleID: "com.google.Chrome", host: "example.org", secure: false) == .userDisabled)
        let plain = AutocompletePolicy(rules: ["com.google.chrome": .init(enabled: false)], sites: sites)
        #expect(plain.denial(bundleID: "com.google.Chrome", host: "github.com", secure: false) == nil)
        // Written and read back as it was.
        let data = try JSONEncoder().encode(MindoraConfig.Autocomplete.AppRule(enabled: false, overSites: true))
        #expect(try JSONDecoder().decode(MindoraConfig.Autocomplete.AppRule.self, from: data) == .init(enabled: false, overSites: true))
        #expect(String(decoding: try JSONEncoder().encode(MindoraConfig.Autocomplete.AppRule(enabled: false)), as: UTF8.self) == "false")
    }

    @Test func aSiteCanBeKeptOutOfTheTypingHistory() {
        var settings = MindoraConfig.Autocomplete()
        settings.personalization.record = true
        settings.sites = ["example.com": .init(record: false)]
        var page = TextContext(bundleID: "com.google.Chrome", host: "app.example.com", role: "AXTextArea", fieldID: "f", isEditable: true, before: "hello")
        #expect(!RecordingRules.allows(page, settings: settings))
        page.host = "other.org"
        #expect(RecordingRules.allows(page, settings: settings))
    }

    @Test func siteRulesDecodeAsWrittenByHand() throws {
        let json = #"{"sites": {"Docs.Google.com": false, "www.example.com": {"enabled": true, "record": false}, "bad": true}}"#
        let decoded = try JSONDecoder().decode(MindoraConfig.Autocomplete.self, from: Data(json.utf8))
        #expect(decoded.sites == ["docs.google.com": .init(enabled: false), "example.com": .init(enabled: true, record: false)])
        let again = try JSONDecoder().decode(MindoraConfig.Autocomplete.self, from: JSONEncoder().encode(decoded))
        #expect(again.sites == decoded.sites)
    }
}

@Suite struct AutocompleteStatisticsTests {
    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.firstWeekday = 2  // Monday
        return calendar
    }
    let now = ISO8601DateFormatter().date(from: "2026-12-18T15:00:00Z")!  // a Friday

    func row(_ day: String, _ app: String = "com.apple.mail", shown: Int = 10, accepted: Int = 4, words: Int = 6, characters: Int = 40, taken: Int = 5) -> AutocompleteStatsRow {
        AutocompleteStatsRow(day: day, bundleID: app, shown: shown, accepted: accepted, words: words, characters: characters, fixesOffered: 0, fixesAccepted: 0, taken: taken)
    }

    @Test func everyDayGetsABarAndTotalsAddUp() {
        let rows = [row("2026-12-18"), row("2026-12-16", "com.tinyspeck.slackmacgap", accepted: 6, characters: 160), row("2026-11-01")]
        let s = AutocompleteStatistics.summarize(rows, days: 7, grouping: .day, measure: .completions, now: now, calendar: calendar)
        #expect(s.buckets.count == 7)
        #expect(s.buckets.last?.value == 4 && s.buckets[4].value == 6 && s.buckets[0].value == 0)
        #expect(s.total == 10)  // the November row is out of range
        #expect(s.activeDays == 2 && s.dailyAverage == 5)
        #expect(s.minutesSaved == 1.0)  // 200 characters at 200 a minute
        #expect(s.acceptance == 0.5)
        #expect(s.today == .init(completions: 4, words: 6, characters: 40))
        #expect(s.topApps.map(\.bundleID) == ["com.tinyspeck.slackmacgap", "com.apple.mail"])
    }

    @Test func weeksStartOnTheCalendarsFirstWeekday() {
        let rows = [row("2026-12-14", words: 3), row("2026-12-18", words: 5), row("2026-12-12", words: 7)]
        let s = AutocompleteStatistics.summarize(rows, days: 14, grouping: .week, measure: .words, now: now, calendar: calendar)
        // Dec 18 is a Friday: Dec 5–6 (the end of the week of Nov 30), Dec 7–13 and Dec 14–18.
        #expect(s.buckets.count == 3)
        #expect(s.buckets.map(\.value) == [0, 7, 8])
        #expect(AutocompleteStatistics.duration(minutes: 0.4) == "under a minute")
        // Taken once per suggestion, never past 100%; days from before it was counted are left out.
        let legacy = [row("2026-12-17", shown: 2, accepted: 9, taken: 0), row("2026-12-18", shown: 4, accepted: 9, taken: 3)]
        #expect(AutocompleteStatistics.summarize(legacy, days: 7, grouping: .day, measure: .completions, now: now, calendar: calendar).acceptance == 0.75)
        // A midnight clock change (Santiago's spring forward, 2026-09-06) keeps every day and today.
        var santiago = Calendar(identifier: .gregorian)
        santiago.timeZone = TimeZone(identifier: "America/Santiago")!
        let after = ISO8601DateFormatter().date(from: "2026-09-20T15:00:00Z")!
        let dst = AutocompleteStatistics.summarize([row("2026-09-20")], days: 30, grouping: .day, measure: .completions, now: after, calendar: santiago)
        #expect(dst.buckets.count == 30 && dst.buckets.last?.value == 4)
        #expect(AutocompleteStatistics.duration(minutes: 65) == "1 h 5 min")
    }
}

@Suite struct WebsiteRuleReviewTests {
    @Test func aPauseBeatsAWebsiteRuleAndProbesKeepWebsiteRules() {
        let paused = AutocompletePolicy(sites: ["mail.google.com": .init(enabled: true)], overrides: ["com.google.Chrome": false])
        #expect(paused.denial(bundleID: "com.google.Chrome", host: "mail.google.com", secure: false) == .userDisabled)
        let forced = AutocompletePolicy(sites: ["docs.google.com": .init(enabled: false)], overrides: ["com.google.Chrome": true])
        #expect(forced.denial(bundleID: "com.google.Chrome", host: "docs.google.com", secure: false) == nil)
        #expect(forced.denial(bundleID: "com.google.Chrome", host: "docs.google.com", secure: true) == .secureField)

        var settings = MindoraConfig.Autocomplete()
        settings.sites = ["example.com": .init(enabled: false)]
        let probe = ContextReadRequest(settings)
        #expect(probe.policy.denial(bundleID: "com.apple.Safari", host: "app.example.com", secure: false) == .userDisabled)
    }

    @Test func aWebsiteTurnedOnIsWatchedForWhileCompletionsAreOff() {
        var settings = MindoraConfig.Autocomplete()
        settings.enabled = false
        #expect(!AutocompletePolicy(settings: settings).turnsSomethingOn)
        settings.sites = ["docs.google.com": .init(enabled: true)]
        #expect(AutocompletePolicy(settings: settings).turnsSomethingOn)
    }
}

@Suite struct EmojiTests {
    typealias Emoji = MindoraConfig.Autocomplete.Emoji

    @Test func aNameAfterAColonOffersTheEmojiInItsPlace() {
        let fix = EmojiSuggestions.replacement(before: "that was close :sweat", settings: Emoji())
        #expect(fix == SpellingReplacement(word: ":sweat", suffix: "", fix: "😅"))
        #expect(EmojiSuggestions.replacement(before: ":tada", settings: Emoji())?.fix == "🎉")
        #expect(EmojiSuggestions.replacement(before: "great (:+1", settings: Emoji())?.fix == "👍")
        // Unicode's own names work too.
        #expect(EmojiSuggestions.search("grinning_face", settings: Emoji()).first == "😀")
    }

    @Test func timesLinksAndOneLetterArentEmoji() {
        for text in ["meet at 10:30", "see http://example.com", "a:b", "hi :s", "note:", "ratio 3:2"] {
            #expect(EmojiSuggestions.replacement(before: text, settings: Emoji()) == nil, "\(text)")
        }
        var off = Emoji()
        off.shortcodes = false
        #expect(EmojiSuggestions.replacement(before: "hi :tada", settings: off) == nil)
    }

    @Test func emoticonsOfferTheirEmojiKeepingTheSpace() {
        #expect(EmojiSuggestions.replacement(before: "thanks :)", settings: Emoji()) == SpellingReplacement(word: ":)", suffix: "", fix: "🙂"))
        #expect(EmojiSuggestions.replacement(before: "love it <3 ", settings: Emoji()) == SpellingReplacement(word: "<3", suffix: " ", fix: "❤️"))
        #expect(EmojiSuggestions.replacement(before: "f(x:)", settings: Emoji()) == nil)
        var off = Emoji()
        off.emoticons = false
        #expect(EmojiSuggestions.replacement(before: "thanks :)", settings: off) == nil)
    }

    @Test func yourSkinToneAndGenderAreUsed() {
        let styled = Emoji(skinTone: .medium, gender: .woman)
        #expect(EmojiSuggestions.search("thumbsup", settings: styled).first == "👍🏽")
        #expect(EmojiSuggestions.search("shrug", settings: styled).first == "🤷🏽‍♀️")
        // An emoji without skin tones or genders stays as it is.
        #expect(EmojiSuggestions.search("tada", settings: styled).first == "🎉")
        let config = try? JSONDecoder().decode(MindoraConfig.Autocomplete.self, from: Data(#"{"emoji": {"skinTone": "dark", "gender": "man"}}"#.utf8))
        #expect(config?.emoji == Emoji(skinTone: .dark, gender: .man))
    }
}

@Suite struct BatterySettingsTests {
    @Test func batteryOptionsAreOffUnlessTurnedOnAndLengthsStepDown() throws {
        #expect(MindoraConfig.Autocomplete().battery == .init())
        let decoded = try JSONDecoder().decode(MindoraConfig.Autocomplete.self, from: Data(#"{"battery": {"onDemandOnly": true, "model": ""}}"#.utf8))
        #expect(decoded.battery.onDemandOnly && decoded.battery.model == nil)
        #expect(CompletionLength.long.shorter == .medium && CompletionLength.medium.shorter == .short && CompletionLength.word.shorter == .word)
    }
}


@Suite struct EmojiReviewTests {
    typealias Emoji = MindoraConfig.Autocomplete.Emoji

    @Test func aCapitalisedNameIsReplacedAsTyped() throws {
        let fix = try #require(EmojiSuggestions.replacement(before: "Great :Tada", settings: Emoji()))
        #expect(fix.word == ":Tada" && fix.fix == "🎉")
        #expect(fix.stillApplies(before: "Great :Tada"))
    }

    @Test func genderedFormsAreWholeSequences() {
        let woman = Emoji(gender: .woman)
        // A text-default base takes FE0F before the joiner.
        #expect(EmojiSuggestions.search("sleuth_or_spy", settings: woman).first == "\u{1F575}\u{FE0F}\u{200D}\u{2640}\u{FE0F}")
        #expect(EmojiSuggestions.search("detective", settings: woman).first == "\u{1F575}\u{FE0F}\u{200D}\u{2640}\u{FE0F}")
        // 🧑 has no woman/man form by joiner: left as it is.
        #expect(EmojiSuggestions.search("adult", settings: woman).first == "🧑")
    }
}

@Suite struct SynonymsTests {
    @Test func onlyAShortSelectionGetsSynonyms() {
        #expect(Synonyms.target(" quick ") == "quick")
        #expect(Synonyms.target("very quick reply") == "very quick reply")
        #expect(Synonyms.target("a much longer selection of words") == nil)
        #expect(Synonyms.target("two\nlines") == nil)
        #expect(Synonyms.target("12345") == nil)
    }

    @Test func theListIsParsedWithoutTheWordAndInItsCapitals() {
        #expect(Synonyms.parse(" fast, rapid, quick, speedy, swift, brisk\nSynonyms for", for: "quick") == ["fast", "rapid", "speedy", "swift", "brisk"])
        #expect(Synonyms.parse(" fast, Rapid.", for: "Quick") == ["Fast", "Rapid"])
        #expect(Synonyms.prompt(for: "quick").hasSuffix("Synonyms for \"quick\":"))
    }
}


/// M3.12: what the selection toolbar offers, and what goes in place of the selection.
@Suite struct SelectionActionsTests {
    @Test func aSelectionIsAWordAPhraseOrText() {
        #expect(SelectionActions.target(" quick ")?.kind == .word)
        #expect(SelectionActions.target(" quick ")?.text == "quick")
        #expect(SelectionActions.target("very quick reply")?.kind == .phrase)
        #expect(SelectionActions.target("can we move the review to Thursday afternoon")?.kind == .text)
        #expect(SelectionActions.target("first line\nsecond line")?.kind == .text)
        #expect(SelectionActions.target("12345") == nil)
        #expect(SelectionActions.target("   ") == nil)
        #expect(SelectionActions.target(String(repeating: "word ", count: 500)) == nil, "longer than 2,000 characters")
        // Judged without its end punctuation: a dragged "world." is a word, looked up bare.
        #expect(SelectionActions.target("world.")?.kind == .word)
        #expect(SelectionActions.target("world.")?.bare == "world")
        #expect(SelectionActions.target("(great idea)")?.bare == "great idea")
        #expect(SelectionActions.target("A long sentence, with commas.")?.bare == "A long sentence, with commas.")
    }

    @Test func aWordGetsOnlyItsSynonymsAndTextTheRewrites() {
        #expect(SelectionActions.actions(for: .word, canRewrite: true).isEmpty)
        #expect(SelectionActions.actions(for: .phrase, canRewrite: true) == [.rewrite, .casual, .formal, .shorter, .fix, .synonyms])
        #expect(SelectionActions.actions(for: .text, canRewrite: true) == [.rewrite, .casual, .formal, .shorter, .fix])
        #expect(SelectionActions.actions(for: .phrase, canRewrite: false) == [.synonyms])
        #expect(SelectionActions.actions(for: .text, canRewrite: false).isEmpty)
        #expect(SelectionAction.allCases.filter(\.isRewrite) == [.rewrite, .casual, .formal, .shorter, .fix])
    }

    @Test func theAnswerKeepsTheSelectionsSpacesAndNoNewLinesItDidntHave() {
        #expect(SelectionActions.fitted("rapid", replacing: "quick ") == "rapid ")
        // A synonym keeps the punctuation the selection took.
        #expect(SelectionActions.fitted("earth", replacing: "world.", keepPunctuation: true) == "earth.")
        #expect(SelectionActions.fitted("fine", replacing: " (great) ", keepPunctuation: true) == " (fine) ")
        #expect(SelectionActions.fitted("  Could we move it?\n", replacing: " can we move it") == " Could we move it?")
        // A one-line selection gets a one-line answer: a chat app's Return would send it.
        #expect(SelectionActions.fitted("Hi Priya,\n\nThanks.", replacing: "hi priya thanks") == "Hi Priya, Thanks.")
        // A selection with lines keeps the answer's.
        #expect(SelectionActions.fitted("Line one.\nLine two.", replacing: "line one\nline two\n") == "Line one.\nLine two.\n")
    }
}
