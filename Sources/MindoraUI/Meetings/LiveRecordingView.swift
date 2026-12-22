import AppKit
import MindoraCore
import SwiftUI

/// The recording in progress (B5, BMeetingLive): the page's one banner is the recording bar (time,
/// app, what's captured, Pause and Stop); live captions name speakers as they talk, with Ask under
/// them; My notes sit beside them with "So far" and the slides. The status well and the menu bar
/// carry the red dot; nothing else on the page competes with the conversation.
struct LiveRecordingView: View {
    let model: MeetingLibraryModel
    /// Back to the library; nil hides the back button.
    var back: (() -> Void)?
    @Environment(\.motionTier) private var motion
    /// The view follows new lines only while you're at the bottom (Q6): scrolled up to read back,
    /// you stay where you are.
    @State private var followsLatest = true
    @State private var scrollPhase = ScrollPhase.idle
    @SceneStorage("live.inspector") private var showsSide = true
    /// "So far": each line's counts, kept by its id and text, so only new or changed lines are read
    /// (B7 review), whatever moves or settles (B9 review); for one meeting at a time.
    @State private var soFarCache: [String: LiveOutcome.Counts] = [:]
    @State private var soFarCounts = LiveOutcome.Counts(decisions: 0, todos: 0)
    @State private var soFarMeeting: String?
    @ScaledMetric(relativeTo: .body) private var sideWidth: CGFloat = 300

    var body: some View {
        Group {
            if let live = model.live {
                ScreenLayout {
                    header(live)
                } content: {
                    VStack(spacing: 0) {
                        banner(live)
                            .padding(.horizontal, 20)
                            .padding(.top, 12)
                        HStack(alignment: .top, spacing: 0) {
                            transcript(live)
                            if showsSide {
                                Divider()
                                VStack(spacing: 0) {
                                    LiveNotesPane(model: model)
                                    Divider()
                                    soFar(live)
                                    Divider()
                                    slides(live)
                                }
                                .frame(width: min(sideWidth, 420) + 45)
                                .transition(motion.arrival(from: .trailing).combined(with: .opacity))
                            }
                        }
                        .animation(motion.glide, value: showsSide)
                    }
                }
                .navigationTitle(live.title)
                .onChange(of: live.transcript, initial: true) { _, lines in
                    if soFarMeeting != live.id {
                        soFarMeeting = live.id
                        soFarCache = [:]
                    }
                    var cache: [String: LiveOutcome.Counts] = [:]
                    var total = LiveOutcome.Counts(decisions: 0, todos: 0)
                    for line in lines {
                        let key = "\(line.id)|\(line.text)"
                        let counts = soFarCache[key] ?? LiveOutcome.scan([line.text])
                        cache[key] = counts
                        total.decisions += counts.decisions
                        total.todos += counts.todos
                    }
                    soFarCache = cache
                    soFarCounts = total
                }
            } else {
                ScreenLayout {
                    ScreenHeader("Recording", subtitle: "Not recording", back: back) { EmptyView() }
                } content: {
                    ContentUnavailableView {
                        Label("Not recording", systemImage: "waveform")
                    } description: {
                        Text("Start a recording with ⌘R or the Record button. Its transcript and slides appear here as they come in.")
                    } actions: {
                        Button("Start Recording") { Task { await model.toggleRecording() } }
                            .buttonStyle(ProminentButtonStyle())
                    }
                }
            }
        }
        .background(Palette.surface)
        .navigationBarBackButtonHidden(true)
        .recordingErrorAlert(model)
    }

    private func header(_ live: LiveMeeting) -> some View {
        ScreenHeader(live.title, back: back) {
            Text("\(live.isPaused ? "Paused" : "Recording") · \(live.appName) · \(ParticipantList.text(live.participants))")
        } trailing: {
            Button {
                showsSide.toggle()
            } label: {
                Image(systemName: "sidebar.right").font(.system(size: 13, weight: .medium))
            }
            .buttonStyle(HeaderIconButtonStyle())
            .keyboardShortcut("i", modifiers: [.command, .option])
            .help(showsSide ? "Hide your notes and slides (⌥⌘I)" : "Show your notes and slides (⌥⌘I)")
            .accessibilityLabel(showsSide ? "Hide inspector" : "Show inspector")
        }
    }

    /// The page's one banner (B2's slot): the recording bar, or the capture problem with its fix.
    @ViewBuilder private func banner(_ live: LiveMeeting) -> some View {
        if let problem = live.problem {
            BannerSlot(.attention, title: problem.bannerTitle, detail: problem.stillWorks) {
                Button(problem.fix.title) { if let url = URL(string: problem.fix.url) { NSWorkspace.shared.open(url) } }
                // Pause and Resume stay reachable while the problem lasts (B5 review).
                Button(live.isPaused ? "Resume" : "Pause") { Task { await model.togglePause() } }
                stop
            }
        } else if live.isPaused {
            BannerSlot(.recording, title: "Paused", detail: "Nothing is captured until you resume · \(live.appName)") {
                Button("Resume") { Task { await model.togglePause() } }
                stop
            }
        } else {
            TimelineView(.periodic(from: live.startedAt, by: 1)) { context in
                BannerSlot(
                    .recording, title: "Recording",
                    detail: "\(RecordingBadge.elapsed(from: live.startedAt, to: context.date)) · \(live.appName) · its audio and your microphone"
                ) {
                    Button("Pause") { Task { await model.togglePause() } }
                        .help("Pause recording: nothing is captured until you resume")
                    stop
                }
            }
        }
    }

    private var stop: some View {
        Button("Stop") { Task { await model.toggleRecording() } }
            .buttonStyle(.borderedProminent)
            .tint(Brand.recordingFill)
            .help("Stop recording and open the meeting (⌘R)")
            .accessibilityLabel("Stop recording")
    }

    /// "So far": likely decisions and to-dos from what's been said, marked provisional.
    private func soFar(_ live: LiveMeeting) -> some View {
        let counts = soFarCounts
        return VStack(alignment: .leading, spacing: 4) {
            Text("So far").font(.system(size: 11, weight: .semibold)).textCase(.uppercase).foregroundStyle(Palette.secondaryText)
            Text("\(counts.decisions) likely decision\(counts.decisions == 1 ? "" : "s") · \(counts.todos) to-do\(counts.todos == 1 ? "" : "s")")
                .windowText(.label).foregroundStyle(Palette.text)
            Text("Shown live; final after the summary.").windowText(.meta).foregroundStyle(Palette.secondaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 13)
        .padding(.trailing, 33)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }

    private func transcript(_ live: LiveMeeting) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 8) {
                        SectionHeading("Live transcript")
                        Text("Speakers named as they talk").windowText(.meta).foregroundStyle(Palette.secondaryText)
                        Spacer(minLength: 8)
                        if let languages = TranscriptLanguages.label(live.transcript) {
                            Chip(languages)
                        }
                    }
                    .padding(.bottom, 15)
                    LazyVStack(alignment: .leading, spacing: 22.5) {
                        ForEach(live.transcript) { line in
                            TranscriptLineRow(
                                line: line, speaker: live.participant(line.speakerID),
                                color: SpeakerPalette.color(for: line.speakerID, in: live.participants), startDate: live.startedAt)
                            .id(line.id)
                            .transition(motion.isStill ? .identity : .opacity.combined(with: .move(edge: .bottom)))
                        }
                        if let caption = live.caption, !live.isPaused {
                            TranscriptLineRow(
                                line: caption, speaker: live.participant(caption.speakerID),
                                color: SpeakerPalette.color(for: caption.speakerID, in: live.participants), startDate: live.startedAt)
                            .opacity(0.55)  // Grey until the line is final.
                            .id("caption")
                            .accessibilityHint("Still being spoken")
                        }
                        HStack(spacing: 8) {
                            MindoraMark(state: live.isPaused ? .muted : .listening, level: .constant(0.6))
                                .frame(width: 16, height: 16)
                            Text(live.isPaused ? "Paused. Nothing is being captured." : "Listening…")
                                .foregroundStyle(Palette.secondaryText)
                        }
                        .windowText(.body)
                        .id("listening")
                        .accessibilityElement(children: .combine)
                    }
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(.leading, 24)
                .padding(.trailing, 13)
                .padding(.vertical, 20)
                .animation(motion.fade, value: live.transcript.count)
            }
            .accessibilityLabel("Live transcript")
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 80
            } action: { _, atBottom in
                // Only your own scrolling changes it (review fix): a growing caption pushed the bottom
                // away and switched following off.
                if scrollPhase == .interacting || scrollPhase == .decelerating || atBottom { followsLatest = atBottom }
            }
            .onScrollPhaseChange { _, phase in scrollPhase = phase }
            .onChange(of: live.transcript.count) {
                guard followsLatest else { return }
                withAnimation(motion.travel) { proxy.scrollTo("listening", anchor: .bottom) }
            }
            .onAppear { proxy.scrollTo("listening", anchor: .bottom) }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                LiveAskArea(ask: model.detail(for: live.id)) { time in
                    // A cited moment: scroll to the line spoken then.
                    guard let line = live.transcript.last(where: { $0.start <= time + 0.5 }) ?? live.transcript.first else { return }
                    withAnimation(motion.travel) { proxy.scrollTo(line.id, anchor: .center) }
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(.leading, 24)
                .padding(.trailing, 13)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func slides(_ live: LiveMeeting) -> some View {
        ScrollView {
            // Lazy (Q3): each slide's picture is decoded as it scrolls into view, not all at once.
            LazyVStack(alignment: .leading, spacing: 14) {
                SectionHeading("Slides")
                if live.slides.isEmpty {
                    Text("Shared slides appear here as Mindora captures them.")
                        .windowText(.body)
                        .foregroundStyle(Palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(live.slides.reversed()) { slide in
                    VStack(alignment: .leading, spacing: 7.5) {
                        SlideThumbnail(slide: slide, cornerRadius: 7)
                        Text("\(MeetingFormat.clock(live.startedAt, plus: slide.shownAt)) · \(slide.title)")
                            .windowText(.meta)
                            .foregroundStyle(Palette.secondaryText)
                        Text(slide.caption)
                            .windowText(.body)
                            .foregroundStyle(Palette.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .transition(motion.isStill ? .identity : .opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Slide \(slide.number), \(slide.title), at \(MeetingFormat.spokenClock(live.startedAt, plus: slide.shownAt))")
                    .accessibilityValue(slide.caption)
                }
            }
            .padding(.leading, 13)
            .padding(.trailing, 32)
            .padding(.vertical, 20)
            .animation(motion.fade, value: live.slides.count)
        }
        .onChange(of: live.slides.count) { old, new in
            guard new > old, let slide = live.slides.last else { return }
            AccessibilityNotification.Announcement("Slide captured: \(slide.title)").post()
        }
    }
}

// MARK: - Previews

#Preview("Live recording") {
    PreviewModels.LibraryHost(recording: true, opensLive: true)
        .frame(width: 960, height: 620)
}

#Preview("Live recording, dark") {
    PreviewModels.LibraryHost(recording: true, opensLive: true)
        .frame(width: 960, height: 620)
        .preferredColorScheme(.dark)
}

#Preview("Live recording, large text") {
    PreviewModels.LibraryHost(recording: true, opensLive: true)
        .frame(width: 1040, height: 680)
        .dynamicTypeSize(.accessibility2)
}

extension View {
    /// Shows why the last start, stop, pause or resume failed, until it's dismissed.
    func recordingErrorAlert(_ model: MeetingLibraryModel) -> some View {
        problemAlert(
            "The recording didn't change",
            isPresented: Binding(get: { model.recordingError != nil }, set: { if !$0 { model.recordingError = nil } }),
            message: (model.recordingError ?? "")
                + "\n\nAnything already recorded is kept on this Mac. Check Settings › Permissions, then try again."
        ) {
            Button("OK") { model.recordingError = nil }
        }
    }
}

/// Ask about the meeting while it's still going: the answer comes from what's been said so far,
/// the latest five minutes first.
private struct LiveAskArea: View {
    @Bindable var ask: MeetingDetailModel
    let onSource: (TimeInterval) -> Void

    var body: some View {
        VStack(spacing: 10) {
            if let exchange = ask.exchanges.last {
                AnswerCard(exchange: exchange, onSource: { onSource($0.at) }, onDismiss: { ask.dismiss(exchange.id) })
                    .transition(.opacity)
            }
            AskComposer(question: $ask.question, prompt: "Ask about what's been said so far", focusRequest: 0, onSubmit: ask.ask)
        }
    }
}

/// The amber banner under the header while capture has a problem (UI3): what's wrong, what still
/// works, and the one button that fixes it.
struct CaptureBanner: View {
    let problem: CaptureProblem

    var body: some View {
        Banner(
            title: problem.bannerTitle, detail: problem.stillWorks, actionTitle: problem.fix.title,
            action: { if let url = URL(string: problem.fix.url) { NSWorkspace.shared.open(url) } }, strip: true)
    }
}

/// My notes during a recording (UI3): typed here or in the notch, kept word for word, and the
/// summary adds the details under each line after the call.
struct LiveNotesPane: View {
    let model: MeetingLibraryModel
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionHeading("My notes")
                Spacer()
                Text("Merged into the summary").windowText(.meta).foregroundStyle(Palette.secondaryText)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(model.liveNotes.enumerated()), id: \.offset) { _, line in
                        BulletText(line)
                    }
                    if model.liveNotes.isEmpty {
                        Text("Type a line and press Return. The summary adds the details under each line after the call.")
                            .windowText(.meta)
                            .foregroundStyle(Palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 180)
            TextField("Add a note", text: $draft)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    // Cleared only once it's kept (review fix: a note that couldn't be added was lost).
                    let line = draft
                    Task { if await model.addLiveNote(line), draft == line { draft = "" } }
                }
                .accessibilityLabel("Add a note")
            if let error = model.noteError {
                Text(error).windowText(.meta).foregroundStyle(Brand.needsApproval)
            }
        }
        .padding(.leading, 13)
        .padding(.trailing, 33)
        .padding(.vertical, 16)
        // Lines typed in the notch show here too: looked at every few seconds while this is open.
        .task {
            while !Task.isCancelled {
                await model.loadLiveNotes()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}
