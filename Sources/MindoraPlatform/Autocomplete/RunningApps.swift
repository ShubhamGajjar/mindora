import AppKit
import ApplicationServices
import Darwin
import Foundation
import MindoraCore

/// Running apps (from Launch Services) plus background processes' names (Karabiner's daemons have
/// no app), for autocomplete's conflict warnings.
public struct RunningApps: RunningAppsListing {
    public init() {}

    public func running() async -> [RunningAppInfo] {
        apps() + Self.processNames().map { RunningAppInfo(name: $0) }
    }

    /// Launch Services' apps only: cheap, and enough for tools that are apps (Cotypist).
    public func apps() -> [RunningAppInfo] {
        // An app that's quitting can still be listed as its notification arrives (review fix).
        NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }
            .map { RunningAppInfo(bundleID: $0.bundleIdentifier, name: $0.localizedName) }
    }

    /// One element per app launch or quit, for as long as it's iterated (Q1: instead of scanning
    /// every process every few seconds).
    public static func launchesAndQuits() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let center = NSWorkspace.shared.notificationCenter
            let observers = Observers(
                [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification].map { name in
                    center.addObserver(forName: name, object: nil, queue: nil) { _ in continuation.yield() }
                })
            continuation.onTermination = { _ in observers.tokens.forEach(center.removeObserver) }
        }
    }

    /// Notification tokens, removed together when the stream ends.
    private final class Observers: @unchecked Sendable {
        // @unchecked: set once in init, read once in onTermination.
        let tokens: [any NSObjectProtocol]
        init(_ tokens: [any NSObjectProtocol]) { self.tokens = tokens }
    }

    /// Every process's short name (at most 16 characters, as the kernel keeps it).
    static func processNames() -> [String] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 32)
        let found = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard found > 0 else { return [] }
        var names = Set<String>()
        var buffer = [CChar](repeating: 0, count: 64)
        for pid in pids.prefix(Int(found)) where pid > 0 {
            guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { continue }
            let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            names.insert(String(decoding: bytes, as: UTF8.self))
        }
        return Array(names)
    }
}

/// Autocomplete's macOS parts, put together for the local API (S2, M3.2).
public enum AutocompletePlatform {
    public static func parts() -> AutocompleteParts {
        let reader = AccessibilityContextReader()
        return AutocompleteParts(
            reader: reader, probe: reader, overlay: GhostTextOverlay(), tabs: TabCaptureTest(probe: reader), keystrokes: { KeystrokeTap() },
            apps: RunningApps(), accessibilityTrusted: { AXIsProcessTrusted() })
    }
}
