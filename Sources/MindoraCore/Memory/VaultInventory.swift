import Foundation

/// What Mindora keeps in the vault's main folder, counted from file names and sizes only: no
/// note is opened. For the main window's Vault section.
public struct VaultInventory: Sendable, Equatable {
    /// `Meetings/**/*.md`, outside `Meetings/_assets`.
    public var meetingNotes = 0
    /// `People/*.md`.
    public var peopleNotes = 0
    /// `Templates/**/*.md` (your meeting templates).
    public var templates = 0
    /// `Chats/**/*.md`, chats saved from the terminal.
    public var chats = 0
    /// Files in `Inbox/`, such as the notch shelf's "Add to vault".
    public var inboxFiles = 0
    /// `Meetings/_assets/**`: slides and recordings.
    public var assetFiles = 0
    public var assetBytes: Int64 = 0
    /// Whether the main folder exists yet (Mindora creates it with the first note).
    public var mainFolderExists = false

    public init() {}

    /// Counts `vault`'s main folder. Skips hidden files and folders (`.obsidian`, `.trash`).
    public static func count(_ vault: Vault) -> VaultInventory {
        var inventory = VaultInventory()
        let root = vault.mainFolderURL.resolvingSymlinksInPath().standardizedFileURL
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isFolder), isFolder.boolValue else { return inventory }
        inventory.mainFolderExists = true
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let files = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return inventory }
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        for case let url as URL in files {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard path.hasPrefix(prefix) else { continue }
            let parts = path.dropFirst(prefix.count).split(separator: "/").map(String.init)
            inventory.add(parts, bytes: Int64(values.fileSize ?? 0))
        }
        return inventory
    }

    /// Files a path (its components under the main folder) under the right count.
    mutating func add(_ parts: [String], bytes: Int64) {
        guard parts.count > 1, let top = parts.first else { return }
        let isNote = parts.last?.lowercased().hasSuffix(".md") == true
        switch top {
        case "Meetings":
            if parts[1] == "_assets" {
                assetFiles += 1
                assetBytes += bytes
            } else if isNote {
                meetingNotes += 1
            }
        case PeopleNotes.folder where isNote && parts.count == 2:
            peopleNotes += 1
        case "Templates" where isNote:
            templates += 1
        case "Chats" where isNote:
            chats += 1
        case "Inbox":
            inboxFiles += 1
        default:
            break
        }
    }
}

