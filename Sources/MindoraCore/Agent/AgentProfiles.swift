import Foundation

// M4.5: agents. Each is a Markdown note in the vault's `Mindora/Agents/` (PLAN.md §10): its tools,
// model, privacy, rules and limits in the front matter, its instructions in the body. You edit them
// in Obsidian; the built-in ones are written there the first time, never over your changes.

public struct AgentProfile: Sendable, Equatable {
    /// The note's name, lowercased: "researcher", "meeting-analyst".
    public var name: String
    public var description: String
    /// Allowed tools (`prefix*` for a family); nil: all.
    public var tools: [String]?
    /// "provider/model"; nil: the router's choice.
    public var model: ModelChoice?
    /// Stays on this Mac whatever the routing mode.
    public var localOnly: Bool
    public var rules: [RiskClass: ApprovalRule]
    public var steps: Int?
    public var seconds: Double?
    public var instructions: String

    public init(
        name: String, description: String, tools: [String]? = nil, model: ModelChoice? = nil, localOnly: Bool = false, rules: [RiskClass: ApprovalRule] = [:],
        steps: Int? = nil, seconds: Double? = nil, instructions: String
    ) {
        self.name = name
        self.description = description
        self.tools = tools
        self.model = model
        self.localOnly = localOnly
        self.rules = rules
        self.steps = steps
        self.seconds = seconds
        self.instructions = instructions
    }

    /// A profile from its note; nil when it isn't one (no `type: agent`).
    public static func parse(name: String, text: String) -> AgentProfile? {
        guard let front = FrontMatter.read(text), front.text("type") == "agent" else { return nil }
        // Any `tools` key restricts: a list, a comma-separated line, or nothing (no tools). Only a
        // missing key means every tool (review fix: `tools: a, b` gave all tools).
        var tools: [String]?
        switch front.value("tools") {
        case .list(let items)?: tools = items.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        case .text(let line)?: tools = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        case .raw(let line)?: tools = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        case nil: tools = nil
        }
        var rules: [RiskClass: ApprovalRule] = [:]
        for risk in RiskClass.allCases {
            if let value = front.text(risk.rawValue), let rule = ApprovalRule(rawValue: value) { rules[risk] = rule }
        }
        return AgentProfile(
            name: slug(name), description: front.text("description") ?? "", tools: tools, model: front.text("model").flatMap(ModelChoice.init),
            // Anything but "normal" stays on this Mac (review fix: "Local" meant the cloud).
            localOnly: Self.isLocal(front.text("privacy")), rules: rules, steps: front.text("steps").flatMap(Int.init).map { min(max($0, 1), 40) },
            seconds: front.text("seconds").flatMap(Double.init).map { min(max($0, 10), 3_600) },
            instructions: AgentMemory.body(text).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func isLocal(_ privacy: String?) -> Bool {
        guard let value = privacy?.trimmingCharacters(in: .whitespaces).lowercased(), !value.isEmpty else { return false }
        return value != "normal"
    }

    /// How strict a rule is: a profile's rule can only make your policy stricter (review fix: a note
    /// saying `system: auto` beat your "never").
    static func strictness(_ rule: ApprovalRule) -> Int {
        switch rule {
        case .auto: 0
        case .oncePerSession: 1
        case .ask: 2
        case .deny: 3
        }
    }

    static func slug(_ name: String) -> String {
        name.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: "-")
    }

    /// The note, as written for a built-in.
    public var note: String {
        var front = FrontMatter()
        front.set("type", .text("agent"))
        front.set("description", .text(description))
        if let tools { front.set("tools", .list(tools)) }
        if let model { front.set("model", .text(model.description)) }
        front.set("privacy", .text(localOnly ? "local" : "normal"))
        for risk in RiskClass.allCases { if let rule = rules[risk] { front.set(risk.rawValue, .text(rule.rawValue)) } }
        if let steps { front.set("steps", .raw("\(steps)")) }
        front.set("source", .text("mindora"))
        return front.rendered() + "\n\n" + instructions + "\n"
    }

    /// How a run with this profile works, given the model it resolves to.
    public func setup(model: AgentModel?, policy: AgentPolicy, budget: AgentBudget) -> AgentSetup {
        var rules = policy.rules
        for (risk, rule) in self.rules where Self.strictness(rule) > Self.strictness(rules[risk] ?? .ask) { rules[risk] = rule }
        var limits = budget
        if let steps { limits.steps = steps }
        if let seconds { limits.seconds = seconds }
        return AgentSetup(
            tools: tools, instructions: "You are the \(name) agent. \(description)\n\n\(instructions)", policy: AgentPolicy(rules: rules, alwaysAllowed: policy.alwaysAllowed), model: model,
            budget: limits, localOnly: localOnly)
    }

    // MARK: Built in

    public static let conductor = AgentProfile(
        name: "conductor", description: "The main agent: does the task, or hands parts of it to a specialist agent.",
        instructions: """
            Do the task with your tools. When part of it is mostly research across notes, meetings and documents, \
            writing notes, Mac automation, or meeting analysis, you may hand it to that agent with delegate and use \
            its answer. Use consult for a second opinion from another model on something hard.
            """)

    public static let builtIns: [AgentProfile] = [
        conductor,
        AgentProfile(
            name: "researcher", description: "Finds and explains what the person's notes, meetings and documents say, with citations; never changes anything.",
            tools: ["knowledge_search", "vault_search", "vault_read", "meetings_*", "meeting_*", "memory_recall", "file_read", "files_search", "file_info", "skill_read", "ask_user"],
            instructions: "Search before answering, from more than one angle when the first search is thin. Cite every claim as [n] with its source's name. Say plainly when the sources don't say."),
        AgentProfile(
            name: "scribe", description: "Writes and files notes in the person's vault, in their style.",
            tools: ["knowledge_search", "vault_search", "vault_read", "daily_note_append", "memory_recall", "memory_remember", "documents_add", "skill_read", "ask_user"],
            instructions: "Read related notes first and match their style. Keep what you write short and linked to where it came from. Ask before anything you're unsure of."),
        AgentProfile(
            name: "operator", description: "Works the Mac: files, conversions, apps, reminders, calendar, Shortcuts and scripts.",
            tools: [
                "files_*", "file_*", "images_to_pdf", "pdf_*", "image_*", "markdown_to_pdf", "media_convert", "reveal_in_finder", "apps_list", "app_*", "url_open",
                "clipboard_*", "screen_read", "screenshot", "camera_capture", "system_status", "volume_set", "reminders_list", "reminder_*", "calendar_*",
                "contacts_search", "shortcuts_list", "shortcut_run", "applescript_run", "shell_run", "skill_read", "ask_user",
            ],
            instructions: "Check what's there before changing anything, prefer the dedicated tool over a script, and say exactly what you changed."),
        AgentProfile(
            name: "coder", description: "Hands coding work in a project folder to a coding agent (Claude, Codex, OpenCode, Gemini CLI, Hermes) and reports back.",
            tools: ["code_task", "files_search", "file_read", "file_info", "knowledge_search", "skill_read", "ask_user"],
            instructions: "Find the project folder first, then give code_task the whole task with what it needs. Report what the coding agent changed."),
        AgentProfile(
            name: "meeting-analyst", description: "Answers questions about meetings, writes digests and follow-ups.",
            tools: ["meetings_*", "meeting_*", "knowledge_search", "memory_recall", "reminder_add", "calendar_events", "daily_note_append", "skill_read", "ask_user"],
            instructions: "Quote who said what with the time in the meeting. For follow-ups, list each action item with its owner and date."),
    ]
}

/// The agents: your notes in `Mindora/Agents/`, over the built-in ones.
public actor AgentProfiles {
    let vault: @Sendable () async -> Vault?
    let writer: VaultWriter
    private var wrote = false

    public init(vault: @escaping @Sendable () async -> Vault?, writer: VaultWriter) {
        self.vault = vault
        self.writer = writer
    }

    /// Every agent, the conductor first.
    public func all() async -> [AgentProfile] {
        var byName = Dictionary(uniqueKeysWithValues: AgentProfile.builtIns.map { ($0.name, $0) })
        if let vault = await vault(), let folder = vault.url(for: "\(vault.mainFolder)/Agents") {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            for file in files where file.pathExtension == "md" {
                guard let text = try? String(contentsOf: file, encoding: .utf8),
                    let profile = AgentProfile.parse(name: file.deletingPathExtension().lastPathComponent, text: text)
                else { continue }
                byName[profile.name] = profile
            }
        }
        return byName.values.sorted { ($0.name == "conductor" ? 0 : 1, $0.name) < ($1.name == "conductor" ? 0 : 1, $1.name) }
    }

    public func named(_ name: String) async -> AgentProfile? {
        let key = AgentProfile.slug(name)
        return await all().first { $0.name == key }
    }

    /// Writes the built-in agents' notes where they're missing (once a session), so you can edit
    /// them; a note you changed or deleted on purpose is left as it is... once written, never again.
    public func writeBuiltIns() async {
        guard !wrote, let vault = await vault(), vault.problems().isEmpty else { return }
        wrote = true
        let folder = "\(vault.mainFolder)/Agents"
        // Written only into a folder that doesn't exist yet: deleting a built-in's note keeps it gone.
        guard let url = vault.url(for: folder), !FileManager.default.fileExists(atPath: url.path) else { return }
        for profile in AgentProfile.builtIns {
            guard let note = vault.url(for: "\(folder)/\(Self.title(profile.name)).md") else { continue }
            let content = profile.note
            try? await writer.update(note) { existing in existing ?? content }
        }
    }

    /// "meeting-analyst" → "Meeting analyst".
    static func title(_ name: String) -> String {
        let words = name.split(separator: "-").map(String.init)
        guard let first = words.first else { return name }
        return ([first.prefix(1).uppercased() + first.dropFirst()] + words.dropFirst()).joined(separator: " ")
    }
}
