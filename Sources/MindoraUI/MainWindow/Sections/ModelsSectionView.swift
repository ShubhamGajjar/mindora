import MindoraCore
import SwiftUI

/// Models, simplified (the user's approved design, 2026-12-18): routing; one line per feature with
/// its model picker; what's in memory; what's installed. Everything else (each job's own picker,
/// servers and cloud keys, downloads, usage) opens in a sheet with the full settings.
struct ModelsSectionView: View {
    let services: MainWindowServices
    let status: AssistantStatus
    var memory: ModelMemoryActions?
    var openAutocomplete: () -> Void = {}
    @State private var showsMore = false
    @State private var memoryItems: [MemoryItem] = []
    @State private var unloading: Set<String> = []
    @State private var speech = ""

    private var model: ModelSettingsModel { services.models }
    private var library: ModelLibraryModel { services.modelLibrary }

    var body: some View {
        SectionPage(.models) {
            Button("Get models") { showsMore = true }
                .buttonStyle(HeaderButtonStyle())
        } content: {
            ScrollView {
                VStack(spacing: 18) {
                    routingCard
                    featuresCard
                    HStack(alignment: .top, spacing: 18) {
                        memoryCard
                        installedCard
                    }
                    linksCard
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 20)
                .frame(maxWidth: 920)
                .frame(maxWidth: .infinity)
            }
        }
        .sheet(isPresented: $showsMore) {
            VStack(spacing: 0) {
                HStack {
                    Text("All model settings").font(.headline)
                    Spacer()
                    Button("Done") { showsMore = false }.keyboardShortcut(.defaultAction)
                }
                .padding(16)
                Divider()
                ModelSettingsView(
                    model: model,
                    leading: AnyView(ModelsOverview(status: status, model: model, library: library, speechStatus: services.speechStatus)),
                    library: library)
            }
            .frame(minWidth: 760, idealWidth: 820, minHeight: 640, idealHeight: 760)
        }
        .task { await refreshMemory() }
        .task(id: status.loaded) { await refreshMemory() }
        .task {
            if library.specs == nil { await library.refreshSpecs() }
            await library.refresh()
        }
        .task {
            while !Task.isCancelled {
                speech = await services.speechStatus()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    // MARK: Cards

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) { content() }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.cardBorder))
    }

    /// Where models may run, as three cards with their plain consequences (UI4, the canvas's
    /// "routing you can see"); Local only carries the lock.
    private var routingCard: some View {
        card {
            Text("Where models may run").font(.headline)
            HStack(alignment: .top, spacing: 10) {
                routingOption(.localOnly, "Local only", "lock.fill", "Everything stays on this Mac. Cloud keys are never used.")
                routingOption(.auto, "Auto", "arrow.triangle.branch", "Local first; the cloud only when no local model answers.")
                routingOption(
                    .manual, "Manual", "pin.fill",
                    model.config.models.pinned == nil
                        ? "Every request uses the model you pin. Pin one in Get models first."
                        : "Every request uses the model you pin.")
            }
        }
    }

    private func routingOption(_ mode: RoutingMode, _ title: String, _ symbol: String, _ consequence: String) -> some View {
        let selected = model.config.models.routing == mode
        // Manual without a pinned model would leave every job with none (review fix).
        let unavailable = mode == .manual && model.config.models.pinned == nil && !selected
        return Button {
            model.update { $0.models.routing = mode }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Label(title, systemImage: symbol)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(selected ? Palette.selectionText : Palette.text)
                Text(consequence)
                    .font(.caption)
                    .foregroundStyle(Palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(selected ? Palette.selectionFill : Palette.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(selected ? Brand.blue : Palette.cardBorder, lineWidth: selected ? 1.5 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(unavailable)
        .opacity(unavailable ? 0.6 : 1)
        .accessibilityLabel("\(title): \(consequence)")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private var featuresCard: some View {
        let roles = ModelRole.all(config: self.model.config, status: status, speech: speech)
        func uses(_ job: String) -> String { roles.first { $0.job == job }?.model ?? "–" }
        return card {
            HStack {
                Text("What each feature uses").font(.headline)
                Spacer()
                Button("Customise jobs") { showsMore = true }.buttonStyle(.link)
            }
            VStack(spacing: 0) {
                featureRow("Meetings", "\(uses("Meeting transcription")) for speech · \(uses("Meeting summaries")) for summaries") {
                    TextJobModelPicker(settings: self.model, library: library, purpose: .summary)
                }
                featureRow("Dictation", "\(uses("Dictation speech")) for speech · \(uses("Dictation clean-up")) for clean-up") {
                    TextJobModelPicker(settings: self.model, library: library, purpose: .dictation)
                }
                featureRow("Autocomplete", uses("Suggestions")) {
                    Button("Change…", action: openAutocomplete).buttonStyle(.link)
                }
                featureRow("Assistant", uses("Chat")) {
                    TextJobModelPicker(settings: self.model, library: library, purpose: .chat)
                }
                // On the page itself, where Dictation's "Change in Models" lands (D5 review).
                featureRow("Voice answers", uses("Voice answers")) {
                    VoiceAnswersPicker(settings: self.model)
                }
            }
        }
    }

    private func featureRow<Trailing: View>(_ title: String, _ detail: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        VStack(spacing: 0) {
            Divider().overlay(Palette.hairline)
            HStack(alignment: .center, spacing: 12) {
                Text(title).fontWeight(.medium).frame(width: 120, alignment: .leading)
                Text(detail).foregroundStyle(Palette.secondaryText).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                trailing().fixedSize()
            }
            .padding(.vertical, 11)
        }
    }

    private var memoryCard: some View {
        card {
            HStack {
                Text("In memory").font(.headline)
                Spacer()
                if !memoryItems.isEmpty {
                    Button("Unload all") { Task { for item in memoryItems { await unload(item) } } }
                        .buttonStyle(.link)
                        .disabled(!unloading.isEmpty)
                }
            }
            Capsule().fill(Palette.track).frame(height: 6)
                .overlay(alignment: .leading) {
                    GeometryReader { proxy in
                        Capsule().fill(Brand.blue).frame(width: proxy.size.width * status.memoryFraction)
                    }
                }
            if memoryItems.isEmpty {
                Text("No model is loaded.").font(.callout).foregroundStyle(Palette.secondaryText)
            }
            ForEach(memoryItems) { item in
                HStack {
                    Text("\(item.name) · \(item.place)").lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if let bytes = item.bytes { Text(LoadedModelsPanel.size(bytes)).foregroundStyle(Palette.secondaryText).monospacedDigit() }
                    if unloading.contains(item.id) {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Unload") { Task { await unload(item) } }.buttonStyle(.link)
                    }
                }
                .font(.callout)
            }
        }
    }

    private var installed: [LibraryModel] {
        ModelLibrarySource.allCases.flatMap { library.state($0).models }.filter(\.isInstalled)
            .sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) }
    }

    private var installedCard: some View {
        let models = installed
        let total = models.reduce(Int64(0)) { $0 + ($1.bytes ?? 0) }
        return card {
            HStack {
                Text("Installed").font(.headline)
                Spacer()
                Text("\(models.count) models · \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
            }
            ForEach(models.prefix(3)) { model in
                HStack {
                    Text(model.name).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if let bytes = model.bytes {
                        Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)).foregroundStyle(Palette.secondaryText).monospacedDigit()
                    }
                }
                .font(.callout)
            }
            Button(models.count > 3 ? "Show all \(models.count) · manage" : "Manage") { showsMore = true }.buttonStyle(.link)
        }
    }

    private var linksCard: some View {
        VStack(spacing: 0) {
            linkRow("Servers & cloud keys", serversSummary)
            Divider().overlay(Palette.hairline)
            linkRow("Usage", "Last 30 days")
        }
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.cardBorder))
    }

    private func linkRow(_ title: String, _ detail: String) -> some View {
        Button { showsMore = true } label: {
            HStack {
                Text(title)
                Spacer()
                Text("\(detail) ›").foregroundStyle(Palette.secondaryText)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var serversSummary: String {
        let running = model.localProviders.filter(\.reachable).map(\.name)
        return running.isEmpty ? "No local server running" : running.joined(separator: ", ") + " running"
    }

    // MARK: Memory

    private func refreshMemory() async {
        guard let memory else { return }
        memoryItems = await memory.list()
    }

    private func unload(_ item: MemoryItem) async {
        guard let memory else { return }
        unloading.insert(item.id)
        _ = await memory.unload(item)
        unloading.remove(item.id)
        await refreshMemory()
    }
}

/// The overview and roles, as the first sections of the Models form.
struct ModelsOverview: View {
    let status: AssistantStatus
    let model: ModelSettingsModel
    /// Downloads for the job pickers, and this Mac's specs for their recommendations.
    var library: ModelLibraryModel?
    let speechStatus: @Sendable () async -> String
    @State private var speech = ""

    var body: some View {
        Section {
            LabeledContent("Routing") {
                VStack(alignment: .trailing, spacing: 2) {
                    Label(status.routing.displayName, systemImage: status.routing.systemImage)
                    Text(status.routing.summary).font(.caption).foregroundStyle(.secondary)
                }
            }
            LabeledContent("Chats go to") {
                Text(status.activeModel ?? (status.checked ? "No model available" : "Checking…"))
                    .foregroundStyle(status.activeModel == nil ? .secondary : .primary)
                    .textSelection(.enabled)
            }
            LabeledContent("Model memory") {
                Text(status.memoryText).monospacedDigit()
            }
            ForEach(status.loaded) { loaded in
                LabeledContent {
                    Text(loaded.bytes.map { $0.formatted(.byteCount(style: .memory)) } ?? "size unknown")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } label: {
                    HStack(spacing: 8) {
                        StatusDot(on: true, color: .accentColor)
                        Text(loaded.name).lineLimit(1).truncationMode(.middle)
                        Text(loaded.provider.displayName).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if let autocomplete = status.autocomplete {
                LabeledContent {
                    Text(autocomplete.bytes.map { $0.formatted(.byteCount(style: .memory)) } ?? "size unknown")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } label: {
                    HStack(spacing: 8) {
                        StatusDot(on: true, color: .accentColor)
                        Text(autocomplete.name).lineLimit(1).truncationMode(.middle)
                        Text("Mindora autocomplete").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        } header: {
            Text("Now")
        } footer: {
            Text("Loaded models come from Ollama and LM Studio, and Mindora's own autocomplete model, checked every 15 seconds; they're unloaded after a while unused. Memory is out of the \(status.totalMemory.formatted(.byteCount(style: .memory))) macOS lets the GPU use for models, of this Mac's \(Int64(ProcessInfo.processInfo.physicalMemory).formatted(.byteCount(style: .memory))).")
                .foregroundStyle(.secondary)
        }
        Section {
            if let library, library.state(.ollama).isLoaded, library.state(.ollama).unavailable != nil {
                HStack(spacing: 12) {
                    Label("Ollama isn't running, so new models can't be downloaded.", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Open Ollama") { OllamaLauncher.open(library: library, settings: model) }.adaptiveGlassButton()
                }
            }
        } header: {
            Text("Models by job")
        } footer: {
            Text("Automatic picks the best model on this Mac for each job, following the routing above; for speech it goes by language. A chosen model goes first; if it doesn't answer, the job falls back to Automatic. Clean-up only ever uses models on this Mac. Speech, voices and echo run on the Neural Engine.")
                .foregroundStyle(.secondary)
        }
        let roles = ModelRole.all(config: model.config, status: status, speech: speech)
        ForEach(ModelRole.Category.allCases, id: \.self) { category in
            let jobs = roles.filter { $0.category == category }
            if !jobs.isEmpty {
                Section(category.title) {
                    ForEach(jobs) { role in
                        if role.choice == .fixed {
                            LabeledContent {
                                Text(role.model)
                                    .multilineTextAlignment(.trailing)
                                    .foregroundStyle(role.inUse ? .primary : .secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            } label: {
                                roleLabel(role)
                            }
                        } else {
                            roleRow(role)
                        }
                    }
                }
            }
        }
        .task {
            while !Task.isCancelled {
                speech = await speechStatus()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}

extension ModelsOverview {
    fileprivate func roleLabel(_ role: ModelRole) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(role.job)
            Text(role.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// A job with a dropdown: the picker, then any download under way and the recommendation.
    /// A job that's switched off says why instead of recommending.
    @ViewBuilder fileprivate func roleRow(_ role: ModelRole) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            switch role.choice {
            case .text(let purpose):
                let picker = TextJobModelPicker(settings: model, library: library, purpose: purpose)
                LabeledContent { picker } label: { roleLabel(role) }
                if let job = ModelJob(purpose: purpose) {
                    picker.progressRow(job)
                    if role.inUse { picker.recommendationRow(job) } else { offNote(role) }
                }
            case .meetingSpeech, .dictationSpeech:
                let meetings = role.choice == .meetingSpeech
                let picker = SpeechJobModelPicker(
                    settings: model, library: library,
                    path: meetings ? \MindoraConfig.meetings.speechModel : \MindoraConfig.dictation.speechModel,
                    language: meetings ? \MindoraConfig.meetings.language : \MindoraConfig.dictation.language,
                    jobName: role.job.lowercased())
                LabeledContent { picker } label: { roleLabel(role) }
                picker.progressRow
                if role.inUse { picker.recommendationRow } else { offNote(role) }
            case .voiceAnswers:
                LabeledContent { VoiceAnswersPicker(settings: model) } label: { roleLabel(role) }
            case .fixed:
                EmptyView()
            }
        }
    }

    fileprivate func offNote(_ role: ModelRole) -> some View {
        Text(role.model).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// One job a model does, which model does it now, and what you can choose for it (M1.9).
struct ModelRole: Identifiable, Equatable {
    enum Choice: Equatable {
        /// A text job: Automatic or one model, through the router.
        case text(ChatPurpose)
        /// Live speech for meetings or dictation: Automatic, Parakeet or Nemotron.
        case meetingSpeech, dictationSpeech
        /// Ask Mindora's spoken answers: fast, usual, or one model (D5).
        case voiceAnswers
        /// Always the same on-device model.
        case fixed
    }

    /// Which part of Mindora the job belongs to: the Models page groups jobs by it.
    enum Category: String, CaseIterable {
        case meetings, dictation, autocomplete, assistant

        var title: String {
            switch self {
            case .meetings: "Meetings"
            case .dictation: "Dictation"
            case .autocomplete: "Autocomplete"
            case .assistant: "Assistant"
            }
        }
    }

    var job: String
    var detail: String
    var model: String
    /// False when the job is switched off by a setting.
    var inUse = true
    var choice = Choice.fixed
    var category = Category.meetings

    var id: String { job }

    /// What each job uses now, from the settings and the model each text job would go to: a
    /// job's own choice first; otherwise chats the routed model, summaries a local one unless
    /// `meetings.allowCloud`, clean-up always a local one.
    static func all(config: MindoraConfig, status: AssistantStatus, speech: String) -> [ModelRole] {
        let meetings = config.meetings
        let chosen = status.activeModel ?? "No model available"
        // Where only local models may answer: say why there's none.
        let noLocal: String = switch config.models.routing {
        case .manual where config.models.pinned == nil: "No pinned model"
        case .manual: "None: the pinned model is a cloud model"
        default: "No local model running"
        }
        func job(_ purpose: ChatPurpose, automatic: String) -> String {
            config.models.job(purpose).map(label) ?? automatic
        }
        let summaryModel = job(.summary, automatic: meetings.allowCloud ? chosen : (status.localModel ?? noLocal))
        let cleanupModel = status.cleanupModel ?? "No local model running"
        let summaryWhere: String = switch (config.models.routing, meetings.allowCloud) {
        case (.localOnly, _): "Local models only"
        case (_, false): "Local models only: transcripts stay on this Mac"
        case (.auto, true): "Local first; the cloud fallback if none answers"
        case (.manual, true): "The pinned model"
        }
        let echoOn = meetings.cancelEcho && !meetings.voiceProcessing
        let speechSuffix = speech.isEmpty ? "" : " · \(speech)"
        let live = meetings.transcription == .live
        return [
            ModelRole(
                job: "Chat", detail: "The `mindora` terminal chat and meeting questions", model: job(.chat, automatic: chosen), choice: .text(.chat),
                category: .assistant),
            ModelRole(
                job: "Voice answers", detail: "Ask Mindora and Hey Mindora: short answers, spoken",
                model: voiceLabel(config.dictation.assistantModel), choice: .voiceAnswers, category: .assistant),
            ModelRole(job: "Meeting summaries", detail: summaryWhere, model: summaryModel, choice: .text(.summary)),
            ModelRole(
                job: "Transcript clean-up", detail: "Hindi and Gujarati lines rewritten in Roman letters; local models only",
                model: meetings.romanizes ? job(.transcript, automatic: cleanupModel) : (meetings.language == "en" ? "Off: meetings are in English" : meetings.recognizerLanguage == "en" ? "Off: Parakeet writes English" : "Off: native script"),
                inUse: meetings.romanizes, choice: .text(.transcript)),
            ModelRole(
                job: "Dictation clean-up", detail: "Punctuation, styles and command mode; local models only",
                model: config.dictation.cleanup ? job(.dictation, automatic: cleanupModel) : "Off in Dictation settings",
                inUse: config.dictation.enabled && config.dictation.cleanup, choice: .text(.dictation), category: .dictation),
            ModelRole(
                job: "Meeting transcription", detail: "Live captions and the transcript" + (live ? speechSuffix : ""),
                model: live ? speechName(meetings.speechModel, language: meetings.language) : "Off: transcribed after the meeting",
                inUse: live, choice: .meetingSpeech),
            ModelRole(
                job: "Dictation speech", detail: "What you say while holding the dictation key",
                model: speechName(config.dictation.speechModel, language: config.dictation.language),
                inUse: config.dictation.enabled, choice: .dictationSpeech, category: .dictation),
            ModelRole(job: "Voice detection", detail: "Where speech starts and stops, in meetings and dictation", model: "Silero VAD (on device)"),
            ModelRole(job: "Speaker names", detail: "Tells voices apart; Teams' window adds names", model: "FluidAudio diarizer (on device)"),
            ModelRole(
                job: "Echo cancellation", detail: "Takes the call's sound out of your microphone",
                model: echoOn ? "LocalVQE (on device)" : "Off", inUse: echoOn),
            ModelRole(
                job: "Suggestions", detail: "Ghost text as you type; chosen on the Autocomplete page, run in Mindora's engine",
                model: config.autocomplete.model.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } ?? "Automatic",
                inUse: config.autocomplete.enabled, category: .autocomplete),
        ]
    }

    /// The voice answers' setting, in words.
    static func voiceLabel(_ setting: String) -> String {
        switch setting {
        case "fast": "Fast: the smallest good local model"
        case "usual": "The agent's usual model"
        default: setting
        }
    }

    /// "Ollama · gemma4:26b".
    static func label(_ choice: ModelChoice) -> String {
        "\(choice.provider.displayName) · \(choice.model)"
    }

    /// The speech model that runs: "Parakeet (on device)", or for Automatic which one and why.
    static func speechName(_ choice: SpeechModelChoice, language: String) -> String {
        let model = choice.resolved(for: language) == .parakeet ? "Parakeet" : "Nemotron"
        return choice == .auto ? "\(model) (on device, for this language)" : "\(model) (on device)"
    }
}

// MARK: - Previews

private struct ModelsPreview: View {
    var body: some View {
        ModelsSectionView(services: PreviewModels.services(), status: .sample).frame(width: 760, height: 900)
    }
}

#Preview("Models") { ModelsPreview() }
#Preview("Models, dark") { ModelsPreview().preferredColorScheme(.dark) }
#Preview("Models, large text") { ModelsPreview().dynamicTypeSize(.accessibility2) }

/// Which model answers Ask Mindora and Hey Mindora (D5): Fast, the agent's usual model, or one of
/// the local chat models, saved as `provider/model`.
struct VoiceAnswersPicker: View {
    let settings: ModelSettingsModel

    var body: some View {
        Picker("Voice answers", selection: Binding(
            get: { settings.config.dictation.assistantModel },
            set: { value in settings.update { $0.dictation.assistantModel = value } })
        ) {
            Text("Fast").tag("fast")
            Text("The agent's usual model").tag("usual")
            let models = settings.localChatModels.map { "\($0.provider.rawValue)/\($0.model)" }
            if !models.isEmpty {
                Section("On this Mac") {
                    ForEach(models, id: \.self) { Text($0).tag($0) }
                }
            }
            // A choice made in config.json that isn't running now still shows.
            let current = settings.config.dictation.assistantModel
            if !["fast", "usual"].contains(current), !models.contains(current) { Text(current).tag(current) }
        }
        .labelsHidden()
        .fixedSize()
    }
}
