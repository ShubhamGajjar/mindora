import Foundation
import GRDB
import Synchronization
import Testing
@testable import MindoraCore

// M3.4: personalization, and the M3.3 review fixes in the controller.

/// Seals with a reversible scramble and a key byte; a box from another key won't open. Enough to
/// show the store never holds plain text; the real AES-GCM is tested in MindoraPlatform.
final class FakeHistoryCrypto: TypingHistoryCrypting {
    let key = Mutex<UInt8>(0x5A)
    struct WrongKey: Error {}

    func seal(_ plaintext: Data) throws -> Data {
        let k = key.withLock { $0 }
        return Data("FAKE".utf8) + Data([k]) + Data(plaintext.map { $0 ^ k })
    }

    func open(_ sealed: Data) throws -> Data {
        let k = key.withLock { $0 }
        guard sealed.count >= 5, sealed.prefix(4) == Data("FAKE".utf8), sealed[sealed.startIndex + 4] == k else { throw WrongKey() }
        return Data(sealed.dropFirst(5).map { $0 ^ k })
    }

    func destroyKey() throws { key.withLock { $0 &+= 1 } }
}

final class Clock: Sendable {
    let date = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    func advance(days: Double) { date.withLock { $0 = $0.addingTimeInterval(days * 86_400) } }
    var now: Date { date.withLock { $0 } }
}

private func field(_ bundleID: String = "com.apple.TextEdit", before: String = "Hello there", secure: Bool = false) -> TextContext {
    var context = TextContext(bundleID: bundleID, appName: "TextEdit", role: "AXTextArea", fieldID: "f", isEditable: true, before: before)
    context.isSecure = secure
    context.denied = AutocompletePolicy().denial(bundleID: bundleID, secure: secure)
    return context
}

private func recording(_ change: (inout MindoraConfig.Autocomplete) -> Void = { _ in }) -> MindoraConfig.Autocomplete {
    var settings = MindoraConfig.Autocomplete()
    settings.personalization.record = true
    change(&settings)
    return settings
}

// MARK: - Encryption and the store

@Suite struct TypingHistoryTests {
    @Test func entriesAreSealedAtRestAndOpenOnlyForDisplay() async throws {
        let store = try Store.inMemory()
        let history = TypingHistory(store: store, crypto: FakeHistoryCrypto())
        await history.record("Dear Priya, thanks for the notes", bundleID: "com.apple.mail", appName: "Mail", field: "a", accepted: false)
        let rows = try await store.typingRows(bundleID: nil, limit: 10)
        #expect(rows.count == 1)
        #expect(String(decoding: rows[0].sealed, as: UTF8.self).contains("Priya") == false)
        #expect(rows[0].characters == 32)
        let entries = try await history.entries(for: "com.apple.mail")
        #expect(entries.map(\.text) == ["Dear Priya, thanks for the notes"])
        // No text column anywhere in the table.
        let columns = try await store.writer.read { db in try db.columns(in: "typing_history").map(\.name) }
        #expect(!columns.contains("text"))
    }

    @Test func oneEntryPerVisitUpdatedAsYouGo() async throws {
        let store = try Store.inMemory()
        let history = TypingHistory(store: store, crypto: FakeHistoryCrypto())
        await history.record("Hello", bundleID: "app", appName: nil, field: "f", accepted: false)
        await history.record("Hello there", bundleID: "app", appName: nil, field: "f", accepted: true)
        #expect(try await store.typingRows(bundleID: nil, limit: 10).count == 1)
        #expect(try await history.entries(for: "app").first?.text == "Hello there")
        #expect(try await history.entries(for: "app").first?.accepted == true)
        await history.endVisit("f")
        await history.record("Another visit", bundleID: "app", appName: nil, field: "f", accepted: false)
        #expect(try await store.typingRows(bundleID: nil, limit: 10).count == 2)
        // Blank text is never recorded.
        await history.record("   ", bundleID: "app", appName: nil, field: "g", accepted: false)
        #expect(try await history.apps().first?.entries == 2)
    }

    @Test func deletePerEntryPerAppAndAllWhichForgetsTheKey() async throws {
        let store = try Store.inMemory()
        let crypto = FakeHistoryCrypto()
        let history = TypingHistory(store: store, crypto: crypto)
        for (index, app) in ["a", "a", "b"].enumerated() {
            await history.record("text \(index)", bundleID: app, appName: nil, field: "f\(index)", accepted: false)
        }
        let first = try #require(try await history.entries(for: "a").first)
        try await history.delete(id: first.id)
        #expect(try await history.apps().map(\.entries).sorted() == [1, 1])
        try await history.delete(bundleID: "a")
        #expect(try await history.apps().map(\.bundleID) == ["b"])
        let sealed = try #require(try await store.typingRows(bundleID: "b", limit: 1).first?.sealed)
        try await history.deleteAll()
        #expect(try await history.apps().isEmpty)
        #expect(throws: (any Error).self) { try crypto.open(sealed) }
    }

    @Test func retentionDropsOldEntriesAndCapsEachApp() async throws {
        let store = try Store.inMemory()
        let clock = Clock()
        let history = TypingHistory(store: store, crypto: FakeHistoryCrypto(), now: { clock.now })
        await history.record("old one", bundleID: "a", appName: nil, field: "old", accepted: false)
        clock.advance(days: 100)
        for index in 0..<5 {
            await history.record("new \(index)", bundleID: "a", appName: nil, field: "n\(index)", accepted: false)
            clock.advance(days: 0.01)
        }
        await history.record("other app", bundleID: "b", appName: nil, field: "b", accepted: false)
        var settings = MindoraConfig.Autocomplete.Personalization()
        settings.retentionDays = 90
        settings.maxEntriesPerApp = 3
        let removed = await history.prune(settings)
        #expect(removed == 3)
        let kept = try await history.entries(for: "a").compactMap(\.text)
        #expect(kept == ["new 4", "new 3", "new 2"])
        #expect(try await history.entries(for: "b").count == 1)
    }

    @Test func historyFeedsTheWordCounts() async throws {
        let store = try Store.inMemory()
        let history = TypingHistory(store: store, crypto: FakeHistoryCrypto())
        await history.record("see you tomorrow. see you soon", bundleID: "a", appName: nil, field: "f", accepted: false)
        #expect(await history.wordCounts.continuations(after: "see", limit: 3).first?.word == "you")
        // Rebuilt from the sealed rows, with the vault's counts beside them.
        let fresh = TypingHistory(store: store, crypto: FakeHistoryCrypto())
        await fresh.rebuildCounts(vault: ["Kind regards, Sam"])
        #expect(await fresh.wordCounts.unigrams["you"] == 2)
        #expect(await fresh.wordCounts.unigrams["regards"] == 1)
    }
}

// MARK: - Recording rules

@Suite struct RecordingRulesTests {
    @Test func offByDefaultAndOnlyWhereItMay() {
        #expect(!RecordingRules.allows(field(), settings: MindoraConfig.Autocomplete()))
        #expect(RecordingRules.allows(field(), settings: recording()))
        #expect(!RecordingRules.allows(field(secure: true), settings: recording()))
        #expect(!RecordingRules.allows(field("com.mitchellh.ghostty"), settings: recording()))
    }

    @Test func perAppOffAndSensitiveAppsEvenWhenCompleting() {
        let off = recording { $0.apps = ["com.apple.TextEdit": .init(record: false)] }
        #expect(!RecordingRules.allows(field(), settings: off))
        // Turned on for completions, a password manager is still never recorded.
        let onPasswords = recording { $0.apps = ["com.1password.1password": .init(enabled: true)] }
        var passwords = field("com.1password.1password")
        passwords.denied = AutocompletePolicy(rules: onPasswords.apps).denial(bundleID: passwords.bundleID, secure: false)
        #expect(passwords.canComplete)
        #expect(!RecordingRules.allows(passwords, settings: onPasswords))
        #expect(!RecordingRules.allows(field("com.example.mybank"), settings: recording { $0.apps = ["com.example.mybank": .init(enabled: true)] }))
    }

    @Test func acceptOnlyMode() {
        let acceptOnly = recording { $0.personalization.recordWithoutAccept = false }
        #expect(!RecordingRules.shouldRecord(field(), settings: acceptOnly, acceptedInField: false))
        #expect(RecordingRules.shouldRecord(field(), settings: acceptOnly, acceptedInField: true))
        #expect(RecordingRules.shouldRecord(field(), settings: recording(), acceptedInField: false))
    }

    @Test func textIsTheFieldsBoundedEnd() {
        var context = field(before: String(repeating: "a", count: 1_900))
        context.after = String(repeating: "b", count: 300)
        let text = RecordingRules.text(of: context)
        #expect(text.count == RecordingRules.maxCharacters)
        #expect(text.hasSuffix("b"))
    }
}

// MARK: - Word choice

/// Q3: the word index answers prefix lookups exactly as the old full scan did, and stays right as
/// words come and go.
@Suite struct WordIndexTests {
    @Test func prefixLookupsFollowAddsAndSubtracts() {
        var counts = WordCounts()
        counts.add("Meeting meeting meet Mean melon Melon zebra")
        counts.add("meeting")
        let found = counts.words(startingWith: "Me", limit: 10)
        #expect(found.first?.word == "meeting" && found.first?.count == 2)
        #expect(Set(found.map(\.word)) == ["Meeting", "meeting", "meet", "Mean", "melon", "Melon"])
        #expect(counts.words(startingWith: "meet", limit: 10).map(\.word).sorted() == ["Meeting", "meeting"])  // Longer only.
        counts.subtract("melon Melon")
        #expect(!counts.words(startingWith: "mel", limit: 10).contains { $0.word.lowercased() == "melon" })
        #expect(counts.words(startingWith: "z", limit: 10).map(\.word) == ["zebra"])
        #expect(counts.words(startingWith: "q", limit: 10).isEmpty)
    }

    @Test func pruningKeepsTheIndexAndCapsNextWords() {
        var counts = WordCounts()
        counts.maxNext = 3
        for word in ["a", "b", "c", "d", "e", "f", "g", "h"] { counts.add("the \(word)") }
        counts.add("the a")  // "a" is the most frequent after "the".
        #expect((counts.bigrams["the"]?.count ?? 0) <= 6)  // Trimmed past twice the cap.
        #expect(counts.continuations(after: "the", limit: 1).first?.word == "a")
        counts.maxWords = 4
        counts.add("zz")  // Over the word limit: pruned, and the index rebuilt.
        #expect(counts.unigrams.count <= 4)
        for (word, _) in counts.unigrams { #expect(counts.words(startingWith: String(word.prefix(0)), limit: 50).contains { $0.word == word } || word.isEmpty) }
    }
}

@Suite struct WordChoiceTests {
    func counts(_ texts: String...) -> WordCounts {
        var counts = WordCounts()
        texts.forEach { counts.add($0) }
        return counts
    }

    @Test func countsWordsAndPairsButNotAcrossSentences() {
        let c = counts("Thanks for the notes. Thanks for the call")
        #expect(c.unigrams["Thanks"] == 2)
        #expect(c.continuations(after: "for", limit: 2).first! == ("the", 2))
        #expect(c.continuations(after: "notes", limit: 2).isEmpty)
    }

    /// What the Personalization pane shows as learned: distinct words, and pairs seen twice or more.
    @Test func learnedCountsWordsAndRepeatedPairs() {
        let c = counts("see you tomorrow", "see you tomorrow", "see you soon")
        #expect(c.learned.words == 4)
        // "see you" ×3 and "you tomorrow" ×2 can nudge; "you soon" once can't.
        #expect(c.learned.pairs == 2)
        #expect(WordCounts().learned == (0, 0))
    }

    @Test func offMeansNoBiasAtAll() {
        let c = counts("see you tomorrow", "see you tomorrow", "see you soon")
        #expect(WordChoice.bias(before: "I'll see ", counts: c, strength: 0).isEmpty)
        #expect(WordChoice.bias(before: "I'll see ", counts: WordCounts(), strength: 1).isEmpty)
    }

    @Test func nudgesTheNextWordsBoundedAndSmall() {
        let c = counts(String(repeating: "see you tomorrow. see you soon. ", count: 10))
        let bias = WordChoice.bias(before: "I'll see ", counts: c, strength: 1)
        #expect(bias.first == CompletionBias(after: nil, text: " you", logit: WordChoice.maxLogit))
        // And what follows "you", for the step after.
        #expect(bias.contains { $0.after == "you" && $0.text == " tomorrow" })
        #expect(bias.count <= WordChoice.maxEntries)
        #expect(bias.allSatisfy { $0.logit > 0 && $0.logit <= WordChoice.maxLogit })
        // Low is a fraction of Max.
        let low = WordChoice.bias(before: "I'll see ", counts: c, strength: 0.25)
        #expect(low.first!.logit == WordChoice.maxLogit * 0.25)
    }

    @Test func midWordFinishesYourWordsAndAfterASentenceNothing() {
        let c = counts("the quarterly roadmap", "the quarterly roadmap", "quarterly review")
        let bias = WordChoice.bias(before: "Here is the quar", counts: c, strength: 1)
        #expect(bias.first?.text == " quarterly")
        #expect(bias.first?.after == nil)
        #expect(WordChoice.bias(before: "Done. ", counts: c, strength: 1).isEmpty)
        // A one-off word isn't nudged.
        #expect(WordChoice.bias(before: "the quarterly ", counts: counts("the quarterly review"), strength: 1).isEmpty)
    }

    @Test func countsStayBounded() {
        var c = WordCounts()
        c.maxHeads = 10
        c.maxWords = 20
        for index in 0..<100 { c.add("w\(index) x\(index)") }
        #expect(c.unigrams.count <= 20)
        #expect(c.bigrams.count <= 10)
    }

    @Test func sliderLabels() {
        #expect([0, 0.25, 0.5, 0.75, 1].map(WordChoice.label) == ["Off", "Low", "Medium", "High", "Max"])
    }
}

// MARK: - Custom instructions

@Suite struct WriterPreambleTests {
    @Test func noneWhenEmptyAndStableWhenSet() {
        #expect(WriterPreamble.text(instructions: "  \n ") == nil)
        let a = WriterPreamble.text(instructions: "I'm Sam. Short, friendly emails.", appName: "Mail")
        let b = WriterPreamble.text(instructions: "I'm Sam. Short, friendly emails.", appName: "Mail")
        #expect(a == b)
        #expect(a?.hasPrefix("Notes about the writer:\nI'm Sam.") == true)
        #expect(a?.hasSuffix("\n\n") == true)
    }

    @Test func capsTheWords() {
        let long = Array(repeating: "word", count: 500).joined(separator: " ")
        let text = WriterPreamble.text(instructions: long)!
        #expect(text.split(whereSeparator: \.isWhitespace).count <= WriterPreamble.wordLimit + 4)
    }
}

// MARK: - Config

@Suite struct PersonalizationConfigTests {
    @Test func defaultsAndLenientValues() throws {
        let defaults = MindoraConfig.Autocomplete().personalization
        #expect(!defaults.record && defaults.recordWithoutAccept && defaults.wordChoice == 0.25 && defaults.instructions.isEmpty)
        #expect(!defaults.learnFromVault && defaults.retentionDays == 90)
        let json = #"{"personalization": {"record": true, "wordChoice": 7, "retentionDays": -3, "instructions": 12, "maxEntriesPerApp": "x"}}"#
        let decoded = try JSONDecoder().decode(MindoraConfig.Autocomplete.self, from: Data(json.utf8)).personalization
        #expect(decoded.record)
        #expect(decoded.wordChoice == 1)
        #expect(decoded.retentionDays == 1)
        #expect(decoded.instructions.isEmpty)
        #expect(decoded.maxEntriesPerApp == 500)
        let broken = try JSONDecoder().decode(MindoraConfig.Autocomplete.self, from: Data(#"{"personalization": 3, "length": "long"}"#.utf8))
        #expect(broken.personalization == defaults)
        #expect(broken.length == .long)
    }

    @Test func perAppRecordRoundTrips() throws {
        let json = #"{"apps": {"com.apple.mail": {"record": false}, "com.apple.Notes": true}}"#
        let decoded = try JSONDecoder().decode(MindoraConfig.Autocomplete.self, from: Data(json.utf8))
        #expect(decoded.apps["com.apple.mail"]?.record == false)
        #expect(decoded.apps["com.apple.mail"]?.enabled == nil)
        #expect(decoded.apps["com.apple.Notes"]?.enabled == true)
        var settings = decoded
        settings.personalization.instructions = "Sam"
        let again = try JSONDecoder().decode(MindoraConfig.Autocomplete.self, from: JSONEncoder().encode(settings))
        #expect(again == settings)
    }

    @Test func requestsCarryPreambleAndBiasAndOldOnesStillDecode() throws {
        let request = CompletionRequest(
            requestID: 1, sessionID: "f", textBeforeCaret: "Hi", preamble: "Notes", bias: [CompletionBias(after: nil, text: " you", logit: 1)])
        #expect(try JSONDecoder().decode(CompletionRequest.self, from: JSONEncoder().encode(request)) == request)
        let old = #"{"requestID": 1, "sessionID": "f", "textBeforeCaret": "Hi", "maxTokens": 4, "stop": {"sentenceEnd": true, "newline": true, "stopStrings": [], "maxCharacters": 80, "wholeWords": true}}"#
        let decoded = try JSONDecoder().decode(CompletionRequest.self, from: Data(old.utf8))
        #expect(decoded.preamble == nil && decoded.bias.isEmpty)
        // R5a: stop rules from before the confidence gate decode with it off.
        #expect(decoded.stop.minFirstProbability == nil && decoded.stop.minProbability == nil)
        #expect(EngineProtocol.version == 5)
    }
}

// MARK: - The vault

@Suite struct VaultWritingTests {
    @Test func readsOnlyYourOwnProse() throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        func write(_ path: String, _ text: String) throws {
            let url = vault.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        try write("Ideas.md", "---\ntags: [x]\n---\nMy own words here.\n```\ncode()\n```\n%% mindora:begin summary abc %%\nGenerated\n%% mindora:end summary %%\nMore of mine.")
        try write("Mindora/Meetings/Standup.md", "Someone else said this.")
        try write(".obsidian/workspace.md", "settings")
        try write("Pictures/photo.png", "png")
        let texts = VaultWriting.texts(vault: vault, excludedFolders: ["Mindora"])
        #expect(texts == ["My own words here.\nMore of mine."])
    }
}

// MARK: - Model recommendation

@Suite struct ModelRecommendationTests {
    @Test func tiersFollowTheSpecs() {
        let pro = AutocompleteModels.ranked(for: MacSpecs(memoryBytes: 64 << 30, chip: "Apple M5 Pro", freeDiskBytes: 500 << 30))
        #expect(pro.first?.spec.id == "gemma-4-e4b")
        #expect(pro.first?.reason.contains("instant") == true)
        let base = AutocompleteModels.ranked(for: MacSpecs(memoryBytes: 24 << 30, chip: "Apple M2", freeDiskBytes: 500 << 30))
        #expect(base.first?.spec.id == "gemma-4-e2b")
        #expect(AutocompleteModels.ranked(for: MacSpecs(memoryBytes: 16 << 30, chip: "Apple M1")).first?.spec.id == "gemma-4-e2b")
        #expect(AutocompleteModels.ranked(for: MacSpecs(memoryBytes: 8 << 30, chip: "Apple M1")).first?.spec.id == "llama-3.2-3b")
        #expect(AutocompleteModels.ranked(for: MacSpecs(memoryBytes: 4 << 30, chip: "Apple M1")).first?.spec.id == "gemma-3-1b")
        #expect(AutocompleteModels.ranked(for: MacSpecs(memoryBytes: 16 << 30, chip: "Intel(R) Core(TM) i7")).first?.spec.id == "qwen3-1.7b")
    }

    @Test func tooBigForMemoryGoesLastAndLowDiskIsMarked() {
        let small = AutocompleteModels.ranked(for: MacSpecs(memoryBytes: 8 << 30, chip: "Apple M1", freeDiskBytes: 2 << 30))
        let e4b = small.first { $0.spec.id == "gemma-4-e4b" }!
        #expect(!e4b.fits)
        #expect(small.last.map { !$0.fits } == true)
        #expect(e4b.reason.contains("24 GB"))
        #expect(small.first { $0.spec.id == "llama-3.2-3b" }!.lacksDisk)
        #expect(!small.first { $0.spec.id == "gemma-3-1b" }!.lacksDisk)
        #expect(small.count == AutocompleteModels.recommended.count)
    }

    @Test func familiesAndAutomaticByFit() {
        let cotypist = InstalledCompletionModel(
            name: "gemma-4-E2B-i1-Q4_K_M", path: "/x/gemma-4-E2B-i1-Q4_K_M.gguf", bytes: 3 << 30, source: "Cotypist", plainTransformer: true)
        let ollama = InstalledCompletionModel(name: "llama3.2:3b", path: "/o/blob", bytes: 2 << 30, source: "Ollama", plainTransformer: true)
        let qwen35 = InstalledCompletionModel(name: "Qwen3.5-0.8B-Base", path: "/q.gguf", bytes: 1 << 30, source: "Mindora", plainTransformer: false)
        #expect(AutocompleteModels.family(of: cotypist) == "gemma-4-e2b")
        // The instruct file is its own entry, not the base model's (R5a).
        let chat = InstalledCompletionModel(
            name: "gemma-4-E2B-it-Q4_0", path: "/m/gemma-4-E2B-it-Q4_0.gguf", bytes: 3 << 30, source: "Mindora", plainTransformer: true)
        #expect(AutocompleteModels.family(of: chat) == "gemma-4-e2b-it")
        #expect(AutocompleteModels.family(of: ollama) == "llama-3.2-3b")
        #expect(AutocompleteModels.family(of: qwen35) == nil)
        #expect(AutocompleteModels.displayName(cotypist) == "Gemma 4 E2B")
        let specs = MacSpecs(memoryBytes: 64 << 30, chip: "Apple M5 Pro")
        // E4B isn't here, so the best installed fit is E2B, ahead of llama3.2.
        #expect(AutocompleteModels.automatic([ollama, cotypist, qwen35], specs: specs)?.path == cotypist.path)
        // Without specs, the M3.3 order holds.
        #expect(AutocompleteModels.automatic([ollama, cotypist, qwen35])?.path == ollama.path)
        #expect(MacSpecs(memoryBytes: 64 << 30, chip: "Apple M5 Pro").summary == "Apple M5 Pro, 64 GB")
    }
}

// MARK: - The controller

@Suite(.serialized) struct AutocompletePersonalizationControllerTests {
    @Test func preambleIsTheSameOnEveryRequestAndBiasIsEmptyAtOff() async throws {
        let store = try Store.inMemory()
        let history = TypingHistory(store: store, crypto: FakeHistoryCrypto())
        await history.learn(String(repeating: "Thanks for the meeting notes. ", count: 5))
        let h = try ACHarness(settings: {
            $0.personalization.instructions = "I'm Sam."
            $0.personalization.wordChoice = 0
        }, history: history)
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        h.type("Thanks for the meeting and")
        _ = await acEventually { await h.engine.suggestions.count >= 2 }
        let calls = await h.engine.calls
        #expect(Set(calls.map(\.preamble)).count == 1)
        #expect(calls.first?.preamble?.contains("I'm Sam.") == true)
        #expect(calls.allSatisfy { $0.bias.isEmpty })
        await h.controller.stop()
    }

    @Test func wordChoiceSendsBoundedBias() async throws {
        let store = try Store.inMemory()
        let history = TypingHistory(store: store, crypto: FakeHistoryCrypto())
        // In the store: the controller rebuilds the counts from it when it starts.
        await history.record(String(repeating: "Thanks for the meeting notes. ", count: 5), bundleID: "a", appName: nil, field: "x", accepted: false)
        let h = try ACHarness(settings: { $0.personalization.wordChoice = 1 }, history: history)
        await h.start()
        h.type("Thanks for ")
        #expect(await h.waitForSuggestion())
        let bias = try #require(await h.engine.suggestions.last?.bias)
        #expect(bias.first?.text == " the")
        #expect(bias.allSatisfy { $0.logit <= WordChoice.maxLogit })
        await h.controller.stop()
    }

    @Test func aTypedFieldIsRecordedWhenFocusLeavesButNotASecureOne() async throws {
        let store = try Store.inMemory()
        let history = TypingHistory(store: store, crypto: FakeHistoryCrypto())
        let h = try ACHarness(settings: { $0.personalization.record = true }, history: history)
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        h.reader.set {
            $0.fieldID = "field-2"
            $0.before = ""
        }
        h.pulses.press(.click)
        #expect(await acEventually { (try? await history.apps().first?.entries) == 1 })
        #expect(try await history.entries(for: "com.apple.TextEdit").first?.text == "Thanks for")
        // A secure field: nothing.
        h.reader.set {
            $0.fieldID = "pw"
            $0.isSecure = true
        }
        h.type("hunter2")
        h.reader.set {
            $0.fieldID = "field-3"
            $0.isSecure = false
        }
        h.pulses.press(.click)
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await history.apps().first?.entries == 1)
        await h.controller.stop()
    }

    @Test func nothingIsRecordedWhenRecordingIsOffOrTheAppIsOff() async throws {
        for settings: (inout MindoraConfig.Autocomplete) -> Void in [
            { _ in }, { $0.personalization.record = true; $0.apps = ["com.apple.TextEdit": .init(record: false)] },
            { $0.personalization.record = true; $0.personalization.recordWithoutAccept = false },
        ] {
            let store = try Store.inMemory()
            let history = TypingHistory(store: store, crypto: FakeHistoryCrypto())
            let h = try ACHarness(settings: settings, history: history)
            await h.start()
            h.type("Thanks for")
            #expect(await h.waitForSuggestion())
            await h.controller.stop()
            try await Task.sleep(for: .milliseconds(50))
            #expect(try await history.apps().isEmpty)
        }
    }

    @Test func theVaultFeedsWordCountsOnlyWhenOn() async throws {
        let store = try Store.inMemory()
        let history = TypingHistory(store: store, crypto: FakeHistoryCrypto())
        let reads = Mutex(0)
        let h = try ACHarness(history: history, vaultTexts: { _, excluded in
            reads.withLock { $0 += 1 }
            #expect(excluded == ["Mindora"])
            return ["Kind regards, Sam"]
        })
        _ = try await h.config.update { $0.vault.path = "/tmp/fixture-vault" }
        await h.start()
        try await Task.sleep(for: .milliseconds(100))
        #expect(reads.withLock { $0 } == 0)
        _ = try await h.config.update { $0.autocomplete.personalization.learnFromVault = true }
        #expect(await acEventually { await history.wordCounts.unigrams["regards"] == 1 })
        _ = try await h.config.update { $0.autocomplete.personalization.learnFromVault = false }
        #expect(await acEventually { await history.wordCounts.unigrams["regards"] == nil })
        await h.controller.stop()
    }
}

// MARK: - M3.3 review fixes

@Suite struct SlidingWindowTests {
    @Test func typedSinceFindsTheTailWhenTheWindowsStartMoves() {
        let long = String(repeating: "lorem ipsum dolor sit amet ", count: 80)
        let shownAfter = String(long.suffix(1500))
        // Typed "ab": the window drops two characters at its start.
        let now = String((long + "ab").suffix(1500))
        #expect(CompletionText.typedSince(shownAfter, now: now) == "ab")
        #expect(CompletionText.typedSince("Hello", now: "Hello wo") == " wo")
        #expect(CompletionText.typedSince("Hello there", now: "Help") == nil)
        #expect(CompletionText.remainder(of: "abcdef", shownAfter: shownAfter, windowNow: now) == "cdef")
    }
}

@Suite(.serialized) struct AutocompleteReviewFixTests {
    @Test func aSlidingWindowKeepsTheSuggestionAsYouTypeIntoIt() async throws {
        let h = try ACHarness()
        await h.start()
        let base = String(repeating: "We met about the roadmap and ", count: 60)
        h.type(String(base.suffix(1500)) + "Thanks for")
        #expect(await h.waitForSuggestion())
        let asked = await h.engine.suggestions.count
        // " t" typed: the window's start moves two characters on.
        h.type(String((base + "Thanks for t").suffix(1500)))
        #expect(await acEventually { h.presenter.last?.text == "he meeting notes" })
        #expect(await h.engine.suggestions.count == asked)
        await h.controller.stop()
    }

    @Test func aLateTabFromTheListenTapDoesntStopTheNextSuggestion() async throws {
        let h = try ACHarness(engine: FakeSuggestionEngine { _ in " notes" })
        await h.start()
        h.type("Thanks for the")
        #expect(await h.waitForSuggestion())
        h.tap.send(.acceptWord)
        #expect(await acEventually { h.inserter.texts == [" notes"] })
        // The listen-only tap's copy of that Tab arrives after it was taken.
        h.pulses.press(.tab)
        let before = await h.engine.suggestions.count
        h.type("Thanks for the notes")
        #expect(await acEventually { await h.engine.suggestions.count > before })
        await h.controller.stop()
    }

    @Test func anUnrelatedConfigChangeDoesntHideTheSuggestion() async throws {
        let h = try ACHarness()
        await h.start()
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        _ = try await h.config.update { $0.vault.mainFolder = "Elsewhere" }
        try await Task.sleep(for: .milliseconds(150))
        #expect(h.presenter.isVisible)
        #expect(h.tap.isArmed)
        await h.controller.stop()
    }

    @Test func aMissingModelIsRetriedWhenModelsChange() async throws {
        let models = Mutex<[InstalledCompletionModel]>([])
        let h = try ACHarness(installedModels: { models.withLock { $0 } })
        await h.start()
        h.type("Thanks for")
        #expect(await acEventually { await h.controller.currentStatus.modelState == "failed" })
        models.withLock {
            $0 = [InstalledCompletionModel(name: "llama3.2:3b", path: "/m/new.gguf", bytes: 2 << 30, source: "Ollama", plainTransformer: true)]
        }
        await h.controller.modelsChanged()
        h.type("Thanks for t")
        #expect(await h.waitForSuggestion())
        #expect(await h.engine.loads == ["/m/new.gguf"])
        await h.controller.stop()
    }

    @Test func aModelChangeWhileLoadingDoesntLeaveTheOldOneReady() async throws {
        let h = try ACHarness(settings: { $0.model = "/m/a.gguf" })
        await h.start()
        _ = try await h.config.update { $0.autocomplete.model = "/m/b.gguf" }
        _ = await acEventually { await h.controller.ensureModel() }
        #expect(await h.controller.currentStatus.model == "/m/b.gguf")
        await h.controller.stop()
    }

    @Test func theTapStartsOnceAccessibilityIsAllowed() async throws {
        let tap = FakeAcceptTap(fails: true)
        let h = try ACHarness(tap: tap)
        await h.start()
        #expect(await h.controller.currentStatus.keyTap == false)
        tap.grant()
        await h.controller.startKeyTap()
        let status = await h.controller.currentStatus
        #expect(status.keyTap)
        #expect(status.problem == nil)
        h.type("Thanks for")
        #expect(await h.waitForSuggestion())
        await h.controller.stop()
    }

    @Test func theAccessoryIsDrawnAgainAfterAnAppSwitch() async throws {
        let h = try ACHarness(settings: { $0.accessoryButton = true })
        await h.start()
        #expect(await acEventually { h.presenter.accessories.withLock { $0.last??.bundleID } == "com.apple.TextEdit" })
        let drawn = h.presenter.accessories.withLock { $0.count }
        h.presenter.send(.appChanged)
        try await Task.sleep(for: .milliseconds(50))
        h.pulses.press(.click)
        #expect(await acEventually { h.presenter.accessories.withLock { $0.count } > drawn })
        await h.controller.stop()
    }

    @Test func aForcedSuggestionWithCompletionsOffCanStillHide() async throws {
        let h = try ACHarness(settings: { $0.enabled = false })
        h.reader.set { $0.before = "Dear Priya, thanks for" }
        await h.controller.start()
        _ = await acEventually { h.shortcuts.continuation.withLock { $0 != nil } }
        h.shortcuts.press(.force)
        #expect(await h.waitForSuggestion())
        // A click now reaches a watcher, which hides it.
        h.pulses.press(.click)
        #expect(await acEventually { !h.presenter.isVisible && !h.tap.isArmed })
        await h.controller.stop()
    }
}

@Suite struct DictationEncryptionTests {
    @Test func dictatedTextIsStoredSealedAndReadBackOpen() async throws {
        let store = try Store.inMemory()
        // One from before encryption, stored plain.
        try await store.saveDictation(StoredDictation(created: Date(timeIntervalSince1970: 1), text: "older words"))
        let crypto = FakeHistoryCrypto()
        store.useDictationCrypto(crypto)
        #expect(try await store.sealPlainDictations() == 1)
        let saved = try await store.saveDictation(StoredDictation(created: Date(timeIntervalSince1970: 2), text: "send the draft"))
        #expect(saved.text == "send the draft")
        // At rest: no plain text in the table.
        let raw = try await store.writer.read { db in try String.fetchAll(db, sql: "SELECT text FROM dictation") }
        let allEmpty = raw.allSatisfy { $0.isEmpty }
        #expect(allEmpty)
        #expect(try await store.recentDictations().map(\.text) == ["send the draft", "older words"])
        // The key gone: shown empty, never scrambled bytes.
        try crypto.destroyKey()
        #expect(try await store.recentDictations().map(\.text) == ["", ""])
    }

    @Test func aDatabaseOnDiskZeroesFreedSpaceAndCompacts() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "mindora-secure-\(UUID().uuidString)/mindora.db")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try Store(url: url)
        #expect(try await store.writer.read { db in try Int.fetchOne(db, sql: "PRAGMA secure_delete") } == 1)
        try await store.saveDictation(StoredDictation(text: "older words"))
        store.useDictationCrypto(FakeHistoryCrypto())
        #expect(try await store.sealPlainDictations() == 1)
        await store.compact()
        #expect(try await store.recentDictations().map(\.text) == ["older words"])
    }
}
