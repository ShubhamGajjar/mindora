import MindoraCore

/// Runs the engine inside the calling process: for tests, previews, and later
/// for platforms without XPC. `.terminate` swaps in a fresh router, as if the
/// helper had been relaunched.
public actor InProcessEngineTransport: EngineTransport {
    private let policy: EngineRouter.Policy
    private let makeCompletions: @Sendable () -> CompletionService
    private var router: EngineRouter

    /// - Parameter completions: makes the completion engine for each router (llama.cpp by default).
    public init(
        policy: EngineRouter.Policy = EngineRouter.Policy(allowsTerminate: true),
        completions: @escaping @Sendable () -> CompletionService = { CompletionService(loader: { try LlamaModel.load($0) }) }
    ) {
        self.policy = policy
        self.makeCompletions = completions
        self.router = EngineRouter(policy: policy, completions: completions())
    }

    public func send(_ request: EngineRequest, timeout: Duration) async throws -> EngineReply {
        let reply = await router.handle(request)
        if reply == .terminating {
            router = EngineRouter(policy: policy, completions: makeCompletions())
        }
        return reply
    }
}
