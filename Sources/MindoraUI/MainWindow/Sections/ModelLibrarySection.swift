import MindoraCore
import SwiftUI

/// "Manage models" (M1.9), as Form sections low on the Models page: Mindora's speech models,
/// then Ollama's and LM Studio's, each with its size, a download with progress, and a delete
/// that names the model and its size before it goes. Picking and downloading the model for a job
/// happens in "Who does what"; this is for tidying up and for models by name.
struct ModelLibrarySection: View {
    @Bindable var model: ModelLibraryModel

    var body: some View {
        // The refresh and the delete dialog are on the Form, through `modelLibraryHost`: on a
        // group of sections SwiftUI would repeat them for each one.
        speech
        // Ollama's suggestions are the job dropdowns' Download lists now.
        server(.ollama, suggestions: [], placeholder: "Another model by name, such as qwen3:8b",
                   footer: "Downloads and deletes go through Ollama, which must be running. The dropdowns above offer the models that suit each job.")
        server(.lmStudio, suggestions: LMStudioListing.suggestions, placeholder: "A model by name, such as qwen/qwen3-8b",
                   footer: "Downloads run LM Studio's lms command. A deleted model goes to the Trash; a folder shared with other versions is left for LM Studio.")
    }

    // MARK: - Speech

    private var speech: some View {
        let state = model.state(.speech)
        return Section {
            if !state.isLoaded {
                ProgressView("Checking speech models…")
            }
            ForEach(state.models) { entry in
                LibraryModelRow(entry: entry, progress: model.progress(of: entry)) {
                    if let progress = model.progress(of: entry) {
                        DownloadProgressView(progress: progress) { model.cancelDownload(entry.id) }
                    } else if entry.isInstalled {
                        deleteButton(entry)
                    } else {
                        Button("Download") { model.download(entry.key, from: .speech) }
                            .accessibilityLabel("Download \(entry.name)")
                    }
                }
            }
            if let problem = state.problem {
                ProblemText(problem)
            }
        } header: {
            Text("Manage models · Speech")
        } footer: {
            Text(speechFooter(state)).foregroundStyle(.secondary)
        }
    }

    private func speechFooter(_ state: ModelLibraryModel.SourceState) -> String {
        let installed = state.models.filter(\.isInstalled)
        let total = installed.compactMap(\.bytes).reduce(0, +)
        var text = "\(installed.count) of \(state.models.count) downloaded, \(ModelLibraryModel.bytes(total))."
        text += " A deleted model downloads again the next time it's needed. Downloading and deleting wait until no meeting is recording and dictation is off."
        return text
    }

    // MARK: - Ollama and LM Studio

    private func server(_ source: ModelLibrarySource, suggestions: [String], placeholder: String, footer: String) -> some View {
        let state = model.state(source)
        return Section {
            if !state.isLoaded {
                ProgressView("Looking for \(source.displayName) models…")
            } else if let unavailable = state.unavailable {
                Text(unavailable).foregroundStyle(.secondary)
            } else if state.models.isEmpty {
                Text("No models yet.").foregroundStyle(.secondary)
            }
            ForEach(state.models) { entry in
                LibraryModelRow(entry: entry, progress: model.progress(of: entry)) {
                    if let progress = model.progress(of: entry) {
                        DownloadProgressView(progress: progress) { model.cancelDownload(entry.id) }
                    } else {
                        deleteButton(entry)
                    }
                }
            }
            ForEach(model.newDownloads(source), id: \.key) { download in
                HStack(spacing: 12) {
                    Text(download.key).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    DownloadProgressView(progress: download.progress) {
                        model.cancelDownload(ModelLibraryModel.downloadID(source, download.key))
                    }
                }
            }
            if state.unavailable == nil || source == .lmStudio {
                DownloadField(
                    text: Binding(get: { model.drafts[source] ?? "" }, set: { model.drafts[source] = $0 }),
                    placeholder: placeholder, suggestions: suggestions, source: source
                ) { model.download($0, from: source) }
            }
            if let problem = state.problem {
                ProblemText(problem)
            }
        } header: {
            HStack {
                Text("Manage models · \(source.displayName)")
                Spacer()
                Button("Refresh") { Task { await model.refresh(source) } }
            }
        } footer: {
            Text(footer).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func deleteButton(_ entry: LibraryModel) -> some View {
        if let reason = entry.undeletableReason {
            Image(systemName: "lock")
                .foregroundStyle(.secondary)
                .help(reason)
                .accessibilityLabel("Can't delete: \(reason)")
        } else {
            Button(entry.source == .lmStudio ? "Move to Trash" : "Delete", role: .destructive) { model.askToDelete(entry) }
                .accessibilityLabel("Delete \(entry.name)")
        }
    }
}

/// One model: name and job on the left; size, state and its action on the right.
private struct LibraryModelRow<Action: View>: View {
    let entry: LibraryModel
    let progress: ModelDownloadProgress?
    @ViewBuilder let action: () -> Action

    /// What it's for, in plain words: the speech catalog's job, a known model's description, or
    /// nothing rather than its technical details.
    private var description: String { LibraryModelRowDescription.text(entry) }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !description.isEmpty {
                    Text(description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(entry.bytes.map(ModelLibraryModel.bytes) ?? "size unknown")
                    .monospacedDigit()
                    .foregroundStyle(entry.isInstalled ? .primary : .secondary)
                if entry.source == .speech {
                    HStack(spacing: 4) {
                        StatusDot(on: entry.isInstalled)
                        Text(entry.isInstalled ? "Downloaded" : "Not downloaded")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            action()
                .frame(minWidth: 96, alignment: .trailing)
        }
        .accessibilityElement(children: .contain)
    }
}

/// A library row's plain-words description (no sizes in billions or file formats).
enum LibraryModelRowDescription {
    static func text(_ entry: LibraryModel) -> String {
        if entry.source == .speech { return entry.job }
        if let candidate = JobModelRecommendations.candidate(matching: entry.key) { return "\(candidate.name): \(candidate.blurb)" }
        let lower = (entry.key + " " + entry.job).lowercased()
        if lower.contains("embed") { return "Used for search, not for chat" }
        if lower.contains("coder") || lower.contains("coding") { return "Made for writing code" }
        return ""
    }
}

/// A download under way: a bar (or a spinner when the size isn't known), and Cancel.
private struct DownloadProgressView: View {
    let progress: ModelDownloadProgress
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            VStack(alignment: .trailing, spacing: 2) {
                if let fraction = progress.fraction {
                    ProgressView(value: fraction)
                        .frame(width: 90)
                        .accessibilityLabel("Downloading")
                        .accessibilityValue("\(Int(fraction * 100)) percent")
                } else {
                    ProgressView().controlSize(.small)
                }
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 140, alignment: .trailing)
            }
            Button {
                cancel()
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Stop downloading")
            .accessibilityLabel("Stop downloading")
        }
    }

    /// "1.2 GB of 4.7 GB", "45%", or what the source says.
    private var caption: String {
        if let completed = progress.completed, let total = progress.total, total > 0 {
            return "\(ModelLibraryModel.bytes(completed)) of \(ModelLibraryModel.bytes(total))"
        }
        if let fraction = progress.fraction, fraction > 0 { return "\(Int(fraction * 100))%" }
        return progress.status
    }
}

/// A name to download, typed or picked from suggestions.
private struct DownloadField: View {
    @Binding var text: String
    let placeholder: String
    let suggestions: [String]
    let source: ModelLibrarySource
    let download: (String) -> Void

    var body: some View {
        HStack(spacing: 8) {
            TextField("Download", text: $text, prompt: Text(placeholder))
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .onSubmit(submit)
                .accessibilityLabel("Model to download from \(source.displayName)")
            if !suggestions.isEmpty {
                Menu("Suggestions") {
                    ForEach(suggestions, id: \.self) { name in
                        Button(name) { text = name }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            Button("Download", action: submit)
                .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private func submit() {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        download(name)
    }
}

private struct ProblemText: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.caption)
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
    }
}

#Preview {
    let model = PreviewModels.modelLibrary()
    Form {
        ModelLibrarySection(model: model)
    }
    .formStyle(.grouped)
    .modelLibraryHost(model)
    .frame(width: 640, height: 900)
}

extension View {
    /// The model library's refresh and its delete confirmation, once for the whole form.
    func modelLibraryHost(_ model: ModelLibraryModel?) -> some View {
        modifier(ModelLibraryHost(model: model))
    }
}

private struct ModelLibraryHost: ViewModifier {
    let model: ModelLibraryModel?

    func body(content: Content) -> some View {
        if let model {
            content
                .task { await model.refresh() }
                .confirmationDialog(
                    model.pendingDelete.map(ModelLibraryModel.deleteTitle) ?? "",
                    isPresented: Binding(get: { model.pendingDelete != nil }, set: { if !$0 { model.pendingDelete = nil } }),
                    titleVisibility: .visible, presenting: model.pendingDelete
                ) { target in
                    Button(target.source == .lmStudio ? "Move to Trash" : "Delete", role: .destructive) {
                        Task { await model.delete(target) }
                    }
                    Button("Cancel", role: .cancel) { model.pendingDelete = nil }
                } message: { target in
                    Text(ModelLibraryModel.deleteMessage(target))
                }
        } else {
            content
        }
    }
}
