import Foundation

/// A file kept on the notch's shelf (M1.8): a reference, not a copy.
public struct ShelfItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var path: String
    public var added: Date

    public init(id: String = UUID().uuidString, path: String, added: Date = Date()) {
        self.id = id
        self.path = path
        self.added = added
    }

    public var url: URL { URL(fileURLWithPath: path) }
    public var name: String { url.lastPathComponent }
}

/// What dragging a file out of the shelf does where it lands (`shell.shelfDragOut`; the user's ask,
/// 2026-12-22). Move lets Finder move the file (on the same disk; another disk gets a copy) and
/// takes it off the shelf; Copy never moves the original. Apps and browsers take a copy either way.
public enum ShelfDragOut: String, Codable, Sendable, CaseIterable {
    case move, copy

    public var displayName: String {
        switch self {
        case .move: "Move"
        case .copy: "Copy"
        }
    }
}

/// The shelf's files, kept across launches in a JSON file (`shelf.json`).
public actor ShelfStore {
    public static let limit = 50
    let file: URL
    public private(set) var items: [ShelfItem]

    public init(file: URL) {
        self.file = file
        let saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([ShelfItem].self, from: $0) } ?? []
        // A file moved or deleted since leaves the shelf.
        items = saved.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Adds the files that exist and aren't on the shelf yet, newest first. Returns the shelf.
    @discardableResult
    public func add(_ urls: [URL]) -> [ShelfItem] {
        // In the order dropped, ahead of what's already there.
        var fresh: [ShelfItem] = []
        for url in urls where url.isFileURL && FileManager.default.fileExists(atPath: url.path) {
            let path = url.standardizedFileURL.path
            guard !items.contains(where: { $0.path == path }), !fresh.contains(where: { $0.path == path }) else { continue }
            fresh.append(ShelfItem(path: path))
        }
        items = Array((fresh + items).prefix(Self.limit))
        save()
        return items
    }

    @discardableResult
    public func remove(_ id: String) -> [ShelfItem] {
        items.removeAll { $0.id == id }
        save()
        return items
    }

    /// Drops files that are no longer there (moved or deleted since). Returns the shelf.
    @discardableResult
    public func pruneMissing() -> [ShelfItem] {
        let kept = items.filter { FileManager.default.fileExists(atPath: $0.path) }
        if kept.count != items.count {
            items = kept
            save()
        }
        return items
    }

    @discardableResult
    public func clear() -> [ShelfItem] {
        items = []
        save()
        return items
    }

    @discardableResult
    public func remove(ids: Set<String>) -> [ShelfItem] {
        items.removeAll { ids.contains($0.id) }
        save()
        return items
    }

    /// Points moved files at where they went, keeping their place on the shelf.
    @discardableResult
    public func moved(_ moves: [String: URL]) -> [ShelfItem] {
        items = items.map { item in
            guard let url = moves[item.id] else { return item }
            return ShelfItem(id: item.id, path: url.standardizedFileURL.path, added: item.added)
        }
        save()
        return items
    }

    /// Moves or copies shelf files into `folder`, each under a free name ("Report 2.pdf" when
    /// "Report.pdf" is there). Returns where each item went, by id; stops at the first failure,
    /// so what's already done is still reported by the error's `done`.
    public static func transfer(_ items: [ShelfItem], to folder: URL, move: Bool) throws(TransferError) -> [String: URL] {
        var done: [String: URL] = [:]
        for item in items {
            let target = freeName(for: item.url, in: folder)
            do {
                if move { try FileManager.default.moveItem(at: item.url, to: target) } else { try FileManager.default.copyItem(at: item.url, to: target) }
            } catch {
                throw TransferError(name: item.name, reason: error.localizedDescription, done: done)
            }
            done[item.id] = target
        }
        return done
    }

    public struct TransferError: Error {
        public var name: String
        public var reason: String
        public var done: [String: URL]
    }

    /// `folder/<name>`, numbered while that's taken.
    static func freeName(for url: URL, in folder: URL) -> URL {
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var target = folder.appending(path: url.lastPathComponent)
        var n = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = folder.appending(path: ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return target
    }

    /// Copies a shelf file into the vault's `<main folder>/Inbox/`, under a free name. Returns where it went.
    public static func addToVault(_ item: ShelfItem, vault: Vault) throws -> URL {
        let inbox = vault.mainFolderURL.appending(path: "Inbox", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let target = freeName(for: item.url, in: inbox)
        try FileManager.default.copyItem(at: item.url, to: target)
        return target
    }

    private func save() {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(items).write(to: file, options: .atomic)
    }
}
