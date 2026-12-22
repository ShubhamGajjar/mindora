import AppKit
import Foundation
import Logging
import MindoraCore
import MindoraPlatform

/// Dictation's parts (M2.1–M2.3), put together for the app.
extension AppServices {
    /// The controller, with the macOS hotkey tap, inserter, microphone and the live models.
    static func makeDictation(
        config: ConfigStore, store: Store, models: ModelRouter, writer: VaultWriter, memory: InsertionMemory, assistant: VoiceAssistant? = nil,
        personal: (any DictationPersonalizing)? = nil
    ) -> DictationController {
        DictationController(
            monitors: { HotkeyTap() },
            inserter: TextInserter(),
            recognizer: DictationSpeech.shared,
            microphone: { MicrophoneCapture() },
            store: store, memory: memory, config: config,
            processor: dictationProcessor(config: config, models: models, personal: personal),
            learner: CorrectionLearner(config: config, file: folder.appending(path: "dictation-learning.json")),
            voiceNotes: VaultVoiceNotes(
                config: config, writer: writer, convert: { from, to in try await AudioFinalizer.convertToAAC(from: from, to: to) }),
            assistant: assistant,
            recordings: folder.appending(path: "voice-notes", directoryHint: .isDirectory),
            play: { sound in
                // Quiet system sounds: a tick to start, a pop to stop.
                let name = switch sound {
                case .start: "Tink"
                case .stop: "Pop"
                case .cancel: "Funk"
                }
                DispatchQueue.main.async {
                    guard let sound = NSSound(named: NSSound.Name(name))?.copy() as? NSSound else { return }
                    sound.volume = 0.35
                    sound.play()
                }
            })
    }

    /// Cleanup, styles, Hinglish and command mode (M2.2–M2.3), through the router's local models,
    /// with your style cards and spellings (MQ5).
    static func dictationProcessor(config: ConfigStore, models: ModelRouter, personal: (any DictationPersonalizing)? = nil) -> (any DictationProcessing)? {
        LocalDictationProcessor(router: models, config: config, personal: personal)
    }

    /// Registers `dictation.status`, `dictation.history` and `dictation.insert` (M2.1).
    func installDictationAPI() async {
        let (dictation, store) = (dictation, store)
        await api.register("dictation.status") { await dictation.status }
        await api.register("dictation.history", params: DictationHistoryParams.self) { params in
            try await store.recentDictations(limit: max(1, min(200, params.limit ?? 20))).map(DictationRow.init)
        }
        // Types text into the frontmost app, only if it's the one named: for testing insertion
        // without speaking (and never into some other window by mistake).
        await api.register("dictation.insert", params: DictationInsertParams.self) { params in
            guard let text = params.text, !text.isEmpty else { throw JSONRPCError.invalidParams("dictation.insert needs \"text\".") }
            let frontmost = await MainActor.run { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
            guard let wanted = params.bundleID, frontmost == wanted else {
                throw JSONRPCError.invalidParams(
                    "dictation.insert types only into the app named by \"bundleID\", and only while it's frontmost (now: \(frontmost ?? "none")).")
            }
            return DictationInsertResult(phase: "\(await dictation.type(text))")
        }
    }
}

nonisolated struct DictationHistoryParams: Codable, Sendable {
    var limit: Int?
}

nonisolated struct DictationInsertParams: Codable, Sendable {
    var text: String?
    var bundleID: String?
}

nonisolated struct DictationInsertResult: Codable, Sendable {
    var phase: String
}

/// A dictation as the local API lists it.
nonisolated struct DictationRow: Codable, Sendable {
    var created: Date
    var app: String?
    var text: String
    var method: String?
    var note: String?
    var latencyMs: Int?

    init(_ item: StoredDictation) {
        created = item.created
        app = item.appName ?? item.bundleID
        text = item.text
        method = item.method?.rawValue
        note = item.note
        latencyMs = item.latency
    }
}
