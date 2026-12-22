import Foundation

public enum NoteWriter {
    /// Writes `text` to `url` atomically: a temporary file, then a rename, so
    /// Obsidian and sync tools never see half a note. Creates missing folders.
    /// For files Mindora alone owns; notes in the vault go through `VaultWriter`.
    public static func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: .atomic)
    }
}

/// The one way Mindora changes notes in your vault (PLAN.md §4.4):
/// 1. read the note;
/// 2. transform it;
/// 3. write a hidden temp file beside it;
/// 4. swap it in, keeping the note's creation date.
///
/// Updates to a note run one at a time. If the note changes while Mindora is writing,
/// by you, Obsidian or a sync tool, the write is dropped and the update re-applied to
/// the new text, so nothing you wrote is overwritten.
public actor VaultWriter {
    /// Gets the note's text (nil if it doesn't exist yet) and returns the new text, or nil to leave it.
    public typealias Transform = @Sendable (String?) throws -> String?

    public enum WriteError: Error, Equatable, CustomStringConvertible {
        case keptChanging(String)
        case notUTF8(String)

        public var description: String {
            switch self {
            case .keptChanging(let path): "\(path) kept changing while Mindora tried to update it"
            case .notUTF8(let path): "\(path) isn't UTF-8 text, so Mindora won't rewrite it"
            }
        }
    }

    private let beforeSwap: (@Sendable (URL) -> Void)?

    /// `beforeSwap` runs between writing the temp file and swapping it in; tests use it to change the note meanwhile.
    public init(beforeSwap: (@Sendable (URL) -> Void)? = nil) {
        self.beforeSwap = beforeSwap
    }

    /// Applies `transform` and writes the result. Returns what the file holds afterwards.
    @discardableResult
    public func update(_ url: URL, _ transform: Transform) throws -> String? {
        for _ in 0..<3 {
            let before = try Self.snapshot(url)
            guard let text = try transform(before?.text), text != before?.text else { return before?.text }
            let temp = try Self.writeTemporary(text, beside: url)
            beforeSwap?(url)
            guard Self.stamp(url) == before?.stamp else {
                try? FileManager.default.removeItem(at: temp)
                continue  // Changed meanwhile: apply the update to the new text.
            }
            do {
                if before == nil {
                    try FileManager.default.moveItem(at: temp, to: url)
                } else {
                    _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
                }
            } catch {
                try? FileManager.default.removeItem(at: temp)
                throw error
            }
            return text
        }
        throw WriteError.keptChanging(url.path)
    }

    private struct Snapshot {
        var text: String
        var stamp: Stamp
    }

    private struct Stamp: Equatable {
        var modified: Date?
        var size: Int64?
    }

    /// The note and its modification stamp, read so the stamp belongs to the text. Nil when
    /// there's no note. A note that isn't valid UTF-8 is refused: decoding it loosely would
    /// turn your characters into replacement marks on the next write.
    private static func snapshot(_ url: URL) throws -> Snapshot? {
        for _ in 0..<3 {
            guard let first = stamp(url) else { return nil }
            let data = try Data(contentsOf: url)
            guard stamp(url) == first else { continue }
            guard let text = String(data: data, encoding: .utf8) else { throw WriteError.notUTF8(url.path) }
            return Snapshot(text: text, stamp: first)
        }
        throw WriteError.keptChanging(url.path)
    }

    /// Read fresh each time: URL resource values are cached, file attributes aren't.
    private static func stamp(_ url: URL) -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return Stamp(modified: attributes[.modificationDate] as? Date, size: (attributes[.size] as? NSNumber)?.int64Value)
    }

    /// A hidden file next to the note, which Obsidian ignores.
    private static func writeTemporary(_ text: String, beside url: URL) throws -> URL {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let temp = folder.appending(path: ".\(url.lastPathComponent).mindora-\(UUID().uuidString.prefix(8)).tmp")
        try Data(text.utf8).write(to: temp)
        return temp
    }
}
