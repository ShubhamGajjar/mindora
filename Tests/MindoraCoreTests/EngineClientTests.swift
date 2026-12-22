import Foundation
import Testing
@testable import MindoraCore

@Suite struct EngineClientTests {
    @Test func infoAcceptsTheCurrentProtocol() async throws {
        let expected = EngineInfo.fixture()
        let client = EngineClient(transport: ScriptedTransport { _ in .info(expected) })
        #expect(try await client.info() == expected)
    }

    @Test func infoRejectsAnotherProtocolVersion() async {
        let newer = EngineProtocol.version + 1
        let client = EngineClient(transport: ScriptedTransport { _ in .info(.fixture(protocolVersion: newer)) })
        await #expect(throws: EngineClientError.protocolMismatch(expected: EngineProtocol.version, actual: newer)) {
            try await client.info()
        }
    }

    @Test func pingReturnsThePidAndATiming() async throws {
        let client = EngineClient(transport: ScriptedTransport { request in
            guard case .ping(let nonce) = request else {
                return .failure(EngineFailure(.badRequest, "expected a ping"))
            }
            return .pong(nonce: nonce, pid: 99)
        })
        let ping = try await client.ping()
        #expect(ping.pid == 99)
        #expect(ping.roundTrip >= .zero)
    }

    @Test func pingRejectsAPongForAnotherNonce() async {
        let client = EngineClient(transport: ScriptedTransport { request in
            guard case .ping(let nonce) = request else { return .terminating }
            return .pong(nonce: nonce &+ 1, pid: 99)
        })
        await #expect(throws: EngineClientError.self) {
            try await client.ping()
        }
    }

    @Test func engineFailuresSurfaceAsErrors() async {
        let failure = EngineFailure(.notPermitted, "release build")
        let client = EngineClient(transport: ScriptedTransport { _ in .failure(failure) })
        await #expect(throws: EngineClientError.engine(failure)) {
            try await client.terminate()
        }
    }

    @Test func terminateTreatsAnInterruptionAsStopped() async throws {
        let client = EngineClient(transport: ScriptedTransport { _ in
            throw EngineClientError.interrupted("helper exited")
        })
        try await client.terminate()
    }

    @Test func unavailableTransportExplainsWhy() async {
        let client = EngineClient(transport: UnavailableEngineTransport(reason: "not bundled"))
        await #expect(throws: EngineClientError.unavailable("not bundled")) {
            try await client.info()
        }
    }

    @Test func millisecondsTextRoundsToTwoDecimals() {
        #expect(Duration.microseconds(420).millisecondsText == "0.42 ms")
        #expect(Duration.milliseconds(1500).millisecondsText == "1500.00 ms")
    }
}
