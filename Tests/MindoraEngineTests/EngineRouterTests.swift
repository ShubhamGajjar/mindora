import Foundation
import MindoraCore
import Synchronization
import Testing
@testable import MindoraEngine

@Suite struct EngineRouterTests {
    @Test func pongEchoesTheNonceFromThisProcess() async {
        let router = EngineRouter(policy: .init(allowsTerminate: false))
        let reply = await router.handle(.ping(nonce: 7))
        #expect(reply == .pong(nonce: 7, pid: ProcessInfo.processInfo.processIdentifier))
    }

    @Test func infoDescribesThisEngine() async {
        let router = EngineRouter(policy: .init(allowsTerminate: false))
        let reply = await router.handle(.info)
        guard case .info(let info) = reply else {
            Issue.record("expected .info, got \(reply)")
            return
        }
        #expect(info.protocolVersion == EngineProtocol.version)
        #expect(info.instanceID == router.instanceID)
        #expect(info.pid == ProcessInfo.processInfo.processIdentifier)
        #expect((info.memoryFootprintBytes ?? 0) > 1_000_000)
    }

    @Test func terminateIsRefusedWhenNotAllowed() async {
        let router = EngineRouter(policy: .init(allowsTerminate: false), onTerminate: {
            Issue.record("onTerminate must not run")
        })
        let reply = await router.handle(.terminate)
        guard case .failure(let failure) = reply else {
            Issue.record("expected .failure, got \(reply)")
            return
        }
        #expect(failure.code == .notPermitted)
    }

    @Test func terminateRunsTheExitHookWhenAllowed() async {
        let hook = CallCounter()
        let router = EngineRouter(policy: .init(allowsTerminate: true), onTerminate: { hook.increment() })
        #expect(await router.handle(.terminate) == .terminating)
        #expect(hook.count == 1)
    }

    @Test func inProcessEnginePassesTheFullDiagnostics() async {
        let diagnostics = EngineDiagnostics(
            client: EngineClient(transport: InProcessEngineTransport()),
            pingCount: 5,
            expectSeparateProcess: false,
            checkRestart: true
        )
        let report = await diagnostics.run()
        #expect(report.passed, "\(report.text)")
    }
}

/// Counts calls from any thread.
final class CallCounter: Sendable {
    private let calls = Mutex(0)

    func increment() {
        calls.withLock { $0 += 1 }
    }

    var count: Int {
        calls.withLock { $0 }
    }
}
