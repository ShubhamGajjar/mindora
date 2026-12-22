import Foundation
import MindoraCore
import Testing
@testable import MindoraUI

@MainActor
@Suite("Notch scenes")
struct NotchSceneTests {
    static func prompt(_ id: String) -> Activity {
        Activity(
            id: id, kind: .approval, title: "Teams call detected", symbol: "phone.fill",
            actions: [ActivityAction(id: "record", title: "Record", isPrimary: true)], badge: "Teams")
    }

    @Test func aLeftoverCallPromptNeverCoversARecording() {
        let state = NotchState()
        state.stack.set(Self.prompt("call.old"))
        #expect(state.scene.kind == NotchScene.prompt(Self.prompt("call.old")).kind)
        state.stack.set(Activity(id: "meeting", kind: .recording, title: "Recording", started: .now, symbol: "record.circle.fill"))
        #expect(state.scene == .ears, "recording shows its ears, not the stale Teams prompt")
    }

    @Test func removeAllTakesEveryCallPrompt() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "notch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let shell = ShellModel(config: try ConfigStore(url: folder.appending(path: "config.json")))
        shell.set(Self.prompt("call.a"))
        shell.set(Self.prompt("call.b"))
        shell.set(Activity(id: "meeting", kind: .recording, title: "Recording", symbol: "record.circle.fill"))
        shell.removeAll(prefix: "call.")
        #expect(shell.stack.activities.map(\.id) == ["meeting"])
    }

    @Test func hiddenNotchIsEmptyUntilPresented() {
        let state = NotchState()
        state.stack.set(Activity(id: "meeting", kind: .recording, title: "Recording", symbol: "record.circle.fill"))
        state.presented = false
        #expect(state.scene == .empty)
        state.presented = true
        #expect(state.scene == .ears)
    }
}
