import AppKit
import Foundation
import MindoraCore
import SwiftUI
import UniformTypeIdentifiers

/// One meeting (B5, BMeetingDetail): the outcome first (what was decided, what's to do, what's still
/// open, as counts and lines), then who spoke when as speaker lanes that scrub the recording and the
/// transcript, then the transcript itself. Slides and Speakers sit in the inspector (⌥⌘I). The
/// header has Export ▾ (⌘E), Rewrite… and the inspector's toggle.
struct MeetingDetailView: View {
    @Bindable var model: MeetingDetailModel
    /// Back to the library; nil hides the back button.
    var back: (() -> Void)?
    /// The library, for Rewrite… and Move to Trash; nil in previews.
    var library: MeetingLibraryModel?
    @Environment(\.openURL) private var openURL
    @Environment(\.motionTier) private var motion
    @State private var isExporting = false
    @State private var rewriting = false
    @State private var player = MeetingAudioPlayer()
    @SceneStorage("meeting.inspector") private var showsInspector = true
    @State private var tab = MeetingInspector.Tab.slides
    @ScaledMetric(relativeTo: .body) private var inspectorWidth: CGFloat = 340

    var body: some View {
        Group {
            if let detail = model.detail {
                ScreenLayout {
                    header(detail)
                } content: {
                    HStack(alignment: .top, spacing: 0) {
                        MeetingReadingColumn(model: model, detail: detail, player: detail.recordingURL == nil ? nil : player)
                            .frame(minWidth: 420, maxWidth: .infinity)
                        if showsInspector {
                            Divider()
                            MeetingInspector(model: model, detail: detail, tab: $tab)
                                .frame(width: min(inspectorWidth, 480))
                                .transition(motion.arrival(from: .trailing).combined(with: .opacity))
                        }
                    }
                    .animation(motion.glide, value: showsInspector)
                }
                .navigationTitle(detail.overview.title)
                .fileExporter(
                    isPresented: $isExporting, document: MarkdownDocument(text: detail.shareableMarkdown), contentType: .markdownText,
                    defaultFilename: detail.overview.title
                ) { _ in }
                .sheet(isPresented: $rewriting) {
                    RewriteSheet(library: library, meetingID: detail.id)
                }
            } else {
                ScreenLayout {
                    ScreenHeader("Meeting", subtitle: model.isLoading ? "Opening…" : "Unavailable", back: back) { EmptyView() }
                } content: {
                    if model.isLoading {
                        ProgressView("Opening meeting…")
                    } else {
                        ContentUnavailableView(
                            "Meeting unavailable", systemImage: "exclamationmark.triangle",
                            description: Text(model.errorMessage ?? "This meeting couldn't be opened."))
                    }
                }
            }
        }
        .background(Palette.surface)
        .navigationBarBackButtonHidden(true)
        .task { if model.detail == nil { await model.load() } else { await model.refresh() } }
        .onChange(of: model.detail?.recordingURL, initial: true) { _, url in
            if let url {
                player.load(url, fallbackDuration: model.detail?.overview.duration ?? 0)
            } else {
                player.unload()
            }
        }
        .onDisappear { player.unload() }
    }

    private func header(_ detail: MeetingDetail) -> some View {
        ScreenHeader(detail.overview.title, back: back) {
            MeetingFormat.subtitle(detail.overview)
        } trailing: {
            Menu {
                Button("Markdown Note…") { isExporting = true }
                    .keyboardShortcut("e", modifiers: .command)
                Button("PDF…") { MeetingExport.savePDF(detail) }
                Button("Transcript (.vtt)…") { MeetingExport.save(MeetingExport.vtt(detail), name: "\(detail.overview.title).vtt", type: .vtt) }
                    .disabled(detail.transcript.isEmpty)
                Button("Transcript (.srt)…") { MeetingExport.save(MeetingExport.srt(detail), name: "\(detail.overview.title).srt", type: .srt) }
                    .disabled(detail.transcript.isEmpty)
                Button("Audio (.m4a)…") { MeetingExport.saveAudio(detail) }
                    .disabled(detail.recordingURL == nil)
                Divider()
                Button("Copy Summary") { MeetingExport.copy(MeetingExport.summary(detail)) }
                    .keyboardShortcut("c", modifiers: [.command, .option])
                Button("Copy Transcript") { MeetingExport.copy(MeetingExport.transcript(detail)) }
                    .disabled(detail.transcript.isEmpty)
                Button("Copy Link to Meeting") { MeetingExport.copy(MeetingExport.link(detail)) }
                Divider()
                Button("Open in Obsidian") { openNote(detail) }
                    .disabled(detail.noteURL == nil && obsidianURL(detail) == nil)
                ShareLink(item: detail.shareableMarkdown, subject: Text(detail.overview.title)) { Text("Share…") }
                if let library {
                    Divider()
                    Button("Move to Trash", role: .destructive) {
                        back?()
                        Task { await library.moveToTrash(detail.id) }
                    }
                }
            } label: {
                Label("Export", systemImage: "arrow.up.to.line")
            }
            .menuStyle(.button)
            .buttonStyle(HeaderButtonStyle())
            .fixedSize()
            .help("Export, copy or share this meeting (⌘E: Markdown note)")
            .accessibilityLabel("Export")

            Button("Rewrite…") { rewriting = true }
                .buttonStyle(HeaderButtonStyle())
                .disabled(library == nil)
                .help("Write the summary again, with another template or an instruction")

            Button {
                showsInspector.toggle()
            } label: {
                Image(systemName: "sidebar.right")
                    .font(.system(size: 13, weight: .medium))
            }
            .buttonStyle(HeaderIconButtonStyle())
            .keyboardShortcut("i", modifiers: [.command, .option])
            .help(showsInspector ? "Hide the slides and speakers (⌥⌘I)" : "Show the slides and speakers (⌥⌘I)")
            .accessibilityLabel(showsInspector ? "Hide inspector" : "Show inspector")
        }
    }

    /// Opens the note in Obsidian (`obsidian://open?path=…`, which finds the vault that holds it),
    /// or in the default app for a note outside a vault or when Obsidian isn't installed.
    private func openNote(_ detail: MeetingDetail) {
        guard let url = obsidianURL(detail) else { return }
        if url.isFileURL || NSWorkspace.shared.urlForApplication(toOpen: url) == nil, let file = detail.noteURL {
            NSWorkspace.shared.open(file)
        } else {
            openURL(url)
        }
    }

    /// The note's Obsidian link: by absolute path when the note file is known (inside the vault),
    /// else `obsidian://open?file=…` by vault-relative path, else the file itself.
    private func obsidianURL(_ detail: MeetingDetail) -> URL? {
        if let file = detail.noteURL {
            return detail.notePath != nil ? ObsidianLink.open(file) ?? file : file
        }
        guard let path = detail.notePath else { return nil }
        var components = URLComponents()
        components.scheme = "obsidian"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "file", value: path)]
        return components.url
    }
}

/// Rewrite… (B5): another template, or an instruction for the summary ("shorter", "for Priya").
struct RewriteSheet: View {
    let library: MeetingLibraryModel?
    let meetingID: MeetingOverview.ID
    @Environment(\.dismiss) private var dismiss
    @State private var templates: [String] = []
    @State private var template = ""
    @State private var instruction = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rewrite the summary").font(.headline)
            Picker("Template", selection: $template) {
                Text("The same template").tag("")
                ForEach(templates, id: \.self) { Text($0).tag($0) }
            }
            TextField("Instruction (optional): shorter, as bullet points, for Priya…", text: $instruction, axis: .vertical)
                .lineLimit(2...4)
            Text("It's written again from the transcript, on this Mac unless Models allows the cloud. Your notes and ticked to-dos stay.")
                .font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).font(.caption).foregroundStyle(Brand.needsApproval) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Rewrite") { rewrite() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
        .task { templates = await library?.store.summaryTemplates() ?? [] }
    }

    private func rewrite() {
        guard let library else { return dismiss() }
        Task {
            do {
                try await library.store.rewrite(meetingID, template: template.isEmpty ? nil : template, instruction: instruction.isEmpty ? nil : instruction)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// The reading column (B5): the outcome as counts (Decided, To do, Open questions) and the lines of
/// the one picked, the summary, who spoke when (the scrubber), the transcript, and the Ask
/// composer with its latest answer under them.
struct MeetingReadingColumn: View {
    enum Outcome: String, CaseIterable, Identifiable {
        case decided, todo, open
        var id: Self { self }
    }

    @Bindable var model: MeetingDetailModel
    let detail: MeetingDetail
    /// The recording's player, when the meeting has a recording.
    let player: MeetingAudioPlayer?
    @State private var outcome = Outcome.decided
    @State private var summaryShown = true
    @State private var highlightFade: Task<Void, Never>?
    /// Where the playhead is without a recording (the lanes still scrub the transcript).
    @State private var cursor: TimeInterval = 0
    @Environment(\.motionTier) private var motion

    /// Open questions: a template's section by that name.
    private var openQuestions: [String] {
        detail.sections.filter { $0.title.lowercased().contains("question") || $0.title.lowercased().hasPrefix("open") }.flatMap(\.lines)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    outcomeStrip
                    outcomeLines
                    summary
                    if !detail.transcript.isEmpty {
                        PlayingLanes(detail: detail, player: player, cursor: $cursor) { time in model.jump(toTime: time) }
                    }
                    transcript
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.top, 20)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Palette.surface)
            // Initial too (review fix): a link opening the meeting sets the target before this column exists.
            .onChange(of: model.scrollTarget, initial: true) { _, target in
                guard let target else { return }
                withAnimation(motion.travel) { proxy.scrollTo(target, anchor: .center) }
                highlightFade?.cancel()
                highlightFade = Task {
                    try? await Task.sleep(for: .seconds(2.5))
                    guard !Task.isCancelled else { return }
                    withAnimation(motion.settle) { model.highlightedLineID = nil }
                    model.scrollTarget = nil
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 10) {
                if let player {
                    MeetingAudioBar(player: player)
                }
                if let exchange = model.exchanges.last {
                    AnswerCard(exchange: exchange, onSource: { model.jump(toTime: $0.at) }, onDismiss: { model.dismiss(exchange.id) })
                        .transition(.opacity)
                }
                AskComposer(question: $model.question, prompt: "Ask about this meeting", onSubmit: model.ask)
            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surface)
        }
    }

    /// "Decided · 2   To do · 3   Open questions · 1": the counts lead; each shows its lines.
    private var outcomeStrip: some View {
        HStack(spacing: 8) {
            countButton(.decided, "Decided", detail.decisions.count)
            countButton(.todo, "To do", detail.actionItems.filter { !$0.isDone }.count)
            countButton(.open, "Open questions", openQuestions.count)
        }
    }

    private func countButton(_ kind: Outcome, _ title: String, _ count: Int) -> some View {
        let selected = outcome == kind
        return Button {
            withAnimation(motion.snap) { outcome = kind }
        } label: {
            Text("\(title) · \(count)")
                .windowText(.label)
                .foregroundStyle(selected ? Palette.selectionText : Palette.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(selected ? Palette.selectionFill : Palette.chip, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    @ViewBuilder private var outcomeLines: some View {
        switch outcome {
        case .decided:
            if detail.decisions.isEmpty {
                Text(detail.summaryState == .pending ? "Decisions show once the summary is written." : "Nothing was decided.")
                    .windowText(.body).foregroundStyle(Palette.secondaryText)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(detail.decisions, id: \.self) { Label($0, systemImage: "checkmark.seal").labelStyle(DecisionLabelStyle()) }
                }
            }
        case .todo:
            if detail.actionItems.isEmpty {
                Text("No to-dos.").windowText(.body).foregroundStyle(Palette.secondaryText)
            } else {
                ActionItemsList(items: detail.actionItems) { id in Task { await model.toggle(id) } }
                    .padding(.vertical, -6.25)
            }
        case .open:
            if openQuestions.isEmpty {
                Text("No open questions.").windowText(.body).foregroundStyle(Palette.secondaryText)
            } else {
                VStack(alignment: .leading, spacing: 5) { ForEach(openQuestions, id: \.self) { BulletText($0) } }
            }
        }
    }

    private var summary: some View {
        DisclosureGroup(isExpanded: $summaryShown) {
            VStack(alignment: .leading, spacing: 14) {
                switch detail.summaryState {
                case .pending:
                    Text("No summary yet. Mindora writes it as soon as a local model is ready; the transcript is all here.")
                        .windowText(.body).foregroundStyle(Palette.secondaryText)
                case .markdown:
                    MarkdownBlocks(text: detail.summary)
                case .ready:
                    Text(detail.summary)
                        .windowText(.body)
                        .foregroundStyle(Palette.text)
                        .lineSpacing(bodyLineSpacing)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if !detail.notes.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Your notes").windowText(.label).foregroundStyle(Palette.text)
                        ForEach(detail.notes) { note in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(note.line).windowText(.body).foregroundStyle(Palette.text)
                                ForEach(note.details, id: \.self) { BulletText($0).padding(.leading, 10) }
                            }
                        }
                    }
                }
                ForEach(detail.sections.filter { !openQuestions.isEmpty ? !($0.title.lowercased().contains("question") || $0.title.lowercased().hasPrefix("open")) : true }) { section in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(section.title).windowText(.label).foregroundStyle(Palette.text)
                        ForEach(section.lines, id: \.self) { BulletText($0) }
                    }
                }
            }
            .padding(.top, 8)
        } label: {
            Text("Summary").font(.system(size: 11, weight: .semibold)).textCase(.uppercase).foregroundStyle(Palette.secondaryText)
        }
    }

    private var transcript: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Transcript").font(.system(size: 11, weight: .semibold)).textCase(.uppercase).foregroundStyle(Palette.secondaryText)
                Spacer()
                if let languages = TranscriptLanguages.label(detail.transcript) {
                    Chip(languages).accessibilityLabel("Languages: \(languages)")
                }
            }
            .padding(.bottom, 12)
            if detail.transcript.isEmpty {
                Text("No transcript for this meeting.").windowText(.body).foregroundStyle(Palette.secondaryText)
            }
            let entries = model.entries
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    row(entry)
                        .padding(.top, index == 0 ? 0 : Self.gap(after: entries[index - 1], before: entry))
                        .id(entry.id)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Transcript")
    }

    @ViewBuilder
    private func row(_ entry: TranscriptEntry) -> some View {
        switch entry {
        case .line(let line):
            TranscriptLineRow(
                line: line, speaker: detail.participant(line.speakerID),
                color: SpeakerPalette.color(for: line.speakerID, in: detail.overview.participants),
                startDate: detail.overview.start, isHighlighted: model.highlightedLineID == line.id,
                onPlay: player.map { player in { player.play(from: line.start) } })
        case .slide(let slide):
            InlineSlideCard(slide: slide, startDate: detail.overview.start)
        }
    }

    /// Space between transcript entries: more between speakers, a little less around a slide.
    static func gap(after previous: TranscriptEntry, before entry: TranscriptEntry) -> CGFloat {
        switch (previous, entry) {
        case (.line, .line): 21.5
        case (.line, .slide): 21
        case (.slide, .line): 19.5
        case (.slide, .slide): 12
        }
    }
}

/// The inspector (B5): the slides and the speakers to rename; the transcript is in the page now.
struct MeetingInspector: View {
    enum Tab: String, CaseIterable, Identifiable {
        case slides, speakers
        var id: Self { self }
    }

    @Bindable var model: MeetingDetailModel
    let detail: MeetingDetail
    @Binding var tab: Tab

    var body: some View {
        VStack(spacing: 0) {
            GlassSegmented(selection: $tab, options: Tab.allCases, accessibilityTitle: "Inspector") { title($0) }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            Divider()
            switch tab {
            case .slides:
                ScrollView {
                    if detail.slides.isEmpty {
                        Text("No slides were shared in this meeting.")
                            .windowText(.body)
                            .foregroundStyle(Palette.secondaryText)
                            .padding(18)
                    } else {
                        SlideGrid(slides: detail.slides, startDate: detail.overview.start, selected: nil) { model.jump(to: $0) }
                            .padding(16)
                    }
                }
            case .speakers:
                SpeakersPane(model: model)
            }
            Divider()
            Text("⌥⌘I hides the inspector.").windowText(.meta).foregroundStyle(Palette.secondaryText).padding(10)
        }
        .background(Palette.surface)
    }

    private func title(_ tab: Tab) -> String {
        switch tab {
        case .slides: detail.slides.isEmpty ? "Slides" : "Slides \(detail.slides.count)"
        case .speakers: "Speakers"
        }
    }
}

/// Inspector → Speakers (UI3): each voice heard, renamed where it shows. Click a name, type (or
/// pick an invitee), Return saves and Esc cancels; Merge joins two voices that are one person.
struct SpeakersPane: View {
    @Bindable var model: MeetingDetailModel
    @State private var editing: MeetingVoice.ID?
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Voices found in this meeting. Click a name to change it; every line by that voice follows, and the name is remembered for later meetings.")
                    .windowText(.meta)
                    .foregroundStyle(Palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if model.voices.isEmpty {
                    Text("Only you, or no separate voices were found.")
                        .windowText(.body)
                        .foregroundStyle(Palette.secondaryText)
                }
                ForEach(model.voices) { voice in row(voice) }
                if let error = model.voiceError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Brand.needsApproval)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
        }
        .task { await model.loadVoices() }
    }

    @ViewBuilder
    private func row(_ voice: MeetingVoice) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if editing == voice.id {
                TextField("Name", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .focused($fieldFocused)
                    .onSubmit { save(voice) }
                    .onExitCommand { editing = nil }
                    .onAppear { fieldFocused = true }
                let suggestions = model.suggestedNames.filter { draft.isEmpty || $0.localizedCaseInsensitiveContains(draft) }
                if !suggestions.isEmpty {
                    Text("Invited to this meeting").windowText(.meta).foregroundStyle(Palette.secondaryText)
                    ForEach(suggestions, id: \.self) { name in
                        Button(name) {
                            draft = name
                            save(voice)
                        }
                        .buttonStyle(.link)
                    }
                }
                Text("Return saves · Esc cancels").windowText(.meta).foregroundStyle(Palette.secondaryText)
            } else {
                HStack(spacing: 10) {
                    Text(String(voice.name.prefix(1)).uppercased())
                        .font(.callout.weight(.semibold))
                        .frame(width: 26, height: 26)
                        .background(Palette.raised, in: Circle())
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Button(voice.name) {
                            draft = voice.named ? voice.name : ""
                            editing = voice.id
                        }
                        .buttonStyle(.plain)
                        .windowText(.label)
                        .foregroundStyle(voice.named ? Palette.text : Brand.blue)
                        .help("Rename this voice")
                        Text([voice.lines == 1 ? "1 line" : "\(voice.lines) lines", voice.sourceText].compactMap { $0 }.joined(separator: " · "))
                            .windowText(.meta)
                            .foregroundStyle(Palette.secondaryText)
                    }
                    Spacer()
                    let others = model.voices.filter { $0.id != voice.id }
                    if !others.isEmpty {
                        Menu("Merge") {
                            ForEach(others) { other in
                                Button("Into \(other.name)") { Task { await model.merge(voice, into: other) } }
                            }
                        }
                        .menuStyle(.button)
                        .fixedSize()
                        .help("This voice and another are one person")
                    }
                }
            }
        }
        .padding(10)
        .windowCard(cornerRadius: 10)
        .accessibilityElement(children: .contain)
    }

    private func save(_ voice: MeetingVoice) {
        let name = draft
        editing = nil
        Task { await model.rename(voice, to: name) }
    }
}

/// The Export menu's texts (UI3).
enum MeetingExport {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// The title, the summary and the action items as plain text.
    static func summary(_ detail: MeetingDetail) -> String {
        var lines = [detail.overview.title, ""]
        if !detail.summary.isEmpty { lines += [detail.summary, ""] }
        if !detail.actionItems.isEmpty {
            lines.append("Action items")
            lines += detail.actionItems.map { "- [\($0.isDone ? "x" : " ")] \(ActionItemsList.text($0))" }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "[mm:ss] Name: text", a line each.
    static func transcript(_ detail: MeetingDetail) -> String {
        detail.transcript.map { line in
            let seconds = max(0, Int(line.start))
            let name = detail.participant(line.speakerID)?.name ?? "Speaker"
            return String(format: "[%02d:%02d] ", seconds / 60, seconds % 60) + "\(name): \(line.text)"
        }.joined(separator: "\n")
    }

    /// `mindora://meeting/<id>`, which opens the meeting in Mindora.
    static func link(_ detail: MeetingDetail) -> String { "mindora://meeting/\(detail.id)" }
}

private struct PanelSection<Content: View>: View {
    let title: String
    var spacing: CGFloat = 11.5
    @ViewBuilder let content: Content

    init(_ title: String, spacing: CGFloat = 11, @ViewBuilder content: () -> Content) {
        self.title = title
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            SectionHeading(title)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct DecisionLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            configuration.icon.foregroundStyle(Palette.secondaryText)
            configuration.title
                .foregroundStyle(Palette.text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .windowText(.body)
    }
}

/// Action items with checkboxes: "Arjun: share the revised cost sheet by Friday". Arrow keys move
/// between them and Space ticks one off.
struct ActionItemsList: View {
    let items: [MeetingActionItem]
    let toggle: (MeetingActionItem.ID) -> Void
    @FocusState private var focused: MeetingActionItem.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(items) { item in
                row(item)
            }
        }
    }

    private func row(_ item: MeetingActionItem) -> some View {
        Toggle(isOn: Binding(get: { item.isDone }, set: { _ in toggle(item.id) })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.text(item))
                    .windowText(.body)
                    .strikethrough(item.isDone)
                    .foregroundStyle(item.isDone ? Palette.secondaryText : Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                if let due = item.due {
                    Text("Due \(due, format: .dateTime.weekday(.abbreviated).day().month(.abbreviated))")
                        .windowText(.meta)
                        .foregroundStyle(Palette.secondaryText)
                }
            }
        }
        .toggleStyle(ActionCheckboxStyle())
        .accessibilityLabel(accessibilityLabel(item))
        .frame(maxWidth: .infinity, alignment: .leading)
        // The focus highlight reaches past the row without moving it.
        .padding(.vertical, 6.25)
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(focused == item.id ? Brand.blue.opacity(0.1) : .clear))
        .padding(.horizontal, -6)
        .focusable()
        .focused($focused, equals: item.id)
        .onKeyPress(.space) {
            toggle(item.id)
            return .handled
        }
        .onKeyPress(.downArrow) { move(from: item.id, by: 1) }
        .onKeyPress(.upArrow) { move(from: item.id, by: -1) }
    }

    /// "Arjun: share the revised cost sheet by Friday".
    static func text(_ item: MeetingActionItem) -> String {
        guard let owner = item.owner, !owner.isEmpty else { return item.task }
        return "\(owner): \(item.task)"
    }

    private func move(from id: MeetingActionItem.ID, by step: Int) -> KeyPress.Result {
        guard let index = items.firstIndex(where: { $0.id == id }), items.indices.contains(index + step) else { return .ignored }
        focused = items[index + step].id
        return .handled
    }

    private func accessibilityLabel(_ item: MeetingActionItem) -> String {
        var label = item.task
        if let owner = item.owner { label += ", for \(owner)" }
        if let due = item.due { label += ", due \(due.formatted(date: .complete, time: .omitted))" }
        if item.isDone { label += ", done" }
        return label
    }
}

/// A rounded checkbox: grey outline, or brand blue with a check when done.
struct ActionCheckboxStyle: ToggleStyle {
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 16
    @ScaledMetric(relativeTo: .body) private var capCentre: CGFloat = 4.9

    func makeBody(configuration: Configuration) -> some View {
        let capCentre = capCentre
        return HStack(alignment: .firstTextBaseline, spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: side * 0.28, style: .continuous)
                    .fill(configuration.isOn ? Brand.blue : Color.clear)
                RoundedRectangle(cornerRadius: side * 0.28, style: .continuous)
                    .strokeBorder(configuration.isOn ? Brand.blue : Palette.secondaryText, lineWidth: 1.5)
                if configuration.isOn {
                    Image(systemName: "checkmark")
                        .font(.system(size: side * 0.62, weight: .bold))
                        .foregroundStyle(Palette.onBrand)
                }
            }
            .frame(width: side, height: side)
            // Centred on the first line's capitals.
            .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + capCentre }
            configuration.label
        }
        .contentShape(Rectangle())
        .onTapGesture { configuration.isOn.toggle() }
    }
}

/// Every captured slide, two to a row, with the time and title under each. Clicking one jumps to
/// its moment in the transcript.
struct SlideGrid: View {
    let slides: [CapturedSlide]
    var startDate: Date?
    var selected: CapturedSlide.ID?
    let open: (CapturedSlide) -> Void

    var body: some View {
        LazyVGrid(
            columns: [GridItem(.flexible(), spacing: 23.5, alignment: .top), GridItem(.flexible(), alignment: .top)],
            alignment: .leading, spacing: 12.5
        ) {
            ForEach(slides) { slide in
                Button {
                    open(slide)
                } label: {
                    VStack(alignment: .leading, spacing: 7.5) {
                        SlideThumbnail(slide: slide, isSelected: slide.id == selected, aspectRatio: 165 / 80.5, cornerRadius: 7)
                        Text("\(time(slide)) · \(slide.title)")
                            .windowText(.meta)
                            .foregroundStyle(Palette.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(slide.caption)
                .accessibilityLabel("Slide \(slide.number): \(slide.title)")
                .accessibilityHint("Jumps to \(spoken(slide)) in the transcript")
            }
        }
    }

    private func time(_ slide: CapturedSlide) -> Text {
        startDate.map { MeetingFormat.clock($0, plus: slide.shownAt) } ?? Text(Timestamp.text(slide.shownAt))
    }

    private func spoken(_ slide: CapturedSlide) -> String {
        startDate.map { MeetingFormat.spokenClock($0, plus: slide.shownAt) } ?? Timestamp.spoken(slide.shownAt)
    }
}

/// Markdown for Export.
nonisolated struct MarkdownDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.markdownText, .plainText]
    var text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        text = configuration.file.regularFileContents.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

extension UTType {
    /// `net.daringfireball.markdown`, which macOS declares.
    nonisolated static let markdownText = UTType("net.daringfireball.markdown") ?? .plainText
    /// WebVTT and SubRip captions (B5's Export).
    nonisolated static let vtt = UTType(filenameExtension: "vtt", conformingTo: .plainText) ?? .plainText
    nonisolated static let srt = UTType(filenameExtension: "srt", conformingTo: .plainText) ?? .plainText
}

// MARK: - Previews

#Preview("Meeting detail") {
    NavigationStack { MeetingDetailView(model: PreviewModels.weeklySync(), back: {}) }
        .frame(width: 1000, height: 680)
}

#Preview("Meeting detail, dark") {
    NavigationStack { MeetingDetailView(model: PreviewModels.weeklySync()) }
        .frame(width: 1000, height: 680)
        .preferredColorScheme(.dark)
}

#Preview("Meeting detail, large text") {
    NavigationStack { MeetingDetailView(model: PreviewModels.weeklySync()) }
        .frame(width: 1100, height: 720)
        .dynamicTypeSize(.accessibility2)
}

private struct SidePanelPreview: View {
    let model = PreviewModels.weeklySync()

    var body: some View {
        if let detail = model.detail {
            MeetingReadingColumn(model: model, detail: detail, player: nil).frame(width: 520, height: 640)
        }
    }
}

#Preview("Side panel") { SidePanelPreview() }
#Preview("Side panel, dark") { SidePanelPreview().preferredColorScheme(.dark) }
#Preview("Side panel, large text") { SidePanelPreview().dynamicTypeSize(.accessibility2) }
