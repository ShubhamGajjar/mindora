import Foundation
import MindoraCore
import Synchronization
import XPC

/// Talks to the MindoraEngine helper, the XPC service inside Mindora.app.
///
/// launchd starts the helper on the first message and again after it exits or
/// crashes, so a dead helper costs one retry, never the app
/// (docs/adr/0001-engine-xpc-helper.md).
public actor XPCEngineTransport: EngineTransport {
    /// The helper's bundle identifier, which is also its XPC service name.
    public nonisolated let serviceName: String
    private var session: XPCSession?

    public init(serviceName: String) {
        self.serviceName = serviceName
    }

    /// An XPC session must be cancelled before it's released; libxpc traps otherwise.
    deinit {
        session?.cancel(reason: "The engine transport was released.")
    }

    /// The helper named by the `MindoraEngineService` key in the app's Info.plist.
    public static func forMainBundle(_ bundle: Bundle = .main) throws -> XPCEngineTransport {
        guard let name = bundle.object(forInfoDictionaryKey: "MindoraEngineService") as? String, !name.isEmpty else {
            throw EngineClientError.unavailable("\(bundle.bundlePath) has no MindoraEngineService entry in its Info.plist")
        }
        return XPCEngineTransport(serviceName: name)
    }

    public func send(_ request: EngineRequest, timeout: Duration) async throws -> EngineReply {
        do {
            return try await attempt(request, timeout: timeout)
        } catch let error as XPCRichError where error.canRetry && request.isIdempotent {
            // The helper went away mid-request; sending again relaunches it.
            do {
                return try await attempt(request, timeout: timeout)
            } catch {
                throw Self.translate(error)
            }
        } catch {
            throw Self.translate(error)
        }
    }

    private func attempt(_ request: EngineRequest, timeout: Duration) async throws -> EngineReply {
        let session = try currentSession()
        do {
            return try await Self.exchange(request, over: session, timeout: timeout)
        } catch let error as XPCRichError {
            discard(session)  // Start from a fresh session after any XPC failure.
            throw error
        }
    }

    private func currentSession() throws -> XPCSession {
        if let session {
            return session
        }
        let fresh = try XPCSession(xpcService: serviceName)
        session = fresh
        return fresh
    }

    private func discard(_ old: XPCSession) {
        guard session === old else { return }
        old.cancel(reason: "replaced after an XPC error")
        session = nil
    }

    /// Sends one message and waits for its reply, the timeout or task
    /// cancellation, whichever comes first.
    private static func exchange(
        _ request: EngineRequest,
        over session: XPCSession,
        timeout: Duration
    ) async throws -> EngineReply {
        let pending = PendingReply()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending.attach(continuation)
                do {
                    try session.send(request) { (result: Result<EngineReply, any Error>) in
                        pending.finish(result)
                    }
                } catch {
                    pending.finish(.failure(error))
                }
                pending.expire(after: timeout)
            }
        } onCancel: {
            pending.finish(.failure(CancellationError()))
        }
    }

    private static func translate(_ error: any Error) -> any Error {
        switch error {
        case is EngineClientError, is CancellationError:
            return error
        case let error as XPCRichError:
            return error.canRetry
                ? EngineClientError.interrupted(error.debugDescription)
                : EngineClientError.unavailable(error.debugDescription)
        case let error as DecodingError:
            return EngineClientError.unexpectedReply("undecodable reply: \(error)")
        default:
            return EngineClientError.unavailable(String(describing: error))
        }
    }
}

/// Resumes a continuation exactly once, with whichever of reply, timeout or
/// cancellation arrives first. Later arrivals are dropped.
private final class PendingReply: Sendable {
    private struct State {
        var continuation: CheckedContinuation<EngineReply, any Error>?
        /// The outcome, when it arrived before the continuation was attached.
        var early: Result<EngineReply, any Error>?
        var finished = false
        var timer: Task<Void, Never>?
    }

    private let state = Mutex(State())

    func attach(_ continuation: CheckedContinuation<EngineReply, any Error>) {
        let early = state.withLock { state -> Result<EngineReply, any Error>? in
            if let early = state.early {
                state.early = nil
                return early
            }
            state.continuation = continuation
            return nil
        }
        if let early {
            continuation.resume(with: early)
        }
    }

    func finish(_ outcome: Result<EngineReply, any Error>) {
        let (continuation, timer) = state.withLock {
            state -> (CheckedContinuation<EngineReply, any Error>?, Task<Void, Never>?) in
            guard !state.finished else { return (nil, nil) }
            state.finished = true
            if state.continuation == nil {
                state.early = outcome
            }
            defer {
                state.continuation = nil
                state.timer = nil
            }
            return (state.continuation, state.timer)
        }
        timer?.cancel()
        continuation?.resume(with: outcome)
    }

    func expire(after timeout: Duration) {
        let timer = Task {
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled {
                self.finish(.failure(EngineClientError.timedOut(timeout)))
            }
        }
        let alreadyFinished = state.withLock { state -> Bool in
            if state.finished {
                return true
            }
            state.timer = timer
            return false
        }
        if alreadyFinished {
            timer.cancel()
        }
    }
}
