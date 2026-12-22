import Foundation
import Testing
@testable import MindoraCore

@Suite struct HubTests {
    func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "mindora-hub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func theShelfKeepsFilesAcrossLaunches() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appending(path: "a.pdf"), b = dir.appending(path: "b.txt")
        try Data("a".utf8).write(to: a)
        try Data("b".utf8).write(to: b)
        let file = dir.appending(path: "shelf.json")
        let store = ShelfStore(file: file)
        let items = await store.add([a, b, a, dir.appending(path: "missing.txt")])
        #expect(items.map(\.name) == ["a.pdf", "b.txt"])  // No duplicates, no missing files.
        #expect(await ShelfStore(file: file).items.count == 2)  // Kept.
        try FileManager.default.removeItem(at: b)
        #expect(await ShelfStore(file: file).items.map(\.name) == ["a.pdf"])  // A deleted file leaves.
        let left = await store.remove(items[0].id)
        #expect(left.map(\.name) == ["b.txt"])
    }

    @Test func addingToTheVaultCopiesIntoInboxUnderAFreeName() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "report.pdf")
        try Data("x".utf8).write(to: file)
        let vault = try #require(Vault(MindoraConfig.Vault(path: dir.appending(path: "vault").path)))
        try FileManager.default.createDirectory(at: vault.root, withIntermediateDirectories: true)
        let first = try ShelfStore.addToVault(ShelfItem(path: file.path), vault: vault)
        let second = try ShelfStore.addToVault(ShelfItem(path: file.path), vault: vault)
        #expect(first.path.hasSuffix("Mindora/Inbox/report.pdf"))
        #expect(second.lastPathComponent == "report 2.pdf")
        #expect(FileManager.default.fileExists(atPath: file.path))  // Copied, not moved.
    }

    @Test func nowPlayingProgressAndNames() {
        let track = NowPlaying(app: "com.spotify.client", title: "Song", duration: 200, position: 50, isPlaying: true)
        #expect(track.progress == 0.25 && track.appName == "Spotify")
        #expect(NowPlaying(app: "com.apple.Music", title: "x", isPlaying: false).progress == nil)
    }

    @Test func quickNotesNeedARecording() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        #expect(await fixture.service.addQuickNote("ask about budget") == false)  // Nothing recording.
    }
}
