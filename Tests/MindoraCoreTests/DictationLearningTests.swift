import Foundation
import Synchronization
import Testing
@testable import MindoraCore

@Suite struct CorrectionLearnerTests {
    @Test func namesAndBrandsAreSpellings() {
        let fixes = CorrectionLearner.corrections(
            inserted: "Ask mindora to update the github issue", field: "Notes: Ask Mindora to update the GitHub issue. Thanks")
        #expect(fixes.map(\.write) == ["Mindora", "GitHub"])
        #expect(fixes.map(\.heard) == ["mindora", "github"])
    }

    @Test func grammarAndRewritesArentLearned() {
        // "their" → "there": a grammar edit.
        #expect(CorrectionLearner.corrections(inserted: "put it over their now", field: "put it over there now").isEmpty)
        // Most words changed: a rewrite.
        #expect(CorrectionLearner.corrections(inserted: "send me the file today", field: "please share the doc tomorrow").isEmpty)
        // Untouched.
        #expect(CorrectionLearner.corrections(inserted: "all good here", field: "Status: all good here").isEmpty)
        // Sentence-start capitals aren't names.
        #expect(!CorrectionLearner.looksLikeSpelling(heard: "review", written: "Review", sentenceStart: true))
        #expect(CorrectionLearner.looksLikeSpelling(heard: "thursday", written: "Thursday"))  // Mid-sentence: a name.
        #expect(CorrectionLearner.corrections(inserted: "review it now please", field: "Done. Review it now please").isEmpty)
        // A long technical word a letter off is.
        #expect(CorrectionLearner.looksLikeSpelling(heard: "cubernetes", written: "kubernetes"))
        #expect(CorrectionLearner.looksLikeSpelling(heard: "gpt4", written: "GPT-4"))  // A product's spelling.
        #expect(CorrectionLearner.looksLikeSpelling(heard: "mac os", written: "macOS") == false)
    }

    @Test func numbersQuotesAndPunctuationArentSpellings() {
        #expect(!CorrectionLearner.looksLikeSpelling(heard: "2024", written: "2025"))
        #expect(!CorrectionLearner.looksLikeSpelling(heard: "3:30", written: "4:30"))
        #expect(!CorrectionLearner.looksLikeSpelling(heard: "email", written: "e-mail"))
        // Notes curls the apostrophe: no correction.
        #expect(CorrectionLearner.corrections(inserted: "it doesn't matter now", field: "it doesn’t matter now").isEmpty)
    }

    @Test func oddTextDoesntCrash() {
        #expect(CorrectionLearner.corrections(inserted: "", field: "x").isEmpty)
        #expect(CorrectionLearner.corrections(inserted: "नमस्ते दोस्तों", field: "नमस्ते दोस्तो").isEmpty)
        #expect(CorrectionLearner.corrections(inserted: "hi 👋 there", field: "").isEmpty)
    }

    @Test func aFixSeenTwiceBecomesAnEntry() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-learn-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let config = try ConfigStore(url: folder.appending(path: "config.json"))
        try await config.update { $0.dictation.dictionary = [DictionaryEntry(heard: "priya", write: "Priya S.")] }
        let learner = CorrectionLearner(config: config, file: folder.appending(path: "learning.json"), delays: [.zero], sleep: { _ in })
        let target = InsertionTarget(bundleID: "com.apple.TextEdit")
        let field = Mutex("Ask Mindora and Priya about it")
        for _ in 0..<2 {
            await learner.observe(inserted: "Ask mindora and priya about it", raw: "", target: target, fieldText: { field.withLock { $0 } })
            try await Task.sleep(for: .milliseconds(100))
        }
        let dictionary = await config.config.dictation.dictionary
        #expect(dictionary.contains(DictionaryEntry(heard: "mindora", write: "Mindora", learned: true)))
        // Your own entry for "priya" stays as you wrote it.
        #expect(dictionary.filter { $0.heard.lowercased() == "priya" } == [DictionaryEntry(heard: "priya", write: "Priya S.")])
    }

    @Test func secureAndUnreadableFieldsAreSkipped() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-learn-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let config = try ConfigStore(url: folder.appending(path: "config.json"))
        let learner = CorrectionLearner(config: config, file: folder.appending(path: "learning.json"), delays: [.zero], sleep: { _ in })
        await learner.observe(inserted: "ask mindora now", raw: "", target: InsertionTarget(isSecure: true), fieldText: { "ask Mindora now" })
        await learner.observe(inserted: "ask mindora now", raw: "", target: InsertionTarget(), fieldText: { nil })
        try await Task.sleep(for: .milliseconds(100))
        #expect(await learner.pendingCount == 0)
    }
}

@Suite struct VoiceNoteTests {
    func setup() async throws -> (vault: URL, notes: VaultVoiceNotes, config: ConfigStore) {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-voice-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let config = try ConfigStore(url: vault.appending(path: ".mindora-test/config.json"))
        try await config.update { [path = vault.path] in $0.vault.path = path }
        let notes = VaultVoiceNotes(config: config, writer: VaultWriter(), convert: { from, to in
            try FileManager.default.copyItem(at: from, to: to)  // Stands in for the AAC conversion.
        }, timeZone: TimeZone(identifier: "UTC")!)
        return (vault, notes, config)
    }

    @Test func savesTheNoteWithItsRecording() async throws {
        let (vault, notes, _) = try await setup()
        defer { try? FileManager.default.removeItem(at: vault) }
        let recording = vault.appending(path: "voice.caf")
        try Data("audio".utf8).write(to: recording)
        let date = Date(timeIntervalSince1970: 1_797_417_000)  // 2026-12-16 10:30 UTC.
        let saved = try await notes.save(text: "Call the bank about the card.", recording: recording, at: date)
        #expect(saved.place == "Inbox")
        #expect(saved.note.path.hasSuffix("Mindora/Inbox/2026-12-16 1030 Voice note.md"))
        let text = try String(contentsOf: saved.note, encoding: .utf8)
        #expect(text.hasPrefix("---\ntype: voice-note\ncreated: 2026-12-16T10:30:00\nsource: mindora\n---\n"))
        #expect(text.contains("Call the bank about the card.\n\n![[Mindora/Inbox/_assets/2026-12-16 1030 Voice note.m4a]]"))
        #expect(FileManager.default.fileExists(atPath: vault.appending(path: "Mindora/Inbox/_assets/2026-12-16 1030 Voice note.m4a").path))
        #expect(!FileManager.default.fileExists(atPath: recording.path))  // Moved into the vault.
        // The same minute again: a free name.
        let second = try await notes.save(text: "Second.", recording: nil, at: date)
        #expect(second.note.lastPathComponent == "2026-12-16 1030 Voice note 2.md")
    }

    @Test func aFailedConversionStillSavesTheNote() async throws {
        let (vault, _, config) = try await setup()
        defer { try? FileManager.default.removeItem(at: vault) }
        let notes = VaultVoiceNotes(config: config, writer: VaultWriter(), convert: { _, _ in throw MCPToolError("no codec") })
        let recording = vault.appending(path: "voice.caf")
        try Data("audio".utf8).write(to: recording)
        let saved = try await notes.save(text: "Kept anyway.", recording: recording, at: Date())
        let text = try String(contentsOf: saved.note, encoding: .utf8)
        #expect(text.contains("Kept anyway.") && !text.contains("![["))
        #expect(FileManager.default.fileExists(atPath: recording.path))  // Kept for a later look.
    }

    @Test func withoutAVaultItSaysSo() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-voice-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let config = try ConfigStore(url: folder.appending(path: "config.json"))
        let notes = VaultVoiceNotes(config: config, writer: VaultWriter(), convert: { _, _ in })
        await #expect(throws: VaultVoiceNotes.Failure.noVault) { _ = try await notes.save(text: "x", recording: nil, at: Date()) }
    }
}
