import Foundation
import Synchronization

/// This Mac, as far as choosing an autocomplete model goes (read live by MindoraPlatform).
public struct MacSpecs: Sendable, Equatable {
    public var memoryBytes: Int64
    /// "Apple M5 Pro", "Intel(R) Core(TM) i7…"; nil when unknown.
    public var chip: String?
    /// Free space on the models folder's volume; nil when unknown.
    public var freeDiskBytes: Int64?
    /// nil when unknown (or a desktop).
    public var onBattery: Bool?

    public init(memoryBytes: Int64, chip: String? = nil, freeDiskBytes: Int64? = nil, onBattery: Bool? = nil) {
        self.memoryBytes = memoryBytes
        self.chip = chip
        self.freeDiskBytes = freeDiskBytes
        self.onBattery = onBattery
    }

    public var memoryGB: Int { Int((Double(memoryBytes) / 1_073_741_824).rounded()) }

    /// How fast the chip runs these models, roughly.
    public enum ChipClass: Int, Sendable, Comparable {
        /// Intel or unknown: no fast GPU to lean on.
        case basic
        /// Apple silicon, base chip (M1, M2…).
        case apple
        /// Apple silicon Pro, Max or Ultra: more memory bandwidth.
        case applePro

        public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    public var chipClass: ChipClass {
        guard let chip else {
            // Unknown: every arm64 Mac is Apple silicon, so never the Intel tier (Q4: the router's
            // Automatic built specs without a chip and ranked a 64 GB M5 Pro like an Intel Mac).
            #if arch(arm64)
            return .apple
            #else
            return .basic
            #endif
        }
        guard chip.lowercased().contains("apple") else { return .basic }
        let lower = chip.lowercased()
        return ["pro", "max", "ultra"].contains(where: { lower.contains(" \($0)") }) ? .applePro : .apple
    }

    /// "Apple M5 Pro, 64 GB".
    public var summary: String {
        [chip, "\(memoryGB) GB"].compactMap { $0 }.joined(separator: ", ")
    }
}

/// A model from the catalog, ranked for this Mac.
public struct ModelRecommendation: Sendable, Equatable, Identifiable {
    public var spec: AutocompleteModelSpec
    /// Fits this Mac's memory.
    public var fits: Bool
    /// Not enough free disk space to download it.
    public var lacksDisk: Bool
    /// One plain sentence: why it's ranked here.
    public var reason: String

    public var id: String { spec.id }
}

extension AutocompleteModels {
    /// Room to leave on the disk beside a download.
    static let diskHeadroom: Int64 = 1 << 30

    /// The catalog ranked for `specs`, best first. Pure: the same specs give the same list.
    ///
    /// - 24 GB or more on a Pro, Max or Ultra chip: Gemma 4 E4B, the best quality that still feels instant.
    /// - 12 GB or more (or 24 GB on a base chip): Gemma 4 E2B, the best balance.
    /// - 8 GB or more: Llama 3.2 3B; less: Gemma 3 1B. Intel Macs: the smallest first.
    /// - Models that need more memory than this Mac has go last, marked as not fitting; one that
    ///   doesn't fit on the disk is marked too (the UI says so instead of offering it).
    public static func ranked(for specs: MacSpecs) -> [ModelRecommendation] {
        let memory = specs.memoryGB
        let chip = specs.chipClass
        let top: String
        let topReason: String
        switch (chip, memory) {
        case (.basic, _):
            top = memory >= 8 ? "qwen3-1.7b" : "gemma-3-1b"
            topReason = "Without Apple silicon's graphics, a small model keeps suggestions quick."
        case (.applePro, 24...):
            top = "gemma-4-e4b"
            topReason = "The best quality that still feels instant, with plenty of memory to spare."
        case (_, 12...):
            top = "gemma-4-e2b"
            topReason = memory >= 24
                ? "Fast on this chip, and leaves memory free for your other apps."
                : "The best balance of speed and quality for \(memory) GB of memory."
        case (_, 8...):
            top = "llama-3.2-3b"
            topReason = "Quick, and light enough for \(memory) GB of memory."
        default:
            top = "gemma-3-1b"
            topReason = "The lightest, so your other apps keep their memory."
        }
        let order = [top] + recommended.map(\.id).filter { $0 != top }
        let ranked = order.compactMap(spec).map { spec -> ModelRecommendation in
            let fits = memory >= spec.minimumMemoryGB && !(chip == .basic && spec.bytes > 3 << 30)
            let lacksDisk = specs.freeDiskBytes.map { $0 < spec.bytes + diskHeadroom } ?? false
            let reason: String
            if spec.id == top {
                reason = topReason
            } else if !fits {
                reason = "Needs about \(spec.minimumMemoryGB) GB of memory; this Mac has \(memory) GB."
            } else {
                reason = spec.note
            }
            return ModelRecommendation(spec: spec, fits: fits, lacksDisk: lacksDisk, reason: reason)
        }
        // Fitting models first, in order; the rest after.
        return ranked.filter(\.fits) + ranked.filter { !$0.fits }
    }

    /// The installed model `ranked` likes best, by catalog family; nil when none matches.
    public static func bestInstalled(_ installed: [InstalledCompletionModel], specs: MacSpecs) -> InstalledCompletionModel? {
        for recommendation in ranked(for: specs) where recommendation.fits {
            if let model = installed.first(where: { $0.specID == recommendation.spec.id || family(of: $0) == recommendation.spec.id }) {
                return model
            }
        }
        return nil
    }

    /// Which catalog model an installed file is, by its name ("gemma-4-E2B-i1-Q4_K_M" → gemma-4-e2b,
    /// Ollama's "llama3.2:3b" → llama-3.2-3b), whatever quantization or folder.
    public static func family(of model: InstalledCompletionModel) -> String? {
        if let id = model.specID { return id }
        let name = (model.name + " " + URL(filePath: model.path).lastPathComponent).lowercased()
            .replacingOccurrences(of: "_", with: "-").replacingOccurrences(of: ":", with: "-").replacingOccurrences(of: " ", with: "-")
        let squashed = name.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: ".", with: "")
        let families: [(id: String, keys: [String])] = [
            ("gemma-4-e4b", ["gemma4e4b", "gemma-4-e4b"]),
            // The instruct file before the base family, which its name also contains.
            ("gemma-4-e2b-it", ["gemma4e2bit"]),
            ("gemma-4-e2b", ["gemma4e2b", "gemma-4-e2b"]),
            ("llama-3.2-3b", ["llama323b"]),
            ("qwen3-4b", ["qwen34b"]),
            ("gemma-3-4b", ["gemma34b"]),
            ("qwen3-1.7b", ["qwen317b"]),
            ("gemma-3-1b", ["gemma31b"]),
        ]
        for family in families where family.keys.contains(where: { squashed.contains($0.replacingOccurrences(of: "-", with: "")) }) {
            // "qwen34b" also appears in "qwen3.4b…" names that aren't Qwen3; good enough for a family hint.
            if family.id == "qwen3-4b", squashed.contains("qwen35") { continue }
            return family.id
        }
        return nil
    }

    /// A friendly name: the catalog's for a known family, else the file's own.
    public static func displayName(_ model: InstalledCompletionModel) -> String {
        family(of: model).flatMap { spec($0)?.name } ?? model.name
    }
}

extension MacSpecs {
    /// This Mac's chip, set once at launch by the app (the core can't read it), so choices made
    /// from the memory size alone rank models as the Models page does (Q4).
    public static var localChip: String? {
        get { localChipStore.withLock { $0 } }
        set { localChipStore.withLock { $0 = newValue } }
    }

    private static let localChipStore = Mutex<String?>(nil)
}
