import Foundation
import Synchronization
import Testing

@testable import MindoraCore

/// A synthesizer that records what it was asked to say; `slow` holds each sentence until stopped.
final class FakeVoice: SpeechSynthesizing, Sendable {
    let said = Mutex<[String]>([])
    let stops = Mutex(0)
    let slow: Bool
    private let waiting = Mutex<CheckedContinuation<Void, Never>?>(nil)

    init(slow: Bool = false) { self.slow = slow }

    func speak(_ text: String, language: String?) async {
        said.withLock { $0.append(text) }
        guard slow else { return }
        await withCheckedContinuation { continuation in waiting.withLock { $0 = continuation } }
    }

    func stop() async {
        stops.withLock { $0 += 1 }
        waiting.withLock {
            $0?.resume()
            $0 = nil
        }
    }
}

/// Opens any app but "nonsense"; remembers the volume.
final class VoiceFakeSystem: AgentSystemServices {
    let opened = Mutex<[String]>([])
    let volume = Mutex<Int?>(nil)

    func runningApps() async -> [AgentRunningApp] { [] }
    func openApp(_ app: String) async throws -> String { app }
    func openApp(exactly app: String) async throws -> String {
        guard app != "nonsense" else { throw AgentToolError("no app called nonsense") }
        opened.withLock { $0.append(app) }
        return app.capitalized
    }
    func quitApp(_ app: String) async throws -> String { app }
    func openURL(_ url: URL) async throws {}
    func clipboardText() async -> String? { nil }
    func setClipboardText(_ text: String) async {}
    func screenText() async throws -> String { "" }
    func screenshot(to output: URL) async throws {}
    func cameraStill(to output: URL) async throws {}
    func status() async -> AgentSystemStatus { AgentSystemStatus() }
    func setVolume(_ percent: Int) async throws { volume.withLock { $0 = percent } }
}

@Suite struct VoiceAssistantTests {
    @Test func aQuestionGoesToTheAgentAndIsSpokenSentenceBySentence() async throws {
        let asked = Mutex<[String]>([])
        let voice = FakeVoice()
        let assistant = VoiceAssistant(
            ask: { task in
                asked.withLock { $0.append(task) }
                return (true, "**Three** meetings today [1]. The first is at 10. See [the note](https://example.com).")
            }, voice: voice)
        let end = await assistant.ask("  what's on today  ")
        #expect(end == .answered(heard: "what's on today", answer: "Three meetings today. The first is at 10. See the note."))
        #expect(asked.withLock { $0.first?.hasPrefix(VoiceAssistant.instruction) } == true)
        #expect(asked.withLock { $0.first?.hasSuffix("what's on today") } == true)
        #expect(voice.said.withLock { $0 } == ["Three meetings today.", "The first is at 10.", "See the note."])
    }

    @Test func theFastPathSkipsTheAgent() async throws {
        let asked = Mutex(0)
        let system = VoiceFakeSystem()
        let commands = VoiceCommands(system: system, clock: { Date(timeIntervalSince1970: 0) })
        let assistant = VoiceAssistant(
            ask: { _ in
                asked.withLock { $0 += 1 }
                return (true, "agent")
            }, fast: { await commands.handle($0) }, voice: FakeVoice())
        #expect(await assistant.ask("Open Teams.", speak: false) == .answered(heard: "Open Teams.", answer: "Opened Teams."))
        #expect(system.opened.withLock { $0 } == ["teams"])
        #expect(await assistant.ask("set the volume to 40 percent", speak: false) == .answered(heard: "set the volume to 40 percent", answer: "Volume at 40 percent."))
        #expect(system.volume.withLock { $0 } == 40)
        #expect(asked.withLock { $0 } == 0)
        // Not an app: the agent gets it.
        #expect(await assistant.ask("open nonsense", speak: false) == .answered(heard: "open nonsense", answer: "agent"))
        #expect(await commands.handle("volume to 400") == nil)
        #expect(await commands.handle("what time is it?")?.hasPrefix("It's ") == true)
    }

    @Test func bargeInStopsTheAnswer() async throws {
        let voice = FakeVoice(slow: true)
        let assistant = VoiceAssistant(ask: { _ in (true, "One. Two. Three.") }, voice: voice)
        let states = await assistant.states()
        await assistant.respond(to: "count")
        for await state in states {
            if case .speaking = state { break }
        }
        #expect(await assistant.isBusy)
        await assistant.interrupt()
        #expect(await assistant.isBusy == false)
        #expect(await assistant.state == .idle)
        try await Task.sleep(for: .milliseconds(50))
        #expect(voice.said.withLock { $0 } == ["One."])  // Stopped before the rest.
        #expect(voice.stops.withLock { $0 } >= 1)
    }

    @Test func askReturnsItsOwnQuestionsEnd() async throws {
        let gate = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let assistant = VoiceAssistant(
            ask: { task in
                if task.hasSuffix("slow") { await withCheckedContinuation { continuation in gate.withLock { $0 = continuation } } }
                return (true, task.hasSuffix("slow") ? "Slow answer." : "Quick answer.")
            }, voice: FakeVoice())
        async let first = assistant.ask("slow", speak: false)
        for _ in 0..<100 where gate.withLock({ $0 == nil }) { try await Task.sleep(for: .milliseconds(5)) }
        // A second question replaces it: the first reports it was stopped, not the second's answer.
        let second = await assistant.ask("quick", speak: false)
        gate.withLock { $0?.resume() }
        #expect(second == .answered(heard: "quick", answer: "Quick answer."))
        #expect(await first == .idle)
    }

    @Test func aModifierKeyStopsOnlyWhenTappedAlone() async throws {
        let voice = FakeVoice(slow: true)
        let assistant = VoiceAssistant(ask: { _ in (true, "One. Two.") }, voice: voice)
        var settings = MindoraConfig.Dictation(mode: .toggle)
        let askKey = Hotkey(kind: .modifier, code: 54)  // Right ⌘.
        settings.commandHotkey = nil
        settings.assistantHotkey = askKey
        let rig = try await DictationRig(settings: settings, target: InsertionTarget(bundleID: "com.apple.TextEdit"), assistant: assistant)
        defer { rig.cleanUp() }
        await assistant.respond(to: "count")
        for _ in 0..<100 where voice.said.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(10)) }
        let monitor = try #require(rig.monitor(for: askKey))
        // Right ⌘+C: a copy, not a stop.
        monitor.send(.pressed(at: 0))
        monitor.send(.otherInput(at: 0.05))
        monitor.send(.released(at: 0.1))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await assistant.isBusy)
        monitor.send(.pressed(at: 1))
        monitor.send(.released(at: 1.1))
        for _ in 0..<100 where await assistant.isBusy { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await assistant.isBusy == false)
    }

    @Test func timingsAreMeasured() async throws {
        let now = Mutex(100.0)
        let assistant = VoiceAssistant(
            ask: { _ in
                now.withLock { $0 += 1.25 }  // The agent takes 1.25 s.
                return (true, "One. Two.")
            }, fast: { $0 == "time" ? "Noon." : nil }, voice: FakeVoice(), clock: { now.withLock { $0 } })
        let outcome = await assistant.askTimed("what's up")
        #expect(outcome.timing == VoiceTiming(answerMs: 1_250, firstAudioMs: 1_250, fastPath: false))
        #expect(await assistant.askTimed("time").timing?.fastPath == true)
        #expect(await assistant.askTimed("quiet", speak: false).timing?.firstAudioMs == nil)
    }

    @Test func aFailedRunIsSaidAndShownAsFailed() async throws {
        let assistant = VoiceAssistant(ask: { _ in (false, "The model isn't running.") }, voice: FakeVoice())
        #expect(await assistant.ask("hello") == .failed(heard: "hello", reason: "The model isn't running."))
        let empty = VoiceAssistant(ask: { _ in (true, "  ") }, voice: FakeVoice())
        #expect(await empty.ask("hello") == .failed(heard: "hello", reason: "No answer"))
        let fresh = VoiceAssistant(ask: { _ in (true, "never") }, voice: FakeVoice())
        #expect(await fresh.ask("   ") == .idle)  // Nothing asked.
    }

    @Test func speakableText() {
        #expect(VoiceAssistant.speakable("# Plan\n- **one** thing\n- `two`\n> quoted") == "Plan one thing two quoted")
        #expect(VoiceAssistant.sentences("Hi there. How are you? Fine!") == ["Hi there.", "How are you?", "Fine!"])
    }

    @Test func theAssistantKeyAsksAndBargesIn() async throws {
        let asked = Mutex<[String]>([])
        let voice = FakeVoice(slow: true)
        let assistant = VoiceAssistant(
            ask: { task in
                asked.withLock { $0.append(task) }
                return (true, "One. Two.")
            }, voice: voice)
        var settings = MindoraConfig.Dictation(mode: .toggle)
        let askKey = Hotkey(kind: .key, code: 46, modifiers: [.control, .option])
        settings.assistantHotkey = askKey
        let rig = try await DictationRig(settings: settings, target: InsertionTarget(bundleID: "com.apple.TextEdit"), assistant: assistant)
        defer { rig.cleanUp() }
        let monitor = try #require(rig.monitor(for: askKey))
        monitor.send(.pressed(at: 0))  // A chord in Toggle mode starts at once.
        let listening = await rig.waitFor { isListening($0) }
        if case .listening(let live) = listening { #expect(live.kind == .assistant) }
        rig.microphone?.send()
        monitor.send(.pressed(at: 1))
        #expect(await rig.waitFor { $0 == .idle } != nil)
        // It answers aloud; nothing is typed.
        for _ in 0..<100 where voice.said.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(voice.said.withLock { $0 } == ["One."])
        #expect(asked.withLock { $0.count } == 1)
        #expect(rig.inserter.methodsTried.isEmpty)
        #expect(await assistant.isBusy)
        // The release of the tap that asked doesn't stop it (review fix).
        monitor.send(.released(at: 1.1))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await assistant.isBusy)
        // The key again while it speaks: it stops, and doesn't start listening.
        monitor.send(.pressed(at: 2))
        for _ in 0..<100 where await assistant.isBusy { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await assistant.isBusy == false)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await rig.controller.phase == .idle)
        // Then it asks again.
        monitor.send(.pressed(at: 3))
        #expect(await rig.waitFor { isListening($0) } != nil)
    }
}
