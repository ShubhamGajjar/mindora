import Foundation

/// Where the agent's file tools may reach (M4.2): inside your home folder, never `~/Library`,
/// hidden files and folders, or your vault (which the vault tools reach through `VaultWriter`).
/// Paths are resolved, symlinks included, before they're checked.
public struct AgentPaths: Sendable {
    public var home: URL
    /// Folders the tools never touch (the vault).
    public var blocked: [URL]

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, blocked: [URL] = []) {
        self.home = home
        self.blocked = blocked
    }

    public struct Refusal: Error, Equatable, CustomStringConvertible {
        public var description: String
        init(_ description: String) { self.description = description }
    }

    /// The file a path names: `~/Downloads/x.pdf`, an absolute path, or one relative to your home.
    /// Throws when the policy refuses it; it needn't exist.
    public func resolve(_ path: String) throws -> URL {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = Self.resolved(try url(for: trimmed))
        try check(resolved, as: trimmed)
        return resolved
    }

    /// The path as given, unresolved: `~/…`, absolute, or relative to your home.
    func url(for trimmed: String) throws -> URL {
        guard !trimmed.isEmpty else { throw Refusal("no path given") }
        if trimmed == "~" { return home }
        if trimmed.hasPrefix("~/") { return home.appending(path: String(trimmed.dropFirst(2))) }
        if trimmed.hasPrefix("/") { return URL(filePath: trimmed) }
        return home.appending(path: trimmed)
    }

    /// The policy's checks on a resolved path. Compared without case (review fix): a Mac's disk
    /// usually ignores it, so "~/library" is ~/Library.
    func check(_ resolved: URL, as given: String) throws {
        let path = resolved.path.lowercased()
        let root = Self.resolved(home).path.lowercased()
        guard path == root || path.hasPrefix(root + "/") else {
            throw Refusal("\(given) is outside your home folder")
        }
        let parts = path.dropFirst(root.count).split(separator: "/")
        if parts.first == "library" { throw Refusal("\(given) is in ~/Library, which the agent doesn't touch") }
        if parts.contains(where: { $0.hasPrefix(".") }) { throw Refusal("\(given) is hidden, which the agent doesn't touch") }
        for folder in blockedPaths where path == folder || path.hasPrefix(folder + "/") {
            throw Refusal("\(given) is in your vault: the vault tools read and write notes there")
        }
    }

    /// The blocked folders, resolved and lowercased.
    var blockedPaths: [String] { blocked.map { Self.resolved($0).path.lowercased() } }

    /// An existing file or folder that may be copied or zipped whole: not your home folder (which
    /// holds ~/Library and hidden folders) nor a folder holding your vault (review fix).
    public func whole(_ path: String) throws -> URL {
        let url = try existing(path)
        try checkWhole(url, as: path)
        return url
    }

    func checkWhole(_ url: URL, as given: String) throws {
        let path = Self.resolved(url).path.lowercased()
        if path == Self.resolved(home).path.lowercased() { throw Refusal("\(given) is your whole home folder") }
        if blockedPaths.contains(where: { $0.hasPrefix(path + "/") }) { throw Refusal("\(given) holds your vault") }
    }

    /// `resolve`, and it must exist.
    public func existing(_ path: String) throws -> URL {
        let url = try resolve(path)
        guard FileManager.default.fileExists(atPath: url.path) else { throw Refusal("\(path) doesn't exist") }
        return url
    }

    /// An existing file or folder that may be moved, renamed or trashed: not your home folder, one
    /// of its top-level folders (Documents, Downloads…), or a folder holding your vault. A symlink
    /// is the link itself, never what it points to (review fix: trashing a link to a folder trashed
    /// the folder).
    public func movable(_ path: String) throws -> URL {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let given = try url(for: trimmed).standardizedFileURL
        guard given.path != "/" else { throw Refusal("\(trimmed) can't be moved") }
        let url = Self.resolved(given.deletingLastPathComponent()).appending(path: given.lastPathComponent)
        try check(url, as: trimmed)
        // Whether the item itself (a link not followed) is there.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { throw Refusal("\(trimmed) doesn't exist") }
        try checkWhole(url, as: trimmed)
        let isFolder = (attributes[.type] as? FileAttributeType) == .typeDirectory
        if isFolder, url.deletingLastPathComponent().path.lowercased() == Self.resolved(home).path.lowercased() {
            throw Refusal("\(trimmed) is one of your home folder's main folders, which the agent doesn't move or trash")
        }
        return url
    }

    /// An existing folder.
    public func folder(_ path: String) throws -> URL {
        let url = try existing(path)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue else {
            throw Refusal("\(path) isn't a folder")
        }
        return url
    }

    /// `~/…` for a path in your home, for the model and for you.
    public func display(_ url: URL) -> String {
        let root = Self.resolved(home).path
        let path = Self.resolved(url).path
        if path == root { return "~" }
        return path.hasPrefix(root + "/") ? "~" + path.dropFirst(root.count) : path
    }

    /// `url`, or "name 2.ext", "name 3.ext"… when it's taken (or in `taken`).
    public static func freeName(for url: URL, taken: Set<String> = []) -> URL {
        func free(_ candidate: URL) -> Bool {
            !FileManager.default.fileExists(atPath: candidate.path) && !taken.contains(candidate.standardizedFileURL.path)
        }
        if free(url) { return url }
        let folder = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        for number in 2...10_000 {
            let name = ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)"
            let candidate = folder.appending(path: name)
            if free(candidate) { return candidate }
        }
        return folder.appending(path: "\(base) \(UUID().uuidString.prefix(6))\(ext.isEmpty ? "" : "." + ext)")
    }

    /// Symlinks resolved, also when the last parts don't exist yet.
    static func resolved(_ url: URL) -> URL {
        var existing = url.standardizedFileURL
        var tail: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            tail.insert(existing.lastPathComponent, at: 0)
            existing = existing.deletingLastPathComponent()
        }
        var result = existing.resolvingSymlinksInPath()
        for part in tail { result = result.appending(path: part) }
        return result.standardizedFileURL
    }
}
