import Foundation
import Testing
@testable import MindoraCore

@Suite struct EngineDiagnosticsTests {
    @Test func healthyEnginePassesEveryCheck() async {
        let diagnostics = EngineDiagnostics(
            client: EngineClient(transport: FakeEngine()),
            pingCount: 5,
            checkRestart: true
        )
        let report = await diagnostics.run()
        #expect(report.passed, "\(report.text)")
        #expect(report.checks.map(\.step) == EngineDiagnostics.Step.allCases)
        #expect(report.text.hasSuffix("PASS 4/4"))
    }

    @Test func unreachableEngineStopsAfterTheFirstCheck() async {
        let diagnostics = EngineDiagnostics(client: EngineClient(transport: UnavailableEngineTransport(reason: "gone")))
        let report = await diagnostics.run()
        #expect(!report.passed)
        #expect(report.checks.map(\.step) == [.reachable])
    }

    @Test func engineInsideTheAppProcessFailsTheIsolationCheck() async {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let diagnostics = EngineDiagnostics(client: EngineClient(transport: FakeEngine(pid: ownPID)), pingCount: 1)
        let report = await diagnostics.run()
        #expect(!report.passed)
        #expect(report.checks.first(where: { $0.step == .separateProcess })?.passed == false)
    }

    @Test func engineThatIgnoresTerminateFailsTheRestartCheck() async {
        let info = EngineInfo.fixture()
        let stubborn = ScriptedTransport { request in
            switch request {
            case .ping(let nonce): .pong(nonce: nonce, pid: fakeEnginePID)
            case .info: .info(info)
            case .terminate: .terminating
            default: .done
            }
        }
        let diagnostics = EngineDiagnostics(
            client: EngineClient(transport: stubborn),
            pingCount: 1,
            checkRestart: true,
            restartTimeout: .milliseconds(200)
        )
        let report = await diagnostics.run()
        #expect(report.checks.last?.step == .restart)
        #expect(report.checks.last?.passed == false)
    }
}
