import Foundation
import MindoraCore
import Observation

/// Whether Mindora is listening for "Hey Mindora" (M5.2), for the menu bar's ear and Settings.
@Observable
public final class WakeIndicatorModel {
    public private(set) var state = WakeListenerState.off
    private var following: Task<Void, Never>?

    public init() {}

    /// The ear shows while the microphone is open for the wake phrase.
    public var isListening: Bool {
        switch state {
        case .listening, .awake: true
        default: false
        }
    }

    /// One line for Settings.
    public var summary: String {
        switch state {
        case .off: "Off"
        case .listening: "Listening for \u{201C}Hey Mindora\u{201D}"
        case .awake: "Listening for your question"
        case .paused(let reason): "Paused: \(reason)"
        case .failed(let reason): "Couldn't start: \(reason)"
        }
    }

    public func follow(_ listener: WakeWordListener) {
        following?.cancel()
        following = Task { [weak self] in
            for await state in await listener.states() {
                guard let self else { return }
                self.state = state
            }
        }
    }

    /// For previews and tests.
    public func show(_ state: WakeListenerState) { self.state = state }
}
