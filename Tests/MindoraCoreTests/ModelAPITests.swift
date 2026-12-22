import Foundation
import Testing
@testable import MindoraCore

/// `models.list`, `models.discover`, `chat` and `usage` over JSON-RPC, through the real router.
@Suite struct ModelAPITests {
    let local = FakeProvider(.ollama, kind: .local, models: ["gemma4:26b"])
    let cloud = FakeProvider(.anthropic, kind: .cloud, models: ["claude-opus-5-5"])

    func api(routing: RoutingMode = .localOnly) async throws -> JSONRPCRouter {
        let url = FileManager.default.temporaryDirectory.appending(path: "mindora-api-\(UUID().uuidString)/config.json")
        let config = try ConfigStore(url: url) {
            MindoraConfig(models: .init(routing: routing, cloudFallback: ModelChoice(provider: .anthropic, model: "claude-opus-5-5")))
        }
        let store = try Store.inMemory()
        let providers: [any ModelProvider] = [local, cloud]
        let router = ModelRouter(config: config, store: store) { _ in providers }
        let api = JSONRPCRouter()
        await api.installModelAPI(router: router, config: config, store: store) {
            DiscoveryReport(memoryBytes: 64 << 30, models: [])
        }
        return api
    }

    func call(_ api: JSONRPCRouter, _ line: String) async throws -> [String: Any] {
        let reply = try #require(await api.handle(line: Data(line.utf8)))
        return try #require(try JSONSerialization.jsonObject(with: reply) as? [String: Any])
    }

    @Test func listsProvidersWithoutContactingBlockedOnes() async throws {
        let reply = try await call(try await api(), #"{"jsonrpc":"2.0","id":1,"method":"models.list"}"#)
        let result = try #require(reply["result"] as? [String: Any])
        #expect(result["mode"] as? String == "localOnly")
        let providers = try #require(result["providers"] as? [[String: Any]])
        #expect(providers.map { $0["id"] as? String } == ["ollama", "anthropic"])
        #expect(providers[0]["models"] as? [String] == ["gemma4:26b"])
        #expect(providers[1]["allowed"] as? Bool == false)
        #expect(cloud.log.isEmpty)
    }

    @Test func chatsThroughTheRouterAndRecordsUsage() async throws {
        let api = try await api()
        let reply = try await call(api, #"{"jsonrpc":"2.0","id":1,"method":"chat","params":{"messages":[{"role":"user","content":"Hi"}]}}"#)
        let result = try #require(reply["result"] as? [String: Any])
        #expect(result["text"] as? String == "hello from ollama")
        #expect(result["provider"] as? String == "ollama")
        #expect(result["model"] as? String == "gemma4:26b")

        let blocked = try await call(
            api, #"{"jsonrpc":"2.0","id":2,"method":"chat","params":{"messages":[{"role":"user","content":"Hi"}],"model":"anthropic/claude-opus-5-5"}}"#)
        let error = try #require(blocked["error"] as? [String: Any])
        #expect(error["code"] as? Int == -32_001)
        #expect((error["message"] as? String)?.contains("Local-only") == true)
        #expect(cloud.log.isEmpty)

        let usage = try await call(api, #"{"jsonrpc":"2.0","id":3,"method":"usage","params":{"days":7}}"#)
        let totals = try #require(usage["result"] as? [[String: Any]])
        #expect(totals.count == 1)
        #expect(totals.first?["provider"] as? String == "ollama")
        #expect(totals.first?["calls"] as? Int == 1)
        #expect(totals.first?["inputTokens"] as? Int == 10)
    }

    @Test func rejectsMalformedChats() async throws {
        let api = try await api()
        let cases = [
            #"{"messages":[]}"#,
            #"{"messages":[{"role":"tool","content":"x"}]}"#,
            #"{"messages":[{"role":"user","content":"x"}],"model":"gemma4"}"#,
            #"{"messages":[{"role":"user","content":"  "}]}"#,
            #"{"messages":[{"role":"system","content":"Be brief"}]}"#,
            #"{"messages":[{"role":"user","content":"Write a haiku"},{"role":"assistant","content":"Silent"}]}"#,
        ]
        for params in cases {
            let reply = try await call(api, #"{"jsonrpc":"2.0","id":1,"method":"chat","params":"# + params + "}")
            #expect((reply["error"] as? [String: Any])?["code"] as? Int == -32_602, "\(params)")
        }
        #expect(local.log.filter { $0.hasPrefix("complete") }.isEmpty)
    }

    @Test func returnsTheDiscoveryReport() async throws {
        let reply = try await call(try await api(), #"{"jsonrpc":"2.0","id":1,"method":"models.discover"}"#)
        let result = try #require(reply["result"] as? [String: Any])
        #expect(result["memoryBytes"] as? Int == 64 << 30)
        #expect((result["models"] as? [Any])?.isEmpty == true)
    }
}
