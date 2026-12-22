import Foundation

/// Encrypts the typing history at rest (M3.4). On macOS, AES-GCM with a 256-bit key kept in the
/// login Keychain (service `dev.mindora.typing-history`), in MindoraPlatform; tests use an
/// in-memory fake. Sealed boxes carry their own nonce and tag.
public protocol TypingHistoryCrypting: Sendable {
    func seal(_ plaintext: Data) throws -> Data
    /// Throws when the box was altered or sealed with another key.
    func open(_ sealed: Data) throws -> Data
    /// Forgets the key (after "Delete all"): earlier boxes can't be opened again.
    func destroyKey() throws
}
