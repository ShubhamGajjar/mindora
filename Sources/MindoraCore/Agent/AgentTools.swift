import Foundation

// M4.1 part C: the first tools. Reading the vault and meetings, a line in today's daily note
// (undoable), and asking you a question. See `docs/specs/M4.1.md`.

public struct AgentToolError: Error, Equatable, CustomStringConvertible {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// Builds the agent's tools from what Mindora has: the vault, the vault writer and the meetings.
public struct AgentToolbox: Sendable {
    /// The vault and the agent's settings now (nil vault: none chosen); read on every call.
    public typealias Settings = @Sendable () async -> (vault: Vault?, agent: MindoraConfig.Agent, meetingsAllowCloud: Bool)

    let settings: Settings
    let writer: VaultWriter
    let meetings: MeetingTools?
    let clock: @Sendable () -> Date
    let timeZone: TimeZone

    public init(
        settings: @escaping Settings, writer: VaultWriter, meetings: MeetingTools? = nil, clock: @escaping @Sendable () -> Date = Date.init,
        timeZone: TimeZone = .current
    ) {
        self.settings = settings
        self.writer = writer
        self.meetings = meetings
        self.clock = clock
        self.timeZone = timeZone
    }

    public func tools() -> [AgentTool] {
        [vaultSearch(), vaultRead(), dailyNoteAppend(), askUser()] + meetingTools()
    }

    // MARK: Vault

    /// The vault, the folder the agent may read (the main folder, or the whole vault), and
    /// whether Mindora's own notes must stay on this Mac (`meetings.allowCloud` off: they hold
    /// meeting summaries and what people said).
    func readableVault() async throws -> (vault: Vault, scope: URL, mindoraIsLocal: Bool) {
        let now = await settings()
        guard let vault = now.vault, FileManager.default.fileExists(atPath: vault.root.path) else {
            throw AgentToolError("No vault is chosen, or its folder isn't there.")
        }
        return (vault, now.agent.wholeVault ? vault.root : vault.mainFolderURL, !now.meetingsAllowCloud)
    }

    /// True for a vault-relative path inside Mindora's main folder.
    static func inMainFolder(_ path: String, of vault: Vault) -> Bool {
        path.hasPrefix(vault.mainFolder + "/")
    }

    func vaultSearch() -> AgentTool {
        AgentTool(
            name: "vault_search",
            description: "Finds notes in the person's Obsidian vault whose name or text holds all the words of the query. Gives each note's path (for vault_read) and a snippet.",
            parameters: JSONValue.schema([
                "query": JSONValue.property("string", "Words to find"),
                "limit": JSONValue.property("number", "Most notes to return (default 10, at most 30)"),
            ], required: ["query"]),
            risk: .read
        ) { arguments, _ in
            let query = arguments["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !query.isEmpty else { throw AgentToolError("query is empty") }
            let limit = arguments["limit"]?.clampedInt(1...30) ?? 10
            let (vault, scope, mindoraIsLocal) = try await readableVault()
            let hits = await Task.detached { VaultSearch.search(query, in: scope, root: vault.root, limit: limit) }.value
            if hits.isEmpty { return ToolResult(text: "No notes match \"\(query)\".") }
            // Snippets are notes' text: other people's words may be in them (review fix).
            return ToolResult(
                text: hits.map { "- \($0.path)\($0.snippet.isEmpty ? "" : ": \($0.snippet)")" }.joined(separator: "\n"), untrusted: true,
                localOnly: mindoraIsLocal && hits.contains { Self.inMainFolder($0.path, of: vault) })
        }
    }

    func vaultRead() -> AgentTool {
        AgentTool(
            name: "vault_read",
            description: "Reads one note from the person's Obsidian vault, by its path from vault_search (vault-relative, ending in .md).",
            parameters: JSONValue.schema(["path": JSONValue.property("string", "The note's vault-relative path")], required: ["path"]),
            risk: .read
        ) { arguments, _ in
            let path = arguments["path"]?.stringValue ?? ""
            let (vault, scope, mindoraIsLocal) = try await readableVault()
            guard let url = VaultSearch.readable(path, vault: vault, scope: scope) else {
                throw AgentToolError("\(path) isn't a note the agent may read (a vault-relative .md path inside \(scope == vault.root ? "the vault" : vault.mainFolder)).")
            }
            guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
                throw AgentToolError("\(path) couldn't be read.")
            }
            // A note may hold someone else's words (a meeting, a clipped page), and Mindora's notes
            // stay on this Mac while meetings do (review fix).
            return ToolResult(
                text: text.isEmpty ? "(the note is empty)" : text, untrusted: true,
                localOnly: mindoraIsLocal && Self.inMainFolder(path, of: vault))
        }
    }

    // MARK: Daily note

    func dailyNoteAppend() -> AgentTool {
        AgentTool(
            name: "daily_note_append",
            description: "Adds one line to the end of today's daily note in the person's vault (their own daily note when Obsidian's daily notes are on and today's exists; Mindora's otherwise). Can be undone.",
            parameters: JSONValue.schema(["text": JSONValue.property("string", "The line, such as \"- [ ] Call Priya about the budget\"")], required: ["text"]),
            risk: .write
        ) { arguments, _ in
            let line = DailyNote.oneLine(arguments["text"]?.stringValue ?? "")
            guard !line.isEmpty else { throw AgentToolError("text is empty") }
            guard let vault = await settings().vault, vault.problems().isEmpty else {
                throw AgentToolError("No vault is chosen, or Mindora can't write to it.")
            }
            let daily = DailyNote(vault: vault, writer: writer, timeZone: timeZone)
            let target = daily.noteForTool(on: clock())
            let marked = try await daily.append(line, to: target.url, date: clock())
            return ToolResult(
                text: "Added to \(target.path).",
                undo: { try await daily.remove(marked, from: target.url) },
                undoSummary: "remove the line added to \(target.path)")
        }
    }

    // MARK: Asking you

    func askUser() -> AgentTool {
        AgentTool(
            name: "ask_user",
            description: "Asks the person a short question and waits for their typed answer. Use it when the task is unclear or a choice is theirs to make.",
            parameters: JSONValue.schema(["question": JSONValue.property("string", "The question")], required: ["question"]),
            risk: .read
        ) { arguments, context in
            let question = (arguments["question"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !question.isEmpty else { throw AgentToolError("question is empty") }
            let request = ApprovalRequest(
                kind: .question, runID: context.runID, tool: "ask_user", arguments: arguments.compactJSON, risk: .read,
                reason: "Mindora asks", question: String(question.prefix(1_000)))
            switch await context.broker.ask(request, announce: { context.emit(.approvalNeeded(request)) }) {
            case .text(let answer): return ToolResult(text: answer.isEmpty ? "(an empty answer)" : answer)
            case .once, .session, .always: return ToolResult(text: "(the person said yes)")
            case .deny: return ToolResult(text: "The person didn't answer.")
            }
        }
    }

    // MARK: Meetings

    /// Meeting tools to read, renamed for the agent. Transcripts are other people's words
    /// (untrusted), and stay on this Mac unless `meetings.allowCloud` is on.
    static let meetingToolNames: [(mcp: String, agent: String)] = [
        ("search", "meetings_search"), ("list_meetings", "meetings_list"), ("get_meeting", "meeting_get"), ("get_transcript", "meeting_transcript"),
    ]

    func meetingTools() -> [AgentTool] {
        guard let meetings else { return [] }
        let read = Dictionary(meetings.readTools().map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let settings = settings
        return Self.meetingToolNames.compactMap { names in
            guard let tool = read[names.mcp] else { return nil }
            return AgentTool(name: names.agent, description: tool.description, parameters: tool.inputSchema, risk: .read) { arguments, _ in
                guard case .object(let object) = arguments else { throw AgentToolError("arguments must be an object") }
                let text = try await tool.handler(object)
                return ToolResult(text: text, untrusted: true, localOnly: !(await settings().meetingsAllowCloud))
            }
        }
    }
}

// MARK: - Vault search

enum VaultSearch {
    struct Hit: Equatable {
        var path: String
        var snippet: String
        var score: Int
    }

    /// The most notes looked at, and the largest one read, so a huge vault can't stall a run.
    static let maxNotes = 5_000
    static let maxBytes = 1 << 20
    static let deadline: TimeInterval = 2

    /// Notes under `scope` whose name or text holds every word of `query`, best first: names that
    /// match, then the most matches. Paths are relative to `root`.
    static func search(_ query: String, in scope: URL, root: URL, limit: Int) -> [Hit] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty, let files = FileManager.default.enumerator(
            at: scope, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return [] }
        let started = Date()
        var hits: [Hit] = []
        var seen = 0
        let rootPath = root.standardizedFileURL.path
        for case let url as URL in files {
            guard url.pathExtension.lowercased() == "md" else { continue }
            seen += 1
            if seen > maxNotes || Date().timeIntervalSince(started) > deadline { break }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true, (values?.fileSize ?? 0) <= maxBytes else { continue }
            let name = url.deletingPathExtension().lastPathComponent.lowercased()
            guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else { continue }
            let lower = text.lowercased()
            guard words.allSatisfy({ name.contains($0) || lower.contains($0) }) else { continue }
            let inName = words.filter { name.contains($0) }.count
            let count = words.reduce(0) { $0 + lower.components(separatedBy: $1).count - 1 }
            var path = url.standardizedFileURL.path
            if path.hasPrefix(rootPath + "/") { path.removeFirst(rootPath.count + 1) }
            hits.append(Hit(path: path, snippet: snippet(text, word: words.first { lower.contains($0) }), score: inName * 1_000 + min(count, 999)))
        }
        return Array(hits.sorted { $0.score != $1.score ? $0.score > $1.score : $0.path < $1.path }.prefix(limit))
    }

    /// About 160 characters around the first match, on one line.
    static func snippet(_ text: String, word: String?) -> String {
        guard let word, let range = text.range(of: word, options: .caseInsensitive) else { return "" }
        let start = text.index(range.lowerBound, offsetBy: -80, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: 80, limitedBy: text.endIndex) ?? text.endIndex
        let piece = text[start..<end].split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return (start > text.startIndex ? "…" : "") + piece + (end < text.endIndex ? "…" : "")
    }

    /// The file for a vault-relative note path the agent may read: a `.md` file inside `scope`,
    /// even after symlinks are followed. Nil otherwise.
    static func readable(_ path: String, vault: Vault, scope: URL) -> URL? {
        guard path.lowercased().hasSuffix(".md"), let url = vault.url(for: path) else { return nil }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        let inside = scope.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolved.hasPrefix(inside.hasSuffix("/") ? inside : inside + "/") else { return nil }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isFolder), !isFolder.boolValue else { return nil }
        return URL(filePath: resolved)
    }
}

// MARK: - Daily note

/// Today's daily note: the tool's lines, and the agent's log of changes.
public struct DailyNote: Sendable {
    public let vault: Vault
    public let writer: VaultWriter
    public let timeZone: TimeZone

    public init(vault: Vault, writer: VaultWriter, timeZone: TimeZone = .current) {
        self.vault = vault
        self.writer = writer
        self.timeZone = timeZone
    }

    /// The heading the agent's log goes under.
    public static let logHeading = "## Agent actions"

    /// Mindora's own daily note: `<main folder>/Daily/2026/2026-12-18.md` (PLAN.md §10).
    public func mindoraNote(on date: Date) -> (url: URL, path: String) {
        let parts = Calendar.dateParts(of: date, in: timeZone)
        let path = "\(vault.mainFolder)/Daily/\(parts.year)/\(parts.day).md"
        return (vault.root.appending(path: path), path)
    }

    /// Where the tool's line goes: your own daily note when Obsidian's daily notes are on and
    /// today's exists (Mindora never creates it, so your template still applies), Mindora's otherwise.
    public func noteForTool(on date: Date) -> (url: URL, path: String) {
        let conventions = VaultConventions.read(vault: vault.root)
        if conventions.dailyNotes.enabled {
            let path = conventions.dailyNotePath(for: date, timeZone: timeZone)
            if let url = vault.url(for: path), FileManager.default.fileExists(atPath: url.path) { return (url, path) }
        }
        return mindoraNote(on: date)
    }

    /// One line of at most 500 characters: line breaks become spaces.
    public static func oneLine(_ text: String) -> String {
        String(text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces).prefix(500))
    }

    /// Appends `line` before Mindora's log section (or at the end), making Mindora's note when it's
    /// missing. Returns the line as written, for `remove`.
    @discardableResult
    public func append(_ line: String, to url: URL, date: Date) async throws -> String {
        let title = Calendar.dateParts(of: date, in: timeZone).day
        try await writer.update(url) { existing in
            var lines = (existing ?? Self.newNote(title: title, date: date, timeZone: timeZone)).components(separatedBy: "\n")
            while lines.last == "" { lines.removeLast() }
            if let log = lines.lastIndex(of: Self.logHeading) {
                var at = log
                while at > 0, lines[at - 1].isEmpty { at -= 1 }
                lines.insert(line, at: at)
            } else {
                lines.append(line)
            }
            return lines.joined(separator: "\n") + "\n"
        }
        return line
    }

    /// Removes the last copy of `line` (outside the log). Throws when it's gone or was edited.
    public func remove(_ line: String, from url: URL) async throws {
        let gone = AgentToolError("the line was changed or removed, so it was left alone")
        try await writer.update(url) { existing in
            guard let existing else { throw gone }
            var lines = existing.components(separatedBy: "\n")
            let end = lines.lastIndex(of: Self.logHeading) ?? lines.count
            guard let index = lines[..<end].lastIndex(of: line) else { throw gone }
            lines.remove(at: index)
            return lines.joined(separator: "\n")
        }
    }

    /// Adds `entry` to the log section of Mindora's note for `date`.
    public func log(_ entry: String, at date: Date) async throws {
        let (url, _) = mindoraNote(on: date)
        let title = Calendar.dateParts(of: date, in: timeZone).day
        let line = "- \(Self.time(date, in: timeZone)) \(Self.oneLine(entry))"
        try await writer.update(url) { existing in
            var text = existing ?? Self.newNote(title: title, date: date, timeZone: timeZone)
            while text.hasSuffix("\n\n") { text.removeLast() }
            if !text.hasSuffix("\n") { text += "\n" }
            if !text.components(separatedBy: "\n").contains(Self.logHeading) { text += "\n\(Self.logHeading)\n\n" }
            return text + line + "\n"
        }
    }

    static func newNote(title: String, date: Date, timeZone: TimeZone) -> String {
        var frontMatter = FrontMatter()
        frontMatter.set("type", .text("daily"))
        frontMatter.set("date", .raw(title))
        frontMatter.set("source", .text("mindora"))
        return frontMatter.rendered() + "\n\n# \(title)\n"
    }

    static func time(_ date: Date, in timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
}

// MARK: - The audit log

/// Keeps every call in the store (`agent_action`) and, for writes and beyond, a line in Mindora's
/// daily note when `agent.logToDailyNote` is on.
public struct AgentAuditLog: AgentAuditing {
    public typealias Settings = @Sendable () async -> (vault: Vault?, logToDailyNote: Bool)

    let store: Store
    let settings: Settings
    let writer: VaultWriter
    let timeZone: TimeZone
    let clock: @Sendable () -> Date

    public init(
        store: Store, writer: VaultWriter, timeZone: TimeZone = .current, clock: @escaping @Sendable () -> Date = Date.init, settings: @escaping Settings
    ) {
        self.store = store
        self.writer = writer
        self.timeZone = timeZone
        self.clock = clock
        self.settings = settings
    }

    /// Written from a task of its own: the database refuses writes from a cancelled task, and a
    /// stopped run's last calls must still be logged (review fix).
    @discardableResult
    public func record(_ action: AgentAction) async -> Int64? {
        await Task.detached { [self] in
            let id = try? await store.recordAgentAction(action)
            if action.risk >= .write {
                let outcome = action.outcome == .ran ? "" : " (\(action.outcome.rawValue))"
                await note("\(action.tool)\(outcome): \(String(action.arguments.prefix(160)))", at: action.at)
            }
            return id
        }.value
    }

    public func markUndone(_ id: Int64) async {
        await Task.detached { [self] in
            guard let action = try? await store.markAgentActionUndone(id) else { return }
            await note("undid \(action.tool): \(String(action.arguments.prefix(160)))", at: clock())
        }.value
    }

    private func note(_ entry: String, at date: Date) async {
        let now = await settings()
        guard now.logToDailyNote, let vault = now.vault, vault.problems().isEmpty else { return }
        try? await DailyNote(vault: vault, writer: writer, timeZone: timeZone).log(entry, at: date)
    }
}
