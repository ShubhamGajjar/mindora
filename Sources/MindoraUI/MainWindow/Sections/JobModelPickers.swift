import AppKit
import MindoraCore
import SwiftUI

// The Models page's dropdown per job: Automatic first, the models on this Mac, cloud models where
// the job may use them, and recommended downloads; under it, the model this Mac's specs suggest
// and why. The same pattern as Autocomplete's model picker.

/// Text jobs: chat, meeting summaries, transcript and dictation clean-up. Saves `models.jobs`.
struct TextJobModelPicker: View {
    let settings: ModelSettingsModel
    let library: ModelLibraryModel?
    let purpose: ChatPurpose

    var body: some View {
        if let job = ModelJob(purpose: purpose) {
            content(job)
        }
    }

    @ViewBuilder private func content(_ job: ModelJob) -> some View {
        let ranked = library?.specs.map { JobModelRecommendations.ranked(for: job, specs: $0) } ?? []
        Menu {
            Button {
                select(nil)
            } label: {
                MenuCheck(text: "Automatic (best for this Mac)", checked: current == nil)
            }
            if !local.isEmpty {
                Section("On this Mac") {
                    ForEach(local, id: \.self) { choice in
                        Button { select(choice) } label: { MenuCheck(text: title(choice, among: local), checked: current == choice) }
                    }
                }
            }
            if !cloud.isEmpty {
                Section("Cloud") {
                    ForEach(cloud, id: \.self) { choice in
                        Button { select(choice) } label: { MenuCheck(text: title(choice, among: cloud), checked: current == choice) }
                    }
                }
            }
            if let current, !local.contains(current), !cloud.contains(current) {
                Section("Not available now") {
                    Button {} label: { MenuCheck(text: title(current, among: [current]), checked: true) }
                }
            }
            let downloads = ranked.filter { $0.fits && !isInstalled($0.candidate) }
            if !downloads.isEmpty {
                Section("Download") {
                    if !ollamaReady {
                        Button("Open Ollama to download models") { OllamaLauncher.open(library: library, settings: settings) }
                    }
                    ForEach(downloads) { recommendation in
                        let candidate = recommendation.candidate
                        if recommendation.lacksDisk {
                            Text("\(candidate.name) · \(size(candidate.downloadBytes)) · not enough space")
                        } else {
                            Button {
                                download(candidate)
                            } label: {
                                Label("\(candidate.name) · \(size(candidate.downloadBytes)) · \(candidate.speed.label)", systemImage: "arrow.down.circle")
                            }
                            .disabled(!ollamaReady || downloading(ranked) != nil)
                        }
                    }
                }
            }
        } label: {
            Text(pickerLabel).lineLimit(1)
        }
        .menuStyle(.button)
        .fixedSize()
        .accessibilityLabel("Model for \(jobName(job))")
    }

    // MARK: Rows under the picker

    /// The download under way for this job, with Cancel.
    @ViewBuilder func progressRow(_ job: ModelJob) -> some View {
        let ranked = library?.specs.map { JobModelRecommendations.ranked(for: job, specs: $0) } ?? []
        if let library, let candidate = downloading(ranked), let progress = library.progress(of: candidate.ollamaName, from: .ollama) {
            JobDownloadRow(name: candidate.name, progress: progress) {
                library.cancelDownload(ModelLibraryModel.downloadID(.ollama, candidate.ollamaName))
            }
        }
    }

    /// The model this Mac's specs suggest, why, and Download, Use or In use.
    @ViewBuilder func recommendationRow(_ job: ModelJob) -> some View {
        if let library, let specs = library.specs, let top = JobModelRecommendations.top(for: job, specs: specs) {
            let candidate = top.candidate
            let installed = installedChoice(for: candidate)
            RecommendationRow(
                title: "Recommended for this Mac: \(candidate.name) · \(size(candidate.downloadBytes))",
                reason: installed == nil && top.lacksDisk
                    ? "Not enough free space to download it: it needs about \(size(candidate.downloadBytes)) plus some room to spare."
                    : top.reason,
                note: JobModelRecommendations.batteryNote(for: job, specs: specs)
            ) {
                if let installed {
                    if isInUse(installed) {
                        InUseBadge()
                    } else {
                        Button("Use") { select(installed) }.adaptiveGlassButton()
                    }
                } else if library.isDownloading(candidate.ollamaName, from: .ollama) {
                    EmptyView()
                } else if !ollamaReady {
                    Button("Open Ollama") { OllamaLauncher.open(library: library, settings: settings) }.adaptiveGlassButton()
                } else if !top.lacksDisk {
                    Button("Download") { download(candidate) }
                        .adaptiveGlassButton()
                        .disabled(downloading(JobModelRecommendations.ranked(for: job, specs: specs)) != nil)
                        .accessibilityLabel("Download \(candidate.name), \(size(candidate.downloadBytes))")
                }
            }
        }
    }

    // MARK: State

    private var current: ModelChoice? { settings.config.models.job(purpose) }

    private var local: [ModelChoice] { settings.localChatModels }

    /// Cloud models while this job may use them: chats when routing allows the cloud, summaries
    /// only while meetings may use it, clean-up never.
    private var cloud: [ModelChoice] {
        switch purpose {
        case .transcript, .dictation: []
        case .summary: settings.config.meetings.allowCloud ? settings.cloudModels : []
        default: settings.cloudModels
        }
    }

    private var ollamaReady: Bool {
        guard let library else { return false }
        let state = library.state(.ollama)
        return state.isLoaded && state.unavailable == nil
    }

    /// What Automatic uses now, the way the router picks it for this job.
    private var automatic: String? {
        var models = settings.config.models
        models.jobs = [:]
        let cloudOK = purpose == .chat || (purpose == .summary && settings.config.meetings.allowCloud)
        return AssistantStatus.activeModel(config: models, providers: settings.providers, privacy: cloudOK ? .normal : .local, purpose: purpose)
    }

    private var pickerLabel: String {
        if let current { return title(current, among: [current]) }
        guard let automatic else { return "Automatic: no model running" }
        return "Automatic: \(Self.friendly(label: automatic))"
    }

    private func isInstalled(_ candidate: TextModelCandidate) -> Bool { installedChoice(for: candidate) != nil }

    /// The installed model that is `candidate`: from the running servers, or Ollama's own list.
    private func installedChoice(for candidate: TextModelCandidate) -> ModelChoice? {
        if let choice = local.first(where: { JobModelRecommendations.matches($0.model, candidate) }) { return choice }
        let ollama = library?.state(.ollama).models ?? []
        return ollama.first { JobModelRecommendations.matches($0.key, candidate) }.map { ModelChoice(provider: .ollama, model: $0.key) }
    }

    private func isInUse(_ choice: ModelChoice) -> Bool {
        if let current { return current == choice }
        return automatic == "\(choice.provider.displayName) · \(choice.model)"
    }

    /// The candidate of this job that's downloading, if one is.
    private func downloading(_ ranked: [JobRecommendation]) -> TextModelCandidate? {
        guard let library else { return nil }
        return ranked.first { library.isDownloading($0.candidate.ollamaName, from: .ollama) }?.candidate
    }

    private func select(_ choice: ModelChoice?) {
        settings.update { $0.models.setJob(purpose, choice) }
    }

    /// Downloads through Ollama, then selects it once Ollama lists it.
    private func download(_ candidate: TextModelCandidate) {
        guard let library else { return }
        let (settings, purpose) = (settings, purpose)
        library.download(candidate.ollamaName, from: .ollama) {
            settings.update { $0.models.setJob(purpose, ModelChoice(provider: .ollama, model: candidate.ollamaName)) }
            Task { await settings.refreshProviders() }
        }
    }

    /// "Qwen 3.6 Large · 23 GB", or the model's own name; the source when it isn't Ollama.
    private func title(_ choice: ModelChoice, among others: [ModelChoice]) -> String {
        var name = JobModelRecommendations.candidate(matching: choice.model)?.name ?? choice.model
        // Two variants of one model get their own names too.
        if others.filter({ JobModelRecommendations.candidate(matching: $0.model)?.name == name }).count > 1 { name += " (\(choice.model))" }
        var parts = [name]
        if let bytes = bytes(of: choice) { parts.append(size(bytes)) }
        if choice.provider != .ollama { parts.append(choice.provider.displayName) }
        let available = settings.providers.contains { $0.id == choice.provider && $0.models.contains(choice.model) }
        return parts.joined(separator: " · ") + (available ? "" : " (not available now)")
    }

    private func bytes(of choice: ModelChoice) -> Int64? {
        guard let library else { return nil }
        let source: ModelLibrarySource? = choice.provider == .ollama ? .ollama : choice.provider == .lmStudio ? .lmStudio : nil
        return source.flatMap { source in library.state(source).models.first { $0.key == choice.model }?.bytes }
    }

    /// "Ollama · qwen3.6:35b-a3b" → "Qwen 3.6 Large"; anything unknown stays as it is.
    static func friendly(label: String) -> String {
        guard let separator = label.range(of: " · ") else { return label }
        let model = String(label[separator.upperBound...])
        let bare = model.hasSuffix(" (cloud)") ? String(model.dropLast(8)) : model
        if let candidate = JobModelRecommendations.candidate(matching: bare) { return candidate.name }
        return model.hasSuffix(" (cloud)") ? label : bare
    }

    private func jobName(_ job: ModelJob) -> String {
        switch job {
        case .chat: "chat"
        case .summary: "meeting summaries"
        case .transcriptCleanup: "transcript clean-up"
        case .dictationCleanup: "dictation clean-up"
        case .meetingSpeech: "meeting transcription"
        case .dictationSpeech: "dictation speech"
        }
    }
}

/// Speech jobs: Automatic, Parakeet (English) or Nemotron (multilingual), each "On this Mac" or
/// "Download · 580 MB". Choosing one that isn't downloaded downloads it, then selects it.
struct SpeechJobModelPicker: View {
    let settings: ModelSettingsModel
    let library: ModelLibraryModel?
    let path: any WritableKeyPath<MindoraConfig, SpeechModelChoice> & Sendable
    let language: KeyPath<MindoraConfig, String>
    let jobName: String

    var body: some View {
        Menu {
            Button {
                select(.auto)
            } label: {
                MenuCheck(text: "Automatic (best for the language)", checked: current == .auto)
            }
            Section("Models") {
                ForEach([SpeechModelChoice.parakeet, .nemotron], id: \.self) { choice in
                    Button {
                        choose(choice)
                    } label: {
                        MenuCheck(text: "\(choice.displayName) · \(availability(choice))", checked: current == choice)
                    }
                    .disabled(isDownloading(choice) || (installed(choice) == false && lacksDisk(choice)))
                }
            }
        } label: {
            Text(pickerLabel).lineLimit(1)
        }
        .menuStyle(.button)
        .fixedSize()
        .accessibilityLabel("Speech model for \(jobName)")
    }

    @ViewBuilder var progressRow: some View {
        if let library {
            ForEach([SpeechModelChoice.parakeet, .nemotron], id: \.self) { choice in
                let folder = Self.folder(choice)
                if let progress = library.progress(of: folder, from: .speech) {
                    JobDownloadRow(name: choice.displayName, progress: progress) {
                        library.cancelDownload(ModelLibraryModel.downloadID(.speech, folder))
                    }
                }
            }
        }
    }

    @ViewBuilder var recommendationRow: some View {
        if let library, let specs = library.specs {
            let languageCode = settings.config[keyPath: language]
            let recommendation = JobModelRecommendations.speech(language: languageCode, specs: specs)
            let isInstalled = installed(recommendation.choice)
            RecommendationRow(
                title: "Recommended for \(Self.languageName(languageCode)): \(recommendation.choice.displayName) · \(size(recommendation.downloadBytes))",
                reason: isInstalled == false && recommendation.lacksDisk
                    ? "Not enough free space to download it: it needs about \(size(recommendation.downloadBytes)) plus some room to spare."
                    : recommendation.reason,
                note: nil
            ) {
                if current.resolved(for: languageCode) == recommendation.choice, isInstalled != false {
                    InUseBadge()
                } else if isDownloading(recommendation.choice) {
                    EmptyView()
                } else if isInstalled == false {
                    if !recommendation.lacksDisk {
                        Button("Download") { choose(recommendation.choice) }.adaptiveGlassButton()
                    }
                } else {
                    Button("Use") { select(recommendation.choice) }.adaptiveGlassButton()
                }
            }
        }
    }

    // MARK: State

    private var current: SpeechModelChoice { settings.config[keyPath: path] }

    private var pickerLabel: String {
        let resolved = current.resolved(for: settings.config[keyPath: language])
        return current == .auto ? "Automatic: \(resolved.displayName)" : current.displayName
    }

    static func folder(_ choice: SpeechModelChoice) -> String {
        JobModelRecommendations.speechFolder(choice, language: "en")
    }

    /// Whether it's downloaded; nil until the library has looked.
    private func installed(_ choice: SpeechModelChoice) -> Bool? {
        guard let library, library.state(.speech).isLoaded else { return nil }
        return library.state(.speech).models.first { $0.key == Self.folder(choice) }?.isInstalled
    }

    private func isDownloading(_ choice: SpeechModelChoice) -> Bool {
        library?.isDownloading(Self.folder(choice), from: .speech) ?? false
    }

    private func lacksDisk(_ choice: SpeechModelChoice) -> Bool {
        guard let free = library?.specs?.freeDiskBytes else { return false }
        return free < downloadBytes(choice) + JobModelRecommendations.diskHeadroom
    }

    private func downloadBytes(_ choice: SpeechModelChoice) -> Int64 {
        SpeechModelCatalog.spec(Self.folder(choice))?.downloadBytes ?? 600_000_000
    }

    /// "On this Mac", "Download · 580 MB", "Downloading 40%" or "Not enough space".
    private func availability(_ choice: SpeechModelChoice) -> String {
        if let progress = library?.progress(of: Self.folder(choice), from: .speech) {
            return "Downloading" + (progress.fraction.map { " \(Int(($0 * 100).rounded()))%" } ?? "…")
        }
        switch installed(choice) {
        case true?: return "On this Mac"
        case false?: return lacksDisk(choice) ? "Not enough space" : "Download · \(size(downloadBytes(choice)))"
        case nil: return "Checking…"
        }
    }

    private func select(_ choice: SpeechModelChoice) {
        let path = path
        settings.update { $0[keyPath: path] = choice }
    }

    /// Selects it, downloading it first when it isn't on this Mac.
    private func choose(_ choice: SpeechModelChoice) {
        guard let library, installed(choice) == false else {
            select(choice)
            return
        }
        let (settings, path) = (settings, path)
        library.download(Self.folder(choice), from: .speech) {
            settings.update { $0[keyPath: path] = choice }
        }
    }

    static func languageName(_ code: String) -> String {
        switch code {
        case "en": "English"
        case "hi": "Hindi"
        case "gu": "Gujarati"
        default: "several languages"
        }
    }
}

// MARK: - Pieces

private func size(_ bytes: Int64) -> String { ModelLibraryModel.bytes(bytes) }

/// A menu item with a checkmark when it's the selected one.
private struct MenuCheck: View {
    let text: String
    let checked: Bool

    var body: some View {
        if checked {
            Label(text, systemImage: "checkmark")
        } else {
            Text(text)
        }
    }
}

/// "★ Recommended…", the reason, and an action on the right.
private struct RecommendationRow<Action: View>: View {
    let title: String
    let reason: String
    let note: String?
    @ViewBuilder let action: () -> Action

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Label {
                    Text(title).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "star.fill").foregroundStyle(Brand.blue)
                }
                .font(.callout)
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let note {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            action()
        }
        .accessibilityElement(children: .contain)
    }
}

private struct InUseBadge: View {
    var body: some View {
        Label("In use", systemImage: "checkmark.circle.fill")
            .font(.callout)
            .foregroundStyle(.secondary)
    }
}

/// A download under way for a job: a bar, how far it's got, and Cancel.
private struct JobDownloadRow: View {
    let name: String
    let progress: ModelDownloadProgress
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if let fraction = progress.fraction {
                ProgressView(value: fraction)
                    .frame(maxWidth: 160)
                    .accessibilityLabel("Downloading \(name)")
                    .accessibilityValue("\(Int(fraction * 100)) percent")
            } else {
                ProgressView().controlSize(.small)
            }
            Text(caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            Spacer()
            Button("Cancel", action: cancel).adaptiveGlassButton()
        }
    }

    /// "Downloading Qwen 3.6 Large… 1.2 GB of 23 GB".
    private var caption: String {
        if let completed = progress.completed, let total = progress.total, total > 0 {
            return "Downloading \(name)… \(size(completed)) of \(size(total))"
        }
        if let fraction = progress.fraction, fraction > 0 { return "Downloading \(name)… \(Int(fraction * 100))%" }
        return "Getting \(name) ready…"
    }
}

/// Opens Ollama (or its download page when it isn't installed), then looks again.
enum OllamaLauncher {
    static let bundleID = "com.electron.ollama"

    static func open(library: ModelLibraryModel?, settings: ModelSettingsModel) {
        let workspace = NSWorkspace.shared
        if let app = workspace.urlForApplication(withBundleIdentifier: bundleID) {
            workspace.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
        } else if let page = URL(string: "https://ollama.com/download") {
            workspace.open(page)
            return
        }
        Task {
            for _ in 0..<5 {
                try? await Task.sleep(for: .seconds(2))
                await library?.refresh(.ollama)
                if library?.state(.ollama).unavailable == nil { break }
            }
            await settings.refreshProviders()
        }
    }
}
