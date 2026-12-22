import MindoraCore
import SwiftUI

/// The Assistant section: ask the agent in words, see the steps it takes, answer its approvals,
/// and undo what it changed. By voice: the Ask Mindora key or "Hey Mindora" (Dictation settings).
struct AssistantSectionView: View {
    let chat: AssistantChatModel
    var voiceHint: String?
    var openDictation: () -> Void = {}
    @Environment(\.motionTier) private var motion
    @State private var focusRequest = 0
    /// The chat list beside the conversation (A2), kept between launches.
    @AppStorage("assistant.showsChats") private var showsChats = true

    var body: some View {
        @Bindable var chat = chat
        // The agent picker centred in the toolbar (D9), as a chat app's model picker is.
        SectionPage(.assistant, tabs: AnyView(agentMenu)) {
            Button {
                withAnimation(motion.travel) { showsChats.toggle() }
            } label: {
                Label("Chats", systemImage: "sidebar.left")
            }
            .buttonStyle(HeaderButtonStyle())
            .help(showsChats ? "Hide your chats" : "Show your chats")
            .accessibilityLabel(showsChats ? "Hide chats" : "Show chats")
            Button {
                chat.newChat()
                focusRequest += 1
            } label: {
                Label("New Chat", systemImage: "square.and.pencil")
            }
            .buttonStyle(HeaderButtonStyle())
            .keyboardShortcut("n", modifiers: .command)
            .disabled(chat.isRunning || chat.turns.isEmpty)
            .help(chat.isRunning ? "Wait for the answer, or stop it, to start a new chat" : "Start a new chat (⌘N)")
        } content: {
            HStack(spacing: 0) {
                if showsChats {
                    ChatHistoryList(chat: chat)
                        .frame(width: 236)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                    Divider()
                }
                conversation
            }
        }
        .task { chat.start() }
        .onAppear { focusRequest += 1 }
    }

    private var conversation: some View {
        @Bindable var chat = chat
        return VStack(spacing: 0) {
                ScrollViewReader { scroller in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 22) {
                            if chat.turns.isEmpty { emptyState }
                            ForEach(chat.turns) { turn in
                                TurnView(turn: turn, stop: { chat.stop(turn.id) }, undo: { chat.undo(turn.id) }).id(turn.id)
                            }
                        }
                        .padding(.horizontal, 28)
                        .padding(.vertical, 20)
                        .frame(maxWidth: 820, alignment: .leading)
                        .frame(maxWidth: .infinity)
                    }
                    .onChange(of: chat.turns.last?.id) { _, last in
                        guard let last else { return }
                        withAnimation(motion.travel) { scroller.scrollTo(last, anchor: .bottom) }
                    }
                    .onChange(of: chat.turns.last?.steps.count) {
                        guard let last = chat.turns.last?.id else { return }
                        scroller.scrollTo(last, anchor: .bottom)
                    }
                }
                VStack(spacing: 10) {
                    ForEach(chat.pending) { request in
                        ApprovalCard(request: request) { answer in chat.answer(request, answer) }
                    }
                    AskComposer(question: $chat.draft, prompt: chat.agent.map { "Ask \($0)" } ?? "Ask Mindora", focusRequest: focusRequest) {
                        chat.send()
                    }
                }
                .frame(maxWidth: 820)
                .padding(.horizontal, 28)
                .padding(.bottom, 18)
                .padding(.top, 6)
            }
    }

    private var agentMenu: some View {
        Menu {
            Button("Mindora (picks for you)") { chat.agent = nil }
            if !chat.agents.isEmpty { Divider() }
            ForEach(chat.agents.filter { $0.name != "conductor" }, id: \.name) { profile in
                Button {
                    chat.agent = profile.name
                } label: {
                    Text(profile.name.capitalized)
                    Text(profile.description)
                }
            }
        } label: {
            Label(chat.agent?.capitalized ?? "Mindora", systemImage: "person.crop.circle")
                .labelStyle(.titleAndIcon)
        }
        // The toolbar's own pull-down button and glass.
        .fixedSize()
        .help("Which agent answers")
        .accessibilityLabel("Agent: \(chat.agent ?? "Mindora")")
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("What can I do for you?").windowText(.heading)
            Text("Mindora answers from your vault, meetings and documents, with sources, and can work your Mac: files, apps, reminders, calendar and messages. It asks before it changes anything, and you can undo what it did.")
                .windowText(.body)
                .foregroundStyle(Palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Self.suggestions, id: \.self) { suggestion in
                    Button {
                        chat.send(suggestion)
                    } label: {
                        Label(suggestion, systemImage: "arrow.up.right")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Brand.blue)
                }
            }
            if let voiceHint {
                Button("Voice settings…", action: openDictation)
                    .buttonStyle(.link)
                    .help(voiceHint)
            }
        }
        .padding(.top, 24)
    }

    static let suggestions = [
        "What did we decide in last week's meetings?",
        "What's on my calendar today?",
        "Summarise my notes about the current project",
    ]
}

/// A question, the steps taken, and the answer.
private struct TurnView: View {
    let turn: AssistantChatModel.Turn
    let stop: () -> Void
    let undo: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Spacer(minLength: 80)
                Text(turn.question)
                    .windowText(.body)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Brand.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            if let agent = turn.agent {
                Text("Asked \(agent.capitalized)").font(.caption).foregroundStyle(Palette.secondaryText)
            }
            if !turn.steps.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(turn.steps) { step in StepRow(step: step) }
                }
                .padding(10)
                .windowCard(cornerRadius: 10)
            }
            if let answer = turn.answer {
                Text(Self.markdown(answer))
                    .windowText(.body)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let failure = turn.failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Brand.needsApproval)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                if turn.running {
                    ProgressView().controlSize(.small)
                    Text(turn.steps.last.map { $0.outcome == nil ? "Using \(Self.toolName($0.tool))…" : "Thinking…" } ?? "Thinking…")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                    Button("Stop", action: stop).buttonStyle(HeaderButtonStyle())
                } else if let undone = turn.undone {
                    Text(undone.isEmpty ? "Nothing to undo." : "Undone: \(undone.joined(separator: ", "))")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                } else if turn.changed {
                    Button("Undo changes", systemImage: "arrow.uturn.backward", action: undo)
                        .buttonStyle(HeaderButtonStyle())
                        .help("Take back what this answer changed")
                }
            }
        }
    }

    static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }

    /// "mcp_github_search" → "github search"; "files_move" → "files move".
    static func toolName(_ tool: String) -> String {
        tool.replacingOccurrences(of: "mcp_", with: "").replacingOccurrences(of: "_", with: " ")
    }
}

private struct StepRow: View {
    let step: AssistantChatModel.Step

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(color)
                .frame(width: 16)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(TurnView.toolName(step.tool)).font(.callout.weight(.medium))
                if !step.preview.isEmpty {
                    Text(step.preview)
                        .font(.caption)
                        .foregroundStyle(Palette.secondaryText)
                        .lineLimit(2)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(TurnView.toolName(step.tool)): \(step.outcome ?? "running")")
    }

    private var icon: String {
        switch step.outcome {
        case nil: "circle.dotted"
        case "ran": "checkmark.circle.fill"
        case "denied": "hand.raised.fill"
        default: "xmark.circle.fill"
        }
    }

    private var color: Color {
        switch step.outcome {
        case nil: Palette.secondaryText
        case "ran": Brand.success
        default: Brand.needsApproval
        }
    }
}

/// A call or question waiting for you: its arguments in full, then Deny / Always Allow (where it
/// sticks) / Allow Until Quit / Allow Once, or a reply.
private struct ApprovalCard: View {
    let request: ApprovalRequest
    let answer: (ApprovalAnswer) -> Void
    @State private var reply = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: request.kind == .question ? "questionmark.bubble.fill" : "hand.raised.fill")
                .font(.headline)
                .foregroundStyle(Brand.needsApproval)
            if request.kind == .question {
                Text(request.question ?? "").windowText(.body).textSelection(.enabled)
                HStack {
                    TextField("Your answer", text: $reply).textFieldStyle(.roundedBorder).onSubmit(sendReply)
                    Button("Send", action: sendReply).disabled(reply.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Skip") { answer(.deny) }
                }
            } else {
                if !request.reason.isEmpty {
                    Text(request.reason).font(.callout).foregroundStyle(Palette.secondaryText)
                }
                ScrollView {
                    Text(request.arguments)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 120)
                // Allowing always takes a click: no key does it (review fix). "Always Allow" is
                // remembered across restarts and can be forgotten in Agents › Overview (A1).
                HStack {
                    Button("Deny", role: .cancel) { answer(.deny) }
                    Spacer()
                    if request.remembers == true {
                        Button("Always Allow") { answer(.always) }
                            .help("\(request.tool) runs without asking from now on, even after a restart. Forget it in Agents.")
                    }
                    Button("Allow Until Quit") { answer(.session) }
                        .help("\(request.tool) runs without asking until you quit Mindora")
                    Button("Allow Once") { answer(.once) }
                }
            }
        }
        .padding(14)
        .windowCard(cornerRadius: 12)
        .accessibilityElement(children: .contain)
    }

    private var title: String {
        request.kind == .question ? "Mindora asks" : "Allow \(TurnView.toolName(request.tool))? (\(request.risk.rawValue))"
    }

    private func sendReply() {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        answer(.text(text))
    }
}

/// The Assistant section with its voice hint kept current from the Dictation settings.
struct AssistantScreen: View {
    let chat: AssistantChatModel
    let config: ConfigStore
    let openDictation: () -> Void
    @State private var hint: String?

    var body: some View {
        AssistantSectionView(chat: chat, voiceHint: hint, openDictation: openDictation)
            .task {
                for await now in await config.changes() { hint = Self.hint(now.dictation) }
            }
    }

    /// "Ask here, hold ⌃⌥A, or say "Hey Mindora"".
    static func hint(_ dictation: MindoraConfig.Dictation) -> String? {
        var ways: [String] = []
        if let key = dictation.assistantHotkey { ways.append("hold \(key.label)") }
        if dictation.wakeWord { ways.append("say \u{201C}Hey Mindora\u{201D}") }
        guard !ways.isEmpty else { return nil }
        return "Ask here, " + ways.joined(separator: ", or ") + "; it answers aloud by voice"
    }
}

/// The Assistant's saved chats (A2): grouped by day, newest first, the open one highlighted. Click
/// to open; delete one from its row, or all of them from the foot.
struct ChatHistoryList: View {
    let chat: AssistantChatModel
    @State private var hovered: String?
    @State private var confirmingDeleteAll = false

    var body: some View {
        VStack(spacing: 0) {
            if chat.history.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "bubble.left.and.bubble.right").font(.title2).foregroundStyle(Palette.secondaryText)
                    Text("Your chats appear here").windowText(.body).foregroundStyle(Palette.secondaryText)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(Self.groups(chat.history, now: Date()), id: \.title) { group in
                        Section(group.title) {
                            ForEach(group.chats) { item in row(item) }
                        }
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                Divider()
                Button(role: .destructive) {
                    confirmingDeleteAll = true
                } label: {
                    Label("Delete All Chats…", systemImage: "trash")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Palette.secondaryText)
                .disabled(chat.isRunning)
                .padding(.vertical, 10)
            }
        }
        .confirmationDialog("Delete all your chats?", isPresented: $confirmingDeleteAll) {
            Button("Delete All Chats", role: .destructive) { chat.deleteAll() }
        } message: {
            Text("Every saved Assistant chat is deleted from this Mac. This can't be undone.")
        }
    }

    private func row(_ item: AssistantChatSummary) -> some View {
        let isOpen = item.id == chat.chatID
        return HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title.isEmpty ? "New chat" : item.title).windowText(.body).lineLimit(1)
                Text(item.updatedAt.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(Palette.secondaryText)
            }
            Spacer(minLength: 4)
            if hovered == item.id {
                Button { chat.delete(item.id) } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Palette.secondaryText)
                    .help("Delete this chat")
                    .accessibilityLabel("Delete \(item.title)")
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture { chat.open(item.id) }
        .onHover { hovered = $0 ? item.id : (hovered == item.id ? nil : hovered) }
        .listRowBackground(isOpen ? Palette.selectionFill.clipShape(RoundedRectangle(cornerRadius: 7)) : nil)
        .foregroundStyle(isOpen ? Palette.selectionText : Palette.text)
        .contextMenu {
            Button("Open") { chat.open(item.id) }.disabled(chat.isRunning || isOpen)
            Button("Delete Chat", role: .destructive) { chat.delete(item.id) }
        }
        .help(chat.isRunning && !isOpen ? "Wait for the answer, or stop it, to open another chat" : item.title)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isOpen ? [.isSelected, .isButton] : .isButton)
    }

    /// Today, Yesterday, Previous 7 days, Older: newest first, empty groups left out.
    static func groups(_ chats: [AssistantChatSummary], now: Date, calendar: Calendar = .current) -> [(title: String, chats: [AssistantChatSummary])] {
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let week = calendar.date(byAdding: .day, value: -7, to: today) ?? today
        let buckets: [(String, (Date) -> Bool)] = [
            ("Today", { $0 >= today }), ("Yesterday", { $0 >= yesterday && $0 < today }),
            ("Previous 7 days", { $0 >= week && $0 < yesterday }), ("Older", { $0 < week }),
        ]
        return buckets.compactMap { title, contains in
            let matching = chats.filter { contains($0.updatedAt) }.sorted { $0.updatedAt > $1.updatedAt }
            return matching.isEmpty ? nil : (title, matching)
        }
    }
}
