import Foundation
import MindoraCore
import MindoraPlatform
import MindoraUI

/// What Setup's Models step shows (REL1).
extension AppServices {
    /// Whether summaries and the Assistant have a model (the local server is asked; the cloud never
    /// is), whether Ollama is installed, and what the speech and autocomplete models download.
    func setupModels() async -> SetupModels {
        let config = await config.config
        let check = await DoctorChecks.models(models, mode: config.models.routing, contactCloud: false)
        // What a first meeting and dictation download: every speech model but the backup English one.
        let speech = SpeechModelCatalog.all.filter { $0.folder != "parakeet-tdt-0.6b-v2" }.reduce(Int64(0)) { $0 + $1.downloadBytes }
        let specs = MacSpecsReader.read(modelsFolder: CompletionModelDownloader.defaultFolder)
        let pick = AutocompleteModels.ranked(for: specs).first { $0.fits && !$0.lacksDisk } ?? AutocompleteModels.ranked(for: specs).first
        return SetupModels(
            chatReady: check.ok, chatDetail: check.detail, ollamaInstalled: Self.ollamaInstalled(), speechBytes: speech,
            autocompleteModel: pick?.spec.name, autocompleteBytes: pick?.spec.bytes)
    }

    /// Ollama's app, or its command where Homebrew and the installer put it.
    nonisolated static func ollamaInstalled(fileManager: FileManager = .default) -> Bool {
        let home = fileManager.homeDirectoryForCurrentUser.path
        return ["/Applications/Ollama.app", "\(home)/Applications/Ollama.app", "/usr/local/bin/ollama", "/opt/homebrew/bin/ollama"]
            .contains { fileManager.fileExists(atPath: $0) }
    }
}
