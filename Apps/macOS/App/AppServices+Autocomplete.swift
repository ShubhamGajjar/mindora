import AppKit
import ApplicationServices
import Foundation
import SwiftUI
import MindoraCore
import MindoraPlatform
import MindoraUI
import Synchronization

/// Autocomplete's parts (M3.3), put together for the app.
extension AppServices {
    /// The controller on the macOS pieces: the M3.2 reader and listen-only tap, the consuming tap,
    /// the panels, Carbon shortcuts, the dictation inserter, `NSSpellChecker` (the typo guard and
    /// spelling fixes, swapped in by `WordReplacer`), the engine helper's completions and the
    /// store's statistics.
    static func makeAutocomplete(config: ConfigStore, store: Store, engine: EngineClient, models: ModelRouter, notch: any NotchSuggesting) -> AutocompleteController {
        let folder = CompletionModelDownloader.defaultFolder
        // The selection toolbar's rewrites (M3.12): dictation's command mode on the selection,
        // through the router's local models only.
        let processor = LocalDictationProcessor(router: models, config: config)
        let rewrite: @Sendable (String, String, String?) async throws -> String = { instruction, selection, bundleID in
            try await processor.command(
                instruction, selection: selection,
                context: DictationContext(kind: .command, target: InsertionTarget(bundleID: bundleID, hasSelection: true, isEditable: true)))
        }
        let presenter = SuggestionOverlay(
            card: { display, send in AnyView(SuggestionCard(display: display, send: send)) },
            selection: { display, send in AnyView(SelectionToolbar(display: display, send: send)) },
            // Accept all is a commit point (B14): a haptic on that frame; a word at a time isn't.
            onAccept: { all in if all { Feedback.commit(.decided) } },
            done: { AnyView(SuggestionDonePill()) }, notch: notch)
        var parts = AutocompleteControllerParts(
            reader: AccessibilityContextReader(), keystrokes: { KeystrokeTap() }, keys: SuggestionKeyTap(), presenter: presenter,
            shortcuts: CarbonShortcuts(), engine: CompletionClient(engine: engine), inserter: TextInserter(), spelling: SpellChecker(),
            stats: store, installedModels: { await installedCompletionModels() }, keyAboveTabSymbol: KeyboardLayout.keyAboveTabSymbol,
            history: typingHistory(store: store), macSpecs: { MacSpecsReader.read(modelsFolder: folder) }, replacer: WordReplacer(),
            screenText: ScreenTextReader(), onBattery: { PowerPlan.mode.onBattery(MacSpecsReader.onBattery() ?? false) },
            savingPower: { MotionTierModel.readPower().savingPower }, rewrite: rewrite)
        // Battery's choices follow Low Power Mode, and a low battery while "Under 20%" is on (B7),
        // under Home › Power's mode.
        parts.lowPowerMode = { MotionTierModel.readPower().lowPowerMode }
        parts.lowBattery = {
            let power = MotionTierModel.readPower()
            return power.onBattery && (power.batteryPercent ?? 100) < MotionTier.lowBatteryPercent
        }
        parts.autoUnload = { ModelMemoryPolicy.autoUnload }
        return AutocompleteController(parts: parts, config: config)
    }

    /// The typing history (M3.4): one per app run, encrypted with a Keychain key.
    nonisolated static func typingHistory(store: Store) -> TypingHistory {
        historyLock.withLock { history in
            if let history { return history }
            let made = TypingHistory(store: store, crypto: KeychainHistoryCrypto())
            history = made
            return made
        }
    }

    private nonisolated static let historyLock = Mutex<TypingHistory?>(nil)

    /// Chat GGUFs on this Mac that autocomplete can load, scanned off the main actor.
    nonisolated static func installedCompletionModels() async -> [InstalledCompletionModel] {
        AutocompleteModels.installed(from: await discoverModels())
    }

    /// Starts the controller, and registers `autocomplete.runtime` (state only, never text).
    func startAutocomplete() async {
        let autocomplete = autocomplete
        await autocomplete.start()
        await api.register("autocomplete.runtime") { await autocomplete.currentStatus }
        // What autocomplete did lately, as lengths, timings and outcomes: never text.
        await api.register("autocomplete.trace") { await autocomplete.trace }
        // Cotypist and Mindora would both take Tab: Mindora waits while it runs. Rechecked when any
        // app launches or quits (Q1: no process scan every few seconds), so quitting it brings
        // Mindora's suggestions straight back.
        Task.detached(priority: .utility) {
            let changes = RunningApps.launchesAndQuits()
            var last: String??
            func check() async {
                let found = ConflictDetector.detect(RunningApps().apps()).first { ConflictDetector.exclusive.contains($0.tool) }?.tool
                guard last != .some(found) else { return }
                last = .some(found)
                await autocomplete.setBlocked(by: found)
            }
            await check()
            for await _ in changes {
                await check()
                // Once more a moment later: a quitting app can still be listed as its notification arrives.
                try? await Task.sleep(for: .seconds(1))
                await check()
            }
        }
        // No readings while the screen sleeps or is locked (Q1).
        Task.detached(priority: .utility) {
            for await present in ScreenPresence.changes() { await autocomplete.setSuspended(!present) }
        }
    }

    /// The Autocomplete section's services (M3.3).
    func autocompleteSettings() -> AutocompleteSettings {
        let downloader = CompletionModelDownloader()
        return AutocompleteSettings(
            config: config, controller: autocomplete, installedModels: { await AppServices.installedCompletionModels() },
            download: { downloader.download($0) }, isDownloaded: { downloader.isInstalled($0) }, modelsFolder: downloader.folder,
            keyAboveTabSymbol: KeyboardLayout.keyAboveTabSymbol,
            conflicts: { ConflictDetector.detect(await RunningApps().running()) }, permissions: permissions,
            history: Self.typingHistory(store: store), specs: { MacSpecsReader.read(modelsFolder: downloader.folder) },
            stats: { [store] days in (try? await store.autocompleteStats(days: days)) ?? [] })
    }
}
