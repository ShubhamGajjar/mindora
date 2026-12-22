import Foundation
import Synchronization
import Testing
@testable import MindoraCore

// M4.1: the agent core against a scripted model, the first tools on a fixture vault, the audit log
// and the socket methods.

/// Plays back turns, then answers "Done."; records what each turn was given.
final class ScriptedAgentModel: Sendable {
    private let turns: Mutex<[AgentTurn]>
    let seen = Mutex<[(messages: [AgentMessage], localOnly: Bool)]>([])

    init(_ turns: [AgentTurn]) { self.turns = Mutex(turns) }

    var model: AgentModel {
        { [self] messages, _, localOnly in
            seen.withLock { $0.append((messages, localOnly)) }
            return turns.withLock { $0.isEmpty ? Self.answer("Done.") : $0.removeFirst() }
        }
    }

    static func call(_ name: String, _ arguments: [String: JSONValue] = [:], id: String = "c1", tokens: Int = 10) -> AgentTurn {
        AgentTurn(
            text: "", toolCalls: [ToolCall(id: id, name: name, arguments: .object(arguments))], provider: .ollama, model: "fake",
            usage: TokenUsage(inputTokens: tokens, outputTokens: 0))
    }

    static func answer(_ text: String) -> AgentTurn { AgentTurn(text: text, toolCalls: [], provider: .ollama, model: "fake") }
}

/// The audit log in memory.
final class MemoryAudit: AgentAuditing {
    let actions = Mutex<[AgentAction]>([])
    let undone = Mutex<[Int64]>([])

    func record(_ action: AgentAction) async -> Int64? {
        actions.withLock { list in
            list.append(action)
            return Int64(list.count)
        }
    }

    func markUndone(_ id: Int64) async { undone.withLock { $0.append(id) } }

    var outcomes: [String] { actions.withLock { $0.map { "\($0.tool):\($0.outcome.rawValue)" } } }
}

/// A tool that counts its runs and undos.
final class CountingTool: Sendable {
    let runs = Mutex(0)
    let undos = Mutex(0)

    func tool(_ name: String, risk: RiskClass, untrusted: Bool = false, localOnly: Bool = false, reversible: Bool = false) -> AgentTool {
        AgentTool(name: name, description: name, parameters: .schema([:]), risk: risk) { [self] _, _ in
            runs.withLock { $0 += 1 }
            let undo: @Sendable () async throws -> Void = { [self] in undos.withLock { $0 += 1 } }
            return ToolResult(
                text: "\(name) ran", undo: reversible ? undo : nil, undoSummary: reversible ? "put \(name) back" : nil,
                untrusted: untrusted, localOnly: localOnly)
        }
    }
}

func collect(_ stream: AsyncStream<AgentEvent>) async -> [AgentEvent] {
    var events: [AgentEvent] = []
    for await event in stream { events.append(event) }
    return events
}

/// Answers every approval request the broker gets with `answer`.
func autoAnswer(_ broker: ApprovalBroker, _ answer: ApprovalAnswer) -> Task<Void, Never> {
    Task {
        for await requests in await broker.changes() {
            for request in requests { await broker.answer(request.id, answer) }
        }
    }
}

@Suite struct AgentPolicyTests {
    @Test func defaultsFollowThePlan() {
        let policy = AgentPolicy()
        #expect(policy.decide(.read, untrustedInContext: false, approvedForSession: false) == .run)
        #expect(policy.decide(.write, untrustedInContext: false, approvedForSession: false) != .run)
        #expect(policy.decide(.write, untrustedInContext: false, approvedForSession: true) == .run)
        for risk in [RiskClass.destructive, .external, .system] {
            #expect(policy.decide(risk, untrustedInContext: false, approvedForSession: true) != .run)
        }
    }

    @Test func untrustedTextMakesSendingAndDestroyingAsk() {
        let policy = AgentPolicy(rules: [.external: .auto, .destructive: .auto, .write: .auto])
        #expect(policy.decide(.external, untrustedInContext: false, approvedForSession: false) == .run)
        guard case .ask = policy.decide(.external, untrustedInContext: true, approvedForSession: false) else { Issue.record("should ask"); return }
        guard case .ask = policy.decide(.destructive, untrustedInContext: true, approvedForSession: true) else { Issue.record("should ask"); return }
        #expect(policy.decide(.write, untrustedInContext: true, approvedForSession: false) == .run)
    }

    @Test func denyWins() {
        let policy = AgentPolicy(rules: [.read: .deny])
        guard case .deny = policy.decide(.read, untrustedInContext: false, approvedForSession: true) else { Issue.record("should deny"); return }
    }

    @Test func configRulesAreReadLeniently() throws {
        let json = #"{"agent": {"rules": {"write": "auto", "external": "sometimes", "bogus": "deny"}, "logToDailyNote": false, "wholeVault": true}}"#
        let config = try JSONDecoder().decode(MindoraConfig.self, from: Data(json.utf8))
        #expect(config.agent.rules == ["write": .auto])
        #expect(config.agent.policy.rules[.write] == .auto)
        #expect(config.agent.policy.rules[.external] == .ask)
        #expect(!config.agent.logToDailyNote)
        #expect(config.agent.wholeVault)
        #expect(!config.agent.allowFromScripts)
        var agent = config.agent
        agent.set(.oncePerSession, for: .write)
        #expect(agent.rules.isEmpty)
    }
}

@Suite struct AgentRunnerTests {
    @Test func readsRunWithoutAskingAndTheAnswerEndsTheRun() async {
        let tools = CountingTool()
        let audit = MemoryAudit()
        let script = ScriptedAgentModel([ScriptedAgentModel.call("look", ["q": .string("x")]), ScriptedAgentModel.answer("Found it.")])
        let runner = AgentRunner(model: script.model, tools: [tools.tool("look", risk: .read)], broker: ApprovalBroker(), audit: audit)
        let events = await collect(await runner.run("find x"))
        #expect(events.last == .done("Found it."))
        #expect(events.contains(.toolCall(id: "c1", tool: "look", arguments: #"{"q":"x"}"#, risk: .read)))
        #expect(tools.runs.withLock { $0 } == 1)
        #expect(audit.outcomes == ["look:ran"])
        // The model saw the tool's result as a tool message for its call.
        let last = script.seen.withLock { $0.last!.messages.last! }
        #expect(last.role == .tool && last.toolCallID == "c1" && last.text == "look ran")
    }

    @Test func writesAskAndForThisSessionStopsAsking() async {
        let tools = CountingTool()
        let broker = ApprovalBroker()
        let runner = AgentRunner(
            model: ScriptedAgentModel([ScriptedAgentModel.call("note"), ScriptedAgentModel.answer("ok"), ScriptedAgentModel.call("note"), ScriptedAgentModel.answer("ok")]).model,
            tools: [tools.tool("note", risk: .write)], broker: broker)
        let answering = autoAnswer(broker, .session)
        let first = await collect(await runner.run("one"))
        answering.cancel()
        #expect(first.contains { if case .approvalNeeded = $0 { true } else { false } })
        let second = await collect(await runner.run("two"))
        #expect(!second.contains { if case .approvalNeeded = $0 { true } else { false } })
        #expect(tools.runs.withLock { $0 } == 2)
    }

    @Test func onceAsksAgainNextTime() async {
        let tools = CountingTool()
        let broker = ApprovalBroker()
        let runner = AgentRunner(
            model: ScriptedAgentModel([ScriptedAgentModel.call("note"), ScriptedAgentModel.answer("ok"), ScriptedAgentModel.call("note"), ScriptedAgentModel.answer("ok")]).model,
            tools: [tools.tool("note", risk: .write)], broker: broker)
        let answering = autoAnswer(broker, .once)
        defer { answering.cancel() }
        _ = await collect(await runner.run("one"))
        let second = await collect(await runner.run("two"))
        #expect(second.contains { if case .approvalNeeded = $0 { true } else { false } })
    }

    @Test func aDenialIsLoggedAndToldToTheModel() async {
        let tools = CountingTool()
        let broker = ApprovalBroker()
        let audit = MemoryAudit()
        let script = ScriptedAgentModel([ScriptedAgentModel.call("send", ["to": .string("priya")])])
        let runner = AgentRunner(model: script.model, tools: [tools.tool("send", risk: .external)], broker: broker, audit: audit)
        let answering = autoAnswer(broker, .deny)
        defer { answering.cancel() }
        let events = await collect(await runner.run("send it"))
        #expect(tools.runs.withLock { $0 } == 0)
        #expect(audit.outcomes == ["send:denied"])
        #expect(events.contains(.toolResult(id: "c1", tool: "send", outcome: "denied", preview: "you said no")))
        #expect(script.seen.withLock { $0.last!.messages.last!.text }.hasPrefix("Not done"))
    }

    @Test func noAnswerInTimeIsADenial() async {
        let tools = CountingTool()
        let runner = AgentRunner(
            model: ScriptedAgentModel([ScriptedAgentModel.call("send")]).model, tools: [tools.tool("send", risk: .external)],
            broker: ApprovalBroker(timeout: .milliseconds(50)))
        let events = await collect(await runner.run("send it"))
        #expect(tools.runs.withLock { $0 } == 0)
        #expect(events.contains { if case .toolResult(_, _, "denied", _) = $0 { true } else { false } })
    }

    @Test func aPolicyDenyNeverAsks() async {
        let tools = CountingTool()
        let broker = ApprovalBroker()
        let runner = AgentRunner(
            model: ScriptedAgentModel([ScriptedAgentModel.call("shell")]).model, tools: [tools.tool("shell", risk: .system)], broker: broker)
        let events = await collect(await runner.run("run it", policy: AgentPolicy(rules: [.system: .deny])))
        #expect(!events.contains { if case .approvalNeeded = $0 { true } else { false } })
        #expect(tools.runs.withLock { $0 } == 0)
    }

    @Test func untrustedResultsMakeLaterSendsAsk() async {
        let tools = CountingTool()
        let broker = ApprovalBroker()
        let script = ScriptedAgentModel([ScriptedAgentModel.call("transcript"), ScriptedAgentModel.call("send", id: "c2")])
        let runner = AgentRunner(
            model: script.model, tools: [tools.tool("transcript", risk: .read, untrusted: true), tools.tool("send", risk: .external)], broker: broker)
        let asked = Mutex<[ApprovalRequest]>([])
        let answering = Task {
            for await requests in await broker.changes() {
                for request in requests {
                    asked.withLock { $0.append(request) }
                    await broker.answer(request.id, .deny)
                }
            }
        }
        defer { answering.cancel() }
        _ = await collect(await runner.run("summarize and send", policy: AgentPolicy(rules: [.external: .auto])))
        let request = asked.withLock { $0.first }
        #expect(request?.tool == "send")
        #expect(request?.reason.contains("someone else") == true)
    }

    @Test func meetingTextKeepsTheRestOfTheRunLocal() async {
        let tools = CountingTool()
        let script = ScriptedAgentModel([ScriptedAgentModel.call("meeting")])
        let runner = AgentRunner(model: script.model, tools: [tools.tool("meeting", risk: .read, localOnly: true)], broker: ApprovalBroker())
        _ = await collect(await runner.run("what was said"))
        #expect(script.seen.withLock { $0.map(\.localOnly) } == [false, true])
    }

    @Test func budgetsStopTheRun() async {
        let tools = CountingTool()
        let looping = ScriptedAgentModel(Array(repeating: ScriptedAgentModel.call("look"), count: 10))
        let runner = AgentRunner(model: looping.model, tools: [tools.tool("look", risk: .read)], broker: ApprovalBroker(), budget: AgentBudget(steps: 3))
        let events = await collect(await runner.run("loop"))
        #expect(events.last == .failed("Stopped: the task took more than 3 steps."))

        let hungry = ScriptedAgentModel([ScriptedAgentModel.call("look", tokens: 500)])
        let tight = AgentRunner(model: hungry.model, tools: [tools.tool("look", risk: .read)], broker: ApprovalBroker(), budget: AgentBudget(tokens: 100))
        #expect(await collect(await tight.run("loop")).last == .failed("Stopped: the task used more than 100 tokens."))
    }

    @Test func stopEndsARunWaitingForAnApproval() async throws {
        let tools = CountingTool()
        let broker = ApprovalBroker()
        let runner = AgentRunner(model: ScriptedAgentModel([ScriptedAgentModel.call("send")]).model, tools: [tools.tool("send", risk: .external)], broker: broker)
        let stream = await runner.run("send", runID: "run-1")
        let events = Task { await collect(stream) }
        while await broker.pending().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await runner.stop("run-1"))
        let done = await events.value
        #expect(tools.runs.withLock { $0 } == 0)
        #expect(done.last == .failed("Stopped."))
        #expect(await broker.pending().isEmpty)
        #expect(await runner.running.isEmpty)
    }

    @Test func undoReversesTheLastRunNewestFirst() async {
        let tools = CountingTool()
        let audit = MemoryAudit()
        let script = ScriptedAgentModel([ScriptedAgentModel.call("a"), ScriptedAgentModel.call("b", id: "c2")])
        let runner = AgentRunner(
            model: script.model, tools: [tools.tool("a", risk: .write, reversible: true), tools.tool("b", risk: .write, reversible: true)],
            policy: AgentPolicy(rules: [.write: .auto]), broker: ApprovalBroker(), audit: audit)
        _ = await collect(await runner.run("do both"))
        #expect(await runner.undo() == ["put b back", "put a back"])
        #expect(tools.undos.withLock { $0 } == 2)
        #expect(audit.undone.withLock { $0 } == [2, 1])
        #expect(await runner.undo().isEmpty)
    }

    @Test func anUnknownToolIsToldToTheModel() async {
        let script = ScriptedAgentModel([ScriptedAgentModel.call("nope")])
        let runner = AgentRunner(model: script.model, tools: [], broker: ApprovalBroker())
        let events = await collect(await runner.run("x"))
        #expect(events.last == .done("Done."))
        #expect(script.seen.withLock { $0.last!.messages.last!.text } == "There's no tool named nope.")
    }

    @Test func aModelFailureEndsTheRun() async {
        let runner = AgentRunner(model: { _, _, _ in throw ModelError.noModelAvailable("none") }, tools: [], broker: ApprovalBroker())
        let events = await collect(await runner.run("x"))
        guard case .failed(let message) = events.last else { Issue.record("should fail"); return }
        #expect(message.hasPrefix("The model couldn't answer"))
    }
}

// MARK: - Tools

/// A throwaway vault: Mindora's folder with two notes, and a personal note outside it.
struct AgentVault {
    let root: URL
    let writer = VaultWriter()
    let store: Store
    let config: ConfigStore
    let date = Date(timeIntervalSince1970: 1_797_600_000)  // 2026-12-18 in UTC
    let utc = TimeZone(identifier: "UTC")!

    init(wholeVault: Bool = false) throws {
        root = FileManager.default.temporaryDirectory.appending(path: "mindora-agent-\(UUID().uuidString)")
        store = try Store.inMemory()
        config = ConfigStore.memoryOnly(url: root.appending(path: ".mindora-test/config.json"))
        try write(".obsidian/app.json", "{}")
        try write("Mindora/Meetings/2026/12/Budget review.md", "# Budget review\nThe infra budget is approved for Q1.\n")
        try write("Mindora/People/Priya Sharma.md", "Priya runs the platform budget.\n")
        try write("Personal/Diary.md", "Private budget worries.\n")
    }

    func write(_ path: String, _ text: String) throws {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func read(_ path: String) -> String? { try? String(contentsOf: root.appending(path: path), encoding: .utf8) }

    func toolbox(wholeVault: Bool = false, meetings: MeetingTools? = nil, allowCloud: Bool = false) -> AgentToolbox {
        let vault = Vault(root: root)
        var settings = MindoraConfig.Agent()
        settings.wholeVault = wholeVault
        let agent = settings
        return AgentToolbox(settings: { (vault, agent, allowCloud) }, writer: writer, meetings: meetings, clock: { [date] in date }, timeZone: utc)
    }

    func tool(_ name: String, in box: AgentToolbox) -> AgentTool { box.tools().first { $0.name == name }! }

    func run(_ name: String, _ arguments: [String: JSONValue], in box: AgentToolbox? = nil) async throws -> ToolResult {
        try await tool(name, in: box ?? toolbox()).handler(.object(arguments), ToolContext(runID: "r", broker: ApprovalBroker()))
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

@Suite struct AgentToolTests {
    @Test func everyToolDeclaresItsRisk() throws {
        let vault = try AgentVault()
        defer { vault.cleanUp() }
        let tools = Dictionary(uniqueKeysWithValues: vault.toolbox().tools().map { ($0.name, $0.risk) })
        #expect(tools == ["vault_search": .read, "vault_read": .read, "daily_note_append": .write, "ask_user": .read])
    }

    @Test func searchFindsNotesInMindorasFolderOnly() async throws {
        let vault = try AgentVault()
        defer { vault.cleanUp() }
        let hits = try await vault.run("vault_search", ["query": .string("budget")]).text
        #expect(hits.contains("Mindora/Meetings/2026/12/Budget review.md"))
        #expect(hits.contains("Mindora/People/Priya Sharma.md"))
        #expect(!hits.contains("Diary"))
        // A name match ranks first.
        #expect(hits.hasPrefix("- Mindora/Meetings/2026/12/Budget review.md"))
        let all = try await vault.run("vault_search", ["query": .string("budget worries")], in: vault.toolbox(wholeVault: true)).text
        #expect(all.contains("Personal/Diary.md"))
        #expect(try await vault.run("vault_search", ["query": .string("zebra")]).text.hasPrefix("No notes"))
    }

    @Test func readStaysInsideItsFolder() async throws {
        let vault = try AgentVault()
        defer { vault.cleanUp() }
        let text = try await vault.run("vault_read", ["path": .string("Mindora/People/Priya Sharma.md")]).text
        #expect(text == "Priya runs the platform budget.\n")
        for path in ["Personal/Diary.md", "Mindora/../Personal/Diary.md", "/etc/hosts", "Mindora/People", "../outside.md", "Mindora/missing.md"] {
            await #expect(throws: AgentToolError.self) { try await vault.run("vault_read", ["path": .string(path)]) }
        }
        // A link out of the folder doesn't lead out of it.
        try FileManager.default.createSymbolicLink(
            at: vault.root.appending(path: "Mindora/Link.md"), withDestinationURL: vault.root.appending(path: "Personal/Diary.md"))
        await #expect(throws: AgentToolError.self) { try await vault.run("vault_read", ["path": .string("Mindora/Link.md")]) }
        let whole = try await vault.run("vault_read", ["path": .string("Personal/Diary.md")], in: vault.toolbox(wholeVault: true)).text
        #expect(whole.contains("Private"))
    }

    @Test func dailyNoteAppendWritesMindorasNoteAndUndoRemovesTheLine() async throws {
        let vault = try AgentVault()
        defer { vault.cleanUp() }
        let result = try await vault.run("daily_note_append", ["text": .string("- [ ] Call Priya\nabout the budget")])
        let path = "Mindora/Daily/2026/2026-12-18.md"
        #expect(result.text == "Added to \(path).")
        let note = try #require(vault.read(path))
        #expect(note.contains("type: daily"))
        #expect(note.contains("# 2026-12-18"))
        #expect(note.hasSuffix("- [ ] Call Priya about the budget\n"))
        try await result.undo?()
        #expect(vault.read(path)?.contains("Call Priya") == false)
        // Undone twice, or after you changed the line: left alone.
        await #expect(throws: AgentToolError.self) { try await result.undo?() }
    }

    @Test func dailyNoteAppendUsesYourOwnDailyNoteWhenItExists() async throws {
        let vault = try AgentVault()
        defer { vault.cleanUp() }
        try vault.write(".obsidian/core-plugins.json", #"["daily-notes"]"#)
        try vault.write(".obsidian/daily-notes.json", #"{"folder": "Journal", "format": "YYYY-MM-DD"}"#)
        // Not there yet: Mindora's own note, so your template still applies when you make yours.
        let first = try await vault.run("daily_note_append", ["text": .string("first")])
        #expect(first.text == "Added to Mindora/Daily/2026/2026-12-18.md.")
        try vault.write("Journal/2026-12-18.md", "# Today\n\nMy plans.\n")
        let second = try await vault.run("daily_note_append", ["text": .string("second")])
        #expect(second.text == "Added to Journal/2026-12-18.md.")
        #expect(vault.read("Journal/2026-12-18.md") == "# Today\n\nMy plans.\nsecond\n")
    }

    @Test func askUserWaitsForYourText() async throws {
        let vault = try AgentVault()
        defer { vault.cleanUp() }
        let broker = ApprovalBroker()
        let seen = Mutex<[AgentEvent]>([])
        let answering = autoAnswer(broker, .text("The Q1 one"))
        defer { answering.cancel() }
        let result = try await vault.tool("ask_user", in: vault.toolbox()).handler(
            .object(["question": .string("Which budget?")]), ToolContext(runID: "r", broker: broker, emit: { event in seen.withLock { $0.append(event) } }))
        #expect(result.text == "The Q1 one")
        guard case .approvalNeeded(let request)? = seen.withLock({ $0.first }) else { Issue.record("no question shown"); return }
        #expect(request.kind == .question && request.question == "Which budget?")
    }

    @Test func meetingToolsAreUntrustedAndLocalUnlessCloudIsAllowed() async throws {
        let fixture = try await MCPFixture()
        defer { fixture.cleanUp() }
        let vault = try AgentVault()
        defer { vault.cleanUp() }
        let meetings = MeetingTools(service: fixture.service, timeZone: TimeZone(identifier: "UTC")!)
        let box = vault.toolbox(meetings: meetings)
        #expect(Set(box.tools().map(\.name)).isSuperset(of: ["meetings_search", "meetings_list", "meeting_get", "meeting_transcript"]))
        #expect(box.tools().allSatisfy { $0.risk == .read || $0.name == "daily_note_append" })
        let result = try await vault.run("meetings_search", ["query": .string("budget")], in: box)
        #expect(result.text.contains("Budget review"))
        #expect(result.untrusted && result.localOnly)
        let cloud = try await vault.run("meetings_search", ["query": .string("budget")], in: vault.toolbox(meetings: meetings, allowCloud: true))
        #expect(!cloud.localOnly)
    }
}

// MARK: - Audit

@Suite struct AgentAuditTests {
    @Test func callsAreRowsAndChangesAreLinesInMindorasDailyNote() async throws {
        let vault = try AgentVault()
        defer { vault.cleanUp() }
        let audit = AgentAuditLog(store: vault.store, writer: vault.writer, timeZone: vault.utc, clock: { [date = vault.date] in date }) { (Vault(root: vault.root), true) }
        _ = await audit.record(AgentAction(runID: "r1", tool: "vault_search", risk: .read, arguments: #"{"query":"x"}"#, outcome: .ran, preview: "…", at: vault.date))
        let id = try #require(await audit.record(AgentAction(
            runID: "r1", tool: "daily_note_append", risk: .write, arguments: #"{"text":"hi"}"#, outcome: .ran, preview: "Added", at: vault.date)))
        let rows = try await vault.store.recentAgentActions()
        #expect(rows.map(\.tool) == ["daily_note_append", "vault_search"])
        let note = try #require(vault.read("Mindora/Daily/2026/2026-12-18.md"))
        #expect(note.contains("## Agent actions\n\n- "))
        #expect(note.contains(#"daily_note_append: {"text":"hi"}"#))
        #expect(!note.contains("vault_search"))
        await audit.markUndone(id)
        #expect(try await vault.store.recentAgentActions().first?.outcome == "undone")
        #expect(vault.read("Mindora/Daily/2026/2026-12-18.md")?.contains("undid daily_note_append") == true)
    }

    @Test func theToolsLineGoesAboveTheLog() async throws {
        let vault = try AgentVault()
        defer { vault.cleanUp() }
        let daily = DailyNote(vault: Vault(root: vault.root), writer: vault.writer, timeZone: vault.utc)
        try await daily.log("daily_note_append: x", at: vault.date)
        let url = daily.mindoraNote(on: vault.date).url
        try await daily.append("- my line", to: url, date: vault.date)
        let note = try #require(vault.read("Mindora/Daily/2026/2026-12-18.md"))
        let line = try #require(note.range(of: "- my line"))
        let log = try #require(note.range(of: DailyNote.logHeading))
        #expect(line.lowerBound < log.lowerBound)
        try await daily.remove("- my line", from: url)
        #expect(vault.read("Mindora/Daily/2026/2026-12-18.md")?.contains("my line") == false)
    }

    @Test func noDailyNoteLinesWhenTurnedOff() async throws {
        let vault = try AgentVault()
        defer { vault.cleanUp() }
        let audit = AgentAuditLog(store: vault.store, writer: vault.writer) { (Vault(root: vault.root), false) }
        _ = await audit.record(AgentAction(runID: "r", tool: "daily_note_append", risk: .write, arguments: "{}", outcome: .ran, preview: ""))
        #expect(!FileManager.default.fileExists(atPath: vault.root.appending(path: "Mindora/Daily").path))
        #expect(try await vault.store.recentAgentActions().count == 1)
    }

    @Test func oldRowsArePruned() async throws {
        let store = try Store.inMemory()
        let now = Date()
        try await store.recordAgentAction(AgentAction(runID: "old", tool: "t", risk: .read, arguments: "{}", outcome: .ran, preview: "", at: now.addingTimeInterval(-400 * 86_400)))
        try await store.recordAgentAction(AgentAction(runID: "new", tool: "t", risk: .read, arguments: "{}", outcome: .ran, preview: "", at: now))
        try await store.pruneHistory(now: now)
        #expect(try await store.recentAgentActions().map(\.runID) == ["new"])
    }
}

// MARK: - Routing and the socket

/// A tool-calling backend that answers with text, recording each call.
final class FakeToolProvider: ToolCallingProvider {
    let id: ProviderID
    let name: String
    let kind: ProviderKind
    let calls = Mutex(0)

    init(_ id: ProviderID, kind: ProviderKind) {
        self.id = id
        name = id.rawValue
        self.kind = kind
    }

    func models() async throws -> [String] { ["model-\(name)"] }

    func complete(_ messages: [ChatMessage], model: String, maxTokens: Int) async throws -> ChatReply {
        ChatReply(text: "chat", provider: id, model: model)
    }

    func completeWithTools(_ messages: [AgentMessage], tools: [ToolSpec], model: String, maxTokens: Int) async throws -> AgentTurn {
        calls.withLock { $0 += 1 }
        return AgentTurn(text: "answer from \(name)", toolCalls: [], provider: id, model: model)
    }
}

@Suite struct AgentRoutingTests {
    func router(_ routing: RoutingMode, _ providers: [any ModelProvider]) -> ModelRouter {
        let config = ConfigStore.memoryOnly(
            MindoraConfig(models: .init(routing: routing)), url: FileManager.default.temporaryDirectory.appending(path: "mindora-agent-\(UUID().uuidString).json"))
        return ModelRouter(config: config) { _ in providers }
    }

    @Test func localOnlyNeverReachesTheCloud() async throws {
        let local = FakeToolProvider(.ollama, kind: .local)
        let cloud = FakeToolProvider(.anthropic, kind: .cloud)
        let turn = try await router(.localOnly, [cloud, local]).completeWithTools([.user("hi")], tools: [], request: ChatRequest(messages: []))
        #expect(turn.provider == .ollama)
        #expect(cloud.calls.withLock { $0 } == 0)
    }

    @Test func privateRunsStayLocalWhateverTheMode() async throws {
        let local = FakeToolProvider(.ollama, kind: .local)
        let cloud = FakeToolProvider(.anthropic, kind: .cloud)
        let turn = try await router(.auto, [cloud, local]).completeWithTools(
            [.user("hi")], tools: [], request: ChatRequest(messages: [], privacy: .local))
        #expect(turn.provider == .ollama)
        #expect(cloud.calls.withLock { $0 } == 0)
    }

    @Test func backendsWithoutToolsAreSkipped() async throws {
        let plain = FakeProvider(.lmStudio, kind: .local, models: ["m"])
        let tools = FakeToolProvider(.ollama, kind: .local)
        let turn = try await router(.localOnly, [plain, tools]).completeWithTools([.user("hi")], tools: [], request: ChatRequest(messages: []))
        #expect(turn.provider == .ollama)
        #expect(plain.log.allSatisfy { $0 == "models" })
    }
}

@Suite struct AgentAPITests {
    func setUp(allowed: Bool) async throws -> (JSONRPCRouter, AgentVault) {
        let vault = try AgentVault()
        try await vault.config.update {
            $0.agent.allowFromScripts = allowed
            $0.models.routing = .localOnly
        }
        let models = ModelRouter(config: vault.config) { _ in [FakeToolProvider(.ollama, kind: .local)] }
        let agent = AgentService(router: models, store: vault.store, config: vault.config, writer: vault.writer)
        let api = JSONRPCRouter()
        await api.installAgentAPI(agent: agent, config: vault.config)
        return (api, vault)
    }

    final class Lines: Sendable {
        let items = Mutex<[String]>([])
    }

    func send(_ api: JSONRPCRouter, _ method: String, _ params: [String: JSONValue], notes: Lines? = nil) async throws -> [String: JSONValue] {
        let line = try JSONEncoder().encode(JSONValue.object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string(method), "params": .object(params)]))
        let reply = await api.handle(line: line) { data in
            if let text = String(data: data, encoding: .utf8) { notes?.items.withLock { $0.append(text) } }
        }
        guard let reply, case .object(let object) = try JSONDecoder().decode(JSONValue.self, from: reply) else { return [:] }
        return object
    }

    @Test func offUntilYouAllowIt() async throws {
        let (api, vault) = try await setUp(allowed: false)
        defer { vault.cleanUp() }
        for method in ["agent.run", "agent.approve", "agent.stop", "agent.undo", "agent.log", "agent.list"] {
            let reply = try await send(api, method, method == "agent.run" ? ["task": .string("hi")] : ["id": .string("x")])
            #expect(reply["error"]?["code"]?.numberValue == -32_001, "\(method)")
        }
    }

    @Test func aRunStreamsEventsThenItsResult() async throws {
        let (api, vault) = try await setUp(allowed: true)
        defer { vault.cleanUp() }
        let notes = Lines()
        let reply = try await send(api, "agent.run", ["task": .string("say hi")], notes: notes)
        #expect(reply["result"]?["ok"] == .bool(true))
        #expect(reply["result"]?["text"]?.stringValue == "answer from ollama")
        #expect(notes.items.withLock { $0 }.contains { $0.contains(#""method":"agent.event""#) && $0.contains(#""kind":"done""#) })
        #expect(try await send(api, "agent.run", ["task": .string("  ")])["error"] != nil)
        #expect(try await send(api, "agent.approve", ["id": .string("nope"), "answer": .string("once")])["result"]?["answered"] == .bool(false))
        #expect(try await send(api, "agent.approve", ["id": .string("nope"), "answer": .string("maybe")])["error"] != nil)
        #expect(try await send(api, "agent.undo", [:])["result"]?["undone"] == .array([]))
    }
}

// MARK: - Review fixes

@Suite struct AgentReviewFixTests {
    @Test func stoppingSkipsTheTurnsRemainingCalls() async throws {
        let started = Mutex(false)
        let later = CountingTool()
        let slow = AgentTool(name: "slow", description: "", parameters: .schema([:]), risk: .write) { _, _ in
            started.withLock { $0 = true }
            try await Task.sleep(for: .seconds(30))
            return ToolResult(text: "slow ran")
        }
        let turn = AgentTurn(
            text: "", toolCalls: [ToolCall(id: "c1", name: "slow", arguments: .object([:])), ToolCall(id: "c2", name: "later", arguments: .object([:]))],
            provider: .ollama, model: "fake")
        let runner = AgentRunner(
            model: ScriptedAgentModel([turn]).model, tools: [slow, later.tool("later", risk: .write)], policy: AgentPolicy(rules: [.write: .auto]),
            broker: ApprovalBroker())
        let stream = await runner.run("both", runID: "r")
        let events = Task { await collect(stream) }
        while !started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        await runner.stop("r")
        #expect(await events.value.last == .failed("Stopped."))
        #expect(later.runs.withLock { $0 } == 0)
    }

    @Test func aStoppedRunsDenialIsStillLogged() async throws {
        let store = try Store.inMemory()
        let audit = AgentAuditLog(store: store, writer: VaultWriter()) { (nil, false) }
        let broker = ApprovalBroker()
        let runner = AgentRunner(
            model: ScriptedAgentModel([ScriptedAgentModel.call("send")]).model, tools: [CountingTool().tool("send", risk: .external)], broker: broker,
            audit: audit)
        let stream = await runner.run("send", runID: "r")
        let events = Task { await collect(stream) }
        while await broker.pending().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        await runner.stop("r")
        _ = await events.value
        #expect(try await store.recentAgentActions().map(\.outcome) == ["denied"])
    }

    @Test func anAnswerSentAsSoonAsItsShownCounts() async {
        let broker = ApprovalBroker(timeout: .seconds(5))
        let request = ApprovalRequest(id: "quick", runID: "r", tool: "t", arguments: "{}", risk: .write, reason: "")
        let answer = await broker.ask(request, announce: { Task { await broker.answer("quick", .once) } })
        #expect(answer == .once)
    }

    @Test func notesAreUntrustedAndMindorasStayLocal() async throws {
        let vault = try AgentVault()
        defer { vault.cleanUp() }
        let note = try await vault.run("vault_read", ["path": .string("Mindora/People/Priya Sharma.md")])
        #expect(note.untrusted && note.localOnly)
        let search = try await vault.run("vault_search", ["query": .string("budget")])
        #expect(search.untrusted && search.localOnly)
        let personal = try await vault.run("vault_read", ["path": .string("Personal/Diary.md")], in: vault.toolbox(wholeVault: true))
        #expect(personal.untrusted && !personal.localOnly)
        let cloud = try await vault.run("vault_read", ["path": .string("Mindora/People/Priya Sharma.md")], in: vault.toolbox(allowCloud: true))
        #expect(!cloud.localOnly)
    }

    @Test func hugeNumbersDontCrash() async throws {
        #expect(JSONValue.number(1e20).clampedInt(1...30) == 30)
        #expect(JSONValue.number(-1e300).clampedInt() == -(1 << 52))
        #expect(JSONValue.number(.nan).clampedInt() == nil)
        #expect(JSONValue.number(.infinity).clampedInt() == nil)
        #expect(JSONValue.string("5").clampedInt() == nil)
        let vault = try AgentVault()
        defer { vault.cleanUp() }
        let hits = try await vault.run("vault_search", ["query": .string("budget"), "limit": .number(1e20)])
        #expect(hits.text.contains("Budget review"))
    }

    @Test func callsWithoutIdsGetIdsOfTheirOwn() {
        let message = JSONValue.object(["tool_calls": .array([
            .object(["function": .object(["name": .string("a"), "arguments": .string("{}")])]),
            .object(["function": .object(["name": .string("b"), "arguments": .string("{}")])]),
        ])])
        let first = OpenAIToolFormat.toolCalls(message).map(\.id)
        let second = OpenAIToolFormat.toolCalls(message).map(\.id)
        #expect(Set(first + second).count == 4)
        // Anthropic takes only an object as a call's input.
        let odd = AgentMessage(role: .assistant, text: "", toolCalls: [ToolCall(id: "x", name: "a", arguments: .array([]))])
        let (_, messages) = AnthropicToolFormat.request([.user("hi"), odd])
        #expect(messages.compactJSON.contains(#""input":{}"#))
    }
}
