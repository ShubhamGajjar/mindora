import Foundation

/// `chats.save`'s params: the whole conversation so far. `path` is what the last save returned.
public struct ChatSaveParams: Codable, Sendable {
    public struct Message: Codable, Sendable, Equatable {
        public var role: String
        public var content: String
        /// The model that wrote an assistant message, as "provider/model".
        public var model: String?

        public init(role: String, content: String, model: String? = nil) {
            self.role = role
            self.content = content
            self.model = model
        }
    }

    public var id: String?
    public var path: String?
    public var title: String?
    public var messages: [Message]

    public init(id: String? = nil, path: String? = nil, title: String? = nil, messages: [Message]) {
        self.id = id
        self.path = path
        self.title = title
        self.messages = messages
    }
}

public struct ChatSaveResult: Codable, Sendable, Equatable {
    public var id: String
    public var path: String
}

/// Chats from the terminal UI, saved in `Mindora/Chats/YYYY/MM/` (PLAN.md §10). The
/// conversation sits in a `chat` region, so anything you write around it is kept.
public struct ChatNotebook: Sendable {
    public enum ChatError: Error, Equatable, CustomStringConvertible {
        case nothingToSave
        case vaultMissing(String)
        case noFreeName(String)
        case keptYourEdits(String)

        public var description: String {
            switch self {
            case .nothingToSave: "the chat has no messages yet"
            case .vaultMissing(let path): "the vault folder \(path) isn't there; choose it again in Settings → Vault"
            case .noFreeName(let path): "couldn't find a free name for \(path)"
            case .keptYourEdits(let path): "you edited the conversation in \(path), so Mindora no longer updates it; /new starts a fresh chat"
            }
        }
    }

    public var vault: Vault
    public var writer: VaultWriter
    public var clock: @Sendable () -> Date
    public var timeZone: TimeZone

    public init(vault: Vault, writer: VaultWriter, clock: @escaping @Sendable () -> Date = Date.init, timeZone: TimeZone = .current) {
        self.vault = vault
        self.writer = writer
        self.clock = clock
        self.timeZone = timeZone
    }

    /// Writes the chat: a new note the first time, then only its `chat` region and `models`.
    public func save(_ params: ChatSaveParams) async throws -> ChatSaveResult {
        guard !params.messages.isEmpty else { throw ChatError.nothingToSave }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: vault.root.path, isDirectory: &isFolder), isFolder.boolValue else {
            throw ChatError.vaultMissing(vault.root.path)
        }
        let id = params.id ?? Self.makeID(at: clock())
        let url = try url(for: params, id: id)
        let body = Self.body(params.messages)
        var seen = Set<String>()
        let models = params.messages.compactMap(\.model).filter { seen.insert($0).inserted }
        let title = params.title ?? Self.title(params.messages)
        let start = clock()
        let timeZone = timeZone
        try await writer.update(url) { existing in
            guard let existing else {
                var frontMatter = FrontMatter()
                frontMatter.set("type", .text("chat"))
                frontMatter.set("id", .text(id))
                frontMatter.set("title", .text(title))
                frontMatter.set("start", .raw(MeetingNote.dateTime(start, in: timeZone)))
                frontMatter.set("models", .list(models))
                return frontMatter.rendered() + "\n\n" + ManagedRegion.wrap("chat", body) + "\n"
            }
            let regions = try ManagedRegion.update(existing, [("chat", body)])
            if regions.outcomes["chat"] == .keptYourEdits { throw ChatError.keptYourEdits(url.path) }
            return FrontMatter.update(regions.text) { frontMatter in
                if frontMatter.value("models") != nil { frontMatter.set("models", .list(models)) }
            } ?? regions.text
        }
        return ChatSaveResult(id: id, path: url.path)
    }

    /// The chat's note: where the last save put it, or found by its `id`, else a new free name.
    private func url(for params: ChatSaveParams, id: String) throws -> URL {
        // A path from the client counts only if it really is a chat note: under <main>/Chats once resolved.
        let chats = vault.mainFolderURL.appending(path: "Chats").resolvingSymlinksInPath().standardizedFileURL.path + "/"
        if let path = params.path {
            let resolved = URL(filePath: path).resolvingSymlinksInPath().standardizedFileURL
            if resolved.path.hasPrefix(chats), FileManager.default.fileExists(atPath: resolved.path) { return resolved }
        }
        if params.id != nil, let found = vault.note(withID: id, under: "\(vault.mainFolder)/Chats") { return found }
        let parts = Calendar.dateParts(of: clock(), in: timeZone)
        let name = Vault.safeFileName(params.title ?? Self.title(params.messages), limit: 60)
        let base = "\(vault.mainFolder)/Chats/\(parts.year)/\(parts.month)/\(parts.day) \(parts.time) \(name)"
        for number in 1...99 {
            guard let url = vault.url(for: base + (number == 1 ? "" : " \(number)") + ".md") else { break }
            if !FileManager.default.fileExists(atPath: url.path) { return url }
        }
        throw ChatError.noFreeName(base)
    }

    /// The conversation as Markdown: a bold speaker line, then the message.
    static func body(_ messages: [ChatSaveParams.Message]) -> String {
        messages.filter { $0.role != "system" }.map { message in
            let speaker = message.role == "user" ? "**You**" : "**Mindora**" + (message.model.map { " · \($0)" } ?? "")
            return speaker + "\n" + escapingMarkers(message.content.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        .joined(separator: "\n\n")
    }

    /// A message line that looks like a region marker would end the region early, so it gets a zero-width space.
    static func escapingMarkers(_ text: String) -> String { ManagedRegion.escapingMarkers(text) }

    /// The first words of your first message.
    static func title(_ messages: [ChatSaveParams.Message]) -> String {
        let first = messages.first { $0.role == "user" }?.content ?? "Chat"
        let words = first.split(whereSeparator: \.isWhitespace).prefix(6).joined(separator: " ")
        return words.isEmpty ? "Chat" : words
    }

    /// "chat_" plus a time-sortable code, like meeting IDs.
    public static func makeID(at date: Date = Date()) -> String {
        "chat_" + MeetingNote.makeID(at: date).dropFirst(4)
    }
}
