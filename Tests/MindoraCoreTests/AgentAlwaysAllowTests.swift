import Foundation
import Synchronization
import Testing
@testable import MindoraCore

/// A1: "Always Allow", remembered across restarts, and harmless tools such as opening an app.
@Suite struct AgentAlwaysAllowTests {
    private func asked(_ events: [AgentEvent]) -> Bool {
        events.contains { if case .approvalNeeded = $0 { true } else { false } }
    }

    @Test func alwaysAllowedToolsRunButSomeoneElsesWordsStillAsk() {
        let policy = AgentPolicy(alwaysAllowed: ["note", "send"])
        #expect(policy.decide(.write, untrustedInContext: false, approvedForSession: false, tool: "note") == .run)
        #expect(policy.decide(.write, untrustedInContext: false, approvedForSession: false, tool: "other") != .run)
        // A message from someone else in the task: sending still asks.
        #expect(policy.decide(.external, untrustedInContext: true, approvedForSession: false, tool: "send") != .run)
        // Your rule of deny wins.
        let strict = AgentPolicy(rules: [.write: .deny], alwaysAllowed: ["note"])
        if case .deny = strict.decide(.write, untrustedInContext: false, approvedForSession: false, tool: "note") {} else {
            Issue.record("deny should win over always allowed")
        }
    }

    @Test func alwaysIsRememberedAndNotAskedAgain() async {
        let tools = CountingTool()
        let broker = ApprovalBroker()
        let kept = Mutex<Set<String>>([])
        let runner = AgentRunner(
            model: ScriptedAgentModel([ScriptedAgentModel.call("note"), ScriptedAgentModel.answer("ok"), ScriptedAgentModel.call("note"), ScriptedAgentModel.answer("ok")]).model,
            tools: [tools.tool("note", risk: .write)], broker: broker,
            remembered: { kept.withLock { $0 } }, remember: { tool in kept.withLock { _ = $0.insert(tool) } })
        let answering = autoAnswer(broker, .always)
        #expect(asked(await collect(await runner.run("one"))))
        answering.cancel()
        #expect(kept.withLock { $0 } == ["note"])
        #expect(!asked(await collect(await runner.run("two"))), "remembered, so not asked")
        #expect(tools.runs.withLock { $0 } == 2)
        // Forgotten: asked again.
        kept.withLock { $0.removeAll() }
        let script = ScriptedAgentModel([ScriptedAgentModel.call("note"), ScriptedAgentModel.answer("ok")])
        let fresh = AgentRunner(model: script.model, tools: [tools.tool("note", risk: .write)], broker: broker, remembered: { kept.withLock { $0 } })
        let denying = autoAnswer(broker, .deny)
        defer { denying.cancel() }
        #expect(asked(await collect(await fresh.run("three"))))
    }

    @Test func aToolThatAlwaysAsksIsNeverRemembered() async {
        let broker = ApprovalBroker()
        let kept = Mutex<Set<String>>([])
        let camera = AgentTool(name: "camera", description: "", parameters: .schema([:]), risk: .write, alwaysAsk: true) { _, _ in ToolResult(text: "ok") }
        let runner = AgentRunner(
            model: ScriptedAgentModel([ScriptedAgentModel.call("camera"), ScriptedAgentModel.answer("ok"), ScriptedAgentModel.call("camera"), ScriptedAgentModel.answer("ok")]).model,
            tools: [camera], broker: broker, remembered: { kept.withLock { $0 } }, remember: { tool in kept.withLock { _ = $0.insert(tool) } })
        let answering = autoAnswer(broker, .always)
        defer { answering.cancel() }
        _ = await collect(await runner.run("one"))
        #expect(kept.withLock { $0 }.isEmpty)
        #expect(asked(await collect(await runner.run("two"))))
    }

    @Test func openingAnAppDoesntAsk() async {
        let opened = Mutex(0)
        let open = AgentTool(name: "app_open", description: "", parameters: .schema([:]), risk: .write, harmless: true) { _, _ in
            opened.withLock { $0 += 1 }
            return ToolResult(text: "Opened Spotify.")
        }
        let audit = MemoryAudit()
        let runner = AgentRunner(
            model: ScriptedAgentModel([ScriptedAgentModel.call("app_open"), ScriptedAgentModel.answer("ok")]).model, tools: [open],
            broker: ApprovalBroker(), audit: audit)
        #expect(!asked(await collect(await runner.run("open spotify"))))
        #expect(opened.withLock { $0 } == 1)
        #expect(audit.outcomes == ["app_open:ran"], "still in Activity")
        // Your rule of deny still wins.
        let denied = AgentRunner(
            model: ScriptedAgentModel([ScriptedAgentModel.call("app_open"), ScriptedAgentModel.answer("ok")]).model, tools: [open],
            policy: AgentPolicy(rules: [.write: .deny]), broker: ApprovalBroker())
        _ = await collect(await denied.run("open spotify"))
        #expect(opened.withLock { $0 } == 1)
        // A tool that always asks can't be harmless.
        #expect(!AgentTool(name: "x", description: "", parameters: .schema([:]), risk: .read, alwaysAsk: true, harmless: true) { _, _ in ToolResult(text: "") }.harmless)
    }

    @Test func theListIsKeptInConfigAndCarriedIntoAgents() throws {
        let json = #"{"alwaysAllow": ["app_quit", "", "volume_set"]}"#
        let agent = try JSONDecoder().decode(MindoraConfig.Agent.self, from: Data(json.utf8))
        #expect(agent.alwaysAllow == ["app_quit", "volume_set"])
        #expect(agent.policy.alwaysAllowed.isEmpty, "read live at each call, never copied into a run's policy")
        let round = try JSONDecoder().decode(MindoraConfig.Agent.self, from: JSONEncoder().encode(agent))
        #expect(round.alwaysAllow == agent.alwaysAllow)
    }

    @Test func openingAnAppAsksWhenSomeoneElsesWordsAreInTheTask() async {
        let tools = CountingTool()
        let open = AgentTool(name: "app_open", description: "", parameters: .schema([:]), risk: .write, harmless: true) { _, _ in ToolResult(text: "Opened.") }
        let broker = ApprovalBroker()
        let runner = AgentRunner(
            model: ScriptedAgentModel([
                ScriptedAgentModel.call("read_mail"), ScriptedAgentModel.call("app_open", id: "c2"), ScriptedAgentModel.answer("ok"),
            ]).model,
            tools: [tools.tool("read_mail", risk: .read, untrusted: true), open], broker: broker)
        let denying = autoAnswer(broker, .deny)
        defer { denying.cancel() }
        let seen = Mutex<[ApprovalRequest]>([])
        let watcher = Task { for await requests in await broker.changes() { seen.withLock { $0 += requests } } }
        defer { watcher.cancel() }
        #expect(asked(await collect(await runner.run("read my mail and open what it says"))))
        #expect(seen.withLock { $0.allSatisfy { $0.remembers == false } }, "no Always on a harmless tool's prompt")
    }

    @Test func onlyCallsThatCanBeRememberedOfferAlways() async {
        let broker = ApprovalBroker()
        let seen = Mutex<[ApprovalRequest]>([])
        let watcher = Task {
            for await requests in await broker.changes() {
                for request in requests {
                    seen.withLock { $0.append(request) }
                    await broker.answer(request.id, .deny)
                }
            }
        }
        defer { watcher.cancel() }
        let note = CountingTool().tool("note", risk: .write)
        let camera = AgentTool(name: "camera", description: "", parameters: .schema([:]), risk: .write, alwaysAsk: true) { _, _ in ToolResult(text: "") }
        let runner = AgentRunner(
            model: ScriptedAgentModel([ScriptedAgentModel.call("note"), ScriptedAgentModel.call("camera", id: "c2"), ScriptedAgentModel.answer("ok")]).model,
            tools: [note, camera], broker: broker)
        _ = await collect(await runner.run("both"))
        #expect(seen.withLock { $0.map(\.tool) } == ["note", "camera"])
        #expect(seen.withLock { $0.map(\.remembers) } == [true, false])
    }

    @Test func ofTheMacToolsOnlyOpeningAnAppIsHarmless() throws {
        let fixture = try MacToolsFixture()
        #expect(fixture.tools.filter(\.harmless).map(\.name) == ["app_open"])
    }
}

/// D8: Activity's Undo is offered only for finished runs with changes.
@Suite struct UndoableRunsTests {
    @Test func aFinishedRunWithAChangeIsUndoable() async {
        let tools = CountingTool()
        let runner = AgentRunner(
            model: ScriptedAgentModel([ScriptedAgentModel.call("note"), ScriptedAgentModel.answer("ok")]).model,
            tools: [tools.tool("note", risk: .write, reversible: true)], policy: AgentPolicy(rules: [.write: .auto]), broker: ApprovalBroker())
        _ = await collect(await runner.run("write", runID: "r1"))
        #expect(await runner.undoableRuns == ["r1"])
        _ = await runner.undo(runID: "r1")
        #expect(await runner.undoableRuns.isEmpty)
    }
}
