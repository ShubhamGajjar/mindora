import AppKit
import Foundation
import MindoraCore
import SwiftUI

/// Agents: your agents and what they may do, the MCP servers and coding agents they use, skills,
/// schedules, the model gateway, and Mindora's own MCP server for Claude Code and other AI apps.
/// Imports live in Settings → Import.
struct AgentsSectionView: View {
    let services: MainWindowServices
    @State private var allowChanges = false
    @State private var allowControl = false
    @State private var allowChangesError: String?
    @State private var tools: [MCPTool] = []
    @State private var cliInstalled = false
    @State private var agentConfig = MindoraConfig.Agent()
    @State private var profiles: [AgentProfile] = []
    @State private var servers: [(name: String, state: String)] = []
    @State private var coding: [AgentFeatures.CodingAgent] = []
    @State private var skills: [AgentFeatures.SkillRow] = []
    @State private var skillsNote: String?
    @State private var schedules: [ScheduleStatus] = []
    @State private var scheduleNote: [String: String] = [:]
    @State private var gateway: AgentFeatures.Gateway?
    @State private var actions: [StoredAgentAction] = []
    @State private var undoable: Set<String> = []
    @State private var undoNote: String?
    @SceneStorage("agents.tab") private var tab = Tab.overview

    /// Agents' views, as tabs in the header (D2).
    enum Tab: String, CaseIterable, Identifiable {
        case overview, skills, schedules, activity
        var id: Self { self }
        var title: String {
            switch self {
            case .overview: "Overview"
            case .skills: "Skills"
            case .schedules: "Schedules"
            case .activity: "Activity"
            }
        }
    }

    static let addCommand = "claude mcp add --transport stdio mindora -- ~/.local/bin/mindora mcp"
    static let cliPath = ("~/.local/bin/mindora" as NSString).expandingTildeInPath

    var body: some View {
        SectionPage(
            .agents,
            tabs: AnyView(ToolbarTabs("Agents tab", selection: $tab, options: Tab.allCases) { $0.title })
        ) {
            Form {
                switch tab {
                case .overview:
                    if services.agentFeatures != nil {
                        yourAgents
                        permissions
                        mcpClients
                        codingAgents
                        gatewaySection
                    }
                    mcpServer
                case .skills:
                    if services.agentFeatures != nil { skillsSection } else { unavailable }
                case .schedules:
                    if services.agentFeatures != nil { schedulesSection } else { unavailable }
                case .activity:
                    if services.agentFeatures != nil { activitySection } else { unavailable }
                }
            }
            .formStyle(.grouped)
        }
        // A link from Settings may ask for a tab (D2 review).
        .onAppear { if let asked = SectionTabRequest.take(.agents, as: Tab.self) { tab = asked } }
        .task {
            tools = services.mcpTools()
            cliInstalled = FileManager.default.isExecutableFile(atPath: Self.cliPath)
            await reload()
        }
        .task {
            for await config in await services.config.changes() {
                allowChanges = config.mcp.allowChanges
                allowControl = config.mcp.allowControl
                let changed = config.agent != agentConfig
                agentConfig = config.agent
                if changed { await reload() }
            }
        }
    }

    /// Everything from the live services (on open and when agent settings change).
    private func reload() async {
        guard let features = services.agentFeatures else { return }
        async let profiles = features.agents()
        async let servers = features.mcpServers()
        async let coding = features.codingAgents()
        async let skills = features.skills()
        async let schedules = features.schedules()
        async let gateway = features.gateway()
        async let actions = features.recentActions()
        async let undoable = features.undoableRuns()
        self.profiles = await profiles
        self.servers = await servers.sorted { $0.key < $1.key }.map { (name: $0.key, state: $0.value) }
        self.coding = await coding
        self.skills = await skills
        self.schedules = await schedules
        self.gateway = await gateway
        self.actions = Array(await actions.prefix(40))
        self.undoable = await undoable
    }

    private func setAgent(_ change: @escaping @Sendable (inout MindoraConfig.Agent) -> Void) {
        Task { try? await services.config.update { change(&$0.agent) } }
    }

    // MARK: Your agents

    private var yourAgents: some View {
        Section {
            ForEach(profiles, id: \.name) { profile in
                LabeledContent {
                    Text(profile.model.map { "\($0.provider)/\($0.model)" } ?? (profile.localOnly ? "local only" : "usual model"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(profile.name.capitalized)
                        Text(profile.description).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        } header: {
            Text("Your agents")
        } footer: {
            Text("Ask one by name in the Assistant or with `mindora agent --as <name>`. Add your own as a note in your vault's Mindora/Agents; the built-in ones are written there for you to read and change.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Permissions and recent actions

    private var permissions: some View {
        Section {
            Toggle("Let the terminal run the agent", isOn: Binding(get: { agentConfig.allowFromScripts }, set: { value in setAgent { $0.allowFromScripts = value } }))
            Toggle("Let schedules make changes you can undo", isOn: Binding(get: { agentConfig.schedulesMayWrite }, set: { value in setAgent { $0.schedulesMayWrite = value } }))
            // "Always Allow" choices, each one click from being asked about again (A1).
            ForEach(agentConfig.alwaysAllow, id: \.self) { tool in
                LabeledContent {
                    Button("Forget") { setAgent { $0.alwaysAllow.removeAll { $0 == tool } } }
                        .help("Ask before \(tool.replacingOccurrences(of: "_", with: " ")) again")
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(tool.replacingOccurrences(of: "_", with: " ")).font(.callout.weight(.medium))
                        Text("Always allowed").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("What the agent may do")
        } footer: {
            Text("The agent asks before changes, following your rules in config.json (`agent.rules`). Everything it does is in Activity and in your daily note, and changes can be undone from the Assistant or with `mindora undo`.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Activity

    private var activitySection: some View {
        Section {
            if actions.isEmpty {
                Text("Nothing yet. Each tool call by an agent, a schedule or an AI app shows here.").foregroundStyle(.secondary)
            }
            ForEach(Array(actions.enumerated()), id: \.offset) { index, action in
                ActivityRow(
                    action: action,
                    // Undo once per run, on its newest row (D8).
                    canUndo: undoable.contains(action.runID) && !actions.prefix(index).contains { $0.runID == action.runID },
                    undo: { undoRun(action.runID) })
            }
            if let undoNote {
                Text(undoNote).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Recent actions")
        } footer: {
            Text("Reads are grey, changes blue, denials amber. Undo puts back everything that run changed, for runs since Mindora started; older ones with `mindora undo`.")
                .foregroundStyle(.secondary)
        }
    }

    private func undoRun(_ runID: String) {
        guard let features = services.agentFeatures else { return }
        Feedback.commit(.decided)
        Task {
            let done = await features.undo(runID)
            undoNote = done.isEmpty ? "Nothing left to undo in that run." : "Undone: " + done.joined(separator: ", ")
            await reload()
        }
    }

    private var unavailable: some View {
        Text("Needs the running app.").foregroundStyle(.secondary)
    }

    // MARK: MCP servers the agent uses

    private var mcpClients: some View {
        Section {
            if servers.isEmpty {
                Text("None added.").foregroundStyle(.secondary)
            }
            ForEach(servers, id: \.name) { server in
                LabeledContent(server.name) {
                    HStack(spacing: 6) {
                        StatusDot(on: !server.state.hasPrefix("failed") && server.state != "off")
                        Text(server.state).foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("MCP servers")
        } footer: {
            Text("Tools from other MCP servers, for the agent. Add them to `agent.mcpServers` in config.json, in Claude Desktop's shape; a server's tokens go in the Keychain. Read-only hints count only for servers you mark `trusted`.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Coding agents (ACP)

    private var codingAgents: some View {
        Section {
            ForEach(coding) { agent in
                LabeledContent {
                    HStack(spacing: 6) {
                        StatusDot(on: agent.installed && agent.enabled)
                        Text(!agent.enabled ? "Off" : agent.installed ? "Ready" : "Not installed").foregroundStyle(.secondary)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(agent.name.capitalized)
                        Text(agent.command).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        } header: {
            Text("Coding agents")
        } footer: {
            Text("The agent hands coding tasks to these through the Agent Client Protocol (`code_task`), in a project folder you name. What they want to change comes to you for approval, and can be undone. Mindora is an ACP agent too: `mindora acp` in Zed, JetBrains or T3 Code.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Skills

    private var skillsSection: some View {
        Section {
            if skills.isEmpty {
                Text("No skills yet.").foregroundStyle(.secondary)
            }
            ForEach(skills) { skill in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(skill.name)
                        if !skill.own { Text("from ~/.agents/skills").font(.caption2).foregroundStyle(.secondary) }
                    }
                    Text(skill.description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                .accessibilityElement(children: .combine)
            }
            HStack {
                Button("Share as ~/.agents/skills") {
                    guard let features = services.agentFeatures else { return }
                    Task { skillsNote = await features.linkSkills() }
                }
                if let skillsNote { Text(skillsNote).font(.caption).foregroundStyle(.secondary) }
            }
        } header: {
            Text("Skills")
        } footer: {
            Text("Procedures the agent follows, in your vault's Mindora/Skills (the Agent Skills format: a folder with a SKILL.md). Shared as ~/.agents/skills, Claude Code, OpenCode and Hermes use them too.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Schedules

    private var schedulesSection: some View {
        Section {
            if schedules.isEmpty {
                Text("No schedules yet.").foregroundStyle(.secondary)
            }
            ForEach(schedules, id: \.name) { schedule in
                LabeledContent {
                    HStack(spacing: 8) {
                        if let note = scheduleNote[schedule.name] {
                            Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Button("Run now") { runNow(schedule.name) }
                            .disabled(scheduleNote[schedule.name] == "Running…")
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(schedule.name + (schedule.enabled ? "" : " (off)"))
                        Text(Self.scheduleLine(schedule)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("Schedules")
        } footer: {
            Text("Tasks the agent does on its own: a note with `type: schedule` in your vault's Mindora/Schedules, with `when: weekdays at 08:30`, `when: after a meeting`, or `watch: ~/Downloads`. Answers go to your daily note.")
                .foregroundStyle(.secondary)
        }
    }

    static func scheduleLine(_ schedule: ScheduleStatus) -> String {
        var parts = [schedule.when]
        if let next = schedule.next { parts.append("next \(next.formatted(date: .abbreviated, time: .shortened))") }
        if let outcome = schedule.outcome { parts.append("last: \(outcome)") }
        return parts.joined(separator: " · ")
    }

    private func runNow(_ name: String) {
        guard let features = services.agentFeatures else { return }
        scheduleNote[name] = "Running…"
        Task {
            do {
                _ = try await features.runSchedule(name)
                scheduleNote[name] = "Done"
            } catch {
                scheduleNote[name] = "Didn't run"
            }
            schedules = await features.schedules()
        }
    }

    // MARK: Model gateway

    private var gatewaySection: some View {
        Section {
            Toggle("Model gateway for other agents", isOn: Binding(get: { agentConfig.gateway.enabled }, set: { value in setAgent { $0.gateway.enabled = value } }))
            if let gateway, gateway.enabled {
                if let problem = gateway.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Brand.needsApproval)
                }
                CommandRow(command: gateway.url, label: "Gateway base URL")
                if let token = gateway.token {
                    Button("Copy API key") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(token, forType: .string)
                    }
                }
            }
        } header: {
            Text("Model gateway")
        } footer: {
            Text("An OpenAI-compatible endpoint on this Mac only, so Hermes, OpenCode or T3 Code can use your models through Mindora's routing. In Local-only mode they get only local models.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: MCP

    private var readTools: [MCPTool] { tools.filter(\.isReadOnly) }
    private var changeTools: [MCPTool] { tools.filter { !$0.isReadOnly } }

    private var mcpServer: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text("Add Mindora to Claude Code")
                CommandRow(command: Self.addCommand, label: "Command to add Mindora")
            }
            LabeledContent("Terminal command") {
                HStack(spacing: 6) {
                    StatusDot(on: cliInstalled)
                    Text(cliInstalled ? "Installed in ~/.local/bin" : "Not installed: run make install-tui")
                        .foregroundStyle(.secondary)
                }
            }
            Toggle("Let AI apps make changes", isOn: Binding(
                get: { allowChanges },
                set: { value in
                    let previous = allowChanges
                    allowChanges = value
                    allowChangesError = nil
                    Task {
                        do {
                            try await services.config.update { $0.mcp.allowChanges = value }
                        } catch {
                            // Show the setting as it really is, not as it was asked to be.
                            allowChanges = previous
                            allowChangesError = "Mindora couldn't save this setting: \(error.localizedDescription)"
                        }
                    }
                }))
            if let allowChangesError {
                Text(allowChangesError)
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            // The riskiest rung of the ladder (read, change, control), so it's said in amber.
            Toggle(isOn: Binding(get: { allowControl }, set: { value in
                allowControl = value
                Task { try? await services.config.update { $0.mcp.allowControl = value } }
            })) {
                Text("Allow control from scripts")
                Text("Any program running as you can type into apps through Mindora, read a call's window, delete slides and change where models run.")
                    .foregroundStyle(allowControl ? Brand.needsApproval : .secondary)
            }
            LabeledContent("Tools") {
                Text("\(readTools.count) to read, always on; \(changeTools.count) that change things, \(allowChanges ? "on" : "off")")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
            DisclosureGroup("Tool names") {
                Text(readTools.map(\.name).joined(separator: ", "))
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Read tools: \(readTools.map(\.name).joined(separator: ", "))")
                Text(changeTools.map(\.name).joined(separator: ", "))
                    .font(.callout.monospaced())
                    .foregroundStyle(allowChanges ? .primary : .secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Change tools: \(changeTools.map(\.name).joined(separator: ", "))")
            }
        } header: {
            Text("Mindora's MCP server")
        } footer: {
            Text("`mindora mcp` relays to this app, opening it if needed. AI apps can always read your meetings, transcripts and summaries. With changes on, they can also rename meetings, write notes and summaries, start and stop recording, change meeting settings, move meetings to the Trash and import meetings. The tools use Yogurt's names, so prompts written for Yogurt keep working.")
                .foregroundStyle(.secondary)
        }
    }

}

extension MCPTool {
    /// Tools marked `readOnlyHint`; the rest need "Let AI apps make changes".
    var isReadOnly: Bool {
        if case .object(let hints)? = annotations, case .bool(let readOnly)? = hints["readOnlyHint"] { return readOnly }
        return false
    }
}

// MARK: - Previews

private struct AgentsPreview: View {
    var body: some View {
        AgentsSectionView(services: PreviewModels.services()).frame(width: 760, height: 760)
    }
}

#Preview("Agents") { AgentsPreview() }
#Preview("Agents, dark") { AgentsPreview().preferredColorScheme(.dark) }
#Preview("Agents, large text") { AgentsPreview().dynamicTypeSize(.accessibility2) }

/// One row of the activity log (D8): what an agent, a schedule or an AI app did through Mindora.
/// Reads are grey, changes blue (with Undo while it can be), denials amber.
struct ActivityRow: View {
    let action: StoredAgentAction
    var canUndo = false
    var undo: () -> Void = {}

    enum Kind: Equatable { case read, change, denied, failed }

    static func kind(of action: StoredAgentAction) -> Kind {
        switch action.outcome {
        case "denied": .denied
        case "failed": .failed
        case "undone": .read
        default: action.risk == RiskClass.read.rawValue ? .read : .change
        }
    }

    private var color: Color {
        switch Self.kind(of: action) {
        case .read: Palette.secondaryText.opacity(0.5)
        case .change: Brand.blue
        case .denied, .failed: Brand.needsApproval
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(action.tool.replacingOccurrences(of: "_", with: " ")).font(.callout.weight(.medium))
                Text("\(action.at.formatted(date: .abbreviated, time: .shortened)) · \(action.outcome)\(action.preview.isEmpty ? "" : " · \(action.preview.prefix(80))")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if canUndo {
                Button("Undo", action: undo)
                    .help("Puts back everything this run changed")
            }
        }
        .accessibilityElement(children: .combine)
    }
}
