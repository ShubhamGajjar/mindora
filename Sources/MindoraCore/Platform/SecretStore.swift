import Foundation
import Synchronization

/// Where API keys live. On macOS that's the Keychain (`KeychainSecretStore` in
/// MindoraPlatform); keys never go into `config.json` or the logs.
public protocol SecretStore: Sendable {
    func secret(_ account: String) throws -> String?
    /// Saves `value` for `account`; nil deletes it.
    func setSecret(_ value: String?, for account: String) throws
}

/// Keeps secrets in memory only: for tests and platforms without a keychain.
public final class InMemorySecretStore: SecretStore {
    private let values: Mutex<[String: String]>

    public init(_ values: [String: String] = [:]) {
        self.values = Mutex(values)
    }

    public func secret(_ account: String) throws -> String? {
        values.withLock { $0[account] }
    }

    public func setSecret(_ value: String?, for account: String) throws {
        values.withLock { $0[account] = value }
    }
}
