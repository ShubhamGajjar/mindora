import Foundation
import Synchronization

/// Your Obsidian vault and Mindora's one main folder in it (PLAN.md §10).
public struct Vault: Sendable, Equatable {
    public var root: URL
    public var mainFolder: String

    public init(root: URL, mainFolder: String = "Mindora") {
        self.root = root
        self.mainFolder = Self.cleanFolder(mainFolder) ?? "Mindora"
    }

    /// The configured vault, or nil when none is chosen.
    public init?(_ config: MindoraConfig.Vault) {
        guard let path = config.path, !path.isEmpty else { return nil }
        self.init(root: URL(filePath: path, directoryHint: .isDirectory), mainFolder: config.mainFolder)
    }

    /// Obsidian keeps a vault's settings in `.obsidian/`; a folder without it hasn't been opened as a vault.
    public var isObsidianVault: Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: root.appending(path: ".obsidian").path, isDirectory: &isFolder) && isFolder.boolValue
    }

    public var mainFolderURL: URL { root.appending(path: mainFolder, directoryHint: .isDirectory) }

    /// The file for a vault-relative path such as `Mindora/Meetings/…/note.md`.
    /// Nil for a path that's absolute or climbs out of the vault with `..`.
    public func url(for relativePath: String) -> URL? {
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !relativePath.hasPrefix("/"), !parts.isEmpty,
            parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { return nil }
        return root.appending(path: relativePath)
    }

    /// What stops Mindora from writing here, in plain words; empty when it's ready.
    public func problems() -> [String] {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isFolder) else {
            return ["The vault folder \(root.path) doesn't exist."]
        }
        guard isFolder.boolValue else { return ["\(root.path) isn't a folder."] }
        var problems: [String] = []
        if !FileManager.default.isWritableFile(atPath: root.path) {
            problems.append("Mindora can't write to \(root.path).")
        }
        if FileManager.default.fileExists(atPath: mainFolderURL.path, isDirectory: &isFolder), !isFolder.boolValue {
            problems.append("\(mainFolder) in the vault is a file, not a folder.")
        }
        return problems
    }

    /// Things that work but could be better, in plain words.
    public func warnings() -> [String] {
        guard !isObsidianVault else { return [] }
        if let enclosing = Self.enclosingVault(of: root) {
            return ["This folder is inside the vault at \(enclosing.path). Choose that folder instead, so links to Mindora's notes work."]
        }
        return ["This folder hasn't been opened in Obsidian yet. Open it as a vault there, so links to Mindora's notes work."]
    }

    /// The nearest folder above `url` that is an Obsidian vault, for a folder picked inside one.
    public static func enclosingVault(of url: URL) -> URL? {
        var path = url.path
        while true {
            let parent = (path as NSString).deletingLastPathComponent
            guard !parent.isEmpty, parent != path else { return nil }
            path = parent
            let folder = URL(filePath: path, directoryHint: .isDirectory)
            if Vault(root: folder).isObsidianVault { return folder }
        }
    }

    /// A main folder setting as a plain relative path ("Mindora", "Areas/Mindora"); nil when nothing usable is left.
    public static func cleanFolder(_ folder: String) -> String? {
        let parts = folder.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != "." }
        guard !parts.isEmpty, !parts.contains(".."), !parts.contains(where: { $0.hasPrefix(".") }) else { return nil }
        return parts.joined(separator: "/")
    }

    /// `name` made safe as a note's file name: characters Obsidian won't allow in names
    /// (`* " \ / < > : | ?`) or in links (`# ^ [ ] |`) become spaces, and leading dots go,
    /// since those files would be hidden.
    public static func safeFileName(_ name: String, limit: Int = 120) -> String {
        let forbidden = Set("*\"\\/<>:|?#^[]")
        let spaced = String(name.map { forbidden.contains($0) || $0.isNewline ? " " : $0 })
        var cleaned = spaced.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        cleaned = String(cleaned.prefix(limit)).trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return cleaned.isEmpty ? "Untitled" : cleaned
    }

    /// The note under `folder` (vault-relative; "" for the whole vault) whose frontmatter `id` is
    /// `id`, for a note you moved or renamed.
    /// A note found once is remembered (the note-id index): the next lookup checks that file first,
    /// and walks the folder only when it moved again or its `id` changed. Every walk also records
    /// the ids it reads on the way, so other moved notes are found without a walk of their own.
    public func note(withID id: String, under folder: String) -> URL? {
        guard let start = folder.isEmpty ? root : url(for: folder) else { return nil }
        let prefix = start.standardizedFileURL.path + "/"
        if let known = Self.noteIndex.withLock({ $0[Self.indexKey(root, id)] }), known.standardizedFileURL.path.hasPrefix(prefix),
            Self.hasID(id, known)
        {
            return known
        }
        guard let files = FileManager.default.enumerator(at: start, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return nil }
        var seen: [String: URL] = [:]
        defer { if !seen.isEmpty { Self.noteIndex.withLock { index in for (key, url) in seen { index[key] = url } } } }
        for case let url as URL in files where url.pathExtension.lowercased() == "md" {
            guard let found = Self.idLine(in: Self.head(url)) else { continue }
            seen[Self.indexKey(root, found)] = url
            // Quoted ids ("mtg_1") count too: the plain-text check missed them.
            if found == id, let text = try? String(contentsOf: url, encoding: .utf8), FrontMatter.read(text)?.text("id") == id {
                return url
            }
        }
        return nil
    }

    /// Notes by vault and `id`, as last found.
    private static let noteIndex = Mutex<[String: URL]>([:])

    private static func indexKey(_ root: URL, _ id: String) -> String { root.standardizedFileURL.path + "#" + id }

    /// The note's first 4 KB, where its frontmatter is.
    private static func head(_ url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 4_096)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// The `id:` in a note's frontmatter, from its head; nil without frontmatter or an id.
    static func idLine(in head: String) -> String? {
        guard head.hasPrefix("---") else { return nil }
        for line in head.split(separator: "\n").dropFirst() {
            if line.hasPrefix("---") { return nil }
            if line.hasPrefix("id:") {
                let value = line.dropFirst(3).trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    /// Whether the note at `url` still exists and still has `id`.
    private static func hasID(_ id: String, _ url: URL) -> Bool {
        guard idLine(in: head(url)) == id, let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return FrontMatter.read(text)?.text("id") == id
    }

    /// Every note name in the vault (file name without `.md`) with how many notes share it,
    /// for deciding when a short link is unambiguous. Skips hidden folders such as `.obsidian` and `.trash`.
    public func noteNameCounts() -> [String: Int] {
        var counts: [String: Int] = [:]
        guard let files = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return counts }
        for case let url as URL in files where url.pathExtension.lowercased() == "md" {
            counts[url.deletingPathExtension().lastPathComponent, default: 0] += 1
        }
        return counts
    }
}

/// The vault as `vault.status` and Settings show it.
public struct VaultStatus: Codable, Sendable, Equatable {
    public var path: String?
    public var mainFolder: String
    /// Mindora can write notes here.
    public var ready: Bool
    public var problems: [String]
    public var warnings: [String]
    /// Set when the chosen folder is inside a vault rather than its root.
    public var enclosingVault: String?
    /// Only the vault's settings; never note contents.
    public var conventions: VaultConventions?

    public static func check(_ config: MindoraConfig.Vault) -> VaultStatus {
        guard let vault = Vault(config) else {
            return VaultStatus(
                path: nil, mainFolder: config.mainFolder, ready: false, problems: ["No vault chosen yet."], warnings: [],
                enclosingVault: nil, conventions: nil)
        }
        let problems = vault.problems()
        let enclosing = vault.isObsidianVault ? nil : Vault.enclosingVault(of: vault.root)
        return VaultStatus(
            path: vault.root.path, mainFolder: vault.mainFolder, ready: problems.isEmpty, problems: problems,
            warnings: problems.isEmpty ? vault.warnings() : [], enclosingVault: enclosing?.path,
            conventions: problems.isEmpty && vault.isObsidianVault ? VaultConventions.read(vault: vault.root) : nil)
    }
}

/// Links that open notes in Obsidian.
public enum ObsidianLink {
    /// `obsidian://open?path=<absolute path>`, which opens the note in whichever vault holds it.
    public static func open(_ file: URL) -> URL? {
        // `&`, `=`, `+` and `#` would end the value early, so they're encoded too.
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+#?")
        guard let path = file.path.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "obsidian://open?path=\(path)")
    }

    /// `obsidian://open?vault=<name>`: Obsidian knows a vault by its folder's name.
    public static func openVault(_ root: URL) -> URL? {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+#?")
        guard let name = root.lastPathComponent.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "obsidian://open?vault=\(name)")
    }
}
