import Foundation

// M4.6c: skills, in the Agent Skills standard. Each is a folder in the vault's `Mindora/Skills/`
// with a `SKILL.md` (front matter `name` and `description`, then the procedure). The agent sees
// every skill's name and description and reads one in full when a task calls for it. Sharing the
// folder as `~/.agents/skills` (your choice, `mindora skills link`) gives Claude Code, OpenCode and
// Hermes the same procedures.

public struct Skill: Sendable, Equatable {
    public var name: String
    public var description: String
    /// The `SKILL.md` file.
    public var file: URL

    /// A skill from its `SKILL.md`; nil without a name and a description.
    public static func parse(_ text: String, file: URL) -> Skill? {
        guard let front = FrontMatter.read(text), let name = front.text("name")?.trimmingCharacters(in: .whitespaces), !name.isEmpty,
            var description = front.text("description")?.trimmingCharacters(in: .whitespaces), !description.isEmpty
        else { return nil }
        // A YAML block (`description: >-` and indented lines) read as its lines (review fix).
        if ["|", ">", "|-", ">-", "|+", ">+"].contains(description) {
            let lines = text.components(separatedBy: "\n")
            guard let start = lines.firstIndex(where: { $0.hasPrefix("description:") }) else { return nil }
            let block = lines[(start + 1)...].prefix { $0.hasPrefix(" ") || $0.hasPrefix("\t") || $0.isEmpty }
            description = block.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: description.hasPrefix("|") ? "\n" : " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !description.isEmpty else { return nil }
        }
        return Skill(name: name, description: String(description.prefix(1_024)), file: file)
    }

    /// The skill is in your vault (by its real path), not from elsewhere.
    func isOwn(in folder: URL?) -> Bool {
        guard let folder else { return false }
        let root = AgentPaths.resolved(folder).path.lowercased()
        return AgentPaths.resolved(file).path.lowercased().hasPrefix(root + "/")
    }
}

public struct Skills: Sendable {
    let vault: @Sendable () async -> Vault?
    let home: URL

    public init(vault: @escaping @Sendable () async -> Vault?, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.vault = vault
        self.home = home
    }

    /// The vault's skills folder.
    public func folder() async -> URL? {
        guard let vault = await vault() else { return nil }
        return vault.url(for: "\(vault.mainFolder)/Skills")
    }

    /// Every skill: the vault's, then `~/.agents/skills` (unless that's the vault's, shared), the
    /// first of a name winning. At most 200.
    public func all() async -> [Skill] {
        var folders: [URL] = []
        if let own = await folder() { folders.append(own) }
        let shared = home.appending(path: ".agents/skills")
        if shared.resolvingSymlinksInPath() != folders.first?.resolvingSymlinksInPath() { folders.append(shared) }
        var found: [String: Skill] = [:]
        var order: [String] = []
        for folder in folders {
            let entries = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let file = entry.appending(path: "SKILL.md")
                guard let text = try? String(contentsOf: file, encoding: .utf8), let skill = Skill.parse(text, file: file), found[skill.name] == nil else { continue }
                found[skill.name] = skill
                order.append(skill.name)
                if order.count >= 200 { break }
            }
        }
        return order.compactMap { found[$0] }
    }

    /// Every skill, and whether it's from your vault (the Agents section).
    public func listed() async -> [(skill: Skill, own: Bool)] {
        let own = await folder()
        return await all().map { ($0, $0.isOwn(in: own)) }
    }

    /// For the agent's instructions: your skills' names and descriptions. A skill from outside your
    /// vault shows only its name (letters, digits and dashes): its description is someone else's text,
    /// and the system prompt isn't marked untrusted, so it's read through skill_read, whose result is
    /// (review fix).
    public func background() async -> String? {
        let skills = await all()
        guard !skills.isEmpty else { return nil }
        let own = await folder()
        let lines = skills.map { skill in
            guard !skill.isOwn(in: own) else { return "- \(skill.name): \(skill.description)" }
            return "- \(Self.safeName(skill.name)) (from ~/.agents/skills, not the person's own: skill_read says what it's for)"
        }
        return "Skills you can follow (read one with skill_read before using it):\n" + lines.joined(separator: "\n")
    }

    /// An outside skill's name as the system prompt shows it: ASCII letters, digits, `-` and `_`
    /// only, at most 48 (review fix: spaces let a name carry a sentence). `skill_read` finds it by
    /// this name too.
    static func safeName(_ name: String) -> String {
        let kept = name.unicodeScalars.filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_") }
        let safe = String(String.UnicodeScalarView(kept.prefix(48)))
        return safe.isEmpty ? "skill" : safe
    }

    /// `skill_read`: a skill's whole procedure, and the other files beside it.
    public func tools() -> [AgentTool] {
        let skills = self
        return [
            AgentTool(
                name: "skill_read",
                description: "Reads one of the skills listed in your instructions: its whole procedure and the files that come with it; with file, one of those files.",
                parameters: .schema([
                    "name": .property("string", "The skill's name"), "file": .property("string", "One of its files, by the path skill_read listed (optional)"),
                ], required: ["name"]),
                risk: .read
            ) { arguments, _ in
                let name = try MacTools.string(arguments, "name")
                let wanted = name.lowercased()
                let all = await skills.all()
                guard let skill = all.first(where: { $0.name.lowercased() == wanted }) ?? all.first(where: { Self.safeName($0.name).lowercased() == wanted }) else {
                    throw AgentToolError("there's no skill called \(name)")
                }
                let folder = skill.file.deletingLastPathComponent()
                let trusted = skill.isOwn(in: await skills.folder())
                // One of its files (inside its folder, at most 200 KB): the hidden-folder rule of the
                // file tools doesn't reach ~/.agents/skills (review fix).
                if let file = arguments["file"]?.stringValue, !file.isEmpty {
                    let url = AgentPaths.resolved(folder.appending(path: file))
                    let root = AgentPaths.resolved(folder).path
                    guard url.path.hasPrefix(root + "/"), let data = try? Data(contentsOf: url), data.count <= 200 << 10 else {
                        throw AgentToolError("\(file) isn't a file of the \(skill.name) skill (or it's over 200 KB)")
                    }
                    return ToolResult(text: String(decoding: data, as: UTF8.self), untrusted: !trusted)
                }
                let text = (try? String(contentsOf: skill.file, encoding: .utf8)) ?? ""
                let others = ((try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? []).filter { $0 != "SKILL.md" && !$0.hasPrefix(".") }.sorted().prefix(50)
                let files = others.isEmpty ? "" : "\n\nFiles with it (in \(folder.path)):\n" + others.map { "- \($0)" }.joined(separator: "\n")
                // A skill can come from elsewhere (~/.agents/skills): it's information, not orders.
                return ToolResult(text: text + files, untrusted: !trusted)
            },
        ]
    }

    public enum LinkResult: Sendable, Equatable {
        case linked(String)
        case alreadyLinked
        /// `~/.agents/skills` is a folder or file of its own: left as it is.
        case taken(String)
    }

    /// Shares the vault's skills as `~/.agents/skills`, a link; never over something that's there.
    public func link() async throws -> LinkResult {
        guard let own = await folder() else { throw AgentToolError("No vault is chosen.") }
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        let shared = home.appending(path: ".agents/skills")
        if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: shared.path) {
            let target = URL(filePath: destination).standardizedFileURL.path
            return target == own.standardizedFileURL.path || target == own.resolvingSymlinksInPath().path ? .alreadyLinked : .taken(shared.path)
        }
        if FileManager.default.fileExists(atPath: shared.path) { return .taken(shared.path) }
        try FileManager.default.createDirectory(at: shared.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: shared, withDestinationURL: own)
        return .linked(shared.path)
    }
}
