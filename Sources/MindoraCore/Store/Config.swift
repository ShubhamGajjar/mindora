import Foundation

/// Mindora's settings, saved as readable JSON in `config.json`. Every key is
/// optional on disk, and a key that can't be read falls back to its default, so a
/// hand-edited or older file still loads with the rest of its settings intact.
public struct MindoraConfig: Codable, Sendable, Equatable {
    public struct Vault: Codable, Sendable, Equatable {
        /// The Obsidian vault's root folder.
        public var path: String?
        /// The one main folder inside the vault (PLAN.md §10).
        public var mainFolder = "Mindora"

        public init(path: String? = nil, mainFolder: String = "Mindora") {
            self.path = path
            self.mainFolder = mainFolder
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            path = c.lenient(String.self, forKey: .path)
            mainFolder = c.lenient(String.self, forKey: .mainFolder).flatMap(MindoraCore.Vault.cleanFolder) ?? "Mindora"
        }
    }

    public struct Models: Codable, Sendable, Equatable {
        /// An extra OpenAI-compatible server, such as another Mindora or a self-hosted one.
        public struct CustomServer: Codable, Sendable, Equatable {
            public var name: String
            public var baseURL: URL
            public var kind: ProviderKind

            public init(name: String, baseURL: URL, kind: ProviderKind) {
                self.name = name
                self.baseURL = baseURL
                self.kind = kind
            }
        }

        /// Local-only until you choose otherwise (PLAN.md §18 Q7).
        public var routing = RoutingMode.localOnly
        /// Manual mode's model.
        public var pinned: ModelChoice?
        /// Tried first among local models in Auto and Local-only.
        public var preferredLocal: ModelChoice?
        /// Auto mode's cloud model, used only when no local model answers and the data may leave the Mac.
        public var cloudFallback: ModelChoice?
        public var customServers: [CustomServer] = []
        /// A model chosen for a job, by `ChatPurpose` ("chat", "summary", "transcript", "dictation").
        /// A job that isn't here is Automatic: it follows the routing above (M1.9).
        public var jobs: [String: ModelChoice] = [:]
        /// Models leave memory after a while unused (Home › Memory › Auto unload). Off keeps them
        /// loaded until unloaded by hand (`ModelMemoryPolicy`).
        public var autoUnload = true

        /// The model chosen for `purpose`, or nil for Automatic.
        public func job(_ purpose: ChatPurpose) -> ModelChoice? { jobs[purpose.rawValue] }

        public mutating func setJob(_ purpose: ChatPurpose, _ choice: ModelChoice?) {
            jobs[purpose.rawValue] = choice
        }

        public init(
            routing: RoutingMode = .localOnly, pinned: ModelChoice? = nil, preferredLocal: ModelChoice? = nil,
            cloudFallback: ModelChoice? = nil, customServers: [CustomServer] = []
        ) {
            self.routing = routing
            self.pinned = pinned
            self.preferredLocal = preferredLocal
            self.cloudFallback = cloudFallback
            self.customServers = customServers
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            routing = c.lenient(RoutingMode.self, forKey: .routing) ?? .localOnly
            pinned = c.lenient(ModelChoice.self, forKey: .pinned)
            preferredLocal = c.lenient(ModelChoice.self, forKey: .preferredLocal)
            cloudFallback = c.lenient(ModelChoice.self, forKey: .cloudFallback)
            customServers = c.lenient([CustomServer].self, forKey: .customServers) ?? []
            jobs = c.lenient([String: ModelChoice].self, forKey: .jobs) ?? [:]
            autoUnload = c.lenient(Bool.self, forKey: .autoUnload) ?? true
            // M0.2 kept one server choice and model; carry a chosen local model over.
            if preferredLocal == nil,
                let server = c.lenient(String.self, forKey: .server), server == "lmStudio" || server == "ollama",
                let model = c.lenient(String.self, forKey: .model), !model.isEmpty
            {
                preferredLocal = ModelChoice(provider: ProviderID(rawValue: server), model: model)
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(routing, forKey: .routing)
            try c.encodeIfPresent(pinned, forKey: .pinned)
            try c.encodeIfPresent(preferredLocal, forKey: .preferredLocal)
            try c.encodeIfPresent(cloudFallback, forKey: .cloudFallback)
            try c.encode(customServers, forKey: .customServers)
            try c.encode(jobs, forKey: .jobs)
            try c.encode(autoUnload, forKey: .autoUnload)
        }

        enum CodingKeys: String, CodingKey {
            case routing, pinned, preferredLocal, cloudFallback, customServers, jobs, autoUnload
            case server, model  // M0.2, read only.
        }
    }

    /// Noticing calls and what to do about them (M1.1).
    public struct Detection: Codable, Sendable, Equatable {
        public var enabled = true
        /// Per call app ("teams", "zoom", "meet"…): record automatically, ask, or never. Missing means ask.
        public var rules: [String: CallRule] = [:]
        /// Record calendar meetings with a call link without asking. Off by default: recording
        /// without a prompt can run against consent rules where you are.
        public var autoRecordCalendarMeetings = false
        /// Stop recording when the call ends.
        public var autoStop = true

        public init(enabled: Bool = true, rules: [String: CallRule] = [:], autoRecordCalendarMeetings: Bool = false, autoStop: Bool = true) {
            self.enabled = enabled
            self.rules = rules
            self.autoRecordCalendarMeetings = autoRecordCalendarMeetings
            self.autoStop = autoStop
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = c.lenient(Bool.self, forKey: .enabled) ?? true
            rules = c.lenient([String: CallRule].self, forKey: .rules) ?? [:]
            autoRecordCalendarMeetings = c.lenient(Bool.self, forKey: .autoRecordCalendarMeetings) ?? false
            autoStop = c.lenient(Bool.self, forKey: .autoStop) ?? true
        }
    }

    /// When meetings are transcribed (M1.3).
    public enum TranscriptionTiming: String, Codable, Sendable, CaseIterable {
        /// As people speak, with live captions.
        case live
        /// From the saved audio once the meeting stops: less work during the call.
        case afterCall
    }

    /// How Hindi and Gujarati are written in transcripts (M1.3).
    public enum TranscriptScript: String, Codable, Sendable, CaseIterable {
        /// In Latin letters as people type in chat (Hinglish, Gujlish), English words in English.
        case roman
        /// Devanagari or Gujarati script, as the speech model writes it.
        case native
    }

    public struct Meetings: Codable, Sendable, Equatable {
        public var app = "teams"
        /// Experimental: cleaner Me track, but voice processing turns the call down (spike S1).
        public var voiceProcessing = false
        /// Let meeting summaries use the cloud fallback in Auto mode. Off: transcripts stay on this Mac.
        public var allowCloud = false
        public var detection = Detection()
        /// "en" (Parakeet), "hi" or "gu" (Nemotron, Hindi or Gujarati) or "auto" (Nemotron, any of its languages).
        public var language = "en"
        /// Names, products and acronyms to spell right; "word: alias, alias" also works.
        public var customWords: [String] = []
        public var transcription = TranscriptionTiming.live
        public var script = TranscriptScript.roman
        /// Capture shared screens as slides (M1.5).
        public var captureSlides = true
        /// Put a mixed recording in the vault and play it in the note (`_assets/<id>/recording.m4a`).
        public var embedRecording = true
        /// The summary template: "auto" picks one from the meeting's title (M1.6), or a template's name.
        public var template = "auto"
        /// Remove the call's sound from the mic before it's transcribed and saved (echo cancellation, M1.8).
        public var cancelEcho = true
        /// Which live speech model transcribes meetings (M1.9).
        public var speechModel = SpeechModelChoice.auto

        public static let languages = ["en", "hi", "gu", "auto"]

        /// The language the live recognizer is built for, after the speech model choice.
        public var recognizerLanguage: String { SpeechModelChoice.recognizerLanguage(speechModel, language: language) }

        /// Whether finished lines are romanized by a local model (Hindi, Gujarati and Automatic in Roman script).
        public var romanizes: Bool { script == .roman && recognizerLanguage != "en" }

        public init(
            app: String = "teams", voiceProcessing: Bool = false, allowCloud: Bool = false, detection: Detection = Detection(),
            language: String = "en", customWords: [String] = [], transcription: TranscriptionTiming = .live,
            script: TranscriptScript = .roman
        ) {
            self.app = app
            self.voiceProcessing = voiceProcessing
            self.allowCloud = allowCloud
            self.detection = detection
            self.language = language
            self.customWords = customWords
            self.transcription = transcription
            self.script = script
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            app = c.lenient(String.self, forKey: .app) ?? "teams"
            voiceProcessing = c.lenient(Bool.self, forKey: .voiceProcessing) ?? false
            allowCloud = c.lenient(Bool.self, forKey: .allowCloud) ?? false
            detection = c.lenient(Detection.self, forKey: .detection) ?? Detection()
            language = c.lenient(String.self, forKey: .language).flatMap { Self.languages.contains($0) ? $0 : nil } ?? "en"
            customWords = c.lenient([String].self, forKey: .customWords) ?? []
            transcription = c.lenient(TranscriptionTiming.self, forKey: .transcription) ?? .live
            script = c.lenient(TranscriptScript.self, forKey: .script) ?? .roman
            captureSlides = c.lenient(Bool.self, forKey: .captureSlides) ?? true
            embedRecording = c.lenient(Bool.self, forKey: .embedRecording) ?? true
            template = c.lenient(String.self, forKey: .template).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 } ?? "auto"
            cancelEcho = c.lenient(Bool.self, forKey: .cancelEcho) ?? true
            speechModel = c.lenient(SpeechModelChoice.self, forKey: .speechModel) ?? .auto
        }
    }

    public struct Shell: Codable, Sendable, Equatable {
        /// Where live activity shows: the notch, the pill, or nowhere (M0.6).
        public var notch = NotchPlacement.auto
        /// While recording, the latest line said shows under the notch (the design's "Recording live").
        public var captions = true
        /// Light or dark windows, or whatever the system uses.
        public var appearance = AppAppearance.system
        /// Which screens the notch shows on; the pill has its own choice.
        public var notchScreens = ShellScreens.all
        public var pillScreens = ShellScreens.all
        /// Solid surfaces instead of Liquid Glass in Mindora's windows, pill and hub, on top of the
        /// system's own Reduce transparency.
        public var reduceTransparency = false
        /// The notch's look; black to glass unless chosen otherwise.
        public var notchStyle = NotchStyle.blackToGlass
        /// Liquid Glass or a plain blur for the notch's glass styles and the pill.
        public var liquidGlass = LiquidGlassMode.exceptLowPower
        /// Mindora's icon in the menu bar. Hidden, opening the app shows the main window instead.
        public var showMenuBarIcon = true
        /// The hub's Home and Shelf tabs (D7). Meeting shows while recording, whatever these say;
        /// one of the two always stays on.
        public var hubHome = true
        public var hubShelf = true
        /// Notch parity (N1): now playing from any app (browsers too) through the MediaRemote
        /// adapter, else Spotify and Music only.
        public var nowPlayingAnyApp = true
        /// Moving bars beside the playing track.
        public var visualizer = true
        /// The bars follow the sound (N1 fix): the playing app's audio is tapped while the hub is
        /// open and shows them, once Mindora may record system audio. Off, they only move.
        public var visualizerSound = true
        /// Battery level and charging in the notch; off by default.
        public var battery = false
        /// Volume and brightness keys show their level in the notch instead of macOS's overlay; off
        /// by default.
        public var systemHUD = false
        /// Two-finger swipes on the notch: down opens the hub, up closes it, sideways skips the
        /// track; off by default.
        public var gestures = false
        /// A Live Activity in the menu bar where the pill would show (N2); off by default.
        public var liveActivities = false
        /// Three optional earcons: recording starts, recording stops, an error (B1). Off by default.
        public var sounds = false
        /// The camera preview button beside the hub's calendar (the user's ask, 2026-12-21).
        public var cameraButton = true
        /// The pill's look (the user's ask, 2026-12-21): the notch's three styles, on a capsule.
        public var pillStyle = NotchStyle.blackToGlass
        /// The hub's player in the album art's colours (N3): the visualizer, a tint, the seek bar.
        public var artVisualizer = true
        public var artTint = true
        public var artSeekBar = true
        /// Calendars and reminder lists the hub leaves out (N3), by identifier: new ones show.
        public var hiddenCalendars: [String] = []
        public var hiddenReminderLists: [String] = []
        /// Dragging a file out of the shelf moves it (the default) or copies it.
        public var shelfDragOut = ShelfDragOut.move

        public init(
            notch: NotchPlacement = .auto, captions: Bool = true, appearance: AppAppearance = .system,
            notchScreens: ShellScreens = .all, pillScreens: ShellScreens = .all
        ) {
            self.notch = notch
            self.captions = captions
            self.appearance = appearance
            self.notchScreens = notchScreens
            self.pillScreens = pillScreens
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            notch = c.lenient(NotchPlacement.self, forKey: .notch) ?? .auto
            captions = c.lenient(Bool.self, forKey: .captions) ?? true
            appearance = c.lenient(AppAppearance.self, forKey: .appearance) ?? .system
            notchScreens = c.lenient(ShellScreens.self, forKey: .notchScreens) ?? .all
            pillScreens = c.lenient(ShellScreens.self, forKey: .pillScreens) ?? .all
            reduceTransparency = c.lenient(Bool.self, forKey: .reduceTransparency) ?? false
            notchStyle = c.lenient(NotchStyle.self, forKey: .notchStyle) ?? .blackToGlass
            liquidGlass = c.lenient(LiquidGlassMode.self, forKey: .liquidGlass) ?? .exceptLowPower
            showMenuBarIcon = c.lenient(Bool.self, forKey: .showMenuBarIcon) ?? true
            hubHome = c.lenient(Bool.self, forKey: .hubHome) ?? true
            hubShelf = c.lenient(Bool.self, forKey: .hubShelf) ?? true
            if !hubHome && !hubShelf { hubHome = true }
            nowPlayingAnyApp = c.lenient(Bool.self, forKey: .nowPlayingAnyApp) ?? true
            visualizer = c.lenient(Bool.self, forKey: .visualizer) ?? true
            visualizerSound = c.lenient(Bool.self, forKey: .visualizerSound) ?? true
            battery = c.lenient(Bool.self, forKey: .battery) ?? false
            systemHUD = c.lenient(Bool.self, forKey: .systemHUD) ?? false
            gestures = c.lenient(Bool.self, forKey: .gestures) ?? false
            liveActivities = c.lenient(Bool.self, forKey: .liveActivities) ?? false
            sounds = c.lenient(Bool.self, forKey: .sounds) ?? false
            pillStyle = c.lenient(NotchStyle.self, forKey: .pillStyle) ?? .blackToGlass
            cameraButton = c.lenient(Bool.self, forKey: .cameraButton) ?? true
            artVisualizer = c.lenient(Bool.self, forKey: .artVisualizer) ?? true
            artTint = c.lenient(Bool.self, forKey: .artTint) ?? true
            artSeekBar = c.lenient(Bool.self, forKey: .artSeekBar) ?? true
            hiddenCalendars = c.lenient([String].self, forKey: .hiddenCalendars) ?? []
            hiddenReminderLists = c.lenient([String].self, forKey: .hiddenReminderLists) ?? []
            shelfDragOut = c.lenient(ShelfDragOut.self, forKey: .shelfDragOut) ?? .move
        }
    }

    public var vault = Vault()
    public var models = Models()
    public var meetings = Meetings()
    public var shell = Shell()

    /// What AI apps may do through Mindora's MCP tools (M1.7).
    public struct MCP: Codable, Sendable, Equatable {
        /// Let AI apps make changes: rename, notes, summaries, recording, settings, Trash, imports.
        /// Off by default: reading is always allowed.
        public var allowChanges = false
        /// Let scripts and the command line use the control methods (typing into apps, test taps,
        /// reading a call's window, the routing mode, deleting slides). Off by default (Q5).
        public var allowControl = false

        public init(allowChanges: Bool = false, allowControl: Bool = false) {
            self.allowChanges = allowChanges
            self.allowControl = allowControl
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            allowChanges = c.lenient(Bool.self, forKey: .allowChanges) ?? false
            allowControl = c.lenient(Bool.self, forKey: .allowControl) ?? false
        }
    }

    public var mcp = MCP()

    /// Dictation (M2.1): hold or tap a key, speak, and the words are typed where you are.
    public struct Dictation: Codable, Sendable, Equatable {
        public var enabled = true
        public var hotkey = Hotkey.rightOption
        public var mode = DictationMode.auto
        /// "en" (Parakeet), "hi" or "gu" (Nemotron), or "auto" (Nemotron, any of its languages). Mixed
        /// ("auto", Roman letters) by default (2026-12-20): English comes out right through it too,
        /// and Hinglish said to the English-only model came out as nonsense.
        public var language = "auto"
        /// Hindi and Gujarati in Roman letters (Hinglish, Gujlish) or their own script (M2.3).
        public var script = TranscriptScript.roman
        public var sounds = true
        /// Command mode's key (M2.2): select text, hold it and say what to do. Right ⌘ by default; nil turns it off.
        public var commandHotkey: Hotkey? = Hotkey(kind: .modifier, code: 54)
        /// Voice notes' key (M2.3): what you say goes into the vault's Inbox. Off until you choose one.
        public var voiceNoteHotkey: Hotkey?
        /// Hold to ask Mindora by voice (M5.1); off when nil.
        public var assistantHotkey: Hotkey?
        /// Listen for "Hey Mindora" (M5.2): off by default. Never during meetings or dictation, with
        /// the screen locked, or while another app uses the microphone.
        public var wakeWord = false
        /// The model voice questions run on (M5.3): "fast" (the smallest good local model; the
        /// agent's usual one when none is installed), "usual", or "provider/model".
        public var assistantModel = "fast"
        /// Tidy dictated text with the fast local model: fillers, punctuation, lists, the app's style (M2.2).
        public var cleanup = true
        /// Your style per app (bundle ID) or website (host); the built-in defaults fill the rest (M2.2).
        public var styles: [String: DictationStyle] = [:]
        /// Words written your way (M2.3).
        public var dictionary: [DictionaryEntry] = []
        /// Learn dictionary words from the corrections you make right after a dictation (M2.3).
        public var learnCorrections = true
        /// Every dictation also goes on the clipboard once it's typed, in case it didn't land where
        /// you meant (the user's ask, 2026-12-21). Never a password field's.
        public var copyAfterTyping = true
        /// Which speech model hears dictation (M1.9).
        public var speechModel = SpeechModelChoice.auto
        /// The languages you speak (B6), English first: Dictation's choices are built from them.
        /// Filled from the Mac's languages at first, plus what `language` already says you speak.
        public var spokenLanguages: [String] = DictationLanguages.newInstall()
        /// The "How you dictate" choice last picked (`DictationLanguages.Option.id`), so Hindi and
        /// Hinglish read as what you chose; `language` and `script` are what the recognizer uses.
        public var dictateIn: String?
        /// The style where no app or site has one of its own (B6): Clean (neutral) by default.
        public var defaultStyle = DictationStyle.neutral

        /// The language the recognizer is built for, after the speech model choice.
        public var recognizerLanguage: String { SpeechModelChoice.recognizerLanguage(speechModel, language: language) }

        /// A new install dictates in Mixed (M2.3: Hinglish said to the English-only model came out as
        /// nonsense, on English Macs too), and lists the languages Mixed hears, so what Dictation
        /// shows and what the recognizer does agree (B6, B7 reviews).
        public init(enabled: Bool = true, hotkey: Hotkey = .rightOption, mode: DictationMode = .auto, language: String = "auto", sounds: Bool = true) {
            self.enabled = enabled
            self.hotkey = hotkey
            self.mode = mode
            self.language = language
            self.sounds = sounds
        }

        /// "English", "Hinglish", "Hindi", "Gujlish", "Gujarati", "Mixed", "Automatic": the notch's
        /// language pill.
        public var languageLabel: String {
            // The way you chose (Spanish, Spanglish…) when it still matches the recognizer (B6 review).
            if dictateIn != nil, let option = DictationLanguages.current(spoken: spokenLanguages, language: language, chosen: dictateIn, script: script) {
                return option.title
            }
            return languageChoice.title
        }

        /// The language and how it's written, as one choice (the Language menu).
        public var languageChoice: LanguageChoice {
            get { LanguageChoice(language: language, script: script) }
            set {
                language = newValue.language
                if let script = newValue.script { self.script = script }
            }
        }

        /// What you speak and how it's typed, named the way people say it: Hinglish is Hindi and
        /// English mixed, typed in Roman letters as in chat; Gujlish the same for Gujarati. Mixed
        /// follows you between Hindi, Gujarati and English in one sentence.
        public enum LanguageChoice: String, CaseIterable, Sendable, Identifiable {
            case english, hinglish, hindi, gujlish, gujarati, mixed, automatic

            public var id: Self { self }

            public init(language: String, script: TranscriptScript) {
                switch (language, script) {
                case ("en", _): self = .english
                case ("hi", .roman): self = .hinglish
                case ("hi", .native): self = .hindi
                case ("gu", .roman): self = .gujlish
                case ("gu", .native): self = .gujarati
                case (_, .roman): self = .mixed
                case (_, .native): self = .automatic
                }
            }

            public var language: String {
                switch self {
                case .english: "en"
                case .hinglish, .hindi: "hi"
                case .gujlish, .gujarati: "gu"
                case .mixed, .automatic: "auto"
                }
            }

            /// Nil for English, which has one way to write it: the Hindi and Gujarati setting stays.
            public var script: TranscriptScript? {
                switch self {
                case .english: nil
                case .hinglish, .gujlish, .mixed: .roman
                case .hindi, .gujarati, .automatic: .native
                }
            }

            public var title: String {
                switch self {
                case .english: "English"
                case .hinglish: "Hinglish"
                case .hindi: "Hindi"
                case .gujlish: "Gujlish"
                case .gujarati: "Gujarati"
                case .mixed: "Mixed"
                case .automatic: "Automatic"
                }
            }

            /// One line under the menu: what you say, and how it's typed.
            public var detail: String {
                switch self {
                case .english: "English, typed as said."
                case .hinglish: "Hindi and English mixed, typed in Roman letters as in chat: \"kal meeting hai na\"."
                case .hindi: "Hindi, typed in Devanagari; English words stay in English."
                case .gujlish: "Gujarati and English mixed, typed in Roman letters as in chat: \"kale meeting che ne\"."
                case .gujarati: "Gujarati, typed in Gujarati script; English words stay in English."
                case .mixed: "Hindi, Gujarati and English as you switch between them, all in Roman letters."
                case .automatic: "Any language Mindora hears, each in its own script."
                }
            }
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = c.lenient(Bool.self, forKey: .enabled) ?? true
            hotkey = c.lenient(Hotkey.self, forKey: .hotkey) ?? .rightOption
            mode = c.lenient(DictationMode.self, forKey: .mode) ?? .auto
            language = c.lenient(String.self, forKey: .language).flatMap { Meetings.languages.contains($0) ? $0 : nil } ?? "auto"
            script = c.lenient(TranscriptScript.self, forKey: .script) ?? .roman
            sounds = c.lenient(Bool.self, forKey: .sounds) ?? true
            // A missing key keeps the default; an explicit null turns command mode off.
            if c.contains(.commandHotkey) {
                commandHotkey = (try? c.decodeNil(forKey: .commandHotkey)) == true ? nil : c.lenient(Hotkey.self, forKey: .commandHotkey)
            }
            voiceNoteHotkey = c.lenient(Hotkey.self, forKey: .voiceNoteHotkey)
            assistantHotkey = c.lenient(Hotkey.self, forKey: .assistantHotkey)
            wakeWord = c.lenient(Bool.self, forKey: .wakeWord) ?? false
            assistantModel = c.lenient(String.self, forKey: .assistantModel).flatMap { $0.isEmpty ? nil : $0 } ?? "fast"
            cleanup = c.lenient(Bool.self, forKey: .cleanup) ?? true
            styles = c.lenient([String: DictationStyle].self, forKey: .styles) ?? [:]
            dictionary = c.lenient([DictionaryEntry].self, forKey: .dictionary) ?? []
            learnCorrections = c.lenient(Bool.self, forKey: .learnCorrections) ?? true
            copyAfterTyping = c.lenient(Bool.self, forKey: .copyAfterTyping) ?? true
            speechModel = c.lenient(SpeechModelChoice.self, forKey: .speechModel) ?? .auto
            // Your languages (B6): the saved list, else the Mac's plus what the old setting implies.
            if let saved = c.lenient([String].self, forKey: .spokenLanguages), !saved.isEmpty {
                var list = (["en"] + saved.filter { $0 != "en" && DictationLanguages.language($0) != nil }).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                // English alone beside a Mixed recognizer would show "English only" while Mixed
                // dictates: the languages Mixed hears are added, so both agree (B9 review).
                if list == ["en"], language == "auto", script == .roman { list += ["hi", "gu"] }
                spokenLanguages = list
            } else {
                // Mixed (auto in Roman letters) is Hindi, Gujarati and English by name; Automatic and
                // English say nothing more than the Mac does (B7 review).
                var implied = DictationLanguages.fromMac()
                let named: [String] = language == "auto" ? (script == .roman ? ["hi", "gu"] : []) : [language]
                for code in named where code != "en" && !implied.contains(code) { implied.append(code) }
                spokenLanguages = implied
            }
            dictateIn = c.lenient(String.self, forKey: .dictateIn)
            defaultStyle = c.lenient(DictationStyle.self, forKey: .defaultStyle) ?? .neutral
        }

        /// Encodes `commandHotkey` as null when it's off, so turning it off survives a relaunch.
        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(enabled, forKey: .enabled)
            try c.encode(hotkey, forKey: .hotkey)
            try c.encode(mode, forKey: .mode)
            try c.encode(language, forKey: .language)
            try c.encode(script, forKey: .script)
            try c.encode(sounds, forKey: .sounds)
            if let commandHotkey { try c.encode(commandHotkey, forKey: .commandHotkey) } else { try c.encodeNil(forKey: .commandHotkey) }
            try c.encodeIfPresent(voiceNoteHotkey, forKey: .voiceNoteHotkey)
            try c.encodeIfPresent(assistantHotkey, forKey: .assistantHotkey)
            try c.encode(wakeWord, forKey: .wakeWord)
            try c.encode(assistantModel, forKey: .assistantModel)
            try c.encode(cleanup, forKey: .cleanup)
            try c.encode(styles, forKey: .styles)
            try c.encode(dictionary, forKey: .dictionary)
            try c.encode(learnCorrections, forKey: .learnCorrections)
            try c.encode(copyAfterTyping, forKey: .copyAfterTyping)
            try c.encode(speechModel, forKey: .speechModel)
            try c.encode(spokenLanguages, forKey: .spokenLanguages)
            try c.encodeIfPresent(dictateIn, forKey: .dictateIn)
            try c.encode(defaultStyle, forKey: .defaultStyle)
        }

        enum CodingKeys: String, CodingKey {
            case enabled, hotkey, mode, language, script, sounds, commandHotkey, voiceNoteHotkey, assistantHotkey, wakeWord, assistantModel, cleanup, styles, dictionary, learnCorrections, copyAfterTyping
            case speechModel
            case spokenLanguages, dictateIn, defaultStyle  // B6
        }
    }

    public var dictation = Dictation()

    /// Autocomplete (Phase 3): per-app rules and context limits (`Autocomplete/AutocompleteConfig.swift`).
    public var autocomplete = Autocomplete()

    /// The agent (Phase 4): policy, the daily-note log, the socket (`Agent/AgentConfig.swift`).
    public var agent = Agent()

    /// The knowledge index (M4.3, `Knowledge/KnowledgeConfig.swift`).
    public var knowledge = Knowledge()

    /// Today › Statistics (B4): when each feature's counts were last reset, by its raw value
    /// ("dictation"). Nothing counted before it shows.
    public var statisticsResets: [String: Date] = [:]

    /// Model quality (MQ1–MQ5, `Quality/QualityConfig.swift`).
    public var quality = Quality()

    /// Home › Power: follow the Mac's power plan, or always high or low (`Power/PowerMode.swift`).
    public struct Power: Codable, Sendable, Equatable {
        public var mode: PowerMode = .automatic

        public init(mode: PowerMode = .automatic) { self.mode = mode }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            mode = c.lenient(PowerMode.self, forKey: .mode) ?? .automatic
        }
    }

    public var power = Power()

    public init(vault: Vault = Vault(), models: Models = Models(), meetings: Meetings = Meetings(), shell: Shell = Shell()) {
        self.vault = vault
        self.models = models
        self.meetings = meetings
        self.shell = shell
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        vault = c.lenient(Vault.self, forKey: .vault) ?? Vault()
        models = c.lenient(Models.self, forKey: .models) ?? Models()
        meetings = c.lenient(Meetings.self, forKey: .meetings) ?? Meetings()
        shell = c.lenient(Shell.self, forKey: .shell) ?? Shell()
        mcp = c.lenient(MCP.self, forKey: .mcp) ?? MCP()
        dictation = c.lenient(Dictation.self, forKey: .dictation) ?? Dictation()
        autocomplete = c.lenient(Autocomplete.self, forKey: .autocomplete) ?? Autocomplete()
        agent = c.lenient(Agent.self, forKey: .agent) ?? Agent()
        knowledge = c.lenient(Knowledge.self, forKey: .knowledge) ?? Knowledge()
        statisticsResets = c.lenient([String: Date].self, forKey: .statisticsResets) ?? [:]
        quality = c.lenient(Quality.self, forKey: .quality) ?? Quality()
        power = c.lenient(Power.self, forKey: .power) ?? Power()
    }
}

extension KeyedDecodingContainer {
    /// The value, or nil when it's missing or can't be read: one bad hand edit
    /// shouldn't cost every other setting.
    fileprivate func lenient<T: Decodable>(_ type: T.Type, forKey key: Key) -> T? {
        try? decodeIfPresent(type, forKey: key)
    }
}

/// Loads, saves and announces changes to `config.json`.
public actor ConfigStore {
    public nonisolated let url: URL
    public private(set) var config: MindoraConfig
    private var watchers: [UUID: AsyncStream<MindoraConfig>.Continuation] = [:]
    /// False for `memoryOnly`: settings last until quit.
    private let persists: Bool

    /// Loads `url`. When there's no file yet, starts from `legacy()` (settings an older
    /// version kept elsewhere) or the defaults, and writes it. A file that's there but can't be
    /// read throws, rather than counting as missing and being overwritten (Q2).
    public init(url: URL, legacy: @Sendable () -> MindoraConfig? = { nil }) throws {
        self.url = url
        persists = true
        if FileManager.default.fileExists(atPath: url.path) {
            config = try JSONDecoder().decode(MindoraConfig.self, from: Data(contentsOf: url))
        } else {
            config = legacy() ?? MindoraConfig()
            try Self.write(config, to: url)
        }
    }

    private init(memoryOnly config: MindoraConfig, url: URL) {
        self.url = url
        self.config = config
        persists = false
    }

    /// Settings for this run only, when Mindora's folder can't be written (a full disk, say): the
    /// app runs instead of crashing at launch (Q2), and changes last until it quits.
    public static func memoryOnly(_ config: MindoraConfig = MindoraConfig(), url: URL) -> ConfigStore {
        ConfigStore(memoryOnly: config, url: url)
    }

    /// Changes, saves and announces the config. Returns the new value.
    @discardableResult
    public func update(_ change: @Sendable (inout MindoraConfig) -> Void) throws -> MindoraConfig {
        var updated = config
        change(&updated)
        guard updated != config else { return config }
        if persists { try Self.write(updated, to: url) }
        config = updated
        for watcher in watchers.values {
            watcher.yield(updated)
        }
        return updated
    }

    /// The current config, then every change.
    public func changes() -> AsyncStream<MindoraConfig> {
        let (stream, continuation) = AsyncStream.makeStream(of: MindoraConfig.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        watchers[id] = continuation
        continuation.yield(config)
        continuation.onTermination = { _ in
            Task { await self.removeWatcher(id) }
        }
        return stream
    }

    private func removeWatcher(_ id: UUID) {
        watchers[id] = nil
    }

    private static func write(_ config: MindoraConfig, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = try encoder.encode(config)
        if let existing = try? Data(contentsOf: url),
            let old = (try? JSONSerialization.jsonObject(with: existing)) as? [String: Any],
            let new = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        {
            let merged = keepingUnknownKeys(old, in: new, of: config)
            data = try JSONSerialization.data(withJSONObject: merged, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        }
        try data.write(to: url, options: .atomic)
    }

    /// `new` plus the keys of `old` this version doesn't have (Q5, R4 1.4): a newer Mindora's
    /// settings, or your own notes, were dropped by lenient decoding and erased by the next save.
    /// Keys are known by the properties of the value at each level, so a setting set to nothing
    /// (an absent optional) stays absent. Two levels: the sections and their settings.
    /// Keys older versions wrote that this one reads once and replaces (review fix): kept, the M0.2
    /// `server`/`model` pair brought a cleared preferred model back at every launch.
    static let retiredKeys: [String: Set<String>] = ["models": ["server", "model"]]

    static func keepingUnknownKeys(
        _ old: [String: Any], in new: [String: Any], of value: Any, depth: Int = 0, retired: Set<String> = []
    ) -> [String: Any] {
        let known = Dictionary(Mirror(reflecting: value).children.compactMap { child in child.label.map { ($0, child.value) } }) { first, _ in first }
        var result = new
        for (key, oldValue) in old where !retired.contains(key) {
            if let section = known[key] {
                if depth == 0, let oldSection = oldValue as? [String: Any], let newSection = new[key] as? [String: Any] {
                    result[key] = keepingUnknownKeys(oldSection, in: newSection, of: section, depth: 1, retired: retiredKeys[key] ?? [])
                }
            } else if result[key] == nil {
                result[key] = oldValue
            }
        }
        return result
    }
}

/// The live speech model for a job (M1.9): chosen by language, or always one of the two.
public enum SpeechModelChoice: String, Codable, Sendable, CaseIterable {
    /// Parakeet for English, Nemotron for everything else.
    case auto
    /// Parakeet, the English streaming model.
    case parakeet
    /// Nemotron, the multilingual model (Hindi, Gujarati, English and more).
    case nemotron

    public var displayName: String {
        switch self {
        case .auto: "Automatic"
        case .parakeet: "Parakeet (English)"
        case .nemotron: "Nemotron (multilingual)"
        }
    }

    /// The language code a recognizer is built for: Parakeet builds for "en"; Nemotron with
    /// English set detects the language ("auto"); Automatic keeps the language as it is.
    public static func recognizerLanguage(_ choice: SpeechModelChoice, language: String) -> String {
        switch choice {
        case .auto: language
        case .parakeet: "en"
        case .nemotron: language == "en" ? "auto" : language
        }
    }

    /// The model that will actually run for `language`.
    public func resolved(for language: String) -> SpeechModelChoice {
        self == .auto ? (language == "en" ? .parakeet : .nemotron) : self
    }
}
