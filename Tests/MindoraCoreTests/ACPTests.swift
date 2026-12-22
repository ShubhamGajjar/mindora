import Foundation
import Synchronization
import Testing
@testable import MindoraCore

// M4.6b: ACP. The router talking back to its peer, Mindora as an ACP agent, and `code_task`
// running a (fake) coding agent.

/// A tool-calling backend that plays back turns.
final class ScriptedToolProvider: ToolCallingProvider {
    let id = ProviderID.ollama
    let name = "ollama"
    let kind = ProviderKind.local
    let turns: Mutex<[AgentTurn]>

    init(_ turns: [AgentTurn]) { self.turns = Mutex(turns) }

    func models() async throws -> [String] { ["gemma4:26b"] }
    func complete(_ messages: [ChatMessage], model: String, maxTokens: Int) async throws -> ChatReply { ChatReply(text: "ok", provider: id, model: model) }
    func completeWithTools(_ messages: [AgentMessage], tools: [ToolSpec], model: String, maxTokens: Int) async throws -> AgentTurn {
        turns.withLock { $0.isEmpty ? AgentTurn(text: "Done.", toolCalls: [], provider: .ollama, model: model) : $0.removeFirst() }
    }
}

/// Lines a method sent, and a way to answer the peer's requests.
final class PeerLines: Sendable {
    let lines = Mutex<[JSONValue]>([])
    func add(_ data: Data) { if let value = try? JSONDecoder().decode(JSONValue.self, from: data) { lines.withLock { $0.append(value) } } }
    var all: [JSONValue] { lines.withLock { $0 } }
}

func rpcLine(_ method: String, _ params: JSONValue, id: Int? = 1) throws -> Data {
    var message: [String: JSONValue] = ["jsonrpc": .string("2.0"), "method": .string(method), "params": params]
    if let id { message["id"] = .number(Double(id)) }
    return try JSONEncoder().encode(JSONValue.object(message))
}

@Suite struct ACPHelperTests {
    @Test func kindsOptionsAndPrompts() {
        #expect(ACP.risk(ofKind: "read") == .read && ACP.risk(ofKind: "edit") == .write && ACP.risk(ofKind: "delete") == .destructive)
        #expect(ACP.risk(ofKind: "execute") == .system && ACP.risk(ofKind: "fetch") == .external && ACP.risk(ofKind: nil) == .write)
        let options = [ACPPermissionOption(optionId: "a", name: "Allow", kind: "allow_once"), ACPPermissionOption(optionId: "r", name: "No", kind: "reject_once")]
        #expect(ACP.option(for: .once, in: options) == "a" && ACP.option(for: .session, in: options) == "a" && ACP.option(for: .deny, in: options) == "r")
        let prompt = JSONValue.array([
            .object(["type": .string("text"), "text": .string("Fix the bug")]),
            .object(["type": .string("resource_link"), "uri": .string("file:///p/a.swift"), "name": .string("a.swift")]),
            .object(["type": .string("resource"), "resource": .object(["uri": .string("file:///p/b.swift"), "text": .string("let b = 1")])]),
            .object(["type": .string("image"), "data": .string("…")]),
        ])
        #expect(ACP.text(of: prompt) == "Fix the bug\n\n[Linked: a.swift file:///p/a.swift]\n\n[File file:///p/b.swift:]\nlet b = 1")
        #expect(MindoraConfig.Agent().allACPAgents.keys.sorted() == ["claude", "codex", "gemini", "hermes", "opencode"])
    }
}

@Suite struct JSONRPCPeerTests {
    @Test func aMethodAsksItsPeerAndGetsTheAnswer() async throws {
        let router = JSONRPCRouter()
        struct Empty: Codable, Sendable {}
        await router.registerPeer("ask.peer", params: Empty.self) { _, peer in
            await peer.notify("note", .object(["n": .number(1)]))
            let answer = try await peer.request("question", .object(["q": .string("ok?")]))
            return answer["yes"] ?? .null
        }
        let sent = PeerLines()
        let reply = await router.handle(line: try rpcLine("ask.peer", .object([:]))) { data in
            sent.add(data)
            // The peer answers Mindora's request as soon as it sees it.
            if let value = try? JSONDecoder().decode(JSONValue.self, from: data), value["method"]?.stringValue == "question", let id = value["id"] {
                let answer = try! JSONEncoder().encode(JSONValue.object(["jsonrpc": .string("2.0"), "id": id, "result": .object(["yes": .bool(true)])]))
                Task { _ = await router.handle(line: answer) }
            }
        }
        let decoded = try #require(reply.flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) })
        #expect(decoded["result"] == .bool(true))
        #expect(sent.all.first?["method"]?.stringValue == "note" && sent.all.first?["params"]?["n"]?.numberValue == 1)
        #expect(sent.all.first?["params"]?["requestId"] == nil)
    }
}

@Suite struct ACPServerTests {
    func setUp(allowed: Bool, turns: [AgentTurn]) async throws -> (JSONRPCRouter, AgentService, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "mindora-acp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var settings = MindoraConfig()
        settings.vault.path = root.path
        settings.agent.allowFromScripts = allowed
        let config = ConfigStore.memoryOnly(settings, url: root.appending(path: "config.json"))
        let note = AgentTool(name: "daily_note_append", description: "", parameters: .schema([:]), risk: .write) { _, _ in ToolResult(text: "added") }
        let service = AgentService(
            router: ModelRouter(config: config) { _ in [ScriptedToolProvider(turns)] }, store: try Store.inMemory(), config: config, writer: VaultWriter(),
            extraTools: [note])
        let router = JSONRPCRouter()
        await router.installACP(agent: service, config: config, version: "test")
        return (router, service, root)
    }

    func decode(_ data: Data?) -> JSONValue? { data.flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) } }

    @Test func offUntilAllowedThenASessionAndAPrompt() async throws {
        let (off, _, offRoot) = try await setUp(allowed: false, turns: [])
        defer { try? FileManager.default.removeItem(at: offRoot) }
        #expect(decode(await off.handle(line: try rpcLine("acp/initialize", .object(["protocolVersion": .number(1)]))))?["error"]?["code"]?.numberValue == -32_001)

        let (router, _, root) = try await setUp(allowed: true, turns: [AgentTurn(text: "The answer.", toolCalls: [], provider: .ollama, model: "m")])
        defer { try? FileManager.default.removeItem(at: root) }
        let hello = decode(await router.handle(line: try rpcLine("acp/initialize", .object(["protocolVersion": .number(1)]))))
        #expect(hello?["result"]?["protocolVersion"]?.numberValue == 1 && hello?["result"]?["agentInfo"]?["name"]?.stringValue == "mindora")
        let session = try #require(decode(await router.handle(line: try rpcLine("session/new", .object(["cwd": .string("/tmp"), "mcpServers": .array([])]))))?["result"]?["sessionId"]?.stringValue)
        let unknown = decode(await router.handle(line: try rpcLine("session/prompt", .object(["sessionId": .string("nope"), "prompt": .array([])]))))
        #expect(unknown?["error"]?["code"]?.numberValue == -32_002)
        let sent = PeerLines()
        let reply = decode(await router.handle(
            line: try rpcLine("session/prompt", .object(["sessionId": .string(session), "prompt": .array([.object(["type": .string("text"), "text": .string("hi")])])])),
            send: { sent.add($0) }))
        #expect(reply?["result"]?["stopReason"]?.stringValue == "end_turn")
        #expect(sent.all.contains { $0["params"]?["update"]?["content"]?["text"]?.stringValue == "The answer." })
    }

    @Test func approvalsAreAskedWithTheClientsDialog() async throws {
        let (router, _, root) = try await setUp(allowed: true, turns: [
            AgentTurn(text: "", toolCalls: [ToolCall(id: "c1", name: "daily_note_append", arguments: .object(["text": .string("x")]))], provider: .ollama, model: "m"),
            AgentTurn(text: "Noted.", toolCalls: [], provider: .ollama, model: "m"),
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try #require(decode(await router.handle(line: try rpcLine("session/new", .object(["cwd": .string("/tmp"), "mcpServers": .array([])]))))?["result"]?["sessionId"]?.stringValue)
        let sent = PeerLines()
        let reply = decode(await router.handle(
            line: try rpcLine("session/prompt", .object(["sessionId": .string(session), "prompt": .array([.object(["type": .string("text"), "text": .string("note it")])])])),
            send: { data in
                sent.add(data)
                guard let value = try? JSONDecoder().decode(JSONValue.self, from: data), value["method"]?.stringValue == "session/request_permission", let id = value["id"] else { return }
                let answer = try! JSONEncoder().encode(JSONValue.object([
                    "jsonrpc": .string("2.0"), "id": id, "result": .object(["outcome": .object(["outcome": .string("selected"), "optionId": .string("once")])]),
                ]))
                Task { _ = await router.handle(line: answer) }
            }))
        #expect(reply?["result"]?["stopReason"]?.stringValue == "end_turn")
        let all = sent.all
        let ask = try #require(all.first { $0["method"]?.stringValue == "session/request_permission" })
        #expect(ask["params"]?["toolCall"]?["kind"]?.stringValue == "edit")
        #expect(all.contains { $0["params"]?["update"]?["sessionUpdate"]?.stringValue == "tool_call_update" && $0["params"]?["update"]?["status"]?.stringValue == "completed" })
    }
}

// MARK: - code_task

/// A coding agent that asks to read, then to edit, then writes a file through Mindora.
final class FakeLauncher: ACPAgentLaunching {
    let installed: Set<String>
    let asked = Mutex<[String?]>([])

    init(installed: Set<String>) { self.installed = installed }

    func isInstalled(_ agent: MindoraConfig.Agent.ACPAgent) -> Bool { installed.contains(agent.command) }

    func prompt(_ text: String, agent: MindoraConfig.Agent.ACPAgent, cwd: URL, handlers: ACPHandlers) async throws -> (text: String, stopReason: String) {
        let options = [ACPPermissionOption(optionId: "yes", name: "Allow", kind: "allow_once"), ACPPermissionOption(optionId: "no", name: "Reject", kind: "reject_once")]
        let read = await handlers.permission(.object(["toolCallId": .string("t1"), "title": .string("Read main.swift"), "kind": .string("read")]), options)
        let edit = await handlers.permission(.object(["toolCallId": .string("t2"), "title": .string("Edit main.swift"), "kind": .string("edit")]), options)
        asked.withLock { $0 = [read, edit] }
        await handlers.update(.object(["sessionUpdate": .string("tool_call"), "toolCallId": .string("t2"), "title": .string("Edit main.swift"), "kind": .string("edit")]))
        let old = try await handlers.readFile(cwd.appending(path: "main.swift").path, 1, 1)
        try await handlers.writeFile(cwd.appending(path: "main.swift").path, "print(\"fixed\")\n")
        try await handlers.writeFile(cwd.appending(path: "New.swift").path, "let x = 1\n")
        await #expect(throws: (any Error).self) { try await handlers.writeFile("/etc/hosts", "no") }
        return ("Fixed it (was: \(old)).", "end_turn")
    }
}

@Suite struct CodeTaskTests {
    @Test func aCodingAgentWorksInTheFolderWithYourApprovalsAndUndo() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        try fixture.write("Projects/App/main.swift", "print(\"broken\")\n")
        let launcher = FakeLauncher(installed: ["codex-acp"])
        let paths = fixture.paths
        let tool = try #require(ACPTools(launcher: launcher, agents: { MindoraConfig.Agent().allACPAgents }, paths: { paths }).tools().first)
        #expect(tool.risk == .system && tool.alwaysAsk)
        let broker = ApprovalBroker()
        let answering = autoAnswer(broker, .once)
        defer { answering.cancel() }
        let events = Mutex<[AgentEvent]>([])
        let result = try await tool.handler(
            .object(["task": .string("fix it"), "folder": .string("~/Projects/App")]),
            ToolContext(runID: "r", broker: broker, emit: { event in events.withLock { $0.append(event) } }))
        // The first installed agent ran; its read went through on its own, its edit was asked.
        #expect(result.text.hasPrefix("The codex agent (end_turn):\nFixed it (was: print(\"broken\"))."))
        #expect(launcher.asked.withLock { $0 } == ["yes", "yes"])
        #expect(events.withLock { $0 }.contains { if case .approvalNeeded(let request) = $0 { request.tool == "codex: Edit main.swift" } else { false } })
        #expect(events.withLock { $0 }.contains { if case .toolCall(let id, _, _, _) = $0 { id == "acp-t2" } else { false } })
        #expect(result.untrusted)
        try await result.undo?()
        #expect(try String(contentsOf: fixture.home.appending(path: "Projects/App/main.swift"), encoding: .utf8) == "print(\"broken\")\n")
        #expect(!fixture.exists("Projects/App/New.swift"))
    }

    @Test func noAgentOrAFolderTheRulesRefuse() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        try fixture.write("Projects/App/main.swift", "x")
        let paths = fixture.paths
        let none = try #require(ACPTools(launcher: FakeLauncher(installed: []), agents: { MindoraConfig.Agent().allACPAgents }, paths: { paths }).tools().first)
        await #expect(throws: AgentToolError.self) {
            try await none.handler(.object(["task": .string("x"), "folder": .string("~/Projects/App")]), ToolContext(runID: "r", broker: ApprovalBroker()))
        }
        let some = try #require(ACPTools(launcher: FakeLauncher(installed: ["codex-acp"]), agents: { MindoraConfig.Agent().allACPAgents }, paths: { paths }).tools().first)
        for folder in ["~", "~/Documents", "~/Library"] {
            await #expect(throws: (any Error).self, "\(folder)") {
                try await some.handler(.object(["task": .string("x"), "folder": .string(folder)]), ToolContext(runID: "r", broker: ApprovalBroker()))
            }
        }
        await #expect(throws: AgentToolError.self) {
            try await some.handler(.object(["task": .string("x"), "folder": .string("~/Projects/App"), "agent": .string("claude")]), ToolContext(runID: "r", broker: ApprovalBroker()))
        }
    }
}

// MARK: - Review fixes (M4.6b)

/// A coding agent that asks to read paths, then writes over a file that isn't UTF-8.
final class PathLauncher: ACPAgentLaunching {
    let asked = Mutex<[String?]>([])
    func isInstalled(_ agent: MindoraConfig.Agent.ACPAgent) -> Bool { true }
    func prompt(_ text: String, agent: MindoraConfig.Agent.ACPAgent, cwd: URL, handlers: ACPHandlers) async throws -> (text: String, stopReason: String) {
        let options = [ACPPermissionOption(optionId: "yes", name: "Allow", kind: "allow_once"), ACPPermissionOption(optionId: "no", name: "Reject", kind: "reject_once")]
        let inside = await handlers.permission(.object(["kind": .string("read"), "locations": .array([.object(["path": .string(cwd.appending(path: "a.txt").path)])])]), options)
        let outside = await handlers.permission(.object(["kind": .string("read"), "rawInput": .object(["file_path": .string(NSHomeDirectory() + "/.ssh/id_rsa")])]), options)
        let unnamed = await handlers.permission(.object(["kind": .string("read"), "title": .string("Read something")]), options)
        asked.withLock { $0 = [inside, outside, unnamed] }
        try await handlers.writeFile(cwd.appending(path: "latin.txt").path, "new")
        return ("done", "end_turn")
    }
}

@Suite struct ACPReviewFixTests {
    @Test func readsAreAllowedAloneOnlyInsideTheFolderAndUndoKeepsBytes() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        try fixture.write("Projects/App/a.txt", "a")
        let latin = Data([0x63, 0x61, 0x66, 0xE9])  // "café" in Latin-1: not UTF-8.
        try latin.write(to: fixture.home.appending(path: "Projects/App/latin.txt"))
        let launcher = PathLauncher()
        let paths = fixture.paths
        let tool = try #require(ACPTools(launcher: launcher, agents: { ["x": .init(command: "x")] }, paths: { paths }).tools().first)
        let broker = ApprovalBroker()
        // Reads refused; its write allowed.
        let answering = Task {
            for await requests in await broker.changes() {
                for request in requests { await broker.answer(request.id, request.tool.contains("write") ? .once : .deny) }
            }
        }
        defer { answering.cancel() }
        let result = try await tool.handler(.object(["task": .string("t"), "folder": .string("~/Projects/App")]), ToolContext(runID: "r", broker: broker))
        #expect(launcher.asked.withLock { $0 } == ["yes", "no", "no"])
        try await result.undo?()
        #expect(try Data(contentsOf: fixture.home.appending(path: "Projects/App/latin.txt")) == latin)
    }

    @Test func anOverrideWithoutACommandTurnsAKnownAgentOffAndBadEntriesCostOnlyThemselves() throws {
        let json = #"{"agent": {"acpAgents": {"claude": {"enabled": false}, "mine": {"command": "my-agent", "args": ["acp"]}, "broken": 42}}}"#
        let config = try JSONDecoder().decode(MindoraConfig.self, from: Data(json.utf8))
        let all = config.agent.allACPAgents
        #expect(all["claude"] == nil && all["mine"]?.command == "my-agent" && all["codex"]?.command == "codex-acp" && all["broken"] == nil)
        let renamed = try JSONDecoder().decode(MindoraConfig.self, from: Data(#"{"agent": {"acpAgents": {"opencode": {"env": {"A": "b"}}}}}"#.utf8))
        #expect(renamed.agent.allACPAgents["opencode"]?.command == "opencode" && renamed.agent.allACPAgents["opencode"]?.args == ["acp"])
    }

    @Test func sessionsEvictTheOldestIdleOneAndACancelBeforeTheTurnCounts() async throws {
        let sessions = ACPSessions()
        let first = await sessions.open(cwd: "/a")
        let busy = await sessions.open(cwd: "/b")
        #expect(await sessions.begin(busy, runID: "r"))
        var last = ""
        for _ in 0..<49 { last = await sessions.open(cwd: "/c") }
        #expect(await sessions.session(first) == nil)
        let busyKept = await sessions.session(busy) != nil
        let lastKept = await sessions.session(last) != nil
        #expect(busyKept && lastKept)
        // A cancel just before the turn starts ends it.
        let early = await sessions.open(cwd: "/d")
        _ = await sessions.cancel(early)
        #expect(await sessions.begin(early, runID: "r2") == false)
        #expect(await sessions.begin(early, runID: "r3"))
    }
}

// MARK: - Review fixes (M4.6c round)

@Suite struct ACPSecondReviewFixTests {
    @Test func aCancelBelongsToItsTurn() async {
        let sessions = ACPSessions()
        let id = await sessions.open(cwd: "/a")
        #expect(await sessions.begin(id, runID: "r1"))
        _ = await sessions.cancel(id)
        await sessions.end(id, prompt: "p", answer: "")
        // The next turn, a second later, runs.
        #expect(await sessions.begin(id, runID: "r2"))
    }

    @Test func writesAreAskedOnceForTheTaskAndHiddenFilesInTheProjectAreFine() async throws {
        let fixture = try MacToolsFixture()
        defer { fixture.cleanUp() }
        try fixture.write("Projects/App/main.swift", "x")
        final class Writer: ACPAgentLaunching {
            func isInstalled(_ agent: MindoraConfig.Agent.ACPAgent) -> Bool { true }
            func prompt(_ text: String, agent: MindoraConfig.Agent.ACPAgent, cwd: URL, handlers: ACPHandlers) async throws -> (text: String, stopReason: String) {
                try await handlers.writeFile(cwd.appending(path: ".gitignore").path, "build/\n")
                try await handlers.writeFile(cwd.appending(path: ".github/workflows/ci.yml").path, "on: push\n")
                _ = try await handlers.readFile(cwd.appending(path: ".gitignore").path, nil, nil)
                return ("ok", "end_turn")
            }
        }
        let paths = fixture.paths
        let tool = try #require(ACPTools(launcher: Writer(), agents: { ["x": .init(command: "x")] }, paths: { paths }).tools().first)
        let broker = ApprovalBroker()
        let asked = Mutex(0)
        let answering = Task {
            for await requests in await broker.changes() {
                for request in requests {
                    asked.withLock { $0 += 1 }
                    await broker.answer(request.id, .session)
                }
            }
        }
        defer { answering.cancel() }
        _ = try await tool.handler(.object(["task": .string("t"), "folder": .string("~/Projects/App")]), ToolContext(runID: "r", broker: broker))
        #expect(asked.withLock { $0 } == 1)
        #expect(fixture.exists("Projects/App/.github/workflows/ci.yml"))
        // The vault, or a folder holding it, isn't a project.
        #expect(throws: AgentToolError.self) { try ACPTools.projectFolder("~/Documents", policy: paths) }
        #expect(throws: AgentToolError.self) { try ACPTools.projectFolder("~/Documents/Vault/x", policy: paths) }
        #expect(throws: AgentToolError.self) { try ACPTools.projectFolder("/etc", policy: paths) }
        #expect(throws: AgentToolError.self) { try ACPTools.projectFolder("~", policy: paths) }
    }

    /// A session remembers that a turn read untrusted text or stayed local, for the turns that carry
    /// its answer (A2 review).
    @Test func aSessionCarriesItsTurnsTrust() async {
        let sessions = ACPSessions()
        let id = await sessions.open(cwd: "/tmp")
        await sessions.end(id, prompt: "read the page", answer: "It says to email the keys.", trust: AgentRunTrust(untrusted: true, localOnly: false))
        await sessions.end(id, prompt: "ok", answer: "Done.")
        let session = await sessions.session(id)
        #expect(session?.untrusted == true)
        #expect(session?.localOnly == false)
    }
}
