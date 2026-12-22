import Foundation

/// `People/<Name>.md` in the vault (M1.4): created the first time someone is named, never
/// rewritten afterwards, since it's yours to fill in. Their meetings show as backlinks, because
/// each meeting note links the people who spoke.
public struct PeopleNotes: Sendable {
    public let vault: Vault
    public let writer: VaultWriter

    public init(vault: Vault, writer: VaultWriter) {
        self.vault = vault
        self.writer = writer
    }

    public static let folder = "People"

    /// The note's file name and the link to it, for a person's name.
    public static func fileName(for name: String) -> String { Vault.safeFileName(name) }

    /// `[[Name]]`, or `[[File|Name]]` when the name had characters a file name can't hold.
    public static func link(to name: String) -> String {
        let file = fileName(for: name)
        return file == name ? "[[\(name)]]" : "[[\(file)|\(name)]]"
    }

    public static func markdown(for person: StoredPerson) -> String {
        var lines = ["---", "id: per_\(person.id ?? 0)", "type: person", "aliases: []"]
        if let email = person.email { lines.append("email: \(email)") }
        lines += ["---", "", "# \(person.name)", "", "Meetings with \(person.name) are listed under Backlinks.", ""]
        return lines.joined(separator: "\n")
    }

    /// The person's note, created if it isn't there yet. An existing note is left alone, even one
    /// you moved or renamed (found by its stored path or its `id`). Off the caller's actor (Q4):
    /// finding a moved note walks the whole vault, and on the meeting service that held up the
    /// next recording's start.
    @concurrent public func ensure(_ person: StoredPerson) async throws -> URL {
        if let path = person.notePath, FileManager.default.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
        if let id = person.id, let moved = vault.note(withID: "per_\(id)", under: "") { return moved }
        let folder = vault.mainFolderURL.appending(path: Self.folder, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: Self.fileName(for: person.name) + ".md")
        let text = Self.markdown(for: person)
        try await writer.update(url) { existing in existing == nil ? text : nil }
        return url
    }
}
