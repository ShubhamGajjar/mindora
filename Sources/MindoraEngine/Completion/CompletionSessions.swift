import Foundation
import MindoraCore

/// Keeps one context per focused field and answers completions from it, reusing as much of the
/// field's KV cache as the new text allows (PLAN.md §8 "Engine"):
/// 1. typed exactly the start of the last suggestion: the rest comes back, nothing decoded;
/// 2. otherwise the longest common token prefix with the cache is kept, the rest of the cache is
///    removed, and only the new prompt tokens are decoded;
/// 3. then up to `maxTokens` tokens are generated greedily, stopping at a phrase boundary.
///
/// Token healing: when the text ends partway through a word ("notes fr"), its last token is left out
/// of the prompt and the first generated token must start with that token's text, so the model
/// finishes the word ("om yesterday") instead of treating "fr" as a whole word. It also keeps the
/// prompt's tokens the same while a word is typed, so the cache stays valid.
///
/// Not thread-safe: `CompletionService` calls it from its serial queue.
final class CompletionSessions {
    /// A newer request replaced the one running.
    struct Cancelled: Error {}

    /// Characters inside a word that a healed token can continue.
    private static let joiners: Set<Character> = ["'", "’", "-"]
    /// The fewest prompt tokens a context must leave room for beside the suggestion.
    static let minimumPromptBudget = 16

    let model: any CompletionLanguageModel
    let maxSessions: Int
    private var sessions: [String: Session] = [:]
    private var tick: UInt64 = 0

    private final class Session {
        let context: any CompletionContext
        /// Exactly what the context's KV cache holds, from position 0.
        var cached: [Int32] = []
        /// The text before the caret that `suggestion` was shown after, while it's still valid.
        var shownAfter: String?
        var suggestion = ""
        /// The preamble `suggestion` was made with: another one can't be consumed into.
        var preamble: String?
        var lastUsed: UInt64 = 0

        init(context: any CompletionContext) {
            self.context = context
        }
    }

    init(model: any CompletionLanguageModel, maxSessions: Int) {
        self.model = model
        self.maxSessions = max(1, maxSessions)
    }

    /// Fields with a context now.
    var count: Int { sessions.count }

    /// Tokens in a field's cache, for tests and diagnostics.
    func cachedTokens(_ id: String) -> [Int32]? { sessions[id]?.cached }

    /// Frees a field's context.
    func end(_ id: String) {
        sessions[id] = nil
    }

    /// Answers one completion. `isCancelled` is checked between decode steps; when it says a newer
    /// request is waiting, this throws `Cancelled`, leaving the cache consistent for the next one.
    func complete(_ request: CompletionRequest, isCancelled: () -> Bool) throws -> CompletionReply {
        let clock = ContinuousClock()
        let started = clock.now
        tick += 1
        var timings = CompletionTimings()
        func reply(_ text: String, _ reason: CompletionStopReason, alternatives: [String] = []) -> CompletionReply {
            timings.totalMilliseconds = started.duration(to: clock.now).inMilliseconds
            return CompletionReply(
                requestID: request.requestID, sessionID: request.sessionID, text: text, stopReason: reason, timings: timings,
                alternatives: alternatives)
        }

        // 1. Typed ahead into the last suggestion: no model needed.
        let preamble = Self.preamble(request.preamble)
        if let session = sessions[request.sessionID], let shownAfter = session.shownAfter, session.preamble == preamble,
           let rest = CompletionText.remainder(of: session.suggestion, shownAfter: shownAfter, now: request.textBeforeCaret) {
            session.shownAfter = request.textBeforeCaret
            session.suggestion = rest
            session.lastUsed = tick
            return reply(rest, .consumed)
        }

        let prompt = CompletionText.prompt(for: request.textBeforeCaret)
        guard prompt.text.contains(where: { !$0.isWhitespace }) else {
            sessions[request.sessionID]?.shownAfter = nil
            return reply("", .emptyPrompt)
        }
        let session = try session(for: request.sessionID, timings: &timings)
        session.shownAfter = nil
        session.suggestion = ""
        session.preamble = nil
        let maxTokens = min(max(1, request.maxTokens), 64)
        let budget = session.context.capacity - maxTokens - 2
        // Too small a context for any prompt beside the suggestion (review fix: a budget of 0 or less
        // used to mean no limit, decoding past n_ctx).
        guard budget >= Self.minimumPromptBudget else { return reply("", .contextFull) }
        // The preamble (M3.4) leads, with the BOS token, and the window never cuts it: it's the
        // stable start of the field's cache. At most half the budget, so the field keeps room.
        var head = model.addsBOS ? Array(model.tokenize("").prefix(1)) : []
        let headLimit = budget / 2
        if let chat = model.chatPrefix(instructions: preamble, limit: headLimit) {
            // An instruct model: a turn asking to continue, and its reply starts with the field (R5a).
            // Its instructions are cut from the front to fit; the turn's markers always stay.
            head = chat
        } else if let preamble {
            // Too long: cut from the front (review fix), keeping BOS, so the end stays: the newest
            // conversation lines and "My reply:", which the field's text follows.
            let tokens = model.tokenize(preamble)
            let bos = model.addsBOS ? 1 : 0
            head = tokens.count <= headLimit ? tokens : Array(tokens.prefix(bos)) + Array(tokens.suffix(max(0, headLimit - bos)))
        }
        var body = model.tokenize(prompt.text)
        if model.addsBOS, !body.isEmpty { body.removeFirst() }
        // The window's budget counts the field's tokens only; the preamble's come out of it.
        let bosCount = model.addsBOS ? 1 : 0
        var tokens = CompletionText.window(head + body, budget: budget - (head.count - bosCount), keep: head.count)
        guard tokens.count > head.count else { return reply("", .emptyPrompt) }
        var heal: [UInt8] = []
        // Mid-word means a letter, digit, apostrophe or hyphen last ("yesterday'" heals into "'s").
        // After a dropped space the word is finished: "the " mustn't heal into "there".
        if !prompt.droppedSpace, let last = prompt.text.last, last.isLetter || last.isNumber || Self.joiners.contains(last),
           tokens.count > head.count + 1 {
            heal = model.piece(tokens.removeLast())
        }
        let typedWord = heal.isEmpty ? "" : Self.trailingWord(prompt.text)
        // After a typed space (dropped from the prompt: the tokenizer puts it on the next word), the
        // first token must start with a space, which then comes off, as healing does for a word. A
        // reply starting with "," or "!" after "hello " used to be thrown away whole: no suggestion.
        if prompt.droppedSpace { heal = [0x20] }
        timings.promptTokens = tokens.count

        do {
            // 2. Keep what the cache shares with the prompt. The last prompt token is always decoded
            // again, because only a decode leaves logits to sample from.
            var keep = min(CompletionText.commonPrefixLength(session.cached, tokens), tokens.count - 1)
            if keep < session.cached.count {
                if session.context.removeTokens(from: keep) {
                    session.cached.removeSubrange(keep...)
                } else {
                    session.context.clear()
                    session.cached = []
                    keep = 0
                }
            }
            timings.reusedTokens = keep
            var position = keep
            while position < tokens.count {
                if isCancelled() { throw Cancelled() }
                let end = min(tokens.count, position + max(1, session.context.batchSize))
                try session.context.decode(tokens[position..<end], at: position)
                session.cached.append(contentsOf: tokens[position..<end])
                position = end
            }
            timings.decodedTokens = tokens.count - keep
            session.context.synchronize()
            let prefilled = clock.now
            timings.prefillMilliseconds = started.duration(to: prefilled).inMilliseconds

            // 3. Generate until a phrase boundary or the token limit.
            let result = try generate(
                in: session, healing: heal, spaceHealed: prompt.droppedSpace, maxTokens: maxTokens, rules: request.stop,
                bias: resolve(request.bias), typedWord: typedWord, timings: &timings, isCancelled: isCancelled)
            timings.generateMilliseconds = prefilled.duration(to: clock.now).inMilliseconds
            // The typed space was healed off already (above).
            let suggestion = result.text
            // A one-token answer is a warm-up's (review fix): kept as the suggestion, the next request
            // for the same text was answered from it, one word instead of a phrase.
            if maxTokens > 1 {
                session.shownAfter = request.textBeforeCaret
                session.suggestion = suggestion
                session.preamble = preamble
            }
            var seen: Set<String> = [suggestion]
            let alternatives = result.branches.sorted { $0.probability > $1.probability }.compactMap { branch -> String? in
                let text = branch.text
                guard text.contains(where: { !$0.isWhitespace }), seen.insert(text).inserted else { return nil }
                return text
            }
            return reply(suggestion, result.reason, alternatives: Array(alternatives.prefix(Self.alternativeLimit)))
        } catch let error as Cancelled {
            throw error
        } catch {
            // A failed decode may leave part of a batch in the cache: start this field over.
            session.context.clear()
            session.cached = []
            throw error
        }
    }

    /// - Parameter healing: the left-out last token's text, which the first token must start with.
    ///   It's part of what you typed, so it's taken off the suggestion.
    private func generate(
        in session: Session, healing: [UInt8], spaceHealed: Bool, maxTokens: Int, rules: CompletionStopRules, bias: ResolvedBias,
        typedWord: String, timings: inout CompletionTimings, isCancelled: () -> Bool
    ) throws -> (text: String, reason: CompletionStopReason, branches: [Branch]) {
        var branches: [Branch] = []
        let found = try generateText(
            in: session, healing: healing, spaceHealed: spaceHealed, maxTokens: maxTokens, rules: rules, bias: bias, typedWord: typedWord,
            timings: &timings, isCancelled: isCancelled, branches: &branches)
        return (found.text, found.reason, branches)
    }

    /// Tokens a healed step may take: those starting with what was typed, never one with a line break.
    private func healingCandidates(_ healing: [UInt8]) -> [Int32] {
        let candidates = model.tokens(startingWith: healing)
        return lineBreaks.isEmpty ? candidates : candidates.filter { !lineBreaks.contains($0) }
    }

    private lazy var lineBreaks = Set(model.lineBreakTokens)

    /// A token the model nearly chose: the suggestion's text up to that step, then that token.
    struct Branch {
        var text: String
        var probability: Double
    }

    /// Alternatives kept per step, at most, and in all.
    static let alternativesPerStep = 4
    static let alternativeLimit = 24
    /// Less likely than this, a token isn't worth offering.
    static let alternativeFloor = 0.02

    /// Records the tokens the model nearly chose at this step (raw logits; the one chosen left out).
    private func noteBranches(
        _ session: Session, chosen: Int32, generated bytes: [UInt8], healing: [UInt8], candidates: [Int32]?, into branches: inout [Branch]
    ) {
        for (token, probability) in session.context.topTokens(Self.alternativesPerStep + 1, among: candidates)
        where token != chosen && probability >= Self.alternativeFloor && !model.isEndOfGeneration(token) {
            var alternative = model.piece(token)
            if !healing.isEmpty { alternative = alternative.starts(with: healing) ? Array(alternative.dropFirst(healing.count)) : alternative }
            let text = CompletionText.decodeUTF8(bytes + alternative)
            guard !alternative.isEmpty, !text.contains("\n") else { continue }
            branches.append(Branch(text: text, probability: probability))
        }
    }

    /// - Parameter spaceHealed: `healing` is the space you typed, not part of a word: its token is the
    ///   first word's first, so it's the one the first-token gate judges (review fix).
    private func generateText(
        in session: Session, healing: [UInt8], spaceHealed: Bool, maxTokens: Int, rules: CompletionStopRules, bias: ResolvedBias,
        typedWord: String, timings: inout CompletionTimings, isCancelled: () -> Bool, branches: inout [Branch]
    ) throws -> (text: String, reason: CompletionStopReason) {
        let cutter = CompletionCutter(rules)
        var bytes: [UInt8] = []
        var generated = 0
        var healing = healing
        var gated = false
        while true {
            let token: Int32
            // The nudges for this step: the first token's, then those after the last word generated.
            var nudges = bias.isEmpty ? [:] : bias.forStep(generated: bytes, typedWord: typedWord)
            // The first freely chosen token never breaks the line: after "." or "," the model would
            // often end the paragraph, an empty suggestion. Its best same-line continuation instead.
            if !gated, healing.isEmpty { for token in model.lineBreakTokens { nudges[token] = -1_000 } }
            if healing.isEmpty {
                token = nudges.isEmpty ? session.context.sampleNext() : session.context.sampleNext(bias: nudges)
            } else {
                let candidates = healingCandidates(healing)
                if candidates.isEmpty {
                    token = nudges.isEmpty ? session.context.sampleNext() : session.context.sampleNext(bias: nudges)
                } else {
                    token = nudges.isEmpty
                        ? session.context.sampleNext(among: candidates) : session.context.sampleNext(among: candidates, bias: nudges)
                }
            }
            if model.isEndOfGeneration(token) {
                return (cutter.finish(CompletionText.decodeUTF8(bytes), reason: .endOfText), .endOfText)
            }
            if !healing.isEmpty {
                let candidates = healingCandidates(healing)
                noteBranches(session, chosen: token, generated: bytes, healing: healing, candidates: candidates.isEmpty ? nil : candidates, into: &branches)
            } else if generated < maxTokens {
                noteBranches(session, chosen: token, generated: bytes, healing: [], candidates: nil, into: &branches)
            }
            if spaceHealed, !healing.isEmpty, !gated {
                // After a typed space the healed token starts the first word: the first-token gate is
                // its, so at an open start a weak guess still says nothing.
                let probability = session.context.probability(of: token)
                timings.firstProbability = probability
                if let threshold = rules.minFirstProbability, let probability, probability < threshold { return ("", .lowConfidence) }
                gated = true
            }
            var piece = model.piece(token)
            if !healing.isEmpty {
                // The healed token: what you typed comes off, the rest of the word stays. It isn't counted.
                piece = piece.starts(with: healing) ? Array(piece.dropFirst(healing.count)) : piece
                healing = []
                bytes += piece
                if let cut = cutter.cut(CompletionText.decodeUTF8(bytes)) {
                    return cut
                }
                if session.cached.count >= session.context.capacity {
                    return (cutter.finish(CompletionText.decodeUTF8(bytes), reason: .contextFull), .contextFull)
                }
                if isCancelled() { throw Cancelled() }
                try session.context.decode([token][...], at: session.cached.count)
                session.cached.append(token)
                continue
            }
            // The confidence gate (R5a), on freely chosen tokens: the first decides whether to say
            // anything; a later unlikely one ends the suggestion at its last whole word.
            // The first one's probability is always recorded, for the trace, gated or not.
            let threshold = gated ? rules.minProbability : rules.minFirstProbability
            let probability = !gated || threshold != nil ? session.context.probability(of: token) : nil
            if !gated { timings.firstProbability = probability }
            if let threshold, let probability {
                if probability < threshold {
                    let next = CompletionText.decodeUTF8(piece).first
                    let startsNewWord = next.map { $0.isWhitespace || $0.isPunctuation || $0.isSymbol } ?? false
                    let text = cutter.finish(CompletionText.decodeUTF8(bytes), reason: .maxTokens, lastWordComplete: startsNewWord)
                    return (text, .lowConfidence)
                }
            }
            gated = true
            if generated == maxTokens {
                // A peek past the limit: a next token that starts with a space or punctuation means the last word was whole.
                let next = CompletionText.decodeUTF8(piece).first
                let startsNewWord = next.map { $0.isWhitespace || $0.isPunctuation || $0.isSymbol } ?? false
                return (cutter.finish(CompletionText.decodeUTF8(bytes), reason: .maxTokens, lastWordComplete: startsNewWord), .maxTokens)
            }
            bytes += piece
            generated += 1
            timings.generatedTokens = generated
            let text = CompletionText.decodeUTF8(bytes)
            if let cut = cutter.cut(text) {
                return cut
            }
            if generated == maxTokens, !(rules.wholeWords && (text.last.map { $0.isLetter || $0.isNumber } ?? false)) {
                return (cutter.finish(text, reason: .maxTokens), .maxTokens)  // No partial word to check: skip the peek.
            }
            if session.cached.count >= session.context.capacity {
                return (cutter.finish(text, reason: .contextFull), .contextFull)
            }
            if isCancelled() { throw Cancelled() }
            try session.context.decode([token][...], at: session.cached.count)
            session.cached.append(token)
        }
    }

    /// The request's preamble, or nil when there's none (M3.4). It ends with a blank line, so the
    /// field's text starts on a line of its own.
    static func preamble(_ text: String?) -> String? {
        guard let text, text.contains(where: { !$0.isWhitespace }) else { return nil }
        return text.hasSuffix("\n\n") ? text : text.trimmingCharacters(in: .newlines) + "\n\n"
    }

    /// The word fragment the text ends with ("see you tomor" → "tomor").
    static func trailingWord(_ text: String) -> String {
        String(text.reversed().prefix { $0.isLetter || $0.isNumber || joiners.contains($0) }.reversed())
    }

    /// Word-choice nudges by token (M3.4): each entry's text maps to its first token. Clamped to
    /// `CompletionBias.engineLimit` and `engineMaxEntries`, whatever was sent.
    struct ResolvedBias {
        var first: [Int32: Float] = [:]
        var after: [String: [Int32: Float]] = [:]

        var isEmpty: Bool { first.isEmpty && after.isEmpty }

        /// The nudges for the next token, given the bytes generated so far.
        /// - Parameter typedWord: the partial word before the caret that the first token finishes, so
        ///   the word it makes is looked up whole ("mee" + "ting").
        func forStep(generated: [UInt8], typedWord: String = "") -> [Int32: Float] {
            if generated.isEmpty { return first }
            guard let word = Self.lastWord(typedWord + CompletionText.decodeUTF8(generated)) else { return [:] }
            return after[word] ?? [:]
        }

        /// The same splitter as the counts' (review fix: "follow-up" is one word on both sides).
        static func lastWord(_ text: String) -> String? {
            WordCounts.lastWord(text)
        }
    }

    func resolve(_ entries: [CompletionBias]) -> ResolvedBias {
        var resolved = ResolvedBias()
        for entry in entries.prefix(CompletionBias.engineMaxEntries) where entry.logit.isFinite && entry.logit != 0 {
            var tokens = model.tokenize(entry.text)
            if model.addsBOS, !tokens.isEmpty { tokens.removeFirst() }
            guard let token = tokens.first else { continue }
            let logit = min(max(entry.logit, -CompletionBias.engineLimit), CompletionBias.engineLimit)
            if let after = entry.after {
                resolved.after[after.lowercased(), default: [:]][token] = max(resolved.after[after.lowercased()]?[token] ?? 0, logit)
            } else {
                resolved.first[token] = max(resolved.first[token] ?? 0, logit)
            }
        }
        return resolved
    }

    private func session(for id: String, timings: inout CompletionTimings) throws -> Session {
        if let session = sessions[id] {
            session.lastUsed = tick
            return session
        }
        while sessions.count >= maxSessions, let oldest = sessions.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            sessions[oldest] = nil  // Frees its context and KV cache.
        }
        let session = Session(context: try model.makeContext())
        session.lastUsed = tick
        sessions[id] = session
        timings.newContext = true
        return session
    }
}
