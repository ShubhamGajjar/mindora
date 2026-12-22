import Foundation
import Testing

@testable import MindoraCore

@Suite struct JobModelRecommendationTests {
    static let gib: Int64 = 1 << 30

    static func mac(_ gb: Int64, chip: String? = "Apple M5 Pro", free: Int64? = nil, battery: Bool? = nil) -> MacSpecs {
        MacSpecs(memoryBytes: gb * gib, chip: chip, freeDiskBytes: free, onBattery: battery)
    }

    static func top(_ job: ModelJob, _ specs: MacSpecs) -> String? {
        JobModelRecommendations.top(for: job, specs: specs)?.candidate.ollamaName
    }

    @Test func tiersFollowMemory() {
        #expect(MachineTier(specs: Self.mac(8)) == .feather)
        #expect(MachineTier(specs: Self.mac(16)) == .light)
        #expect(MachineTier(specs: Self.mac(24)) == .standard)
        #expect(MachineTier(specs: Self.mac(32)) == .standard)
        #expect(MachineTier(specs: Self.mac(64)) == .max)
        #expect(MachineTier(specs: Self.mac(128)) == .max)
        // Intel counts one size smaller.
        #expect(MachineTier(specs: Self.mac(64, chip: "Intel(R) Core(TM) i9")) == .standard)
        #expect(MachineTier(specs: Self.mac(8, chip: nil)) == .feather)
    }

    @Test(arguments: [
        (Int64(64), "qwen3.6:35b-a3b"), (32, "gemma4:26b"), (16, "qwen3.5:9b"), (8, "qwen3.5:4b"),
    ])
    func chatAndSummariesGetTheBiggestThatFits(memory: Int64, expected: String) {
        #expect(Self.top(.chat, Self.mac(memory)) == expected)
        #expect(Self.top(.summary, Self.mac(memory)) == expected)
    }

    @Test(arguments: [Int64(8), 16, 32, 64])
    func cleanupGetsSmallFastModels(memory: Int64) {
        for job in [ModelJob.transcriptCleanup, .dictationCleanup] {
            let ranked = JobModelRecommendations.ranked(for: job, specs: Self.mac(memory))
            #expect(!ranked.isEmpty)
            // Nothing bigger than about 10 GB is ever offered for clean-up.
            #expect(ranked.allSatisfy { $0.candidate.downloadBytes < 10_000_000_000 })
        }
        #expect(Self.top(.dictationCleanup, Self.mac(memory)) == "llama3.2:3b")
    }

    @Test func transcriptCleanupPrefersMultilingualModels() {
        #expect(Self.top(.transcriptCleanup, Self.mac(64)) == "gemma4:e4b")
        #expect(Self.top(.transcriptCleanup, Self.mac(32)) == "gemma3:4b")
        #expect(Self.top(.transcriptCleanup, Self.mac(16)) == "gemma3:4b")
        #expect(Self.top(.transcriptCleanup, Self.mac(8)) == "gemma3:1b")
    }

    @Test func modelsThatDontFitGoLastWithAReason() {
        let ranked = JobModelRecommendations.ranked(for: .chat, specs: Self.mac(16))
        let firstMisfit = ranked.firstIndex { !$0.fits } ?? ranked.count
        #expect(ranked[firstMisfit...].allSatisfy { !$0.fits })
        #expect(ranked.prefix(firstMisfit).allSatisfy { $0.fits })
        let big = ranked.first { $0.candidate.ollamaName == "qwen3.6:35b-a3b" }
        #expect(big?.fits == false)
        #expect(big?.reason == "Needs about 48 GB of memory; this Mac has 16 GB.")
    }

    @Test func lowDiskMeansNotEnoughSpace() {
        // 20 GB free: the 23 GB model can't download; the 19 GB one can't either (headroom); 14 GB can.
        let specs = Self.mac(64, free: 20_000_000_000)
        let ranked = JobModelRecommendations.ranked(for: .chat, specs: specs)
        #expect(ranked.first { $0.candidate.ollamaName == "qwen3.6:35b-a3b" }?.lacksDisk == true)
        #expect(ranked.first { $0.candidate.ollamaName == "gemma4:26b" }?.lacksDisk == true)
        #expect(ranked.first { $0.candidate.ollamaName == "gpt-oss:20b" }?.lacksDisk == false)
        #expect(JobModelRecommendations.best(for: .chat, specs: specs)?.candidate.ollamaName == "gpt-oss:20b")
        // Still ranked first, so the page can say why it isn't offered.
        #expect(Self.top(.chat, specs) == "qwen3.6:35b-a3b")
        // Unknown free space doesn't block anything.
        #expect(JobModelRecommendations.ranked(for: .chat, specs: Self.mac(64)).allSatisfy { !$0.lacksDisk })
    }

    @Test func reasonsUseTheRealSpecs() {
        let reason = JobModelRecommendations.top(for: .chat, specs: Self.mac(64))?.reason ?? ""
        #expect(reason.contains("64 GB"))
        let intel = JobModelRecommendations.top(for: .chat, specs: Self.mac(32, chip: "Intel(R) Core(TM) i7"))
        #expect(intel?.candidate.ollamaName == "qwen3.5:9b")
        #expect(intel?.reason.contains("Apple silicon") == true)
        #expect(JobModelRecommendations.batteryNote(for: .chat, specs: Self.mac(16, battery: true)) != nil)
        #expect(JobModelRecommendations.batteryNote(for: .chat, specs: Self.mac(16, battery: false)) == nil)
        #expect(JobModelRecommendations.batteryNote(for: .dictationCleanup, specs: Self.mac(16, battery: true)) == nil)
    }

    @Test func noJargonInWhatThePageShows() {
        let banned = ["gguf", "q4", "quant", "token", "kv", "moe", "a3b", "parameter"]
        for job in ModelJob.allCases where !job.isSpeech {
            for memory in [Int64(8), 16, 32, 64] {
                for recommendation in JobModelRecommendations.ranked(for: job, specs: Self.mac(memory, battery: true)) {
                    let text = [recommendation.candidate.name, recommendation.candidate.blurb, recommendation.reason].joined(separator: " ").lowercased()
                    for word in banned { #expect(!text.contains(word), "\(word) in \(text)") }
                }
            }
        }
    }

    @Test func installedNamesMatchTheirModelInAnyApp() {
        let qwen = JobModelRecommendations.candidate("qwen3.6:35b-a3b")!
        #expect(JobModelRecommendations.matches("qwen3.6:35b-a3b", qwen))
        #expect(JobModelRecommendations.matches("qwen/qwen3.6-35b-a3b", qwen))
        #expect(!JobModelRecommendations.matches("qwen3.6:27b", qwen))
        let gemma = JobModelRecommendations.candidate("gemma4:26b")!
        #expect(JobModelRecommendations.matches("google/gemma-4-26b-a4b", gemma))
        let qwen3 = JobModelRecommendations.candidate("qwen3:4b")!
        #expect(!JobModelRecommendations.matches("qwen3.5:4b", qwen3))
        #expect(!JobModelRecommendations.matches("qwen3:14b", qwen3))
        #expect(JobModelRecommendations.candidate(matching: "llama3.2:3b")?.name == "Llama 3.2 Small")
        #expect(JobModelRecommendations.candidate(matching: "mistral-small") == nil)
    }

    @Test func automaticPicksTheBestInstalledModelForTheJob() {
        let installed = [
            ModelChoice(provider: .ollama, model: "llama3.2:3b"),
            ModelChoice(provider: .ollama, model: "gemma4:26b"),
            ModelChoice(provider: .lmStudio, model: "qwen/qwen3.6-35b-a3b"),
            ModelChoice(provider: .ollama, model: "nomic-embed-text"),
        ]
        #expect(JobModelRecommendations.automatic(for: .chat, installed: installed, specs: Self.mac(64))?.model == "qwen/qwen3.6-35b-a3b")
        // On 32 GB the large Qwen doesn't fit: Gemma 4 Large instead.
        #expect(JobModelRecommendations.automatic(for: .chat, installed: installed, specs: Self.mac(32))?.model == "gemma4:26b")
        // Clean-up takes the small fast one, never the big ones.
        #expect(JobModelRecommendations.automatic(for: .dictationCleanup, installed: installed, specs: Self.mac(64))?.model == "llama3.2:3b")
        #expect(JobModelRecommendations.automatic(for: .transcriptCleanup, installed: installed, specs: Self.mac(64))?.model == "llama3.2:3b")
        // Nothing from the job's list: nil, and the server's usual default takes over.
        #expect(JobModelRecommendations.automatic(for: .chat, installed: [ModelChoice(provider: .ollama, model: "mistral-small")], specs: Self.mac(64)) == nil)
        #expect(JobModelRecommendations.automaticModel(for: .chat, from: ["mistral-small"], memoryBytes: 64 * Self.gib) == "mistral-small")
        #expect(JobModelRecommendations.automaticModel(for: .dictation, from: ["gemma4:26b", "llama3.2:3b"], memoryBytes: 64 * Self.gib) == "llama3.2:3b")
        #expect(JobModelRecommendations.automaticModel(for: .test, from: ["gemma4:26b", "llama3.2:3b"], memoryBytes: 64 * Self.gib) == "gemma4:26b")
    }

    @Test func speechFollowsTheLanguage() {
        let mac = Self.mac(16, free: 100 * Self.gib)
        #expect(JobModelRecommendations.speech(language: "en", specs: mac).choice == .parakeet)
        #expect(JobModelRecommendations.speech(language: "hi", specs: mac).choice == .nemotron)
        #expect(JobModelRecommendations.speech(language: "gu", specs: mac).choice == .nemotron)
        #expect(JobModelRecommendations.speech(language: "auto", specs: mac).choice == .nemotron)
        #expect(JobModelRecommendations.speech(language: "hi", specs: mac).reason.contains("Hindi"))
        #expect(JobModelRecommendations.speech(language: "en", specs: mac).folder == "parakeet-unified-en-0.6b")
        #expect(JobModelRecommendations.speech(language: "en", specs: Self.mac(16, free: 1 * Self.gib)).lacksDisk)
        #expect(JobModelRecommendations.speechFolder(.auto, language: "hi") == "nemotron-multilingual")
    }

    @Test func everyOrderedModelIsInTheCatalog() {
        for job in ModelJob.allCases {
            for tier in MachineTier.allCases {
                for name in JobModelRecommendations.order(for: job, tier: tier) {
                    #expect(JobModelRecommendations.candidate(name) != nil, "\(name)")
                    #expect(JobModelRecommendations.pool(for: job).contains(name), "\(name) not in \(job)'s pool")
                }
            }
        }
    }
}
