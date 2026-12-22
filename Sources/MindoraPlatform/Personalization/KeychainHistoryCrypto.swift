import CryptoKit
import Foundation
import MindoraCore
import Security
import Synchronization

/// The typing history's encryption (M3.4): AES-GCM (CryptoKit) with a 256-bit key made on first use
/// and kept in the login Keychain, service `dev.mindora.typing-history`, readable only after the
/// Mac is first unlocked and never synced. Each sealed box is nonce + ciphertext + tag.
public final class KeychainHistoryCrypto: TypingHistoryCrypting {
    public static let service = "dev.mindora.typing-history"
    static let account = "aes-gcm-key"

    private let service: String
    private let cached = Mutex<SymmetricKey?>(nil)

    public init(service: String = KeychainHistoryCrypto.service) {
        self.service = service
    }

    public func seal(_ plaintext: Data) throws -> Data {
        let box = try AES.GCM.seal(plaintext, using: key(create: true))
        guard let combined = box.combined else { throw KeychainError(status: errSecInternalError) }
        return combined
    }

    public func open(_ sealed: Data) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key(create: false))
    }

    public func destroyKey() throws {
        cached.withLock { $0 = nil }
        let status = SecItemDelete(query() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }

    private func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: Self.account]
    }

    private func key(create: Bool) throws -> SymmetricKey {
        try cached.withLock { cached in
            if let cached { return cached }
            var lookup = query()
            lookup[kSecReturnData as String] = true
            lookup[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            let status = SecItemCopyMatching(lookup as CFDictionary, &item)
            if status == errSecSuccess, let data = item as? Data, data.count == 32 {
                let key = SymmetricKey(data: data)
                cached = key
                return key
            }
            // A key that's there but isn't 32 bytes is damaged or someone else's: an error, never a
            // silent new key that leaves every stored row unreadable (Q2).
            guard status == errSecItemNotFound else { throw KeychainError(status: status == errSecSuccess ? errSecDecode : status) }
            guard create else { throw KeychainError(status: errSecItemNotFound) }
            let key = SymmetricKey(size: .bits256)
            var add = query()
            add[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecAttrLabel as String] = "Mindora: typing history key"
            SecItemDelete(query() as CFDictionary)
            let added = SecItemAdd(add as CFDictionary, nil)
            guard added == errSecSuccess else { throw KeychainError(status: added) }
            cached = key
            return key
        }
    }
}

/// The same AES-GCM sealing with a key held in memory: for tests of the real cipher without the Keychain.
public final class MemoryKeyHistoryCrypto: TypingHistoryCrypting {
    private let key = Mutex(SymmetricKey(size: .bits256))

    public init() {}

    public func seal(_ plaintext: Data) throws -> Data {
        guard let combined = try AES.GCM.seal(plaintext, using: key.withLock { $0 }).combined else { throw KeychainError(status: errSecInternalError) }
        return combined
    }

    public func open(_ sealed: Data) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key.withLock { $0 })
    }

    public func destroyKey() throws {
        key.withLock { $0 = SymmetricKey(size: .bits256) }
    }
}
