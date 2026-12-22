import Foundation
import Testing
@testable import MindoraCore

@Suite struct JSONRPCRouterTests {
    func router() async -> JSONRPCRouter {
        let router = JSONRPCRouter()
        await router.installLocalAPI(
            status: {
                StatusReport(
                    version: "0.1.0", engine: "running", speech: "ready", recording: nil, vault: "/V",
                    modelServer: "LM Studio", queuedJobs: 1, failedJobs: 0)
            },
            doctor: { DoctorReport(checks: [.init(name: "vault", ok: true, detail: "/V/Mindora")]) }
        )
        return router
    }

    func call(_ router: JSONRPCRouter, _ line: String) async throws -> [String: Any] {
        let reply = try #require(await router.handle(line: Data(line.utf8)))
        return try #require(try JSONSerialization.jsonObject(with: reply) as? [String: Any])
    }

    @Test func answersStatus() async throws {
        let reply = try await call(await router(), #"{"jsonrpc":"2.0","id":1,"method":"status"}"#)
        let result = try #require(reply["result"] as? [String: Any])
        #expect(reply["id"] as? Int == 1)
        #expect(result["speech"] as? String == "ready")
        #expect(result["queuedJobs"] as? Int == 1)
    }

    @Test func answersDoctorWithAnOverallVerdict() async throws {
        let reply = try await call(await router(), #"{"jsonrpc":"2.0","id":"a","method":"doctor"}"#)
        let result = try #require(reply["result"] as? [String: Any])
        #expect(reply["id"] as? String == "a")
        #expect(result["ok"] as? Bool == true)
        #expect((result["checks"] as? [[String: Any]])?.first?["name"] as? String == "vault")
    }

    @Test func reportsTheStandardErrors() async throws {
        let router = await router()
        func code(_ line: String) async throws -> Int? {
            ((try await call(router, line))["error"] as? [String: Any])?["code"] as? Int
        }
        #expect(try await code(#"{"jsonrpc":"2.0","id":2,"method":"nope"}"#) == -32_601)
        #expect(try await code("not json") == -32_700)
        #expect(try await code(#"{"hello":"world"}"#) == -32_600)
        #expect(try await code(#"{"jsonrpc":"1.0","id":3,"method":"status"}"#) == -32_600)
    }

    @Test func rejectsBadParams() async throws {
        let router = JSONRPCRouter()
        struct Echo: Codable, Sendable { var text: String }
        await router.register("echo", params: Echo.self) { $0 }
        let ok = try await call(router, #"{"jsonrpc":"2.0","id":1,"method":"echo","params":{"text":"hi"}}"#)
        #expect((ok["result"] as? [String: Any])?["text"] as? String == "hi")
        let bad = try await call(router, #"{"jsonrpc":"2.0","id":2,"method":"echo","params":{"txt":1}}"#)
        #expect((bad["error"] as? [String: Any])?["code"] as? Int == -32_602)
    }

    @Test func staysSilentForNotifications() async {
        #expect(await router().handle(line: Data(#"{"jsonrpc":"2.0","method":"status"}"#.utf8)) == nil)
    }
}
