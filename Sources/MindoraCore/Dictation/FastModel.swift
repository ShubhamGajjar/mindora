import Foundation

/// Picks dictation's fast model (M2.2): the smallest chat model the local servers offer, read from
/// its name (e2b, 1b–4b, mini, small, tiny), so tidying a sentence takes a fraction of a second.
/// The pick is kept for a minute (ten seconds when there's none, so a server started meanwhile is
/// noticed). Requests name it as their model; with none, they go out without one and the router
/// makes its usual local pick. The router stays in charge: it still checks a named model is allowed.
public actor FastModelChooser {
    public typealias Servers = @Sendable () async -> [ProviderStatus]

    private let servers: Servers
    private let lifetime: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private var cached: (choice: ModelChoice?, at: ContinuousClock.Instant)?
    private var pending: Task<ModelChoice?, Never>?

    /// `servers`: the local backends and their models; cloud ones are ignored.
    public init(
        lifetime: Duration = .seconds(60), now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        servers: @escaping Servers
    ) {
        self.servers = servers
        self.lifetime = lifetime
        self.now = now
    }

    /// The local servers your config lists (LM Studio, Ollama, local custom ones), the same set the
    /// router's local candidates come from; the cloud is never contacted.
    public init(config: ConfigStore, lifetime: Duration = .seconds(60)) {
        self.init(lifetime: lifetime) { await LoadedModels.localServers(config.config.models) }
    }

    /// The fast model now, or nil to leave the choice to the router.
    public func choice() async -> ModelChoice? {
        if let cached, now() - cached.at < (cached.choice == nil ? min(lifetime, .seconds(10)) : lifetime) {
            return cached.choice
        }
        if let pending { return await pending.value }
        let servers = servers
        let task = Task { Self.pick(from: await servers()) }
        pending = task
        let choice = await task.value
        pending = nil
        cached = (choice, now())
        return choice
    }

    /// The pick didn't answer: look again next time.
    public func forget() {
        cached = nil
    }

    // MARK: Choosing

    /// The smallest usable chat model on a reachable local server. Models of 1.5–4B come first,
    /// smallest first; then 1B-class ones, which are barely faster and follow a prompt less well;
    /// then ones only called mini, small or tiny. On a tie, MLX builds (faster on Apple silicon),
    /// then the servers' order (LM Studio, Ollama, custom).
    public static func pick(from servers: [ProviderStatus]) -> ModelChoice? {
        var best: (rank: (Int, Double, Int, Int), choice: ModelChoice)?
        for (index, server) in servers.enumerated() where server.kind == .local && server.allowed && server.reachable {
            for model in server.models {
                guard let size = smallSize(model) else { continue }
                let tier = size.keyword ? 2 : size.billions < 1.5 ? 1 : 0
                let rank = (tier, size.billions, model.lowercased().contains("mlx") ? 0 : 1, index)
                if best == nil || rank < best!.rank {
                    best = (rank, ModelChoice(provider: server.id, model: model))
                }
            }
        }
        return best?.choice
    }

    /// Kinds that aren't for writing prose: embeddings, rerankers, safety classifiers, coding,
    /// speech, vision-only, base (untuned) and always-thinking models.
    static let unsuitable = [
        "embed", "rerank", "guard", "shield", "coder", "coding", "whisper", "tts", "ocr", "vision", "distill", "thinking",
        "stral-small",  // Mistral Small and its kin are 22–24B.
    ]
    static let unsuitableWords: Set<String> = ["base", "pt", "vl", "r1", "math", "audio"]

    /// A small chat model's size in billions, or nil when it isn't one (too big, unknown, not for chat).
    static func smallSize(_ model: String) -> (billions: Double, keyword: Bool)? {
        let lower = model.lowercased()
        guard ModelDiscovery.role(name: model) == .chat, !unsuitable.contains(where: { lower.contains($0) }) else { return nil }
        let words = words(lower)
        guard !words.contains(where: { unsuitableWords.contains($0) }) else { return nil }
        if let billions = parameters(in: model) {
            return (1...4.05).contains(billions) ? (billions, false) : nil
        }
        if let rank = ["tiny", "mini", "small"].firstIndex(where: { words.contains($0) }) {
            return (3.9 + Double(rank) * 0.01, true)
        }
        return nil
    }

    /// A model's size in billions of parameters, read from its name: "gemma4:e2b" 2 (Gemma's
    /// effective size), "llama3.2:3b" 3, "gemma-3-270m" 0.27, "mixtral:8x7b" 56. For a mixture of
    /// experts, its total: "qwen3:30b-a3b" is 30.
    public static func parameters(in model: String) -> Double? {
        for word in words(model.lowercased()) {
            if word.hasSuffix("b"), let value = number(word.dropLast(), allowingE: true) { return value }
            if word.hasSuffix("m"), let value = number(word.dropLast(), allowingE: false), value >= 10 { return value / 1_000 }
            if word.hasSuffix("b"), let x = word.firstIndex(of: "x"), let experts = Double(word[..<x]),
                let each = Double(word[word.index(after: x)...].dropLast())
            {
                return experts * each
            }
        }
        return nil
    }

    /// "2", "0.8", or Gemma's "e2"; not "a3" (active parameters) or "q4".
    private static func number(_ text: Substring, allowingE: Bool) -> Double? {
        var digits = text
        if allowingE, digits.first == "e" { digits = digits.dropFirst() }
        guard let first = digits.first, first.isNumber else { return nil }
        return Double(digits)
    }

    /// The name split at anything but letters, digits and dots: "gemma4:e2b-mlx" → gemma4, e2b, mlx.
    private static func words(_ lower: String) -> [String] {
        lower.split { !($0.isLetter || $0.isNumber || $0 == ".") }.map(String.init)
    }
}
