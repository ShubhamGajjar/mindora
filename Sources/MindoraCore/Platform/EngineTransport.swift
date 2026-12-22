/// Carries one request to the model engine and brings back its reply.
///
/// MindoraPlatform implements it over XPC, where the engine runs in its own
/// process. MindoraEngine has an in-process version for tests and for
/// platforms without XPC.
public protocol EngineTransport: Sendable {
    /// Sends `request` and waits up to `timeout` for the reply.
    /// Throws `EngineClientError` when the engine can't be reached or doesn't answer.
    func send(_ request: EngineRequest, timeout: Duration) async throws -> EngineReply
}
