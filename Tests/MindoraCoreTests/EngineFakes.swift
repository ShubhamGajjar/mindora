import Foundation
@testable import MindoraCore

/// Above macOS's PID_MAX (99998), so it's never this test process's own pid.
let fakeEnginePID: Int32 = 99_999

extension EngineInfo {
    static func fixture(
        instanceID: UUID = UUID(),
        pid: Int32 = fakeEnginePID,
        protocolVersion: Int = EngineProtocol.version
    ) -> EngineInfo {
        EngineInfo(
            protocolVersion: protocolVersion,
            engineVersion: "test",
            instanceID: instanceID,
            pid: pid,
            startedAt: Date(timeIntervalSinceReferenceDate: 800_000_000),
            memoryFootprintBytes: 6_000_000,
            backends: []
        )
    }
}

/// Answers every request with whatever `respond` returns.
struct ScriptedTransport: EngineTransport {
    let respond: @Sendable (EngineRequest) throws -> EngineReply

    func send(_ request: EngineRequest, timeout: Duration) async throws -> EngineReply {
        try respond(request)
    }
}

/// A well-behaved helper that comes back as a new instance after `.terminate`.
actor FakeEngine: EngineTransport {
    let pid: Int32
    private var instanceID = UUID()

    init(pid: Int32 = fakeEnginePID) {
        self.pid = pid
    }

    func send(_ request: EngineRequest, timeout: Duration) async throws -> EngineReply {
        switch request {
        case .ping(let nonce):
            return .pong(nonce: nonce, pid: pid)
        case .info:
            return .info(.fixture(instanceID: instanceID, pid: pid))
        case .terminate:
            instanceID = UUID()
            return .terminating
        case .loadModel, .complete:
            return .failure(EngineFailure(.modelNotLoaded, "the fake engine has no models"))
        case .cancelCompletions, .endSession, .unloadModel:
            return .done
        }
    }
}
