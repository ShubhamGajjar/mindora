import Foundation

// M4.3: the agent's knowledge tools. Searching your notes, meetings and documents with a citation
// for every result, and adding documents (indexed, with a note in the vault's Documents folder).

public struct KnowledgeTools: Sendable {
    let index: KnowledgeIndex
    let convert: any AgentConverting
    let writer: VaultWriter
    let settings: @Sendable () async -> (vault: Vault?, meetingsAllowCloud: Bool)
    let paths: @Sendable () async -> AgentPaths
    let clock: @Sendable () -> Date
    let timeZone: TimeZone

    public init(
        index: KnowledgeIndex, convert: any AgentConverting, writer: VaultWriter, settings: @escaping @Sendable () async -> (vault: Vault?, meetingsAllowCloud: Bool),
        paths: @escaping @Sendable () async -> AgentPaths, clock: @escaping @Sendable () -> Date = Date.init, timeZone: TimeZone = .current
    ) {
        self.index = index
        self.convert = convert
        self.writer = writer
        self.settings = settings
        self.paths = paths
        self.clock = clock
        self.timeZone = timeZone
    }

    public func tools() -> [AgentTool] { [search(), addDocuments()] }

    static let kindNames: [String: KnowledgeSource.Kind] = ["notes": .note, "note": .note, "meetings": .meeting, "meeting": .meeting, "documents": .document, "document": .document]

    func search() -> AgentTool {
        let index = index
        let settings = settings
        let timeZone = timeZone
        return AgentTool(
            name: "knowledge_search",
            description: "Searches the person's notes, meeting transcripts and added documents by meaning and by words. Each result has a number and a citation; cite them in your answer as [1], [2].",
            parameters: .schema([
                "query": .property("string", "What to find: a question or words"),
                "limit": .property("number", "Most results (default 8, at most 20)"),
                "kinds": .object([
                    "type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Only these: notes, meetings, documents"),
                ]),
            ], required: ["query"]),
            risk: .read
        ) { arguments, _ in
            let query = try MacTools.string(arguments, "query")
            var kinds: Set<KnowledgeSource.Kind>?
            if case .array(let names)? = arguments["kinds"] {
                let picked = names.compactMap { $0.stringValue.flatMap { Self.kindNames[$0.lowercased()] } }
                if !picked.isEmpty { kinds = Set(picked) }
            }
            let hits = try await index.search(query, limit: arguments["limit"]?.clampedInt(1...20) ?? 8, kinds: kinds)
            guard !hits.isEmpty else { return ToolResult(text: "Nothing in the notes, meetings or documents matches \"\(query)\".") }
            let text = hits.enumerated().map { number, hit in
                "[\(number + 1)] \(hit.citation(timeZone: timeZone))\n\(String(hit.text.prefix(900)))"
            }.joined(separator: "\n\n") + "\n\nCite these as [1], [2]… with their names."
            // Meetings, and Mindora's own notes (meeting summaries), stay on this Mac while meetings do.
            let now = await settings()
            let mainFolder = now.vault.map { $0.mainFolder + "/" }
            let local = !now.meetingsAllowCloud && hits.contains { hit in
                hit.source.kind == .meeting || (hit.source.kind == .note && mainFolder.map { hit.source.location.hasPrefix($0) } == true)
            }
            return ToolResult(text: text, untrusted: true, localOnly: local)
        }
    }

    func addDocuments() -> AgentTool {
        let index = index
        let convert = convert
        let writer = writer
        let settings = settings
        let paths = paths
        let clock = clock
        let timeZone = timeZone
        return AgentTool(
            name: "documents_add",
            description: "Adds documents (PDF, DOCX, PPTX, XLSX, text, images) to the person's knowledge: indexed for knowledge_search, with a note for each in the vault's Mindora/Documents/<collection> folder. Give a summary to put in the note when adding one document. Can be undone.",
            parameters: .schema([
                "paths": MacTools.pathList, "collection": .property("string", "A folder for them under Documents (default Inbox)"),
                "summary": .property("string", "A summary for the note, when adding one document (optional)"),
            ], required: ["paths"]),
            risk: .write
        ) { arguments, _ in
            let policy = await paths()
            let files = try MacTools.strings(arguments, "paths", max: 20).map { try policy.existing($0) }
            for file in files {
                var isFolder: ObjCBool = false
                if FileManager.default.fileExists(atPath: file.path, isDirectory: &isFolder), isFolder.boolValue {
                    throw AgentToolError("\(policy.display(file)) is a folder: give its files")
                }
            }
            guard let vault = await settings().vault, vault.problems().isEmpty else { throw AgentToolError("No vault is chosen, or Mindora can't write to it.") }
            let collection = Vault.cleanFolder(arguments["collection"]?.stringValue ?? "").map { Vault.safeFileName($0) } ?? "Inbox"
            let summary = files.count == 1 ? arguments["summary"]?.stringValue : nil
            var added: [(id: String, note: URL)] = []
            var lines: [String] = []
            do {
                for file in files {
                    // Once is enough: a second add would share the first's index entry (review fix).
                    if let existing = await index.existingDocumentNote(file, vault: vault) {
                        throw AgentToolError("\(policy.display(file)) is already in your knowledge, with the note \(existing)")
                    }
                    let read = try await convert.extractPages(from: file)
                    let text = read.pages.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { throw AgentToolError("\(policy.display(file)) has no text Mindora can read") }
                    let title = file.deletingPathExtension().lastPathComponent
                    let folder = "\(vault.mainFolder)/Documents/\(collection)"
                    let note = AgentPaths.freeName(for: vault.root.appending(path: "\(folder)/\(Vault.safeFileName(title)).md"))
                    let notePath = "\(folder)/\(note.lastPathComponent)"
                    let content = Self.note(
                        title: title, file: file, pages: read.pages.count, unit: read.unit, collection: collection, summary: summary, excerpt: text,
                        date: clock(), timeZone: timeZone)
                    try await writer.update(note) { existing in existing ?? content }
                    // Taken back with the rest if indexing it fails (review fix: its note stayed).
                    added.append(("doc:" + file.path, note))
                    _ = try await index.addDocument(file, title: title, collection: collection, notePath: notePath, pages: read.pages, unit: read.unit)
                    lines.append("- \(policy.display(file)): \(read.pages.count) \(read.unit)\(read.pages.count == 1 ? "" : "s"), note \(notePath)")
                }
            } catch {
                // All or nothing: what was added goes again.
                for item in added { await Self.takeBack(item, index: index, vault: vault) }
                throw error
            }
            let undo: @Sendable () async throws -> Void = { [added] in
                for item in added { await Self.takeBack(item, index: index, vault: vault) }
            }
            return ToolResult(
                text: "Added to your knowledge:\n" + lines.joined(separator: "\n"), undo: undo,
                undoSummary: "take the \(added.count == 1 ? "document" : "\(added.count) documents") out of the index, and their notes to the vault's .trash")
        }
    }

    /// Takes a document out of the index, and its note into the vault's `.trash` (Obsidian's).
    static func takeBack(_ item: (id: String, note: URL), index: KnowledgeIndex, vault: Vault) async {
        try? await index.remove(item.id)
        guard FileManager.default.fileExists(atPath: item.note.path) else { return }
        let trash = vault.root.appending(path: ".trash", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        try? FileManager.default.moveItem(at: item.note, to: AgentPaths.freeName(for: trash.appending(path: item.note.lastPathComponent)))
    }

    /// The document's note: front matter, a link to the file, the summary, and the start of its text.
    static func note(
        title: String, file: URL, pages: Int, unit: String, collection: String, summary: String?, excerpt: String, date: Date, timeZone: TimeZone
    ) -> String {
        var frontMatter = FrontMatter()
        frontMatter.set("type", .text("document"))
        frontMatter.set("file", .text(file.path))
        frontMatter.set("\(unit)s", .raw("\(pages)"))
        frontMatter.set("collection", .text(collection))
        frontMatter.set("added", .raw(MeetingNote.dateTime(date, in: timeZone)))
        frontMatter.set("source", .text("mindora"))
        let link = "[Open \(file.lastPathComponent)](\(file.absoluteString))"
        let start = String(excerpt.prefix(800)).trimmingCharacters(in: .whitespacesAndNewlines) + (excerpt.count > 800 ? "…" : "")
        let summaryText = summary.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 } ?? "_Not summarized yet._"
        return [frontMatter.rendered(), "", "# \(title)", "", link, "", "## Summary", "", summaryText, "", "## Beginning", "", start].joined(separator: "\n") + "\n"
    }
}
