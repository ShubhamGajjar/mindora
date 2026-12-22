import Foundation
import MindoraCore

/// Answers engine requests. It knows nothing about transports: the XPC host
/// and `InProcessEngineTransport` both feed it, and tests call it directly.
public actor EngineRouter {
    public struct Policy: Sendable {
        /// Whether `.terminate` is honoured. Debug builds allow it so the
        /// self-test can prove the app survives the helper dying.
        public var allowsTerminate: Bool

        public init(allowsTerminate: Bool) {
            self.allowsTerminate = allowsTerminate
        }

        /// What this build allows.
        public static var current: Policy {
            #if DEBUG
            return Policy(allowsTerminate: true)
            #else
            return Policy(allowsTerminate: false)
            #endif
        }
    }

    /// New for every router, so a restarted engine is distinguishable from the old one.
    public nonisolated let instanceID = UUID()
    public nonisolated let startedAt = Date()
    private let policy: Policy
    private let onTerminate: @Sendable () -> Void
    /// Autocomplete's model and per-field contexts (M3.1).
    public nonisolated let completions: CompletionService

    /// - Parameters:
    ///   - completions: the completion engine; llama.cpp unless a test passes a fake.
    ///   - onTerminate: runs when `.terminate` is accepted, before the reply goes out.
    public init(
        policy: Policy = .current,
        completions: CompletionService = CompletionService(loader: { try LlamaModel.load($0) }),
        onTerminate: @escaping @Sendable () -> Void = {}
    ) {
        self.policy = policy
        self.completions = completions
        self.onTerminate = onTerminate
    }

    /// Answers one request. Completions run on their own queue, so while one runs the router
    /// still answers pings and info.
    public func handle(_ request: EngineRequest) async -> EngineReply {
        switch request {
        case .ping(let nonce):
            return .pong(nonce: nonce, pid: ProcessInfo.processInfo.processIdentifier)
        case .info:
            return .info(EngineInfo(
                protocolVersion: EngineProtocol.version,
                engineVersion: Self.engineVersion,
                instanceID: instanceID,
                pid: ProcessInfo.processInfo.processIdentifier,
                startedAt: startedAt,
                memoryFootprintBytes: ProcessStats.memoryFootprint(),
                backends: ["llama.cpp"]
            ))
        case .terminate:
            guard policy.allowsTerminate else {
                return .failure(EngineFailure(.notPermitted, "terminate is only honoured in debug builds"))
            }
            onTerminate()
            return .terminating
        case .loadModel(let load):
            return await completions.load(load)
        case .complete(let completion):
            return await completions.complete(completion)
        case .cancelCompletions(let through):
            return completions.cancel(through: through)
        case .endSession(let id):
            return await completions.endSession(id)
        case .unloadModel:
            return await completions.unload()
        }
    }

    /// The helper bundle's version, or "dev" outside a bundle (as under `swift test`).
    private static var engineVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }
}
