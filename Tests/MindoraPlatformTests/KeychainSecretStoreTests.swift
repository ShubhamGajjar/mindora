import Foundation
import MindoraCore
import Testing
@testable import MindoraPlatform

@Suite struct KeychainSecretStoreTests {
    @Test func savesReadsUpdatesAndDeletesASecret() throws {
        let store = KeychainSecretStore(service: "dev.mindora.tests.\(UUID().uuidString)")
        let account = "provider.anthropic"
        defer { try? store.setSecret(nil, for: account) }

        #expect(try store.secret(account) == nil)
        try store.setSecret("sk-first", for: account)
        #expect(try store.secret(account) == "sk-first")
        try store.setSecret("sk-second", for: account)
        #expect(try store.secret(account) == "sk-second")
        try store.setSecret(nil, for: account)
        #expect(try store.secret(account) == nil)
    }
}
