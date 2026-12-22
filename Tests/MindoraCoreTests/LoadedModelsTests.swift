import Foundation
import Testing
@testable import MindoraCore

@Suite("Loaded models and the vault inventory")
struct LoadedModelsTests {
    @Test func ollamaPsGivesNamesAndSizes() {
        let json = #"{"models":[{"name":"gemma4:26b","model":"gemma4:26b","size":17179869184,"size_vram":17179869184},{"model":"qwen3:4b","size":3000}]}"#
        let models = LoadedModels.parseOllama(Data(json.utf8))
        #expect(models == [
            LoadedModel(provider: .ollama, name: "gemma4:26b", bytes: 17_179_869_184),
            LoadedModel(provider: .ollama, name: "qwen3:4b", bytes: 3000),
        ])
        #expect(LoadedModels.totalBytes(models) == 17_179_872_184)
        #expect(LoadedModels.parseOllama(Data(#"{"models":[]}"#.utf8)).isEmpty)
        #expect(LoadedModels.parseOllama(Data("not json".utf8)).isEmpty)
    }

    @Test func lmStudioCountsLoadedInstancesOnly() {
        let json = #"{"models":[{"key":"qwen/qwen3-4b","size_bytes":2500000000,"loaded_instances":[{"id":"qwen/qwen3-4b"}]},{"key":"idle","size_bytes":9,"loaded_instances":[]}]}"#
        #expect(LoadedModels.parseLMStudio(Data(json.utf8)) == [LoadedModel(provider: .lmStudio, name: "qwen/qwen3-4b", bytes: 2_500_000_000)])
        #expect(LoadedModels.parseLMStudio(Data(#"{"data":[]}"#.utf8)) == nil)  // Not the v1 shape: try v0.
        let legacy = #"{"data":[{"id":"a","state":"loaded"},{"id":"b","state":"not-loaded"}]}"#
        #expect(LoadedModels.parseLMStudioLegacy(Data(legacy.utf8)) == [LoadedModel(provider: .lmStudio, name: "a", bytes: nil)])
        #expect(LoadedModels.totalBytes(LoadedModels.parseLMStudioLegacy(Data(legacy.utf8))) == 0)
    }

    @Test func inventoryCountsWhatMindoraKeeps() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "vault-inventory-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = Vault(root: root, mainFolder: "Areas/Mindora")
        #expect(VaultInventory.count(vault).mainFolderExists == false)

        func write(_ path: String, bytes: Int = 1) throws {
            let url = vault.mainFolderURL.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 0, count: bytes).write(to: url)
        }
        try write("Meetings/2026/12/2026-12-15 1000 Weekly sync.md")
        try write("Meetings/2026/12/2026-12-16 1100 Standup.md")
        try write("Meetings/_assets/mtg_1/slide-1.png", bytes: 100)
        try write("Meetings/_assets/mtg_1/recording.m4a", bytes: 900)
        try write("Meetings/_assets/mtg_1/notes.md", bytes: 5)  // An asset, not a meeting note.
        try write("People/Priya Sharma.md")
        try write("People/Arjun Mehta.md")
        try write("People/photos/priya.jpg")  // Not a person note.
        try write("Templates/Meeting/Standup.md")
        try write("Chats/2026-12-17 Ideas.md")
        try write("Inbox/report.pdf")
        try write("Inbox/.DS_Store")  // Hidden.
        try write("Loose note.md")  // Outside the folders Mindora keeps.

        let inventory = VaultInventory.count(vault)
        #expect(inventory.mainFolderExists)
        #expect(inventory.meetingNotes == 2)
        #expect(inventory.peopleNotes == 2)
        #expect(inventory.templates == 1)
        #expect(inventory.chats == 1)
        #expect(inventory.inboxFiles == 1)
        #expect(inventory.assetFiles == 3)
        #expect(inventory.assetBytes == 1_005)
    }
}
