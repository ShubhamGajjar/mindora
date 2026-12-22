import AVFoundation
import ApplicationServices
import CoreGraphics
import EventKit
import Darwin
import Foundation
import MindoraCore
import Security

/// Reads and requests macOS permissions (PLAN.md §14). The cards that explain them first live in MindoraUI.
public struct PermissionCenter: PermissionProvider {
    private static let systemAudioKey = "systemAudioWorked"

    public init() {}

    public func state(_ kind: PermissionKind) -> PermissionState {
        switch kind {
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: return .granted
            case .notDetermined: return .notDetermined
            default: return .denied
            }
        case .systemAudio:
            // macOS has no query for audio taps; a tap that has worked once means it's allowed, for
            // the code signature it worked under (see `systemAudioState`).
            let defaults = UserDefaults.standard
            let (state, migrate) = Self.systemAudioState(saved: defaults.object(forKey: Self.systemAudioKey), signature: Self.signature)
            if migrate { defaults.set(Self.signature, forKey: Self.systemAudioKey) }
            return state
        case .accessibility:
            return AXIsProcessTrusted() ? .granted : Self.askedBefore(kind) ? .denied : .notDetermined
        case .inputMonitoring:
            return CGPreflightListenEventAccess() ? .granted : Self.askedBefore(kind) ? .denied : .notDetermined
        case .screenRecording:
            return CGPreflightScreenCaptureAccess() ? .granted : Self.askedBefore(kind) ? .denied : .notDetermined
        case .calendar:
            switch EKEventStore.authorizationStatus(for: .event) {
            case .fullAccess: return .granted
            case .notDetermined: return .notDetermined
            default: return .denied
            }
        }
    }

    /// macOS reports these three only as granted or not, and won't prompt twice, so once
    /// Mindora has asked, "not granted" means refused: the way forward is System Settings.
    private static func askedBefore(_ kind: PermissionKind) -> Bool {
        UserDefaults.standard.bool(forKey: "asked.\(kind.rawValue)")
    }

    /// Shows the system prompt where macOS has one, and returns the state afterwards.
    public func request(_ kind: PermissionKind) async -> PermissionState {
        UserDefaults.standard.set(true, forKey: "asked.\(kind.rawValue)")
        switch kind {
        case .microphone:
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        case .systemAudio:
            break  // Asked by macOS when the first call tap starts.
        case .accessibility:
            // Also adds Mindora to the list in System Settings, where the switch is.
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        case .inputMonitoring:
            _ = CGRequestListenEventAccess()
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
        case .calendar:
            _ = try? await EKEventStore().requestFullAccessToEvents()
        }
        return state(kind)
    }

    /// Called once a call tap has delivered audio: allowed, for this code signature.
    public func noteSystemAudioWorked() {
        UserDefaults.standard.set(Self.signature, forKey: Self.systemAudioKey)
    }

    /// What the saved note says about system audio now. macOS keeps a grant for the app's
    /// designated requirement, so a note saved under another one (a build signed with another
    /// certificate, such as the beta DMG over a developer build) proves nothing, and a tap could
    /// bring up the prompt (review, N1 fix): the notch hub listens only while this says granted.
    /// A note from before the signature was saved (`true`) was made by this same build; it's
    /// rewritten with the signature (`migrate`).
    static func systemAudioState(saved: Any?, signature: String) -> (state: PermissionState, migrate: Bool) {
        if let saved = saved as? String { return (saved == signature ? .granted : .unknown, false) }
        if let saved = saved as? Bool, saved { return (.granted, true) }
        return (.unknown, false)
    }

    /// macOS's own answer for system audio recording, without asking: TCC's preflight, the private
    /// call audio-capture apps use, since macOS has no public query for taps. Nil when it can't be
    /// called. The notch hub listens only while this says granted (review: a saved note can't
    /// know about a reset, a revoke or another signature, and a tap then could bring up the prompt).
    public static func systemAudioPreflight() -> PermissionState? {
        guard let preflight = tccPreflight else { return nil }
        switch preflight("kTCCServiceAudioCapture" as CFString, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .unknown
        }
    }

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int32

    nonisolated(unsafe) private static let tccPreflight: Preflight? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_NOW),
            let symbol = dlsym(handle, "TCCAccessPreflight")
        else { return nil }
        return unsafeBitCast(symbol, to: Preflight.self)
    }()

    /// This app's designated requirement, as macOS's privacy settings match it; "unsigned" if
    /// there's none. An ad-hoc build's names its hash, so it changes with every build, as its
    /// grants do.
    static let signature: String = {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var requirement: SecRequirement?
        var text: CFString?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
            SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
            SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess, let requirement,
            SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text
        else { return "unsigned" }
        return text as String
    }()

    /// The tap gave only silence: system audio may have been turned off since (Q6).
    public func noteSystemAudioSilent() {
        UserDefaults.standard.removeObject(forKey: Self.systemAudioKey)
    }
}
