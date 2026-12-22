import Foundation
import GRDB
import Testing
@testable import MindoraCore

@Suite struct StoreTests {
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    func meeting(_ id: String = "mtg_A") -> StoredMeeting {
        StoredMeeting(id: id, app: "teams", start: start, folder: "/tmp/\(id)")
    }

    @Test func roundTripsMeetingsAndTheirSummaries() async throws {
        let store = try Store.inMemory()
        var saved = meeting()
        try await store.save(saved)
        saved.status = .summarized
        saved.summary = MeetingSummary(title: "Sync", summary: "Short.", decisions: ["Ship"], actionItems: [])
        try await store.save(saved)
        #expect(try await store.meeting(id: "mtg_A") == saved)
        #expect(try await store.recentMeetings().map(\.id) == ["mtg_A"])
    }

    @Test func keepsEchoesButLeavesThemOutByDefault() async throws {
        let store = try Store.inMemory()
        try await store.save(meeting())
        let them = TranscriptSegment(speaker: .them, start: 10, end: 14, text: "We should ship on Friday.")
        let echo = TranscriptSegment(speaker: .me, start: 10.1, end: 14.1, text: "we should ship on friday")
        let reply = TranscriptSegment(speaker: .me, start: 15, end: 16, text: "Sounds good.")
        for segment in [echo, them, reply] {
            try await store.append(segment, to: "mtg_A")
        }
        try await store.markEchoes(of: "mtg_A")
        #expect(try await store.segments(of: "mtg_A") == [them, reply])
        #expect(try await store.segments(of: "mtg_A", includingEchoes: true).count == 3)
    }

    @Test func searchesTranscriptsByWordPrefix() async throws {
        let store = try Store.inMemory()
        try await store.save(meeting())
        try await store.append(TranscriptSegment(speaker: .them, start: 1, end: 2, text: "The budget was approved."), to: "mtg_A")
        try await store.append(TranscriptSegment(speaker: .me, start: 3, end: 4, text: "Great news."), to: "mtg_A")
        let hits = try await store.search("budg appr")
        #expect(hits.map(\.segment.text) == ["The budget was approved."])
        #expect(hits.first?.meetingID == "mtg_A")
        #expect(try await store.search("").isEmpty)
    }

    @Test func deletingAMeetingDeletesItsLines() async throws {
        let store = try Store.inMemory()
        try await store.save(meeting())
        try await store.append(TranscriptSegment(speaker: .me, start: 1, end: 2, text: "Hello"), to: "mtg_A")
        try await store.deleteMeeting(id: "mtg_A")
        #expect(try await store.meeting(id: "mtg_A") == nil)
        #expect(try await store.segments(of: "mtg_A", includingEchoes: true).isEmpty)
        #expect(try await store.search("hello").isEmpty)
    }

    @Test func opensAFileDatabaseTwice() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-db-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "mindora.db")
        try await Store(url: url).save(meeting())
        #expect(try await Store(url: url).meeting(id: "mtg_A") != nil)  // Migrations don't re-run or fail.
    }
}

@Suite struct HistoryPruningTests {
    /// Q5: old usage rows and finished jobs go; recent ones and queued jobs stay.
    @Test func prunesOnlyWhatsPastItsUse() async throws {
        let store = try Store.inMemory()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = now.addingTimeInterval(-400 * 86_400)
        try await store.writer.write { db in
            try db.execute(sql: "INSERT INTO usage (at, provider, model, purpose, durationMs, ok) VALUES (?, 'ollama', 'm', 'chat', 1, 1)", arguments: [old])
            try db.execute(sql: "INSERT INTO usage (at, provider, model, purpose, durationMs, ok) VALUES (?, 'ollama', 'm', 'chat', 1, 1)", arguments: [now])
        }
        let done = try await store.insert(StoredJob(
            id: nil, kind: "x", payload: "", state: .done, attempts: 1, runAfter: old, lastError: nil, createdAt: old, updatedAt: old))
        let waiting = try await store.insert(StoredJob(
            id: nil, kind: "x", payload: "", state: .queued, attempts: 0, runAfter: old, lastError: nil, createdAt: old, updatedAt: old))
        let removed = try await store.pruneHistory(now: now)
        #expect(removed == 2)
        let jobs = try await store.jobs()
        #expect(!jobs.contains { $0.id == done.id } && jobs.contains { $0.id == waiting.id })
        #expect(try await store.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM usage") } == 1)
    }
}

@Suite struct ConfigStoreTests {
    /// Q5: keys this version doesn't know survive a save; a setting cleared to nothing stays cleared.
    @Test func savesKeepUnknownKeysButNotClearedSettings() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "mindora-config-\(UUID().uuidString)/config.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let json = #"{"futureSection": {"x": 1}, "models": {"routing": "auto", "pinned": {"provider": "ollama", "model": "m"}, "futureKey": true}}"#
        try Data(json.utf8).write(to: url)
        let store = try ConfigStore(url: url)
        try await store.update { $0.models.pinned = nil }
        let saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect((saved["futureSection"] as? [String: Any])?["x"] as? Int == 1)
        let models = try #require(saved["models"] as? [String: Any])
        #expect(models["futureKey"] as? Bool == true)
        #expect(models["pinned"] == nil)  // Cleared, not brought back from the old file.
        #expect(models["routing"] as? String == "auto")
    }

    func url() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "mindora-config-\(UUID().uuidString)/config.json")
    }

    @Test func startsFromDefaultsAndSaves() async throws {
        let url = url()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try ConfigStore(url: url)
        #expect(await store.config == MindoraConfig())
        try await store.update { $0.vault.path = "/Users/me/Vault" }
        let reopened = try ConfigStore(url: url)
        #expect(await reopened.config.vault.path == "/Users/me/Vault")
    }

    @Test func importsLegacySettingsOnlyWhenThereIsNoFile() async throws {
        let url = url()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let legacy = MindoraConfig(vault: .init(path: "/Old/Vault"))
        #expect(await (try ConfigStore(url: url) { legacy }).config.vault.path == "/Old/Vault")
        let newer = MindoraConfig(vault: .init(path: "/Other"))
        #expect(await (try ConfigStore(url: url) { newer }).config.vault.path == "/Old/Vault")
    }

    @Test func carriesOverM02ModelSettings() throws {
        let old = Data(#"{"models": {"server": "ollama", "model": "gemma4:26b"}}"#.utf8)
        let config = try JSONDecoder().decode(MindoraConfig.self, from: old)
        #expect(config.models.preferredLocal == ModelChoice(provider: .ollama, model: "gemma4:26b"))
        #expect(config.models.routing == .localOnly)
    }

    @Test func keepsTheRestWhenOneValueIsWrong() throws {
        let text = #"{"vault": {"path": "/V"}, "models": {"routing": "local-only", "pinned": "ollama/gemma4:26b"}, "meetings": {"allowCloud": "yes", "voiceProcessing": true}}"#
        let config = try JSONDecoder().decode(MindoraConfig.self, from: Data(text.utf8))
        #expect(config.vault.path == "/V")
        #expect(config.models.routing == .localOnly)  // Unreadable, so the default.
        #expect(config.models.pinned == ModelChoice(provider: .ollama, model: "gemma4:26b"))
        #expect(config.meetings.allowCloud == false)
        #expect(config.meetings.voiceProcessing == true)
    }

    @Test func writesModelChoicesAsProviderSlashModel() throws {
        let choice = ModelChoice(provider: .lmStudio, model: "qwen/qwen3.6-35b-a3b")
        let data = try JSONEncoder().encode(choice)
        #expect(try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? String == "lmStudio/qwen/qwen3.6-35b-a3b")
        #expect(try JSONDecoder().decode(ModelChoice.self, from: data) == choice)
        let object = Data(#"{"provider": "ollama", "model": "gemma4:26b"}"#.utf8)
        #expect(try JSONDecoder().decode(ModelChoice.self, from: object) == ModelChoice(provider: .ollama, model: "gemma4:26b"))
        let slashed = ModelChoice(provider: .custom("lab/gpu"), model: "m")  // Ambiguous as text, so kept as an object.
        #expect(try JSONDecoder().decode(ModelChoice.self, from: JSONEncoder().encode(slashed)) == slashed)
    }

    @Test func fillsInKeysMissingFromTheFile() throws {
        let partial = Data(#"{"vault": {"path": "/V"}, "meetings": {}}"#.utf8)
        let config = try JSONDecoder().decode(MindoraConfig.self, from: partial)
        #expect(config.vault.mainFolder == "Mindora")
        #expect(config.meetings.app == "teams")
        #expect(config.models.routing == .localOnly)
        #expect(config.meetings.allowCloud == false)
    }

    @Test func announcesChanges() async throws {
        let url = url()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try ConfigStore(url: url)
        var iterator = await store.changes().makeAsyncIterator()
        #expect(await iterator.next()?.models.preferredLocal == nil)
        try await store.update { $0.models.preferredLocal = ModelChoice(provider: .ollama, model: "gemma4:26b") }
        #expect(await iterator.next()?.models.preferredLocal?.model == "gemma4:26b")
    }
}
