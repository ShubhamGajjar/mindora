import Foundation

// Which model suits each job on the Models page, worked out from this Mac's specs (`MacSpecs`,
// read live by MindoraPlatform's `MacSpecsReader`). Pure: the same specs give the same answer.
// Autocomplete has its own catalog in `Autocomplete/ModelRecommendation.swift`; `MacSpecs` is shared.

/// A job on the Models page that a model does.
public enum ModelJob: String, Sendable, CaseIterable {
    case chat, summary, transcriptCleanup, dictationCleanup
    case meetingSpeech, dictationSpeech

    /// The text job for a router purpose; nil for purposes with no picker (`test`).
    public init?(purpose: ChatPurpose) {
        switch purpose {
        case .chat: self = .chat
        case .summary: self = .summary
        case .transcript: self = .transcriptCleanup
        case .dictation: self = .dictationCleanup
        case .test: return nil
        }
    }

    public var isCleanup: Bool { self == .transcriptCleanup || self == .dictationCleanup }
    public var isSpeech: Bool { self == .meetingSpeech || self == .dictationSpeech }
}

/// How much this Mac can run, from its memory (PLAN.md §5.3). Intel Macs count one size smaller.
public enum MachineTier: Int, Sendable, Comparable, CaseIterable {
    /// 8 GB.
    case feather
    /// 16 GB.
    case light
    /// 32 GB.
    case standard
    /// 64 GB or more.
    case max

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    public init(specs: MacSpecs) {
        let memory = specs.memoryGB
        var tier: MachineTier = switch memory {
        case ..<12: .feather
        case ..<24: .light
        case ..<48: .standard
        default: .max
        }
        if specs.chipClass == .basic, tier > .feather { tier = MachineTier(rawValue: tier.rawValue - 1) ?? .feather }
        self = tier
    }
}

/// A text model Mindora can download through Ollama, described without jargon.
public struct TextModelCandidate: Sendable, Equatable, Identifiable {
    public enum Speed: String, Sendable {
        case faster, balanced, betterQuality

        public var label: String {
            switch self {
            case .faster: "Faster"
            case .balanced: "Balanced"
            case .betterQuality: "Better quality"
            }
        }
    }

    /// Ollama's name, as `ollama pull` takes it ("qwen3.6:35b-a3b").
    public var ollamaName: String
    /// "Qwen 3.6 Large".
    public var name: String
    /// About how much it downloads (Ollama's listed size).
    public var downloadBytes: Int64
    /// Memory this Mac needs to run it comfortably beside other apps.
    public var minimumMemoryGB: Int
    /// One plain sentence on what it's good at.
    public var blurb: String
    public var speed: Speed
    /// Letters and digits only, matched inside an installed model's squashed name, so Ollama's
    /// "gemma4:26b" and LM Studio's "google/gemma-4-26b-a4b" both count as Gemma 4 Large.
    public var keys: [String]

    public var id: String { ollamaName }

    /// "Needs about 48 GB of memory".
    public var memoryText: String { "Needs about \(minimumMemoryGB) GB of memory" }
}

/// One candidate ranked for a job on this Mac.
public struct JobRecommendation: Sendable, Equatable, Identifiable {
    public var candidate: TextModelCandidate
    /// Runs comfortably in this Mac's memory.
    public var fits: Bool
    /// Not enough free disk space to download it.
    public var lacksDisk: Bool
    /// One plain sentence: why it's ranked here.
    public var reason: String

    public var id: String { candidate.id }
}

/// The speech model to suggest for a language.
public struct SpeechRecommendation: Sendable, Equatable {
    /// `.parakeet` or `.nemotron`, never `.auto`.
    public var choice: SpeechModelChoice
    /// Its folder in `SpeechModelCatalog`.
    public var folder: String
    public var downloadBytes: Int64
    public var lacksDisk: Bool
    public var reason: String
}

public enum JobModelRecommendations {
    private static let gb: Int64 = 1_000_000_000
    /// Room to leave on the disk beside a download.
    public static let diskHeadroom: Int64 = 2 * 1_000_000_000

    /// Every text model offered for download (Ollama library names checked on ollama.com, Dec 2026).
    public static let catalog: [TextModelCandidate] = [
        TextModelCandidate(
            ollamaName: "qwen3.6:35b-a3b", name: "Qwen 3.6 Large", downloadBytes: 23 * gb, minimumMemoryGB: 48,
            blurb: "The most capable: thinks through long meetings and hard questions.", speed: .betterQuality, keys: ["qwen3635b"]),
        TextModelCandidate(
            ollamaName: "gemma4:26b", name: "Gemma 4 Large", downloadBytes: 19 * gb, minimumMemoryGB: 32,
            blurb: "Great quality, and quick for its size.", speed: .betterQuality, keys: ["gemma426b"]),
        TextModelCandidate(
            ollamaName: "gpt-oss:20b", name: "GPT-OSS Medium", downloadBytes: 14 * gb, minimumMemoryGB: 24,
            blurb: "Good at reasoning, and a little lighter.", speed: .balanced, keys: ["gptoss20b"]),
        TextModelCandidate(
            ollamaName: "qwen3.5:9b", name: "Qwen 3.5 Medium", downloadBytes: 7_600_000_000, minimumMemoryGB: 16,
            blurb: "Solid answers without filling a 16 GB Mac.", speed: .balanced, keys: ["qwen359b"]),
        TextModelCandidate(
            ollamaName: "gemma4:e4b", name: "Gemma 4 Small", downloadBytes: 9_500_000_000, minimumMemoryGB: 12,
            blurb: "Light and capable, and understands many languages.", speed: .faster, keys: ["gemma4e4b"]),
        TextModelCandidate(
            ollamaName: "qwen3.5:4b", name: "Qwen 3.5 Small", downloadBytes: 4 * gb, minimumMemoryGB: 8,
            blurb: "Small enough for an 8 GB Mac, still thoughtful.", speed: .faster, keys: ["qwen354b"]),
        TextModelCandidate(
            ollamaName: "llama3.2:3b", name: "Llama 3.2 Small", downloadBytes: 2 * gb, minimumMemoryGB: 8,
            blurb: "Very fast: tidies text in a blink.", speed: .faster, keys: ["llama323b"]),
        TextModelCandidate(
            ollamaName: "qwen3:4b", name: "Qwen 3 Small", downloadBytes: 2_500_000_000, minimumMemoryGB: 8,
            blurb: "Fast, and careful with punctuation.", speed: .faster, keys: ["qwen34b"]),
        TextModelCandidate(
            ollamaName: "gemma3:4b", name: "Gemma 3 Small", downloadBytes: 3_400_000_000, minimumMemoryGB: 8,
            blurb: "Fast, and good with Hindi and Gujarati.", speed: .faster, keys: ["gemma34b"]),
        TextModelCandidate(
            ollamaName: "qwen3:1.7b", name: "Qwen 3 Tiny", downloadBytes: 1_400_000_000, minimumMemoryGB: 4,
            blurb: "The lightest that still writes well.", speed: .faster, keys: ["qwen317b"]),
        TextModelCandidate(
            ollamaName: "gemma3:1b", name: "Gemma 3 Tiny", downloadBytes: 810_000_000, minimumMemoryGB: 4,
            blurb: "Tiny and quick, for Macs with little memory.", speed: .faster, keys: ["gemma31b"]),
    ]

    public static func candidate(_ ollamaName: String) -> TextModelCandidate? { catalog.first { $0.ollamaName == ollamaName } }

    /// The models a job may use, in the order this tier prefers them.
    static func order(for job: ModelJob, tier: MachineTier) -> [String] {
        switch (job, tier) {
        case (.chat, .max), (.summary, .max): ["qwen3.6:35b-a3b", "gemma4:26b", "gpt-oss:20b"]
        case (.chat, .standard), (.summary, .standard): ["gemma4:26b", "gpt-oss:20b", "qwen3.5:9b"]
        case (.chat, .light), (.summary, .light): ["qwen3.5:9b", "gemma4:e4b", "qwen3.5:4b"]
        case (.chat, .feather), (.summary, .feather): ["qwen3.5:4b", "llama3.2:3b", "gemma3:4b"]
        case (.transcriptCleanup, .max): ["gemma4:e4b", "gemma3:4b", "qwen3:4b"]
        case (.transcriptCleanup, .standard): ["gemma3:4b", "gemma4:e4b", "qwen3:4b"]
        case (.transcriptCleanup, .light): ["gemma3:4b", "qwen3:4b", "llama3.2:3b"]
        case (.transcriptCleanup, .feather): ["gemma3:1b", "qwen3:1.7b", "llama3.2:3b"]
        case (.dictationCleanup, .feather): ["llama3.2:3b", "qwen3:1.7b", "gemma3:1b"]
        case (.dictationCleanup, _): ["llama3.2:3b", "qwen3:4b", "gemma3:4b"]
        case (.meetingSpeech, _), (.dictationSpeech, _): []
        }
    }

    /// Every model a job may use, before ranking: big general models for chat and summaries,
    /// small fast ones for clean-up.
    static func pool(for job: ModelJob) -> [String] {
        switch job {
        case .chat, .summary: ["qwen3.6:35b-a3b", "gemma4:26b", "gpt-oss:20b", "qwen3.5:9b", "gemma4:e4b", "qwen3.5:4b", "llama3.2:3b", "gemma3:4b"]
        case .transcriptCleanup: ["gemma4:e4b", "gemma3:4b", "qwen3:4b", "llama3.2:3b", "qwen3:1.7b", "gemma3:1b"]
        case .dictationCleanup: ["llama3.2:3b", "qwen3:4b", "gemma3:4b", "qwen3:1.7b", "gemma3:1b"]
        case .meetingSpeech, .dictationSpeech: []
        }
    }

    /// The job's models ranked for `specs`, best first: this tier's picks, then the rest of the
    /// job's models; ones that don't fit in memory go last, marked. One that doesn't fit on the
    /// disk is marked too, so the page says "not enough space" instead of offering it.
    public static func ranked(for job: ModelJob, specs: MacSpecs) -> [JobRecommendation] {
        let tier = MachineTier(specs: specs)
        let preferred = order(for: job, tier: tier)
        let rest = pool(for: job).filter { !preferred.contains($0) }
        let memory = specs.memoryGB
        let all = (preferred + rest).compactMap { candidate($0) }.map { candidate -> JobRecommendation in
            let fits = memory >= candidate.minimumMemoryGB
            let lacksDisk = specs.freeDiskBytes.map { $0 < candidate.downloadBytes + diskHeadroom } ?? false
            let reason: String
            if !fits {
                reason = "\(candidate.memoryText); this Mac has \(memory) GB."
            } else if candidate.ollamaName == preferred.first {
                reason = topReason(job: job, tier: tier, specs: specs)
            } else {
                reason = candidate.blurb
            }
            return JobRecommendation(candidate: candidate, fits: fits, lacksDisk: lacksDisk, reason: reason)
        }
        return all.filter(\.fits) + all.filter { !$0.fits }
    }

    /// The first ranked model that fits in memory and on the disk; nil when none does.
    public static func best(for job: ModelJob, specs: MacSpecs) -> JobRecommendation? {
        ranked(for: job, specs: specs).first { $0.fits && !$0.lacksDisk }
    }

    /// Ranked first, ignoring the disk (what to show when it's already installed).
    public static func top(for job: ModelJob, specs: MacSpecs) -> JobRecommendation? {
        ranked(for: job, specs: specs).first { $0.fits }
    }

    private static func topReason(job: ModelJob, tier: MachineTier, specs: MacSpecs) -> String {
        let memory = specs.memoryGB
        var reason: String = switch (job, tier) {
        case (.chat, .max), (.summary, .max):
            "With \(memory) GB of memory, this Mac can run the most capable model and keep your other apps smooth."
        case (.chat, .standard), (.summary, .standard):
            "The best quality that fits comfortably in \(memory) GB of memory."
        case (.chat, .light), (.summary, .light):
            "A good balance of quality and speed for \(memory) GB of memory."
        case (.chat, .feather), (.summary, .feather):
            "Small enough to run beside your other apps in \(memory) GB of memory."
        case (.transcriptCleanup, _):
            "Small and fast, and handles Hindi and Gujarati well: clean-up needs speed more than size."
        case (.dictationCleanup, _):
            "Clean-up needs speed more than size: this one tidies your words almost instantly."
        case (.meetingSpeech, _), (.dictationSpeech, _):
            ""
        }
        if specs.chipClass == .basic { reason += " Without Apple silicon, a smaller model keeps things responsive." }
        return reason
    }

    /// A line to add while the Mac runs on battery; nil otherwise.
    public static func batteryNote(for job: ModelJob, specs: MacSpecs) -> String? {
        guard specs.onBattery == true, job == .chat || job == .summary else { return nil }
        return "On battery: bigger models use more power."
    }

    // MARK: - Installed models

    /// Lowercase letters and digits only: "google/gemma-4-26b-a4b" → "googlegemma426ba4b".
    static func squashed(_ name: String) -> String {
        String(name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// Whether an installed model (an Ollama name or an LM Studio key) is this candidate, in any size variant.
    public static func matches(_ installed: String, _ candidate: TextModelCandidate) -> Bool {
        let name = squashed(installed)
        return candidate.keys.contains { name.contains($0) }
    }

    /// The catalog model an installed one is; nil for anything else.
    public static func candidate(matching installed: String) -> TextModelCandidate? {
        catalog.first { matches(installed, $0) }
    }

    /// Embedding and coding models answer chats badly.
    static func isGeneral(_ name: String) -> Bool {
        let lower = name.lowercased()
        return !lower.contains("embed") && !lower.contains("coding") && !lower.contains("coder")
    }

    /// Automatic for a job among installed `choices`: the best-ranked model that fits this Mac;
    /// nil when none of them is in the job's list.
    public static func automatic(for job: ModelJob, installed choices: [ModelChoice], specs: MacSpecs) -> ModelChoice? {
        let usable = choices.filter { isGeneral($0.model) }
        for recommendation in ranked(for: job, specs: specs) where recommendation.fits {
            if let match = usable.first(where: { matches($0.model, recommendation.candidate) }) { return match }
        }
        return nil
    }

    /// The model one server's Automatic uses for `purpose`: the best-ranked installed model for
    /// the job, else `ChatClient.preferredModel` (the router and the Models page both use this).
    public static func automaticModel(for purpose: ChatPurpose, from models: [String], memoryBytes: Int64) -> String? {
        if let job = ModelJob(purpose: purpose) {
            let choices = models.map { ModelChoice(provider: .ollama, model: $0) }
            if let match = automatic(for: job, installed: choices, specs: MacSpecs(memoryBytes: memoryBytes, chip: MacSpecs.localChip)) {
                return match.model
            }
        }
        return ChatClient.preferredModel(from: models)
    }

    // MARK: - Speech

    /// Parakeet for English, Nemotron for Hindi, Gujarati or detecting the language.
    public static func speech(language: String, specs: MacSpecs) -> SpeechRecommendation {
        let choice: SpeechModelChoice = language == "en" ? .parakeet : .nemotron
        let folder = choice == .parakeet ? "parakeet-unified-en-0.6b" : "nemotron-multilingual"
        let bytes = SpeechModelCatalog.spec(folder)?.downloadBytes ?? 600_000_000
        var reason: String = switch language {
        case "en": "Made for English, and the quickest to show your words."
        case "hi": "Understands Hindi, with English mixed in."
        case "gu": "Understands Gujarati, with English mixed in."
        default: "Works out the language as you speak, across Hindi, Gujarati, English and more."
        }
        if specs.chipClass == .basic { reason += " Speech runs slower on Macs without Apple silicon." }
        let lacksDisk = specs.freeDiskBytes.map { $0 < bytes + diskHeadroom } ?? false
        return SpeechRecommendation(choice: choice, folder: folder, downloadBytes: bytes, lacksDisk: lacksDisk, reason: reason)
    }

    /// The speech folder a choice runs, for `language`.
    public static func speechFolder(_ choice: SpeechModelChoice, language: String) -> String {
        choice.resolved(for: language) == .parakeet ? "parakeet-unified-en-0.6b" : "nemotron-multilingual"
    }
}
