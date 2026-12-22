import Foundation
import Testing

@testable import MindoraCore

/// Home › Power's mode and Home › Memory's Auto unload (2026-12-21).
@Suite struct PowerModeTests {
    @Test func automaticFollowsTheMac() {
        #expect(PowerMode.automatic.lowPowerMode(true))
        #expect(!PowerMode.automatic.lowPowerMode(false))
        #expect(PowerMode.automatic.onBattery(true))
    }

    @Test func highIgnoresThePowerPlan() {
        #expect(!PowerMode.high.lowPowerMode(true))
        #expect(!PowerMode.high.onBattery(true))
    }

    @Test func lowAlwaysSaves() {
        #expect(PowerMode.low.lowPowerMode(false))
        #expect(PowerMode.low.onBattery(true))
        #expect(!PowerMode.low.onBattery(false))
    }

    @Test func settingsDefaultAndRoundTrip() throws {
        let old = try JSONDecoder().decode(MindoraConfig.self, from: Data("{}".utf8))
        #expect(old.power.mode == .automatic)
        #expect(old.models.autoUnload)
        var config = MindoraConfig()
        config.power.mode = .low
        config.models.autoUnload = false
        let again = try JSONDecoder().decode(MindoraConfig.self, from: JSONEncoder().encode(config))
        #expect(again.power.mode == .low)
        #expect(!again.models.autoUnload)
        // A bad hand edit falls back to the default instead of costing the other settings.
        let bad = try JSONDecoder().decode(MindoraConfig.self, from: Data(#"{"power": {"mode": "turbo"}}"#.utf8))
        #expect(bad.power.mode == .automatic)
    }

    @Test func autoUnloadOffKeepsTheAutocompleteModel() {
        #expect(AutocompleteController.idleUnloadSeconds(savingPower: false, autoUnload: false) == nil)
        #expect(AutocompleteController.idleUnloadSeconds(savingPower: true, autoUnload: false) == nil)
        #expect(AutocompleteController.idleUnloadSeconds(savingPower: true, autoUnload: true) == 120)
    }

    @Test func onlyOllamaIsAskedToKeepModels() {
        #expect(ChatServer.ollama.isOllama)
        #expect(!ChatServer.lmStudio.isOllama)
    }

    @Test func ollamaPinsAreFoundByTheirExpiry() {
        let ps = Data(#"{"models":[{"name":"gemma4:e2b-mlx","expires_at":"2319-04-02T16:41:50.532341807-04:00"},{"name":"llama3.2:3b","expires_at":"2026-12-21T16:05:00-05:00"}]}"#.utf8)
        let loaded = ModelMemoryPolicy.parseOllamaLoaded(ps, now: Date(timeIntervalSince1970: 1_798_000_000))
        #expect(loaded == [.init(name: "gemma4:e2b-mlx", keptForever: true), .init(name: "llama3.2:3b", keptForever: false)])
    }
}
