import Foundation
import MindoraCore
import MindoraPlatform
import MindoraUI

extension AppServices {
    /// The services behind the main window's Models, Vault, Notch, Agents and Settings sections (Settings → Import included):
    /// the same config, router, store, shell and notch as the menu and the Settings window. The
    /// section models are the window's own, so a key typed in one window isn't half-shown in the other.
    func windowServices() -> MainWindowServices {
        let (meetings, jobs, models, config, store, secrets, catalog) = (meetings, jobs, models, config, store, secrets, catalog)
        let yogurt = MainWindowServices.YogurtActions(
            pending: {
                let client = StdioMCPClient(executable: YogurtImporter.binary)
                do {
                    let (all, new) = try await YogurtImporter(client: client, service: meetings, prepare: Self.openYogurt).pending()
                    await client.close()
                    return (all.count, new.count)
                } catch {
                    await client.close()
                    throw error
                }
            },
            start: { _ = try await jobs.enqueue(YogurtImporter.job, payload: "") },
            isInstalled: { FileManager.default.isExecutableFile(atPath: YogurtImporter.binary.path) })
        var services = MainWindowServices(
            config: config, router: models,
            models: ModelSettingsModel(
                config: config, router: models, store: store, secrets: secrets, catalog: catalog,
                discover: { await AppServices.discoverModels() }),
            vault: VaultSettingsModel(config: config), shell: shell, notch: notch, permissions: permissions,
            meetings: MeetingsSettings(config: config, store: store, permissions: permissions),
            mcpTools: { MeetingTools(service: meetings, router: models).all() },
            yogurt: yogurt,
            speechStatus: {
                switch await LiveSpeech.shared.status {
                case .notLoaded: "not loaded yet"
                case .loading(let message): message
                case .ready: "ready"
                case .failed(let reason): "failed: \(reason)"
                }
            },
            modelLibrary: modelLibrary())
        services.dictation = dictationSettings()
        services.autocomplete = autocompleteSettings()
        services.importFiles = { urls, kind, progress in
            await FileImporter(service: meetings).run(urls, kind: kind, progress: progress)
        }
        let engine = engine
        services.engineHealth = {
            do {
                let snapshot = try await engine.snapshot()
                let (seconds, attoseconds) = snapshot.roundTrip.components
                return .ready(milliseconds: max(1, Int(seconds) * 1_000 + Int(attoseconds / 1_000_000_000_000_000)))
            } catch {
                return .failed(error.localizedDescription)
            }
        }
        let features = agentFeatures()
        services.agentFeatures = features
        // Chats saved in the store (A2).
        services.assistant = AssistantChatModel(features: features, chats: store)
        // Today › Statistics reads counts from the database (B4).
        services.store = store
        return services
    }

    /// The agent and Phase 4–5's parts, for the Assistant, Agents and Context sections.
    func agentFeatures() -> AgentFeatures {
        let (agent, config, mcpClients, skills, knowledge, memory) = (agent, config, mcpClients, skills, knowledge, memory)
        let scheduler: @MainActor @Sendable () -> Scheduler? = { [weak self] in self?.scheduler }
        let server: @MainActor @Sendable () -> String? = { [weak self] in self?.gatewayProblem }
        var features = AgentFeatures(
            run: { task, runID, name, trust in await agent.run(task, runID: runID, agent: name, untrusted: trust.untrusted, localOnly: trust.localOnly) },
            stop: { runID in _ = await agent.stop(runID) },
            undo: { runID in await agent.undo(runID: runID) },
            broker: agent.broker,
            agents: { await agent.agents() },
            recentActions: { (try? await agent.recent(limit: 50)) ?? [] },
            mcpServers: { await mcpClients.status() },
            codingAgents: {
                let configured = await config.config.agent.acpAgents
                var rows = MindoraConfig.Agent.knownACPAgents.map { known -> AgentFeatures.CodingAgent in
                    let mine = configured[known.name]
                    let command = mine.flatMap { $0.command.isEmpty ? nil : $0.command } ?? known.agent.command
                    let args = mine.flatMap { $0.args.isEmpty ? nil : $0.args } ?? known.agent.args
                    return AgentFeatures.CodingAgent(
                        name: known.name, command: ([command] + args).joined(separator: " "), enabled: mine?.enabled ?? true,
                        installed: StdioMCPClient.resolve(command) != nil)
                }
                for (name, agent) in configured.sorted(by: { $0.key < $1.key }) where !rows.contains(where: { $0.name == name }) && !agent.command.isEmpty {
                    rows.append(AgentFeatures.CodingAgent(
                        name: name, command: ([agent.command] + agent.args).joined(separator: " "), enabled: agent.enabled,
                        installed: StdioMCPClient.resolve(agent.command) != nil))
                }
                return rows
            },
            skills: { await skills.listed().map { AgentFeatures.SkillRow(name: $0.skill.name, description: $0.skill.description, own: $0.own) } },
            linkSkills: {
                do {
                    switch try await skills.link() {
                    case .linked(let path): return "Shared as \(path)."
                    case .alreadyLinked: return "Already shared."
                    case .taken(let path): return "\(path) is a folder of its own, so it was left alone."
                    }
                } catch {
                    return "Couldn't share them: \(error.localizedDescription)"
                }
            },
            schedules: { await scheduler()?.status() ?? [] },
            runSchedule: { name in
                guard let scheduler = await scheduler() else { throw AgentToolError("schedules aren't running") }
                return try await scheduler.runNow(name)
            },
            gateway: {
                let now = await config.config.agent.gateway
                return AgentFeatures.Gateway(
                    enabled: now.enabled, url: "http://127.0.0.1:\(now.port)/v1", problem: now.enabled ? await server() : nil,
                    token: now.enabled ? Self.gatewayToken() : nil)
            },
            knowledge: { await knowledge.status() },
            reindex: { await knowledge.scan() },
            memoryFacts: { await memory.facts() },
            reviewCount: { await memory.reviewCount() })
        features.undoableRuns = { await agent.undoableRuns }
        return features
    }

    /// The Models page's library (M1.9): speech models, Ollama and LM Studio. Speech downloads and
    /// deletes wait while a meeting records or dictation runs.
    func modelLibrary() -> ModelLibraryModel {
        let (meetings, dictation) = (meetings, dictation)
        let speech = SpeechModelLibrary(isBusy: {
            if await meetings.currentMeetingID != nil { return true }
            return await Self.isDictating(dictation)
        })
        // Free space is read where Ollama keeps its models (the same volume as Mindora's, usually).
        let ollamaFolder = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ollama/models", directoryHint: .isDirectory)
        return ModelLibraryModel(
            speech: speech.provider, ollama: OllamaLibraryClient().provider, lmStudio: LMStudioLibrary().provider,
            specs: { MacSpecsReader.read(modelsFolder: ollamaFolder) })
    }

    /// What the Dictation settings need, for the Settings window and the main window (M2.1).
    func dictationSettings() -> DictationSettings {
        DictationSettings(config: config, store: store, controller: dictation, memory: insertionMemory, permissions: permissions, wake: wakeIndicator)
    }
}
