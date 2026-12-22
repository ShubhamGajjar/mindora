import Foundation
import Testing
@testable import MindoraCore

@Suite struct ShelfTransferTests {
    @Test func movesAndCopiesUnderFreeNames() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "mindora-shelf-\(UUID().uuidString)")
        let source = root.appending(path: "src"), target = root.appending(path: "dst")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["Report.pdf", "notes.txt"] { try Data(name.utf8).write(to: source.appending(path: name)) }
        try Data("old".utf8).write(to: target.appending(path: "Report.pdf"))

        let store = ShelfStore(file: root.appending(path: "shelf.json"))
        let items = await store.add([source.appending(path: "Report.pdf"), source.appending(path: "notes.txt")])

        let copied = try ShelfStore.transfer(items, to: target, move: false)
        #expect(Set(copied.values.map(\.lastPathComponent)) == ["Report 2.pdf", "notes.txt"])
        #expect(FileManager.default.fileExists(atPath: source.appending(path: "Report.pdf").path))  // A copy leaves the original.

        let moved = try ShelfStore.transfer(items, to: target, move: true)
        #expect(Set(moved.values.map(\.lastPathComponent)) == ["Report 3.pdf", "notes 2.txt"])
        #expect(!FileManager.default.fileExists(atPath: source.appending(path: "Report.pdf").path))
        let shelf = await store.moved(moved)
        #expect(shelf.map(\.id) == items.map(\.id))  // Same items, same order, new places.
        #expect(shelf.allSatisfy { $0.path.hasPrefix(target.standardizedFileURL.path) })
        #expect(await store.remove(ids: Set(items.map(\.id))).isEmpty)
    }
}
