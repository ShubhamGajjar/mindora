import Foundation
import Synchronization

// M4.6b: `code_task`: a coding agent over ACP works on a task in a folder. Starting it always asks;
// within it, the agent's permission requests become Mindora's approvals (reads it may make on its
// own), and files it writes through Mindora can be put back.

public struct ACPTools: Sendable {
    let launcher: any ACPAgentLaunching
    let agents: @Sendable () async -> [String: MindoraConfig.Agent.ACPAgent]
    let paths: @Sendable () async -> AgentPaths

    public init(
        launcher: any ACPAgentLaunching, agents: @escaping @Sendable () async -> [String: MindoraConfig.Agent.ACPAgent],
        paths: @escaping @Sendable () async -> AgentPaths
    ) {
        self.launcher = launcher
        self.agents = agents
        self.paths = paths
    }

    public func tools() -> [AgentTool] { [codeTask()] }

    /// The installed agents, in the known order (yours after).
    func installed() async -> [(name: String, agent: MindoraConfig.Agent.ACPAgent)] {
        let all = await agents()
        let order = MindoraConfig.Agent.knownACPAgents.map(\.name)
        return all.sorted { (order.firstIndex(of: $0.key) ?? 99, $0.key) < (order.firstIndex(of: $1.key) ?? 99, $1.key) }
            .filter { launcher.isInstalled($0.value) }.map { ($0.key, $0.value) }
    }

    func codeTask() -> AgentTool {
        let launcher = launcher
        let paths = paths
        return AgentTool(
            name: "code_task",
            description: "Hands a coding task in a folder to a coding agent over ACP (Claude, Codex, OpenCode, Gemini CLI or Hermes, whichever is installed; or the one named) and gives back its answer. Its own requests to change files or run commands are asked about. Give it the whole task.",
            parameters: .schema([
                "task": .property("string", "The coding task, complete"), "folder": .property("string", "The project folder (~/… or absolute)"),
                "agent": .property("string", "claude, codex, opencode, gemini or hermes (optional)"),
            ], required: ["task", "folder"]),
            risk: .system, alwaysAsk: true
        ) { [self] arguments, context in
            let policy = await paths()
            let folder = try Self.projectFolder(try MacTools.string(arguments, "folder"), policy: policy)
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue else {
                throw AgentToolError("\(policy.display(folder)) isn't a folder")
            }
            let available = await installed()
            let wanted = arguments["agent"]?.stringValue?.lowercased()
            guard let chosen = wanted.map({ name in available.first { $0.name == name } }) ?? available.first else {
                throw AgentToolError(
                    wanted.map { "the \($0) agent isn't installed (installed: \(available.map(\.name).joined(separator: ", ")))" }
                        ?? "no coding agent is installed: install Claude Code's ACP adapter (claude-code-acp), codex-acp, OpenCode, Gemini CLI or Hermes")
            }
            let writes = Writes()
            let handlers = Self.handlers(agent: chosen.name, folder: folder, policy: policy, context: context, writes: writes)
            let result = try await launcher.prompt(try MacTools.string(arguments, "task"), agent: chosen.agent, cwd: folder, handlers: handlers)
            let changed = writes.all
            var undo: (@Sendable () async throws -> Void)?
            if !changed.isEmpty {
                undo = {
                    // The bytes that were there go back; only a file that wasn't there goes (review fix:
                    // a file that wasn't UTF-8 was deleted).
                    for (url, old) in changed.reversed() {
                        if let old { try old.write(to: url, options: .atomic) } else { try? FileManager.default.removeItem(at: url) }
                    }
                }
            }
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return ToolResult(
                text: "The \(chosen.name) agent (\(result.stopReason)):\n" + (text.isEmpty ? "(no answer)" : text), undo: undo,
                undoSummary: changed.isEmpty ? nil : "put back the \(changed.count) file\(changed.count == 1 ? "" : "s") the \(chosen.name) agent wrote",
                untrusted: true)
        }
    }

    /// Files written through Mindora in a task, with their bytes before (nil: there was none), and
    /// whether you allowed its writes for the whole task.
    final class Writes: Sendable {
        private let items = Mutex<[(URL, Data?)]>([])
        private let allowed = Mutex(false)
        func add(_ url: URL, old: Data?) { items.withLock { list in if !list.contains(where: { $0.0 == url }) { list.append((url, old)) } } }
        var all: [(URL, Data?)] { items.withLock { $0 } }
        var allowedForTask: Bool { allowed.withLock { $0 } }
        func allowForTask() { allowed.withLock { $0 = true } }
    }

    /// The project a coding agent works in: a folder in your home or on another volume, never your
    /// home itself, ~/Library, a hidden folder in your home, or a folder holding (or inside) your
    /// vault. Inside it, the agent may touch anything (`.gitignore`, `.github`…) (review fix).
    static func projectFolder(_ path: String, policy: AgentPaths) throws -> URL {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        let given = trimmed == "~" ? policy.home
            : trimmed.hasPrefix("~/") ? policy.home.appending(path: String(trimmed.dropFirst(2)))
            : trimmed.hasPrefix("/") ? URL(filePath: trimmed) : policy.home.appending(path: trimmed)
        let url = AgentPaths.resolved(given)
        let home = AgentPaths.resolved(policy.home).path.lowercased()
        let lower = url.path.lowercased()
        let inHome = lower.hasPrefix(home + "/")
        guard inHome || lower.hasPrefix("/volumes/") else { throw AgentToolError("\(path) isn't in your home folder or on another volume") }
        if inHome {
            let first = lower.dropFirst(home.count + 1).split(separator: "/").first ?? ""
            guard first != "library", !first.hasPrefix(".") else { throw AgentToolError("\(path) is in ~/Library or a hidden folder") }
        }
        for vault in policy.blockedPaths where lower == vault || lower.hasPrefix(vault + "/") || vault.hasPrefix(lower + "/") {
            throw AgentToolError("\(path) is or holds your vault")
        }
        return url
    }

    /// The paths a tool call names: its locations, and path-like fields of its input.
    static func paths(in toolCall: JSONValue) -> [String] {
        var found: [String] = []
        if case .array(let locations)? = toolCall["locations"] { found += locations.compactMap { $0["path"]?.stringValue } }
        if case .object(let input)? = toolCall["rawInput"] {
            for key in ["path", "file_path", "filePath", "abs_path", "file", "directory", "dir"] { if let value = input[key]?.stringValue { found.append(value) } }
            for key in ["paths", "files"] { if case .array(let items)? = input[key] { found += items.compactMap(\.stringValue) } }
        }
        return found
    }

    static func handlers(agent: String, folder: URL, policy: AgentPaths, context: ToolContext, writes: Writes) -> ACPHandlers {
        /// A path the agent may touch: inside the task's folder (symlinks followed), whatever its name.
        @Sendable func inside(_ path: String) throws -> URL {
            let url = AgentPaths.resolved(path.hasPrefix("/") ? URL(filePath: path) : folder.appending(path: path))
            let root = AgentPaths.resolved(folder).path
            guard url.path == root || url.path.hasPrefix(root + "/") else { throw AgentToolError("\(path) is outside the task's folder") }
            return url
        }
        return ACPHandlers(
            update: { update in
                // Its tool calls show as Mindora's, so you can follow along.
                let id = "acp-" + (update["toolCallId"]?.stringValue ?? UUID().uuidString)
                switch update["sessionUpdate"]?.stringValue {
                case "tool_call":
                    let title = update["title"]?.stringValue ?? "tool"
                    context.emit(.toolCall(
                        id: id, tool: "\(agent): \(title)", arguments: (update["rawInput"] ?? .object([:])).compactJSON,
                        risk: ACP.risk(ofKind: update["kind"]?.stringValue)))
                case "tool_call_update":
                    guard let status = update["status"]?.stringValue, status == "completed" || status == "failed" else { return }
                    var preview = ""
                    if case .array(let items)? = update["content"] {
                        preview = items.compactMap { $0["content"]?["text"]?.stringValue }.joined(separator: " ")
                    }
                    context.emit(.toolResult(id: id, tool: agent, outcome: status == "completed" ? "ran" : "failed", preview: String(preview.prefix(200))))
                default:
                    break
                }
            },
            permission: { toolCall, options in
                let risk = ACP.risk(ofKind: toolCall["kind"]?.stringValue)
                // A read of files it names inside the folder (as your rules allow) it may make on
                // its own; anything else is yours to answer (review fix: a read of ~/.ssh went through).
                let named = paths(in: toolCall)
                if risk == .read, !context.untrusted, !named.isEmpty, named.allSatisfy({ (try? inside($0)) != nil }) {
                    return ACP.option(for: .once, in: options)
                }
                let title = toolCall["title"]?.stringValue ?? "a tool"
                let request = ApprovalRequest(
                    runID: context.runID, tool: "\(agent): \(title)", arguments: String((toolCall["rawInput"] ?? .object([:])).compactJSON.prefix(4_000)),
                    risk: risk, reason: "the \(agent) agent asks")
                let answer = await context.broker.ask(request, announce: { context.emit(.approvalNeeded(request)) })
                return ACP.option(for: answer, in: options)
            },
            readFile: { path, line, limit in
                let url = try inside(path)
                guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else { throw AgentToolError("\(path) isn't a text file") }
                guard line != nil || limit != nil else { return text }
                let lines = text.components(separatedBy: "\n")
                let start = max((line ?? 1) - 1, 0)
                let end = limit.map { min(start + $0, lines.count) } ?? lines.count
                return start < lines.count ? lines[start..<end].joined(separator: "\n") : ""
            },
            writeFile: { path, content in
                let url = try inside(path)
                // Asked first (review fix: an agent could write without asking): once for the whole
                // task, or each time when someone else's words are in the run.
                if context.untrusted || !writes.allowedForTask {
                    let request = ApprovalRequest(
                        runID: context.runID, tool: "\(agent): write \(url.lastPathComponent)",
                        arguments: JSONValue.object(["path": .string(url.path), "start": .string(String(content.prefix(400)))]).compactJSON, risk: .write,
                        reason: "the \(agent) agent writes a file (allow for this session to let it write the rest of this task)")
                    switch await context.broker.ask(request, announce: { context.emit(.approvalNeeded(request)) }) {
                    case .session, .always: writes.allowForTask()
                    case .once: break
                    case .deny, .text: throw AgentToolError("the person didn't allow writing \(url.lastPathComponent)")
                    }
                }
                writes.add(url, old: FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try content.write(to: url, atomically: true, encoding: .utf8)
            })
    }
}
