import AppKit
import Foundation
import MindoraCore
import SwiftUI
import UniformTypeIdentifiers

/// Settings → Import: brings meetings in from other apps and files. Yogurt through its own MCP
/// (a background job); Granola's cache or Markdown exports, Markdown or text notes, and .vtt/.srt
/// subtitles from files the person picks. Each imported meeting is marked with its source, and
/// meetings already here are skipped.
struct ImportSettingsView: View {
    let services: MainWindowServices
    @State private var yogurt = YogurtState.idle
    @State private var files: [FileImportKind: FileState] = [:]

    enum YogurtState: Equatable {
        case idle, checking
        case checked(found: Int, new: Int)
        case importing, started(Int)
        case failed(String)
    }

    enum FileState: Equatable {
        case idle
        case importing(done: Int, total: Int)
        case finished(String)
    }

    var body: some View {
        Form {
            yogurtSource
            ForEach(FileImportKind.allCases, id: \.self) { fileSource($0) }
        }
        .formStyle(.grouped)
    }

    // MARK: Yogurt

    private var yogurtSource: some View {
        Section {
            if let actions = services.yogurt {
                if !actions.isInstalled() {
                    Text("Yogurt isn't installed, so there's nothing to import.").foregroundStyle(.secondary)
                } else {
                    HStack {
                        Text(yogurtText)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        switch yogurt {
                        case .checked(_, let new) where new > 0:
                            Button("Import \(new)") { start(actions) }
                        case .checking, .importing:
                            ProgressView().controlSize(.small)
                        default:
                            Button("Check Yogurt") { check(actions) }
                        }
                    }
                }
            } else {
                Text("Importing from Yogurt isn't available here.").foregroundStyle(.secondary)
            }
        } header: {
            Text("Yogurt")
        } footer: {
            Text("Brings in your Yogurt meetings, with transcripts, notes, summaries and audio, through Yogurt's own MCP; checking opens Yogurt in the background. Meetings already brought in are skipped, and the import runs ten at a time in the background, between new summaries.")
                .foregroundStyle(.secondary)
        }
    }

    private var yogurtText: String {
        switch yogurt {
        case .idle: "Check what would come in. Nothing is imported until you choose to."
        case .checking: "Asking Yogurt…"
        case .checked(let found, let new):
            new == 0 ? "All \(found) Yogurt meetings are already in Mindora." : "Yogurt has \(found) meetings; \(new) would come in."
        case .importing: "Starting the import…"
        case .started(let count): "Importing \(count) meetings in the background. They show in Meetings as they arrive."
        case .failed(let message): "Couldn't reach Yogurt: \(message)"
        }
    }

    private func check(_ actions: MainWindowServices.YogurtActions) {
        yogurt = .checking
        Task {
            do {
                let (found, new) = try await actions.pending()
                yogurt = .checked(found: found, new: new)
            } catch {
                yogurt = .failed(String(describing: error))
            }
        }
    }

    private func start(_ actions: MainWindowServices.YogurtActions) {
        guard case .checked(_, let new) = yogurt else { return }
        yogurt = .importing
        Task {
            do {
                try await actions.start()
                yogurt = .started(new)
            } catch {
                yogurt = .failed(String(describing: error))
            }
        }
    }

    // MARK: Files

    private func fileSource(_ kind: FileImportKind) -> some View {
        let state = files[kind] ?? .idle
        return Section {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    switch state {
                    case .idle:
                        Text(Self.prompt(kind)).foregroundStyle(.secondary)
                    case .importing(let done, let total):
                        if total > 0 {
                            ProgressView(value: Double(done), total: Double(total)) {
                                Text("Importing \(done) of \(total)…").font(.callout)
                            }
                        } else {
                            Text("Reading the files…").foregroundStyle(.secondary)
                        }
                    case .finished(let result):
                        Text(result)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if case .importing = state {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Import…") { choose(kind) }
                        .disabled(services.importFiles == nil)
                        .accessibilityLabel("Import from \(Self.title(kind))")
                }
            }
        } header: {
            Text(Self.title(kind))
        } footer: {
            Text(Self.detail(kind)).foregroundStyle(.secondary)
        }
    }

    static func title(_ kind: FileImportKind) -> String {
        switch kind {
        case .granola: "Granola"
        case .markdown: "Markdown or text files"
        case .subtitles: "Subtitles and transcripts"
        }
    }

    static func prompt(_ kind: FileImportKind) -> String {
        switch kind {
        case .granola: "You pick Granola's cache file, or Markdown files exported from Granola."
        case .markdown: "You pick .md or .txt files, or a folder of them."
        case .subtitles: "You pick .vtt or .srt files, or a folder of them."
        }
    }

    static func detail(_ kind: FileImportKind) -> String {
        switch kind {
        case .granola:
            "Granola keeps its meetings in cache-v3.json, in ~/Library/Application Support/Granola. Each document comes in with its notes, Granola's AI notes as the summary, and the transcript (your side and theirs). Mindora only reads the file you pick."
        case .markdown:
            "Each file becomes a meeting: the title from its first heading or the file's name, the date from its front matter (date:), a date in the file's name, or when it was last changed. Lines like [mm:ss] Name: text, or a run of Name: text lines, become the transcript; the rest becomes your notes."
        case .subtitles:
            "Exports from Zoom, Teams, Otter and Google Meet. Each cue becomes a line of the transcript, with the speaker's name when the file has one, and Mindora writes a summary."
        }
    }

    private func choose(_ kind: FileImportKind) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = kind.extensions.sorted().compactMap { UTType(filenameExtension: $0) } + [.folder]
        panel.prompt = "Import"
        panel.message = Self.prompt(kind)
        if kind == .granola {
            let granola = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Granola")
            if FileManager.default.fileExists(atPath: granola.path) { panel.directoryURL = granola }
        }
        panel.begin { response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            run(kind, urls: panel.urls)
        }
    }

    private func run(_ kind: FileImportKind, urls: [URL]) {
        guard let importFiles = services.importFiles else { return }
        files[kind] = .importing(done: 0, total: 0)
        Task {
            let report = await importFiles(urls, kind) { done, total in
                Task { @MainActor in
                    // Updates can arrive out of order; only move forward.
                    if case .importing(let shown, _) = files[kind], done >= shown { files[kind] = .importing(done: done, total: total) }
                }
            }
            files[kind] = .finished(report.summary + ".")
        }
    }
}

// MARK: - Previews

private struct ImportPreview: View {
    var body: some View {
        ImportSettingsView(services: PreviewModels.services()).frame(width: 760, height: 760)
    }
}

#Preview("Import") { ImportPreview() }
#Preview("Import, dark") { ImportPreview().preferredColorScheme(.dark) }
