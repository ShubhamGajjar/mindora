import AppKit
import Foundation
import Logging
import MindoraCore
import MindoraPlatform
import MindoraUI
import SwiftUI
import Synchronization

/// Entry point. Two command-line modes run without the menu bar:
/// - `Mindora --self-test` checks the engine helper and exits.
/// - `Mindora --transcribe <folder> [--summarize] [--live en|hi|gu|auto] [--words "a, b"] [--roman]` transcribes `me.*` and `them*.*` recordings
///   from a folder (such as an S1 run) through the meeting pipeline and prints the transcript.
/// - `Mindora --diarize <audio file>` prints the voices found in a recording (M1.4).
/// - `Mindora --summarize <transcript.txt> [--template <name>] [--notes <file>]` summarizes `[mm:ss] Name: text`
///   lines and prints the time it took (M1.6).
/// - `Mindora --aec <folder with me.m4a and them.m4a> [--out cleaned.wav] [--shift <ms>] [--start <s>] [--seconds <s>] [--words] [--no-gate|--no-mute]`
///   runs echo cancellation over a recorded meeting and prints the ERLE (M1.8); `--words` also compares transcripts.
/// - `Mindora --cleanup "<text>" [--app <bundle ID>] [--lang hi]` tidies a dictation, and `Mindora --command "<instruction>"
///   [--selection "<text>"]` carries out a command, through the router's fast local model, printing the time taken (M2.2).
/// - `Mindora --complete-bench <model.gguf> [--runs N]` types a paragraph through the engine helper's autocomplete and
///   prints the latency percentiles and KV-cache reuse (M3.1; `CompletionBenchCommand`).
@main
enum MindoraMain {
    static func main() {
        // A write to a pipe or socket whose reader went away (an MCP helper that exited, a client
        // that hung up) returns EPIPE instead of killing the app (Q2).
        signal(SIGPIPE, SIG_IGN)
        OSLogHandler.bootstrap()  // Once per process, before any logger is made.
        let arguments = CommandLine.arguments
        if arguments.contains("--self-test") {
            runSelfTest()
        }
        if let index = arguments.firstIndex(of: "--diarize"), index + 1 < arguments.count {
            let count = arguments.firstIndex(of: "--speakers").flatMap { $0 + 1 < arguments.count ? Int(arguments[$0 + 1]) : nil }
            OfflineTranscription.diarize(URL(fileURLWithPath: arguments[index + 1]), speakers: SpeakerCount(min: count, max: count))
        }
        if let index = arguments.firstIndex(of: "--aec"), index + 1 < arguments.count {
            func value(_ flag: String) -> String? {
                arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
            }
            OfflineTranscription.measureEcho(
                URL(fileURLWithPath: arguments[index + 1], isDirectory: true), output: value("--out").map(URL.init(fileURLWithPath:)),
                shift: value("--shift").flatMap(Double.init), start: value("--start").flatMap(Double.init) ?? 0,
                seconds: value("--seconds").flatMap(Double.init), words: arguments.contains("--words"),
                gate: arguments.contains("--no-gate") ? nil : arguments.contains("--no-mute") ? EchoGate(residualFloorDBFS: nil) : EchoGate())
        }
        if let index = arguments.firstIndex(of: "--dictate"), index + 1 < arguments.count {
            let language = arguments.firstIndex(of: "--lang").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil } ?? "en"
            OfflineTranscription.dictate(URL(fileURLWithPath: arguments[index + 1]), language: language)
        }
        // MQ1's summary suite: `Mindora --summarize --eval scripts/eval/summaries`.
        if arguments.contains("--summarize"), let index = arguments.firstIndex(of: "--eval"), index + 1 < arguments.count {
            QualityEvalCommand.summaries(URL(fileURLWithPath: arguments[index + 1], isDirectory: true))
        }
        if !arguments.contains("--transcribe"), let index = arguments.firstIndex(of: "--summarize"), index + 1 < arguments.count {
            func value(_ flag: String) -> String? {
                arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
            }
            OfflineTranscription.summarize(
                URL(fileURLWithPath: arguments[index + 1]), template: value("--template"), notes: value("--notes").map(URL.init(fileURLWithPath:)))
        }
        if let index = arguments.firstIndex(of: "--transcribe"), index + 1 < arguments.count {
            OfflineTranscription.live = arguments.firstIndex(of: "--live").map { at in
                at + 1 < arguments.count && !arguments[at + 1].hasPrefix("--") ? arguments[at + 1] : "en"
            }
            OfflineTranscription.roman = arguments.contains("--roman")
            if let at = arguments.firstIndex(of: "--words"), at + 1 < arguments.count {
                OfflineTranscription.words = arguments[at + 1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            }
            OfflineTranscription.run(
                folder: URL(fileURLWithPath: arguments[index + 1], isDirectory: true),
                summarize: arguments.contains("--summarize"))
        }
        if arguments.contains("--cleanup") || arguments.contains("--command") {
            DictationCheck.run(arguments)
        }
        if arguments.contains("--complete-bench") {
            CompletionBenchCommand.run(arguments)
        }
        // The menu-bar app from here on (every command-line mode above has exited). One copy at a
        // time, then the database, both before any service starts (R3).
        holdInstanceLock()
        // Before anything creates it: an existing config means Mindora was set up before (UI7).
        AppServices.configExistedAtLaunch = FileManager.default.fileExists(atPath: AppServices.folder.appending(path: "config.json").path)
        AppServices.launchStore = AppServices.openDatabase()
        MindoraApp.main()
    }

    /// Held until the process ends; the kernel releases it however the process exits.
    private static var instanceLock: InstanceLock?

    /// Takes the one-copy lock, or brings the copy that holds it forward and exits. A second copy
    /// would rebind the socket, requeue the first one's running jobs and finalize its live recording.
    private static func holdInstanceLock() {
        let log = Logger(label: "app")
        do {
            var outcome = try InstanceLock.acquire()
            // A copy that's quitting (`make run` relaunches right after `pkill`) lets go within
            // moments: give it up to a second before deciding it's really running.
            for _ in 0..<10 {
                guard case .heldBy = outcome else { break }
                Thread.sleep(forTimeInterval: 0.1)
                outcome = try InstanceLock.acquire()
            }
            switch outcome {
            case .acquired(let lock):
                instanceLock = lock
            case .heldBy(let pid):
                log.notice("Mindora is already running (pid \(pid.map(String.init) ?? "unknown")); bringing it forward")
                activateRunningCopy(pid: pid)
                exit(0)
            }
        } catch {
            // The lock file can't be opened at all (permissions): start anyway rather than not at all.
            log.error("The one-copy lock couldn't be taken", metadata: ["error": "\(error)"])
        }
    }

    /// The copy holding the lock (by its pid, else any other process with this bundle ID).
    private static func activateRunningCopy(pid: pid_t?) {
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        let byPID = pid.flatMap { NSRunningApplication(processIdentifier: $0) }.flatMap { $0.bundleIdentifier == bundleID ? $0 : nil }
        let other = byPID ?? NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first { $0.processIdentifier != getpid() }
        _ = other?.activate(options: [.activateAllWindows])
    }

    /// The M0.1 exit test: the real app bundle talking to the real helper over XPC.
    private static func runSelfTest() -> Never {
        Task {
            // launchd holds back relaunching a helper that ran for under 10 seconds (its throttle
            // interval), and the self-test stops it sooner than that, so the restart check waits longer.
            let diagnostics = EngineDiagnostics(
                client: MindoraApp.engineClient(), checkRestart: isDebugBuild, restartTimeout: .seconds(20))
            let report = await diagnostics.run()
            print(report.text)
            exit(report.passed ? 0 : 1)
        }
        dispatchMain()
    }

    /// The restart check needs a debug helper, which honours `.terminate`.
    private static var isDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }
}

struct MindoraApp: App {
    @State private var engine: EngineStatusModel
    @State private var menuBar: MenuBarModel
    @State private var meetings: MeetingModel
    /// Updates (U1): Sparkle, and what Settings and the menus show of it.
    private let updater: SparkleUpdater
    private let updates: UpdatesModel
    /// The main window, on the real meetings: the database and notes, recording through `meetings` (README: Main window).
    @State private var mainWindow: MainWindowModel
    private let services: AppServices
    /// What the window's Models, Vault, Notch, Agents and Settings sections read and change.
    private let windowServices: MainWindowServices

    init() {
        let services = AppServices()
        self.services = services
        let meetings = MeetingModel(service: services.meetings)
        meetings.shell = services.shell
        meetings.permissions = services.permissions
        meetings.calls = services.calls
        let notifier = CallNotifier()
        notifier.onAnswer = { [weak meetings] call, action in meetings?.notificationAnswer(call, action) }
        meetings.notifier = notifier
        // The agent's approvals in the notch (M4.1); every other prompt is the meetings'.
        let approvals = AgentApprovalsModel(broker: services.agent.broker, shell: services.shell)
        approvals.start()
        services.shell.onAction = { [weak meetings] activity, action in
            if approvals.handle(activity, action) { return }
            meetings?.activityAction(activity, action)
        }
        services.recording = RecordingControl(
            start: { @MainActor [weak meetings] in
                guard let meetings else { throw MCPToolError("Mindora is closing.") }
                await meetings.start()
                guard meetings.isRecording, let id = meetings.meetingID else {
                    throw MCPToolError(meetings.pendingPermission != nil
                        ? "Mindora isn't allowed to use the microphone: the person should turn it on in System Settings → Privacy & Security → Microphone, then try again."
                        : "Mindora couldn't start recording. Check Settings → Permissions in Mindora, then try again.")
                }
                return id
            },
            setPaused: { @MainActor [weak meetings] paused in await meetings?.setPaused(paused) },
            stop: { @MainActor [weak meetings] in await meetings?.stop() })
        // The notch hub (M1.8): meeting, now playing, calendar, shelf and camera mirror. Now playing
        // reads any app through the bundled MediaRemote adapter while that's on (N1).
        let media = SwitchableNowPlaying(adapter: AdapterNowPlaying.bundled(), anyApp: services.shell.isOn(.nowPlayingAnyApp))
        let calendar = EventKitCalendar()
        let hub = HubModel(
            meetings: meetings, shell: services.shell, media: media, calendar: calendar,
            shelfStore: ShelfStore(file: AppServices.folder.appending(path: "shelf.json")), config: services.config,
            // The visualizer follows the playing app's sound while the hub is open, once system
            // audio recording is allowed (a call has been recorded) and macOS confirms it still
            // is, without asking; a hover must never bring up the prompt.
            meter: PlaybackLevelTap(),
            canListen: { [permissions = services.permissions] in
                permissions.state(.systemAudio) == .granted && (PermissionCenter.systemAudioPreflight() ?? .granted) == .granted
            })
        services.notch.hub = hub
        // Battery, the volume and brightness keys, gestures and now playing's source (N1).
        let features = NotchFeatures(
            shell: services.shell, battery: IOKitBattery(), keys: MediaKeyHUD(),
            nowPlaying: .init(use: { media.useAnyApp($0) }, available: { media.adapterAvailable }))
        services.notch.features = features
        hub.features = features
        features.start()
        // The menu bar's Live Activity where the pill would show, while that's on (N2).
        if #available(macOS 27.3, *) {
            let liveActivities = LiveActivityPublisher(shell: services.shell, notch: services.notch, features: features)
            LiveActivityPublisher.current = liveActivities
            liveActivities.start()
        }
        // Dictation's strip in the notch or pill (M2.1).
        let dictationHUD = DictationHUDModel()
        dictationHUD.follow(services.dictation)
        dictationHUD.follow(assistant: services.voiceAssistant)
        services.notch.dictation = dictationHUD
        services.notch.startHubShortcut()
        // The earcons never play into a meeting's capture through speakers (B1 review).
        Earcons.shared.capturing = { [weak meetings] in meetings?.isRecording ?? false }
        Earcons.shared.privateOutput = { AudioRoute.isPrivateListening() }
        _meetings = State(initialValue: meetings)
        let mainWindow = MainWindowModel(store: LiveMeetingStore(
            library: StoredMeetingLibrary(service: services.meetings, router: services.models), recorder: meetings))
        _mainWindow = State(initialValue: mainWindow)
        // The autocomplete accessory button's "Settings…": the main window's Autocomplete section.
        let autocomplete = services.autocomplete
        Task {
            await autocomplete.setOpenSettings { @MainActor in
                // Through Mindora's own link, so the window opens even when it was closed (review fix).
                if let url = URL(string: "mindora://section/autocomplete") { NSWorkspace.shared.open(url) }
            }
        }
        let updater = SparkleUpdater(
            installed: Self.version?.channel ?? .stable, isRecording: { [weak meetings] in meetings?.isBusyRecording ?? false })
        self.updater = updater
        let updates = UpdatesModel(control: updater, installed: Self.version)
        self.updates = updates
        var windowServices = services.windowServices()
        windowServices.updates = updates
        windowServices.dictationHUD = dictationHUD
        windowServices.calendar = calendar
        windowServices.hub = hub
        self.windowServices = windowServices
        // A file's question from the notch goes to the Assistant's conversation (N1).
        hub.assistant = self.windowServices.assistant
        let menuBar = MenuBarModel(
            config: services.config, autocomplete: services.autocomplete,
            recent: { [weak mainWindow] in await mainWindow?.meetings.recentMeetings() ?? [] })
        menuBar.start()
        menuBar.follow(services.agent.broker)
        _menuBar = State(initialValue: menuBar)
        // The menu's status line: the engine's health now, then every minute on power and less
        // often on battery (each check wakes the engine helper); opening the menu checks at once.
        let engine = EngineStatusModel(client: MindoraApp.engineClient())
        _engine = State(initialValue: engine)
        Task { @MainActor in
            while !Task.isCancelled {
                await engine.refresh()
                try? await Task.sleep(for: EngineStatusModel.interval(for: MotionTierModel.shared.powerTier))
            }
        }
        Task { await services.start() }
        // A fresh install: the intro over every screen first (REL1); Setup is already open under it
        // and comes forward as the black drains into the notch.
        if IntroController.shouldPlay(firstRun: Self.firstRun) {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))  // The scenes are up by then.
                IntroController.shared.play { MindoraApp.bringSetupForward() }
            }
        }
        // Voice detection loads at launch, so the first recording doesn't wait for it.
        Task.detached(priority: .utility) { try? await SpeechEngine.shared.prepareVoice() }
    }

    var body: some Scene {
        MenuBarExtra(isInserted: Binding(get: { services.shell.showMenuBarIcon }, set: { services.shell.setShowMenuBarIcon($0) })) {
            MenuBarMenu(window: mainWindow, menu: menuBar, engine: engine, recorder: meetings, updates: updates)
                .motionTier()
        } label: {
            // A monochrome template of the app icon (the m and its outer echo), tinted by macOS; an
            // ear beside it while "Hey Mindora" listens (M5.2).
            HStack(spacing: 2) {
                Image("MenuBarIcon").accessibilityLabel("Mindora")
                // A recording mark while a meeting records (UI2; template images can't be red).
                if meetings.isRecording {
                    Image(systemName: "record.circle.fill").accessibilityLabel("Recording")
                }
                // Something waits for your OK; autocomplete paused everywhere; the engine not
                // answering (D8). Template symbols, tinted by macOS like the icon.
                if !menuBar.waiting.isEmpty {
                    Image(systemName: "hand.raised.fill").accessibilityLabel("\(menuBar.waiting.count) waiting for you")
                }
                if menuBar.pausedEverywhere {
                    Image(systemName: "pause.fill").accessibilityLabel("Autocomplete paused")
                }
                if case .failed = engine.status {
                    Image(systemName: "exclamationmark.triangle.fill").accessibilityLabel("The engine isn't answering")
                }
                if services.wakeIndicator.isListening {
                    Image(systemName: "ear").accessibilityLabel("Listening for Hey Mindora")
                }
            }
        }
        .menuBarExtraStyle(.menu)
        // The main window: opens at launch and from "Open Mindora" in the menu-bar window.
        Window("Mindora", id: MainWindowView.windowID) {
            MainWindowView(model: mainWindow, services: windowServices)
                .motionTier()
                // mindora:// links from notes and AI apps open the meeting, at its time (Q6).
                .onOpenURL { url in
                    // mindora://section/<name>: a section, such as Settings or Autocomplete.
                    if url.host == "section", let section = SidebarSection(rawValue: url.lastPathComponent) {
                        // `?tab=<name>` opens one of its tabs too.
                        if let tab = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "tab" })?.value {
                            SectionTabRequest.request(section, tab: tab)
                        }
                        mainWindow.section = section
                        NSApplication.shared.activate()
                        return
                    }
                    guard let link = MeetingLink(url) else { return }
                    mainWindow.section = .meetings
                    mainWindow.meetings.open(link)
                    NSApplication.shared.activate()
                }
        }
        .handlesExternalEvents(matching: ["meeting", "section"])
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1200, height: 760)
        // On first run the Welcome window comes first and opens this one when it's done (UI7).
        .defaultLaunchBehavior(Self.firstRun ? .suppressed : .presented)
        Window("Welcome to Mindora", id: OnboardingView.windowID) {
            OnboardingView(
                config: services.config, permissions: services.permissions, shell: services.shell,
                version: Self.version?.displayName ?? "", checkModels: { [services] in await services.setupModels() })
                .motionTier()
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(Self.firstRun ? .presented : .suppressed)
        .commands { MainWindowCommands(model: mainWindow, updates: updates) }
        Window("About Mindora", id: AboutView.windowID) {
            AboutView(version: Self.version?.displayNameWithBuild ?? "dev")
                .motionTier()
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
    }

    /// Setup to the front once the intro has drained into the notch.
    static func bringSetupForward() {
        NSApplication.shared.activate()
        let setup = NSApplication.shared.windows.first { $0.identifier?.rawValue.hasPrefix(OnboardingView.windowID) == true }
        setup?.center()
        setup?.makeKeyAndOrderFront(nil)
    }

    /// Decided once at launch: a fresh install sees the Welcome window (UI7).
    static let firstRun = OnboardingView.isFirstRun(
        meetingsFolder: AppServices.folder.appending(path: "meetings", directoryHint: .isDirectory), setUpBefore: AppServices.configExistedAtLaunch)

    /// A client for the engine helper bundled with this app.
    nonisolated static func engineClient() -> EngineClient {
        do {
            return EngineClient(transport: try XPCEngineTransport.forMainBundle())
        } catch {
            return EngineClient(transport: UnavailableEngineTransport(reason: String(describing: error)))
        }
    }

    /// The running build's version (docs/RELEASES.md): `1.5.0-beta.1`, or "dev" without an Info.plist.
    nonisolated static var version: MindoraVersion? { MindoraVersion.bundle(Bundle.main.infoDictionary) }

    /// `1.5.0-beta.1`: for `mindora status`, MCP and ACP.
    nonisolated static var appVersion: String { version?.semver ?? "dev" }
}

/// `Mindora --transcribe <folder>`: the meeting pipeline on recorded files, no permissions needed.
enum OfflineTranscription {
    /// `--live [en|hi|auto]`: the streaming recognizers, files played at speaking pace, with caption lag.
    nonisolated(unsafe) static var live: String?
    /// `--words "Mindora, Parakeet"`: custom words for `--live`.
    nonisolated(unsafe) static var words: [String] = []
    /// `--roman`: finished lines through the local model, as Hinglish or Gujlish.
    nonisolated(unsafe) static var roman = false

    static func run(folder: URL, summarize: Bool) -> Never {
        Task {
            let code = await transcribe(folder: folder, summarize: summarize)
            exit(code)
        }
        dispatchMain()
    }

    /// `Mindora --summarize <transcript.txt>`: a summary of a text transcript through the router,
    /// timed (the M1.6 exit measure). Doesn't touch the vault or the database.
    static func summarize(_ url: URL, template: String?, notes: URL?) -> Never {
        Task {
            do {
                let transcript = TranscriptSegment.lines(fromText: try String(contentsOf: url, encoding: .utf8))
                guard !transcript.isEmpty else {
                    print("No \"[mm:ss] Name: text\" lines in \(url.path).")
                    exit(1)
                }
                let config = try ConfigStore(url: AppServices.folder.appending(path: "config.json"))
                let catalog = ProviderCatalog(secrets: KeychainSecretStore())
                let router = ModelRouter(config: config) { config in catalog.providers(for: config) }
                let settings = await config.config
                let chosen = MeetingTemplate.choose(
                    asked: template, defaultName: settings.meetings.template, title: nil,
                    among: MeetingService.templates(Vault(settings.vault)))
                let myNotes = try notes.map { MyNotes.lines(in: "## My notes\n" + (try String(contentsOf: $0, encoding: .utf8))) } ?? []
                let start = Date()
                let input = MeetingSummarizer.Input(transcript: transcript, app: "teams", start: start, notes: myNotes, template: chosen)
                let length = transcript.last.map { MeetingClock.duration($0.end) } ?? "?"
                print("Summarizing \(transcript.count) lines (\(length)) with the \(chosen.name) template (\(settings.models.routing.rawValue))…")
                let started = ContinuousClock.now
                let (summary, model) = try await MeetingSummarizer.summarize(input, allowCloud: false, router: router)
                let took = ContinuousClock.now - started
                let note = MeetingNote(id: "mtg_BENCH", app: "teams", start: start, duration: transcript.last?.end ?? 0, transcript: [], summary: summary)
                print("\(note.summaryBody)\n\nMemories:\n" + summary.memories.map { "- \($0)" }.joined(separator: "\n"))
                print("\nModel: \(model). Took \(took).")
                exit(0)
            } catch {
                print("Summary failed: \(error)")
                exit(1)
            }
        }
        dispatchMain()
    }

    /// `Mindora --aec <folder>`: echo cancellation over a recorded meeting's `me` and `them` tracks,
    /// with the echo removed (ERLE) and how much of your own speech is kept. `--shift` (ms) moves the
    /// call track; by default the echo delay is measured and lined up as a live tap would be.
    /// `--no-gate` measures the model alone; `--no-mute` keeps the residual echo the gate would mute.
    static func measureEcho(_ folder: URL, output: URL?, shift: Double?, start: Double, seconds: Double?, words: Bool, gate: EchoGate?) -> Never {
        Task {
            do {
                print("Measuring echo cancellation on \(folder.lastPathComponent)…")
                let report = try await EchoMeasurement.run(
                    folder: folder, output: output, shift: shift, start: start, limit: seconds, words: words, gate: gate)
                print(report.text)
                if let output { print("Cleaned mic: \(output.path)") }
                exit(0)
            } catch {
                print("Echo measurement failed: \(error)")
                exit(1)
            }
        }
        dispatchMain()
    }

    /// `Mindora --dictate <audio file> [--lang en]`: plays the file at speaking pace into the
    /// dictation recognizer and prints the text as it comes, then the time from the end of the
    /// audio to the final text (M2.1's target: under 400 ms for 10 s).
    static func dictate(_ url: URL, language: String) -> Never {
        Task {
            do {
                let speech = DictationSpeech()
                let loading = ContinuousClock.now
                try await speech.prepare(language: language, customWords: [])
                print("Model ready in \(ContinuousClock.now - loading).")
                let chunks = try AudioFileSource(url: url, realTime: true).start(recording: nil)
                let ended = Mutex<ContinuousClock.Instant?>(nil)
                let started = ContinuousClock.now
                let (audio, relay) = AsyncStream.makeStream(of: AudioChunk.self)
                Task {
                    for await chunk in chunks { relay.yield(chunk) }
                    ended.withLock { $0 = .now }
                    relay.finish()
                }
                for await text in speech.recognize(audio, language: language, customWords: []) {
                    if text.isFinal {
                        let lag = ended.withLock { $0 }.map { ContinuousClock.now - $0 } ?? .zero
                        print("\nFinal: \(text.text)")
                        print("Audio \(ContinuousClock.now - started - lag); final text \(lag.formatted(.units(allowed: [.milliseconds]))) after the audio ended.")
                    } else {
                        print("[\((ContinuousClock.now - started).formatted(.units(allowed: [.seconds, .milliseconds])))] \(text.text)")
                    }
                }
                exit(0)
            } catch {
                print("Dictation failed: \(error)")
                exit(1)
            }
        }
        dispatchMain()
    }

    /// `Mindora --diarize <file>`: the voices in a recording, with how alike their embeddings are.
    static func diarize(_ url: URL, speakers: SpeakerCount) -> Never {
        Task {
            do {
                let started = ContinuousClock.now
                let result = try await SpeakerDiarizer.shared.diarize(url: url, speakers: speakers)
                print("\(result.embeddings.count) voices, \(result.turns.count) turns in \(ContinuousClock.now - started)")
                for turn in result.turns {
                    print(String(format: "  %@  %6.2f – %6.2f", turn.label, turn.start, turn.end))
                }
                let labels = result.embeddings.keys.sorted()
                for (i, a) in labels.enumerated() {
                    for b in labels.dropFirst(i + 1) {
                        print(String(format: "  cosine %@ ~ %@: %.2f", a, b, SpeakerNaming.cosine(result.embeddings[a]!, result.embeddings[b]!)))
                    }
                }
                exit(0)
            } catch {
                print("Diarization failed: \(error)")
                exit(1)
            }
        }
        dispatchMain()
    }

    private static func romanizer() -> Romanizer {
        let catalog = ProviderCatalog(secrets: KeychainSecretStore())
        let config = try? ConfigStore(url: AppServices.folder.appending(path: "config.json"))
        let router = config.map { config in ModelRouter(config: config) { catalog.providers(for: $0) } }
        return Romanizer { request in
            guard let router else { throw ModelError.noModelAvailable("no config") }
            let started = ContinuousClock.now
            let reply = try await router.complete(request)
            print("  romanized with \(reply.model) in \(ContinuousClock.now - started)")
            return reply
        }
    }

    private static func transcribe(folder: URL, summarize: Bool) async -> Int32 {
        let manager = FileManager.default
        func first(_ names: [String]) -> URL? {
            names.map { folder.appending(path: $0) }.first { manager.fileExists(atPath: $0.path) }
        }
        guard let meURL = first(["me.wav", "me.caf", "me.m4a"]), let themURL = first(["them-teams.wav", "them-all.wav", "them.caf", "them.m4a"]) else {
            print("No me.wav/me.caf/me.m4a and them-teams.wav/them-all.wav/them.caf/them.m4a in \(folder.path)")
            return 1
        }
        print("Loading the speech model…")
        let (live, words) = (Self.live, Self.words)
        do {
            try await SpeechEngine.shared.prepare()
            if let live { try await LiveSpeech.shared.prepare(language: live, customWords: words) }
        } catch {
            print("The speech model couldn't load: \(error)")
            return 1
        }
        let output = manager.temporaryDirectory.appending(path: "mindora-offline", directoryHint: .isDirectory)
        let paced = live != nil
        let recorder = MeetingRecorder(
            app: "teams", meetingsFolder: output,
            me: AudioFileSource(url: meURL, realTime: paced), them: AudioFileSource(url: themURL, realTime: paced),
            transcriber: { () -> any SpeechTranscriber in
                if let live { return LiveTranscriber(language: live, customWords: words) }
                return ParakeetTranscriber()
            }, clock: { 0 }, polish: Self.roman ? Self.romanizer().polish(language: live ?? "hi", timeout: 30) : nil)
        let started = ContinuousClock.now
        let updates: AsyncStream<[TranscriptSegment]>
        do {
            updates = try await recorder.start()
        } catch {
            print("Couldn't start: \(error)")
            return 1
        }
        // How far behind the audio each caption and line shows up: wall time since the start
        // minus where its words end in the audio.
        let lags = Task { () -> (captions: [Double], lines: [Double]) in
            var captions: [Double] = [], lines: [Double] = [], seen = 0
            var shown: [Speaker: TranscriptSegment] = [:]
            for await transcript in updates {
                let now = (ContinuousClock.now - started) / .seconds(1)
                for line in transcript where line.isPartial && shown[line.speaker] != line {
                    shown[line.speaker] = line  // Counted once, when it changes.
                    captions.append(now - line.end)
                }
                let settled = transcript.filter { !$0.isPartial }
                for line in settled.dropFirst(seen) { lines.append(now - line.end) }
                seen = max(seen, settled.count)
            }
            return (captions, lines)
        }
        await recorder.waitForSourcesToEnd()
        let record = await recorder.stop()
        if paced {
            lags.cancel()
            let (captions, lines) = await lags.value
            func describe(_ values: [Double]) -> String {
                guard !values.isEmpty else { return "none" }
                let sorted = values.sorted()
                return String(format: "%d, median %.2f s, 90th %.2f s, max %.2f s", sorted.count, sorted[sorted.count / 2], sorted[sorted.count * 9 / 10], sorted.last!)
            }
            print("\nLive (\(live!)): captions \(describe(captions)); lines \(describe(lines))")
        }
        let raw = (try? String(contentsOf: record.folder.appending(path: "transcript.jsonl"), encoding: .utf8))?
            .split(separator: "\n").count ?? 0
        print("\nTranscript of \(meURL.lastPathComponent) + \(themURL.lastPathComponent) (\(raw) lines, \(raw - record.transcript.count) echoes removed, \(ContinuousClock.now - started)):")
        for line in record.transcript {
            print("  \(line.speaker.label.padding(toLength: 4, withPad: " ", startingAt: 0)) \(MeetingClock.text(line.start))  \(line.text)")
        }
        guard summarize else { return 0 }

        do {
            let config = try ConfigStore(url: AppServices.folder.appending(path: "config.json"))
            let catalog = ProviderCatalog(secrets: KeychainSecretStore())
            let router = ModelRouter(config: config) { config in catalog.providers(for: config) }
            print("\nSummarizing (\(await config.config.models.routing.rawValue))…")
            let (summary, model) = try await MeetingSummarizer.summarize(
                MeetingSummarizer.Input(transcript: record.transcript, app: record.app, start: record.start), allowCloud: false, router: router)
            let note = MeetingNote(
                id: record.id, app: record.app, start: record.start, duration: record.duration,
                transcript: record.transcript, summary: summary)
            let url = record.folder.appending(path: "note.md")
            try NoteWriter.write(note.markdown, to: url)
            print("Model: \(model)\n\(note.summaryBody)\n\nNote: \(url.path)")
            return 0
        } catch {
            print("Summary failed: \(error)")
            return 1
        }
    }
}

/// `Mindora --cleanup "<text>" [--app <bundle ID>] [--name <app name>] [--url <address>] [--lang en|hi|gu|auto]
/// [--script roman|native] [--times N] [--warm]` tidies a dictation, and `Mindora --command "<instruction>" [--selection "<text>"]`
/// (same options) carries out a command, the way the app would (M2.2): your dictation settings, the router, the fast
/// local model. Prints each run's result and time; nothing is typed anywhere. `--warm` loads the model first, as the
/// app does when a dictation starts.
enum DictationCheck {
    static func run(_ arguments: [String]) -> Never {
        func value(_ flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
        }
        Task {
            do {
                let config = try ConfigStore(url: AppServices.folder.appending(path: "config.json"))
                let catalog = ProviderCatalog(secrets: KeychainSecretStore())
                let router = ModelRouter(config: config) { catalog.providers(for: $0) }
                let last = Mutex<ChatReply?>(nil)
                let chooser = FastModelChooser(config: config)
                let processor = LocalDictationProcessor(
                    complete: { request in
                        let reply = try await router.complete(request)
                        last.withLock { $0 = reply }
                        return reply
                    },
                    settings: { await config.config.dictation }, fastModel: chooser)
                // MQ1's dictation suite: `Mindora --cleanup --eval scripts/eval/dictation.jsonl`.
                if let file = value("--eval") {
                    let cases = try Eval.jsonLines(String(contentsOfFile: (file as NSString).expandingTildeInPath, encoding: .utf8), as: DictationEval.Case.self)
                    let results = await DictationEval.run(cases) { item in await processor.tidy(item.heard, context: item.context).text }
                    print(DictationEval.report(results))
                    exit(0)
                }
                let settings = await config.config.dictation
                let bundleID = value("--app")
                let selection = value("--selection")
                let target = InsertionTarget(
                    bundleID: bundleID, appName: value("--name") ?? bundleID.flatMap(appName), hasSelection: selection != nil,
                    selectedText: selection, url: value("--url"))
                let language = value("--lang") ?? settings.language
                let script = value("--script").flatMap(MindoraConfig.TranscriptScript.init(rawValue:)) ?? settings.script
                let style = DictationStyles.style(for: target, overrides: settings.styles)
                print(
                    "Fast model: \(await chooser.choice()?.description ?? "none, the router picks") · \(style.label) style · \(language), "
                        + "\(script.rawValue) script · cleanup \(settings.cleanup ? "on" : "off")")
                if arguments.contains("--warm") {
                    let warming = ContinuousClock.now
                    await processor.warmUp()  // As the app does when a dictation starts.
                    print(String(format: "Warm-up: %.2f s", seconds(ContinuousClock.now - warming)))
                }
                var times: [Double] = []
                for run in 1...max(1, value("--times").flatMap(Int.init) ?? 1) {
                    last.withLock { $0 = nil }
                    let started = ContinuousClock.now
                    if let instruction = value("--command") {
                        let context = DictationContext(kind: .command, target: target, language: language, script: script)
                        let text = try await processor.command(instruction, selection: selection, context: context)
                        times.append(seconds(ContinuousClock.now - started))
                        let model = last.withLock { $0 }.map { "\($0.provider)/\($0.model)" } ?? "?"
                        print(String(format: "\n[%d] %.2f s · %@\n", run, times.last!, model) + text)
                    } else if let raw = value("--cleanup") {
                        let context = DictationContext(kind: .dictate, target: target, language: language, script: script)
                        let result = await processor.tidy(raw, context: context)
                        times.append(seconds(ContinuousClock.now - started))
                        if run == 1 { print("Cheap fixes: \(result.fixed)") }
                        print(String(format: "\n[%d] %.2f s · %@", run, times.last!, result.model ?? "no model"))
                        if let fallback = result.fallback {
                            print("Fell back to the cheap fixes: \(fallback)")
                            if let reply = last.withLock({ $0 }) { print("(The model said: \(reply.text))") }
                        }
                        print(result.text)
                    }
                }
                if times.count > 1 {
                    let sorted = times.sorted()
                    print(String(format: "\nFirst %.2f s · fastest %.2f s · median %.2f s", times[0], sorted[0], sorted[sorted.count / 2]))
                }
                exit(0)
            } catch {
                print("Failed: \(error)")
                exit(1)
            }
        }
        dispatchMain()
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// "Mail" for com.apple.mail, from the installed app.
    private static func appName(_ bundleID: String) -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let bundle = Bundle(url: url)
        return bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? url.deletingPathExtension().lastPathComponent
    }
}

/// `Mindora --summarize --eval <folder>` (MQ1): each made-up meeting in the folder through the
/// summarizer (local models, as the app routes them) and the code check (MQ4), scored against its
/// answer key: keyed facts first, no model judging another's writing.
enum QualityEvalCommand {
    static func summaries(_ folder: URL) -> Never {
        Task {
            do {
                let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                    .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
                let config = try ConfigStore(url: AppServices.folder.appending(path: "config.json"))
                let catalog = ProviderCatalog(secrets: KeychainSecretStore())
                let router = ModelRouter(config: config) { config in catalog.providers(for: config) }
                var scores: [SummaryEval.Score] = []
                for file in files {
                    let item = try JSONDecoder().decode(SummaryEval.Case.self, from: Data(contentsOf: file))
                    let (summary, model) = try await MeetingSummarizer.summarize(SummaryEval.input(for: item), allowCloud: false, router: router)
                    let score = SummaryEval.score(SummaryEval.checked(summary, for: item), for: item)
                    scores.append(score)
                    print("\(item.id) (\(model)): " + SummaryEval.summaryLine([score]))
                }
                print("\nAll: " + SummaryEval.summaryLine(scores))
                exit(0)
            } catch {
                print("Failed: \(error)")
                exit(1)
            }
        }
        dispatchMain()
    }
}
