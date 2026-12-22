import Foundation

/// Reads and requests the OS permissions in `PermissionKind`. On macOS: `PermissionCenter` in MindoraPlatform.
public protocol PermissionProvider: Sendable {
    func state(_ kind: PermissionKind) -> PermissionState
    /// Shows the system prompt where there is one, and returns the state afterwards.
    func request(_ kind: PermissionKind) async -> PermissionState
    /// Records that the call tap delivered audio, which is the only sign macOS gives that it's allowed.
    func noteSystemAudioWorked()
    /// Records that the call tap gave only silence (Q6): the "allowed" remembered earlier is stale.
    func noteSystemAudioSilent()
}

extension PermissionProvider {
    public func noteSystemAudioSilent() {}
}
