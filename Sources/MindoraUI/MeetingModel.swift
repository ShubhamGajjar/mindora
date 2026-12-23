import AppKit
import ApplicationServices
import Foundation
import MindoraCore
import Observation

/// P1's settings in UserDefaults, read once to seed `config.json` (M0.2).
nonisolated public enum LegacyMeetingPreferences {
    private struct Stored: Decodable {
        var vaultPath: String?
        var mainFolder: String?
        var server: String?
        var model: String?
        var voiceProcessing: Bool?
    }

    private static func preferredLocal(server: String?, model: String?) -> ModelChoice? {
        guard let server, server == "lmStudio" || server == "ollama", let model, !model.isEmpty else { return nil }
        return ModelChoice(provider: ProviderID(rawValue: server), model: model)
    }

    public static func config(from defaults: UserDefaults = .standard) -> MindoraConfig? {
        guard
            let data = defaults.data(forKey: "meetingPreferences"),
            let stored = try? JSONDecoder().decode(Stored.self, from: data)
        else { return nil }
        return MindoraConfig(
            vault: .init(path: stored.vaultPath, mainFolder: stored.mainFolder ?? "Mindora"),
            models: .init(preferredLocal: Self.preferredLocal(server: stored.server, model: stored.model)),
            meetings: .init(voiceProcessing: stored.voiceProcessing ?? false))
    }
}

/// Drives meetings from the menu bar on top of `MeetingService`: record, follow
/// the live transcript, then report the note and its summary job.
@Observable
public final class MeetingModel {
    public enum Phase: Equatable {
        case idle
        case recording(since: Date)
        case finishing
        case summarizing
        case done(String)
        case failed(String)
    }

    public private(set) var phase: Phase = .idle {
        didSet { publishActivity() }
    }
    /// A permission to explain before asking for it, and whether it's already been refused.
    public private(set) var pendingPermission: (kind: PermissionKind, denied: Bool)?
    /// Where the notch or pill shows the recording (M0.6).
    public weak var shell: ShellModel?
    /// Checks and asks for permissions; without one, recording starts without the card.
    public var permissions: (any PermissionProvider)?
    /// Told what you chose for each detected call, for the detection log.
    public var calls: CallWatcher?
    /// Posts each call prompt as a macOS notification too.
    public var notifier: CallNotifier?
    /// True while the recording is paused: nothing is captured.
    public private(set) var isPaused = false {
        didSet { publishActivity() }
    }
    /// A detected call waiting for your answer (M1.1).
    public private(set) var pendingCall: DetectedCall?
    /// The detected call being recorded, so it can stop when the call ends.
    private var recordingCall: DetectedCall?
    /// The call to record once the permission card is answered.
    private var callAwaitingPermission: DetectedCall?
    public private(set) var transcript: [TranscriptSegment] = []
    public private(set) var config = MindoraConfig()
    public private(set) var noteURL: URL?
    /// What's wrong with the recording right now (R3): audio that isn't being saved, a microphone
    /// that stopped. Shown in the notch while it lasts; nil when all is well.
    /// The capture problem itself, for the live screen's banner and its fix (UI3).
    public private(set) var captureProblem: CaptureProblem?
    public private(set) var captureWarning: String? {
        didSet { if captureWarning != oldValue { publishActivity() } }
    }

    private let service: MeetingService
    public private(set) var meetingID: String? {
        didSet {
            guard meetingID != oldValue else { return }
            speakers = []
            Task { await loadSpeakers() }
        }
    }
    /// The last meeting's voices and who they are (M1.4), to rename them here.
    public private(set) var speakers: [MeetingSpeaker] = []
    /// Something about the note to report when the summary job finishes, such as kept edits.
    private var noteNotice: (text: String, isProblem: Bool)?
    private var live: Task<Void, Never>?
    private var watchers: [Task<Void, Never>] = []

    public init(service: MeetingService) {
        self.service = service
        watchers.append(Task { [weak self] in
            for await config in await service.config.changes() {
                self?.config = config
            }
        })
        watchers.append(Task { [weak self] in
            for await event in await service.events.subscribe() {
                self?.handle(event)
            }
        })
    }

    public var isRecording: Bool {
        if case .recording = phase { return true }
        return false
    }

    /// A recording is starting, running, or still being saved (audio finalized, the note written):
    /// nothing may quit or relaunch Mindora now (U1: an update's relaunch waits for this).
    public var isBusyRecording: Bool {
        if isStarting { return true }
        switch phase {
        case .recording, .finishing: return true
        default: return false
        }
    }

    /// True from the Record click until recording has started, so a second click does nothing.
    public private(set) var isStarting = false
    /// Stop pressed (in the notch, or over MCP) while the recording was still starting (Q2): it
    /// stops as soon as it has started, instead of the Stop being dropped.
    private var stopAfterStart = false

    public var isBusy: Bool {
        phase == .finishing || isStarting
    }

    public func start(call: DetectedCall? = nil) async {
        guard !isRecording, !isBusy else { return }
        // Just in time (PLAN.md §14): macOS asks for the microphone the first time you record
        // (its prompt carries Mindora's reason); once refused, System Settings opens at the switch.
        switch permissions?.state(.microphone) ?? .granted {
        case .notDetermined:
            let state = await permissions?.request(.microphone) ?? .granted
            guard state == .granted else {
                pendingPermission = (.microphone, true)
                phase = .failed(Self.microphoneOff)
                return
            }
            pendingPermission = nil
        case .denied:
            pendingPermission = (.microphone, true)
            phase = .failed(Self.microphoneOff)
            openSettings(for: .microphone)
            return
        default:
            pendingPermission = nil
        }
        isStarting = true
        stopAfterStart = false
        defer { isStarting = false }
        noteNotice = nil
        isPaused = false
        captureWarning = nil
        captureProblem = nil
        // Started by hand during a detected call: tie it to that call, so it stops when the call ends.
        var call = call
        if call == nil, pendingCall == nil { call = await calls?.currentCall }
        do {
            let (id, updates) = try await service.start(call: call ?? pendingCall)
            if let call = call ?? pendingCall {
                recordingCall = call
                await calls?.answered(call.id, outcome: .recorded, meetingID: id)
            }
            clearPendingCall()
            // Recording now: no call prompt may stay up, including one for an earlier call id
            // (Teams can report the same meeting twice) that `pendingCall` no longer points at.
            shell?.removeAll(prefix: "call.")
            meetingID = id
            slideCount = 0
            isCapturingSlides = false
            // Slides need Screen Recording: asked now (once a session when it's off), without holding up the recording.
            if call ?? recordingCall != nil, config.meetings.captureSlides, !askedScreenRecording,
                let state = permissions?.state(.screenRecording), state == .notDetermined
            {
                askedScreenRecording = true
                let permissions = permissions
                Task { _ = await permissions?.request(.screenRecording) }
            }
            transcript = []
            noteURL = nil
            phase = .recording(since: Date())
            live = Task { [weak self] in
                for await lines in updates {
                    self?.transcript = lines
                    self?.publishActivity()  // The notch shows the latest line as a caption.
                }
            }
        } catch {
            stopAfterStart = false
            recordingCall = nil
            phase = .failed("Couldn't start recording: \(error)")
            return
        }
        if stopAfterStart {
            stopAfterStart = false
            isStarting = false
            await stop()
        }
    }

    public func setPaused(_ paused: Bool) async {
        guard isRecording, paused != isPaused else { return }
        await service.setPaused(paused)
        // Stop may have finished the meeting meanwhile; a stale "Paused" would mislabel the next one.
        guard isRecording else { return }
        isPaused = paused
    }

    public func stop() async {
        guard isRecording else {
            if isStarting { stopAfterStart = true }
            return
        }
        let wasPaused = isPaused
        let phaseBeforeStop = phase
        phase = .finishing
        do {
            let meeting = try await service.stop()
            isPaused = false
            recordingCall = nil
            captureWarning = nil
            captureProblem = nil
            live?.cancel()
            if transcript.contains(where: { $0.speaker == .them }) {
                permissions?.noteSystemAudioWorked()  // The call tap delivered audio, so it's allowed.
            }
            noteURL = meeting?.notePath.map { URL(fileURLWithPath: $0) }
            if await service.lastStopTranscribesLater {
                phase = .done("Saved. Transcribing the recording now; the note fills in when it's done.")
            } else {
                phase = transcript.isEmpty
                    ? .done("Nothing was transcribed.")
                    : .done("Note saved. The summary follows when a model is ready.")
            }
        } catch {
            // The service stops the recorder before anything that can fail, but if it still
            // reports a meeting, keep showing the recording rather than hide a live microphone,
            // and keep the live transcript flowing.
            if await service.currentMeetingID != nil, case .recording = phaseBeforeStop {
                phase = phaseBeforeStop
                isPaused = wasPaused  // Still recording, and still paused if it was.
                // Said where you pressed Stop (Q2): otherwise the notch just kept recording, silently.
                shell?.notify(ShellNotice(title: "Couldn't stop", detail: "Still recording", symbol: "exclamationmark.triangle.fill", isWarning: true))
                return
            }
            live?.cancel()
            isPaused = false
            recordingCall = nil
            captureWarning = nil
            captureProblem = nil
            phase = .failed("Couldn't save the meeting: \(error)")
        }
    }

    /// After the card: asks macOS, then records if it was allowed.
    public func grantPendingPermission() async {
        guard let (kind, denied) = pendingPermission else { return }
        if denied {
            openSettings(for: kind)
            return
        }
        let state = await permissions?.request(kind) ?? .granted
        pendingPermission = state == .granted ? nil : (kind, true)
        if state == .granted, kind == .microphone {
            let call = callAwaitingPermission
            callAwaitingPermission = nil
            await start(call: call)
        }
    }

    static let microphoneOff = "Mindora isn't allowed to use the microphone. Turn it on in System Settings → Privacy & Security → Microphone, then record again."

    public func dismissPermission() {
        pendingPermission = nil
        callAwaitingPermission = nil
    }

    public func openSettings(for kind: PermissionKind) {
        if let url = URL(string: kind.settingsURL) { NSWorkspace.shared.open(url) }
    }

    // MARK: - Detected calls

    /// Records the call you were asked about.
    public func recordPendingCall() async {
        guard let call = pendingCall else { return }
        await start(call: call)
    }

    public func dismissPendingCall() async {
        guard let call = pendingCall else { return }
        clearPendingCall()
        await calls?.answered(call.id, outcome: .dismissed)
    }

    /// Never asks about this app again (Settings → Meetings changes it back).
    public func neverRecordPendingApp() async {
        guard let call = pendingCall else { return }
        clearPendingCall()
        await calls?.answered(call.id, outcome: .never)
        let app = call.app.id
        update { $0.meetings.detection.rules[app] = .never }
    }

    /// True while live activity shows in the notch: its prompts and notices replace the
    /// macOS notifications, which stay for the pill, for Off and for a notch hidden by another app.
    var notchShowsPrompts: Bool { shell?.placement == .notch }

    private func clearPendingCall() {
        if let call = pendingCall {
            shell?.remove("call.\(call.id)")
            notifier?.withdraw(call.id)
        }
        pendingCall = nil
    }

    private func callStarted(_ call: DetectedCall, action: String) async {
        guard !isRecording else { return }
        switch action {
        case "record":
            await start(call: call)
        case "ask":
            // A newer call replaces the prompt for the older one rather than stacking under it.
            clearPendingCall()
            pendingCall = call
            // The notch already asks, in plain sight; a macOS banner too would ask twice.
            if !notchShowsPrompts { notifier?.ask(call) }
            // The design's "Meeting detected": "Teams call detected", "Weekly sync · 4 people".
            let who = call.event.map { event in
                ([event.title] + (event.attendees.isEmpty ? [] : ["\(event.attendees.count + 1) people"])).joined(separator: " · ")
            }
            shell?.set(Activity(
                // A question, so red Record reads as its answer, not as "recording now" (UI5).
                id: "call.\(call.id)", kind: .approval, title: "Record this call?", detail: [call.app.name, who].compactMap { $0 }.joined(separator: " · "),
                symbol: "phone.fill",
                actions: [
                    ActivityAction(id: "dismiss", title: "Not now"), ActivityAction(id: "record", title: "Record", isPrimary: true),
                    ActivityAction(id: "never", title: "Never for \(call.app.name)"),
                ],
                badge: call.app.name))
        default:
            break
        }
    }

    /// Call events run one after another (review fix): back-to-back calls send an end and a start
    /// together, and the start found the stop still finishing and recorded nothing.
    private var callEvents: Task<Void, Never>?

    private func inOrder(_ work: @escaping @MainActor () async -> Void) {
        let previous = callEvents
        callEvents = Task {
            await previous?.value
            await work()
        }
    }

    private func callEnded(_ call: DetectedCall) async {
        if pendingCall?.id == call.id { clearPendingCall() }
        if recordingCall?.id == call.id, isRecording, config.meetings.detection.autoStop {
            recordingCall = nil
            await stop()
            // Said only when it really stopped (review fix: a failed stop keeps recording).
            guard !isRecording else { return }
            if notchShowsPrompts {
                shell?.notify(ShellNotice(title: "Call ended", detail: "Saved"))
            } else {
                notifier?.stopped(call)
            }
        }
    }

    /// A button on the call's notification.
    public func notificationAnswer(_ callID: String, _ action: String) {
        guard pendingCall?.id == callID else { return }
        activityAction("call.\(callID)", action)
    }

    /// A button on the notch or pill.
    public func activityAction(_ activityID: String, _ action: String) {
        if activityID == "meeting" {
            Task {
                switch action {
                case "pause": await setPaused(true)
                case "resume": await setPaused(false)
                case "slide": await captureSlide()
                default: await stop()
                }
            }
            return
        }
        guard activityID.hasPrefix("call.") else { return }
        Task {
            switch action {
            case "record": await recordPendingCall()
            case "never": await neverRecordPendingApp()
            default: await dismissPendingCall()
            }
        }
    }

    /// The gallery's sample recording (D10): the phase and lines a real recording shows, with no
    /// recorder and nothing saved. Only `Gallery` calls it, for the design canvas's pictures.
    func showSampleRecording(since: Date, transcript lines: [TranscriptSegment]) {
        transcript = lines
        if phase != .recording(since: since) { phase = .recording(since: since) }
    }

    private func publishActivity() {
        switch phase {
        case .recording(let since):
            // Started by hand with no call detected: say "Recording", not the default capture app's name.
            let title = recordingCall?.title ?? "Recording"
            // Live captions: the latest line, as the expanded notch's detail; a recording problem
            // (R3: audio not saved, the mic stopped) takes its place while it lasts.
            let detail = captureWarning ?? transcript.last.map { "\($0.displayName): \($0.text.suffix(90))" } ?? title
            // The call app's name in the notch's right ear, beside the timer.
            let app = recordingCall?.app.name
            if isPaused {
                shell?.set(Activity(
                    id: "meeting", kind: .recording, title: "Paused", detail: detail, symbol: "pause.circle.fill",
                    actions: [ActivityAction(id: "resume", title: "Resume", isPrimary: true), ActivityAction(id: "stop", title: "Stop")],
                    badge: app, warning: captureProblem?.title))
            } else {
                shell?.set(Activity(
                    id: "meeting", kind: .recording, title: recordingTitle, detail: detail, started: since,
                    symbol: captureWarning == nil ? "record.circle.fill" : "exclamationmark.triangle.fill",
                    actions: [ActivityAction(id: "pause", title: "Pause"), ActivityAction(id: "stop", title: "Stop", isPrimary: true)],
                    badge: app, warning: captureProblem?.title))
            }
        case .finishing:
            shell?.set(Activity(id: "meeting", kind: .summarizing, title: "Saving the note", symbol: "doc.text"))
        case .summarizing:
            shell?.set(Activity(id: "meeting", kind: .summarizing, title: "Summarizing", symbol: "sparkles"))
        default:
            shell?.remove("meeting")
        }
    }

    /// Whether the Screen Recording card was shown since Mindora started.
    private var askedScreenRecording = false

    /// Slides captured in the recording so far.
    public private(set) var slideCount = 0 { didSet { publishActivity() } }
    /// Whether the call window is being captured for slides right now.
    public private(set) var isCapturingSlides = false { didSet { publishActivity() } }

    /// The detected call's app id (`teams`, `zoom`…), or nil for a recording started by hand.
    var recordingCallAppID: String? { recordingCall?.app.id }

    /// "Recording", "Recording · Capturing" while slides are captured, then with their count.
    var recordingTitle: String {
        guard isCapturingSlides || slideCount > 0 else { return "Recording" }
        return slideCount > 0 ? "Recording · Capturing · \(slideCount)" : "Recording · Capturing"
    }

    /// Takes the shared screen's current frame as a slide.
    public func captureSlide() async {
        if await !service.captureSlide() {
            noteNotice = ("No shared screen to capture yet: Mindora needs Screen Recording and the call window.", true)
        }
    }

    /// Names a voice of the last meeting; the note is re-rendered and the voiceprint learns it.
    public func renameSpeaker(_ label: String, to name: String) async {
        guard let meetingID, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        do {
            try await service.renameSpeaker(label, of: meetingID, to: name)
            await loadSpeakers()
        } catch {
            noteNotice = ("Couldn't rename the speaker: \(error)", true)
        }
    }

    private func loadSpeakers() async {
        guard let meetingID else { return }
        speakers = (try? await service.speakers(of: meetingID)) ?? []
    }

    /// The summary templates' names, for Rewrite… (M1.6).
    public private(set) var templateNames: [String] = []

    public func loadTemplates() async {
        templateNames = await service.templates().map(\.name)
    }

    /// A line typed in the notch's quick note, for the note's `## My notes` (M1.8).
    public func addQuickNote(_ text: String) async -> Bool {
        await service.addQuickNote(text)
    }

    /// Queues a new summary of the latest meeting; with a template or an instruction, a rewrite.
    public func summarizeAgain(template: String? = nil, instruction: String? = nil) async {
        noteNotice = nil
        do {
            if meetingID == nil {
                meetingID = try await service.latestMeeting()?.id
            }
            guard let meetingID else { return }
            try await service.summarizeAgain(meetingID: meetingID, template: template, instruction: instruction)
        } catch {
            phase = .failed("Couldn't queue the summary: \(error)")
        }
    }

    public func update(_ change: @escaping @Sendable (inout MindoraConfig) -> Void) {
        Task {
            try? await service.config.update(change)
        }
    }

    /// Asks for the vault's root folder.
    public func chooseVault() {
        if let path = VaultPicker.choose(mainFolder: config.vault.mainFolder) {
            update { $0.vault.path = path }
        }
    }

    /// Whether macOS lets Mindora read other apps' windows (needed for speaker names, M1.4).
    public var hasAccessibility: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt, which also adds Mindora to Privacy & Security → Accessibility,
    /// then opens that pane.
    public func requestAccessibility() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Opens the note in Obsidian, or in the default app when Obsidian can't take it.
    public func openNote() {
        guard let noteURL else { return }
        // Obsidian opens only files inside a vault it knows; anything else opens in the default app.
        if let root = config.vault.path, noteURL.path.hasPrefix(root.hasSuffix("/") ? root : root + "/"),
            let obsidian = ObsidianLink.open(noteURL),
            NSWorkspace.shared.urlForApplication(toOpen: obsidian) != nil
        {
            NSWorkspace.shared.open(obsidian)
        } else {
            NSWorkspace.shared.open(noteURL)
        }
    }

    public var notesFolderDescription: String {
        guard let vault = config.vault.path else { return "Notes stay in Mindora's folder until you choose a vault." }
        return "Notes go to \((vault as NSString).abbreviatingWithTildeInPath)/\(config.vault.mainFolder)/Meetings"
    }

    private func handle(_ event: MindoraEvent) {
        switch event {
        case .noteSaved(let id, let path) where id == meetingID:
            noteURL = URL(fileURLWithPath: path)
        case .meetingRecovered(let id, let start) where !isRecording:
            meetingID = id
            phase = .done("Mindora quit while recording the meeting from \(start.formatted(date: .omitted, time: .shortened)). It's saved: the note is in your vault, and the summary follows.")
        case .callStarted(let call, let action):
            inOrder { await self.callStarted(call, action: action) }
        case .callEnded(let call):
            inOrder { await self.callEnded(call) }
        case .noteKeptEdits(let id, let regions) where id == meetingID:
            let names = regions.joined(separator: " and ")
            noteNotice = ("You'd edited the \(names) in the note, so Mindora kept your version. Empty that section to get a new one.", false)
        case .noteNotUpdated(let id, let reason) where id == meetingID || meetingID == nil:
            // After a relaunch there's no current meeting, so say it now rather than lose it.
            if meetingID == nil, !isRecording {
                meetingID = id
                phase = .failed(reason)
            } else {
                noteNotice = (reason, true)
            }
        case .slideCaptured(let id, _) where id == meetingID:
            slideCount += 1
            shell?.notify(ShellNotice(title: "Slide \(slideCount)", detail: "Captured"))
        case .slideCapture(let id, let active) where id == meetingID:
            isCapturingSlides = active
        case .captureProblem(let id, let problem) where id == meetingID && isRecording:
            // Said once as a notice when it starts; the notch keeps showing it until it's fixed.
            // A silent call is news only for a detected call (review fix): a recording started by hand
            // for an in-person meeting taps an app that plays nothing. Only a warning: silence alone
            // doesn't prove access was taken away, so the remembered state stays.
            let problem = problem == .callSilent && recordingCall == nil ? nil : problem
            if let problem, captureWarning == nil { shell?.notify(ShellNotice(title: problem.title, detail: problem.shortDetail)) }
            // The problem first: setting the warning publishes the activity, which reads it (review fix).
            captureProblem = problem
            captureWarning = problem?.message
        case .jobChanged(let job) where job.kind == MeetingService.identifySpeakersJob && job.payload == meetingID && job.state == .done:
            Task { await loadSpeakers() }
        case .jobChanged(let job) where [MeetingService.summarizeJob, MeetingService.summarizeImportedJob].contains(job.kind)
            && MeetingService.SummaryRequest(payload: job.payload).id == meetingID:
            guard !isRecording else { return }
            switch job.state {
            case .running:
                noteNotice = nil
                phase = .summarizing
            case .done:
                if let notice = noteNotice {
                    phase = notice.isProblem ? .failed(notice.text) : .done(notice.text)
                } else {
                    phase = .done("Summary added to the note.")
                    shell?.notify(ShellNotice(title: "Summary ready", detail: "Obsidian"))
                }
                noteNotice = nil
            case .queued where job.attempts > 0:
                phase = .done("Waiting for LM Studio or Ollama; the summary will be added automatically.")
            case .queued:
                break
            case .failed:
                phase = .failed("The summary failed: \(job.lastError ?? "unknown error")")
            }
        default:
            break
        }
    }
}
