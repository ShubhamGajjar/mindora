import Foundation
import MindoraCore
import MindoraEngine
import Testing
@testable import MindoraUI

@MainActor
@Suite struct EngineStatusModelTests {
    @Test func refreshShowsARunningEngine() async {
        let model = EngineStatusModel(client: EngineClient(transport: InProcessEngineTransport()))
        #expect(model.status == .unknown)
        await model.refresh()
        guard case .running(let snapshot) = model.status else {
            Issue.record("expected .running, got \(model.status)")
            return
        }
        #expect(snapshot.info.protocolVersion == EngineProtocol.version)
    }

    @Test func refreshExplainsAnUnreachableEngine() async {
        let transport = UnavailableEngineTransport(reason: "not in the app bundle")
        let model = EngineStatusModel(client: EngineClient(transport: transport))
        await model.refresh()
        guard case .failed(let message) = model.status else {
            Issue.record("expected .failed, got \(model.status)")
            return
        }
        #expect(message.contains("not in the app bundle"))
    }
}
