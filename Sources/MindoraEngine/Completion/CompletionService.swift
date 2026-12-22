import Dispatch
import Foundation
import MindoraCore
import Synchronization

/// The helper's completion engine (M3.1): one model, a context per focused field, and the rule that
/// the newest keystroke wins. Model calls block, so they run one at a time on a serial queue of their
/// own, never on Swift's shared threads; everything about the model is touched only there.
///
/// Cancelling: each request carries a rising id. One that arrives while an older one is queued or
/// running makes the older one stop at its next decode step (a token, or a batch of prompt tokens)
/// and answer `.cancelled`; `.cancelCompletions(through:)` does the same without a new request.
public final class CompletionService: Sendable {
    public typealias Loader = @Sendable (CompletionModelLoad) throws -> any CompletionLanguageModel

    private let loader: Loader
    private let queue = DispatchQueue(label: "dev.mindora.engine.completion", qos: .userInteractive)
    private let confined = Confined()
    private let ids = Mutex(RequestIDs())

    /// Which completions are still wanted, per client scope (the id's high 32 bits): one client's
    /// requests never make another's look old. Read from the queue while a request runs.
    struct RequestIDs {
        struct Scope {
            var newest: UInt64 = 0
            var cancelledThrough: UInt64 = 0
            var used: UInt64 = 0
        }

        var scopes: [UInt32: Scope] = [:]
        private var uses: UInt64 = 0
        /// Scopes kept; the least recently used goes first (clients come and go over the helper's life).
        static let keep = 16

        func isStale(_ id: UInt64) -> Bool {
            guard let scope = scopes[CompletionRequest.scope(of: id)] else { return false }
            return id < scope.newest || id <= scope.cancelledThrough
        }

        mutating func arrived(_ id: UInt64) {
            update(id) { $0.newest = max($0.newest, id) }
        }

        mutating func cancel(through id: UInt64) {
            update(id) { $0.cancelledThrough = max($0.cancelledThrough, id) }
        }

        private mutating func update(_ id: UInt64, _ change: (inout Scope) -> Void) {
            uses += 1
            let key = CompletionRequest.scope(of: id)
            var scope = scopes[key] ?? Scope()
            change(&scope)
            scope.used = uses
            scopes[key] = scope
            if scopes.count > Self.keep, let oldest = scopes.min(by: { $0.value.used < $1.value.used })?.key {
                scopes[oldest] = nil
            }
        }
    }

    /// State that only the queue touches.
    private final class Confined: @unchecked Sendable {
        var model: (any CompletionLanguageModel)?
        var sessions: CompletionSessions?
        var load: CompletionModelLoad?
        var info: CompletionModelInfo?
        var lastUsed = ContinuousClock.now
        var idleCheckPending = false
    }

    public init(loader: @escaping Loader) {
        self.loader = loader
    }

    /// Loads a model, replacing the one loaded unless it's the same file with the same settings.
    public func load(_ request: CompletionModelLoad) async -> EngineReply {
        await onQueue { [self] in
            // The same model with only a new idle time (power changed, D5) is kept, not reloaded.
            var sameModel = confined.load
            sameModel?.idleUnloadSeconds = request.idleUnloadSeconds
            if let info = confined.info, sameModel == request {
                confined.load = request
                confined.lastUsed = .now
                // An idle time again (it may have been none, with Auto unload off).
                scheduleIdleCheck()
                var again = info
                again.alreadyLoaded = true
                again.loadMilliseconds = 0
                return .modelLoaded(again)
            }
            guard CompletionModelLoad.contextRange.contains(request.contextTokens) else {
                return .failure(EngineFailure(
                    .badRequest,
                    "contextTokens must be \(CompletionModelLoad.contextRange.lowerBound)–\(CompletionModelLoad.contextRange.upperBound), not \(request.contextTokens)"))
            }
            guard FileManager.default.isReadableFile(atPath: request.path) else {
                return .failure(EngineFailure(.badRequest, "no readable model file at \(request.path)"))
            }
            unloadOnQueue()
            let clock = ContinuousClock()
            let started = clock.now
            do {
                let model = try loader(request)
                var info = model.info
                info.loadMilliseconds = started.duration(to: clock.now).inMilliseconds
                info.alreadyLoaded = false
                confined.model = model
                confined.sessions = CompletionSessions(model: model, maxSessions: request.maxSessions)
                confined.load = request
                confined.info = info
                confined.lastUsed = .now
                scheduleIdleCheck()
                return .modelLoaded(info)
            } catch {
                return .failure(EngineFailure(.modelLoadFailed, String(describing: error)))
            }
        }
    }

    /// Answers one completion, unless a newer one replaces it first.
    public func complete(_ request: CompletionRequest) async -> EngineReply {
        let arrived = ContinuousClock.now
        let stale = ids.withLock { ids -> Bool in
            if ids.isStale(request.requestID) { return true }
            ids.arrived(request.requestID)
            return false
        }
        if stale { return Self.cancelled(request) }
        return await onQueue { [self] in
            let isCancelled = { self.ids.withLock { $0.isStale(request.requestID) } }
            if isCancelled() { return Self.cancelled(request) }
            guard let sessions = confined.sessions else {
                return .failure(EngineFailure(.modelNotLoaded, "no completion model is loaded"))
            }
            confined.lastUsed = .now
            let queued = arrived.duration(to: .now).inMilliseconds
            do {
                var reply = try sessions.complete(request, isCancelled: isCancelled)
                reply.timings.queueMilliseconds = queued
                reply.timings.totalMilliseconds += queued
                return .completion(reply)
            } catch is CompletionSessions.Cancelled {
                return Self.cancelled(request)
            } catch {
                return .failure(EngineFailure(.internalError, "completion failed: \(error)"))
            }
        }
    }

    /// Cancels every completion with an id up to `through`.
    public func cancel(through id: UInt64) -> EngineReply {
        ids.withLock { $0.cancel(through: id) }
        return .done
    }

    /// Frees one field's context.
    public func endSession(_ id: String) async -> EngineReply {
        await onQueue { [self] in
            confined.sessions?.end(id)
            return .done
        }
    }

    /// Frees the model and every context.
    public func unload() async -> EngineReply {
        await onQueue { [self] in
            unloadOnQueue()
            return .done
        }
    }

    /// The loaded model, if any.
    public func loadedModel() async -> CompletionModelInfo? {
        await onQueue { [self] in confined.info }
    }

    /// Runs `work` on the queue and returns its result.
    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: work())
            }
        }
    }

    private func unloadOnQueue() {
        confined.sessions = nil  // Contexts first: they belong to the model.
        confined.model = nil
        confined.load = nil
        confined.info = nil
    }

    /// One pending check at a time; it reschedules itself while the model is in use.
    private func scheduleIdleCheck() {
        guard !confined.idleCheckPending, let seconds = confined.load?.idleUnloadSeconds, seconds > 0 else { return }
        confined.idleCheckPending = true
        let due = confined.lastUsed.advanced(by: .milliseconds(Int64(seconds * 1_000)))
        let wait = max(Duration.milliseconds(10), ContinuousClock.now.duration(to: due))
        queue.asyncAfter(deadline: .now() + .milliseconds(Int(wait.inMilliseconds.rounded(.up)))) { [self] in
            confined.idleCheckPending = false
            // The idle time may have changed while this waited: none now (Auto unload off) keeps it.
            guard confined.model != nil, let current = confined.load?.idleUnloadSeconds, current > 0 else { return }
            if confined.lastUsed.duration(to: .now) >= .milliseconds(Int64(current * 1_000)) {
                unloadOnQueue()
            } else {
                scheduleIdleCheck()
            }
        }
    }

    private static func cancelled(_ request: CompletionRequest) -> EngineReply {
        .failure(EngineFailure(.cancelled, "request \(request.requestID) was replaced by a newer one"))
    }
}
