import Foundation
import MindoraCore
import Testing
@testable import MindoraPlatform

// M4.2b: the shell's sandbox, for real, on temporary folders (never the user's home), and the
// message helpers' encoding.

@Suite struct ShellSandboxTests {
    struct Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "mindora-sandbox-\(UUID().uuidString)", directoryHint: .isDirectory)
        var home: URL { root.appending(path: "home") }
        var work: URL { home.appending(path: "Work") }

        init() throws {
            for folder in ["Work", "Library", ".ssh", "Vault"] {
                try FileManager.default.createDirectory(at: root.appending(path: "home/\(folder)"), withIntermediateDirectories: true)
            }
            try Data("library-content-7f3".utf8).write(to: home.appending(path: "Library/token.txt"))
            try Data("ssh-content-7f3".utf8).write(to: home.appending(path: ".ssh/id"))
            try Data("vault-content-7f3".utf8).write(to: home.appending(path: "Vault/note.md"))
        }

        func run(_ command: String) async throws -> (output: String, status: Int32) {
            try await MacAutomation(home: home).runShell(command, folder: work, blocked: [home.appending(path: "Vault")])
        }

        func cleanUp() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func writesInItsFolderOnly() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let made = try await fixture.run("echo hello > out.txt && cat out.txt")
        #expect(made.status == 0 && made.output.contains("hello"))
        // Outside its folder and the temporary folder: refused.
        let outside = "/private/var/tmp/mindora-sandbox-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: outside) }
        let refused = try await fixture.run("echo x > \(outside)")
        #expect(refused.status != 0)
        #expect(!FileManager.default.fileExists(atPath: outside))
    }

    @Test func neverReadsLibraryHiddenFoldersOrTheVault() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        for path in ["Library/token.txt", ".ssh/id", "Vault/note.md"] {
            let result = try await fixture.run("cat \(fixture.home.appending(path: path).path)")
            #expect(result.status != 0, "\(path)")
            #expect(!result.output.contains("content-7f3"), "\(path)")
        }
        let write = try await fixture.run("echo x > \(fixture.home.appending(path: "Library/new.txt").path)")
        #expect(write.status != 0)
    }

    @Test func hasNoNetwork() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let result = try await fixture.run("/usr/bin/curl -s -m 5 -o /dev/null -w '%{http_code}' https://example.com")
        #expect(result.status != 0)
    }

    @Test func profileQuoting() {
        #expect(MacAutomation.regexEscaped("/Users/first.last") == "/Users/first\\.last")
        #expect(MacAutomation.quoted("a\"b\\c") == "\"a\\\"b\\\\c\"")
        let profile = MacAutomation.profile(home: URL(filePath: "/Users/x"), folder: URL(filePath: "/Users/x/Work"), temporary: URL(filePath: "/tmp/t"), blocked: [])
        #expect(profile.contains("(deny network*)") && profile.contains("(deny appleevent-send)"))
    }
}

@Suite struct MessagingHelperTests {
    @Test func mailtoKeepsEverything() throws {
        let url = try #require(MacMessaging.mailto(to: ["a@example.com", "b@example.com"], cc: ["c@example.com"], subject: "Q1 & Q2", body: "1+1=2\nThanks"))
        let text = url.absoluteString
        #expect(text.hasPrefix("mailto:a@example.com,b@example.com?"))
        #expect(text.contains("cc=c@example.com"))
        #expect(text.contains("subject=Q1%20%26%20Q2"))
        #expect(text.contains("1%2B1"))
    }

    @Test func theMessagesScriptTakesItsTextAsArguments() {
        #expect(MacMessaging.messagesScript.contains("item 2 of argv"))
        #expect(!MacMessaging.messagesScript.contains("\\("))
    }
}

// MARK: - Review fixes (M4.2b)

@Suite struct ProcessRunnerTests {
    @Test func theTimeLimitEndsTheWholeGroup() async throws {
        let started = Date()
        let outcome = try await ProcessRunner.run("/bin/sh", ["-c", "sleep 30 & sleep 30"], timeout: 1)
        #expect(outcome.timedOut)
        #expect(Date().timeIntervalSince(started) < 6)
    }

    @Test func backgroundJobsDontHoldTheRunOpen() async throws {
        let started = Date()
        let outcome = try await ProcessRunner.run("/bin/sh", ["-c", "sleep 30 & echo done"], timeout: 20)
        #expect(outcome.output.contains("done") && outcome.status == 0 && !outcome.timedOut)
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test func stoppingTheTaskStopsTheCommand() async throws {
        let started = Date()
        let task = Task { try await ProcessRunner.run("/bin/sleep", ["30"], timeout: 60) }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        let outcome = try await task.value
        #expect(outcome.timedOut)
        #expect(Date().timeIntervalSince(started) < 6)
    }

    @Test func aBigErrorStreamDoesntBlock() async throws {
        let outcome = try await ProcessRunner.run("/bin/sh", ["-c", "yes error | head -c 300000 >&2; echo out"], timeout: 20)
        #expect(outcome.output.contains("out") && outcome.status == 0)
    }
}

@Suite struct SandboxEscapeTests {
    @Test func noOpeningAppsOrWritingPreferences() async throws {
        let fixture = try ShellSandboxTests.Fixture()
        defer { fixture.cleanUp() }
        let launch = try await fixture.run("/usr/bin/lsappinfo info -only bundleid Finder")
        #expect(!launch.output.contains("com.apple.finder"))
        let domain = "dev.mindora.sandbox-test-\(UUID().uuidString.prefix(6))"
        defer { _ = try? Process.run(URL(filePath: "/usr/bin/defaults"), arguments: ["delete", domain]).waitUntilExit() }
        let preference = try await fixture.run("/usr/bin/defaults write \(domain) probe 1 && /usr/bin/defaults read \(domain) probe")
        #expect(preference.status != 0)
    }
}

@Suite struct WhatsAppHeaderTests {
    @Test func aNameMatchesAsWholeWordsAndANumberAsAllItsDigits() {
        #expect(MacMessaging.shows("Priya Sharma", "Priya Sharma"))
        #expect(MacMessaging.shows("Priya Sharma, online", "priya sharma"))
        #expect(!MacMessaging.shows("Priyanka Sharma", "Priya Sharma"))
        #expect(!MacMessaging.shows("Priya", "Priya Sharma"))
        #expect(MacMessaging.shows("+91 98765 43210", "919876543210"))
        #expect(!MacMessaging.shows("+1 381 234 3210", "919876543210"))
    }
}

// M4.6a: a real stdio MCP server (a tiny shell script) through StdioMCPClient.
@Suite struct StdioMCPServerTests {
    @Test func listsAndCallsATool() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-mcp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appending(path: "server.sh")
        try """
            #!/bin/sh
            while IFS= read -r line; do
              id=$(printf '%s' "$line" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p')
              case "$line" in
                *'"initialize"'*)
                  echo "starting up" >&2
                  printf '{"jsonrpc":"2.0","id":%s,"method":"ping"}\\n' "$id"
                  printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-06-18","capabilities":{}}}\\n' "$id" ;;
                *'tools\\/list'*|*'tools/list'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"echo","description":"Echoes","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":true}}]}}\\n' "$id" ;;
                *'tools\\/call'*|*'tools/call'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"echoed %s"}]}}\\n' "$id" "$GREETING" ;;
              esac
            done
            """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        // JSON escapes `/` as `\/`, so the script matches both spellings.
        let client = try StdioMCPClient.server(command: script.path, args: [], env: ["GREETING": "hello"])
        let tools = try await client.listTools()
        #expect(tools.map(\.name) == ["echo"] && tools[0].annotations?["readOnlyHint"] == .bool(true))
        #expect(try await client.call("echo", [:]) == "echoed hello")
        await client.close()
        #expect(throws: (any Error).self) { try StdioMCPClient.server(command: "no-such-mcp-server-xyz", args: [], env: [:]) }
    }
}

// M4.6b: a real stdio ACP agent (a tiny shell script) through MacACPLauncher: initialize, a session,
// a prompt during which it asks permission and waits for Mindora's answer.
@Suite struct ACPClientTests {
    @Test func aPromptWithAPermissionRoundTrip() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-acpc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appending(path: "agent.sh")
        try """
            #!/bin/sh
            while IFS= read -r line; do
              id=$(printf '%s' "$line" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p')
              case "$line" in
                *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1,"agentCapabilities":{}}}\\n' "$id" ;;
                *'"method":"session/new"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"s1"}}\\n' "$id" ;;
                *'"method":"session/prompt"'*)
                  prompt=$id
                  printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Working. "}}}}\\n'
                  printf '{"jsonrpc":"2.0","id":77,"method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"t1","title":"Edit a.txt","kind":"edit"},"options":[{"optionId":"ok","name":"Allow","kind":"allow_once"},{"optionId":"no","name":"Reject","kind":"reject_once"}]}}\\n'
                  IFS= read -r answer
                  case "$answer" in
                    *'"optionId":"ok"'*) word=allowed ;;
                    *) word=refused ;;
                  esac
                  printf '{"jsonrpc":"2.0","id":5,"method":"terminal/create","params":{}}\\n'
                  IFS= read -r ignored
                  printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"%s"}}}}\\n' "$word"
                  printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\\n' "$prompt" ;;
              esac
            done
            """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let launcher = MacACPLauncher()
        let agent = MindoraConfig.Agent.ACPAgent(command: script.path)
        #expect(launcher.isInstalled(agent))
        let handlers = ACPHandlers(
            update: { _ in }, permission: { toolCall, options in
                #expect(toolCall["kind"]?.stringValue == "edit")
                return options.first { $0.kind == "allow_once" }?.optionId
            }, readFile: { _, _, _ in "" }, writeFile: { _, _ in })
        let result = try await launcher.prompt("do it", agent: agent, cwd: folder, handlers: handlers)
        #expect(result.text == "Working. allowed" && result.stopReason == "end_turn")
        #expect(!launcher.isInstalled(.init(command: "no-such-acp-agent-xyz")))
    }
}

// M4.6b review fix: an agent that exits before the prompt fails the task at once.
@Suite struct ACPClientExitTests {
    @Test func anAgentThatExitsFailsAtOnce() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-acpx-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appending(path: "agent.sh")
        try """
            #!/bin/sh
            while IFS= read -r line; do
              id=$(printf '%s' "$line" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p')
              case "$line" in
                *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\\n' "$id" ;;
                *'"method":"session/new"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"s1"}}\\n' "$id"; echo "not logged in" >&2; exit 1 ;;
              esac
            done
            """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let started = Date()
        let handlers = ACPHandlers(update: { _ in }, permission: { _, _ in nil }, readFile: { _, _, _ in "" }, writeFile: { _, _ in })
        await #expect(throws: (any Error).self) { try await MacACPLauncher().prompt("x", agent: .init(command: script.path), cwd: folder, handlers: handlers) }
        #expect(Date().timeIntervalSince(started) < 10)
    }
}

// M4.6c: the gateway's listener on a real local port.
@Suite struct GatewayServerTests {
    @Test func parsesRequestsAndAnswersOverHTTP() async throws {
        let head = "POST /v1/chat/completions HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer t\r\nContent-Length: 2\r\n\r\n"
        #expect(GatewayServer.parse(Data(head.utf8)) == nil)
        let request = try #require(GatewayServer.parse(Data((head + "{}").utf8)))
        #expect(request.method == "POST" && request.path == "/v1/chat/completions" && request.headers["authorization"] == "Bearer t" && request.body == Data("{}".utf8))

        let server = GatewayServer { request in
            request.path == "/v1/models" ? .json(status: 200, .object(["ok": .bool(true)])) : .events(AsyncThrowingStream { continuation in
                continuation.yield("{\"n\":1}")
                continuation.yield("[DONE]")
                continuation.finish()
            })
        }
        let port = Int.random(in: 40_000...49_000)
        server.listen(on: port)
        defer { server.listen(on: nil) }
        try await Task.sleep(for: .milliseconds(200))
        let (data, response) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/v1/models")!)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(try JSONDecoder().decode(JSONValue.self, from: data)["ok"] == .bool(true))
        var post = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
        post.httpMethod = "POST"
        post.httpBody = Data("{}".utf8)
        let (events, _) = try await URLSession.shared.data(for: post)
        #expect(String(decoding: events, as: UTF8.self) == "data: {\"n\":1}\n\ndata: [DONE]\n\n")
    }
}

@Suite struct GatewayServerReviewFixTests {
    @Test func aNegativeLengthIsRefusedNotACrash() {
        let request = GatewayServer.parse(Data("POST /v1/chat/completions HTTP/1.1\r\nContent-Length: -1\r\n\r\n".utf8))
        #expect(request?.method == "BAD")
        #expect(GatewayServer.parse(Data("POST / HTTP/1.1\r\nContent-Length: lots\r\n\r\n".utf8))?.method == "BAD")
    }
}
