import Foundation
import Testing
@testable import MindoraCore

@Suite struct EngineProtocolTests {
    @Test(arguments: [EngineRequest.ping(nonce: 42), .info, .terminate])
    func requestsSurviveCoding(_ request: EngineRequest) throws {
        let data = try JSONEncoder().encode(request)
        #expect(try JSONDecoder().decode(EngineRequest.self, from: data) == request)
    }

    @Test(arguments: [
        EngineReply.pong(nonce: 7, pid: 123),
        .info(.fixture()),
        .terminating,
        .failure(EngineFailure(.notPermitted, "no")),
    ])
    func repliesSurviveCoding(_ reply: EngineReply) throws {
        let data = try JSONEncoder().encode(reply)
        #expect(try JSONDecoder().decode(EngineReply.self, from: data) == reply)
    }

    @Test func onlyRepeatableRequestsMayBeResent() {
        #expect(EngineRequest.ping(nonce: 1).isIdempotent)
        #expect(EngineRequest.info.isIdempotent)
        #expect(!EngineRequest.terminate.isIdempotent)
    }
}
