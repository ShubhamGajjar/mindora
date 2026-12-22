import AppKit
import Foundation
import MindoraCore
import Synchronization
import os

/// Now playing from any app, browsers included (N1), through the bundled MediaRemote adapter:
/// `/usr/bin/perl mediaremote-adapter.pl MediaRemoteAdapter.framework stream`, one JSON line per
/// change. The stream runs only while something asks (`start`), and stops with `stop`. If the
/// adapter fails (an error exit), it isn't started again this launch and `isAvailable` turns false,
/// so the caller falls back to AppleScript.
public final class AdapterNowPlaying: MediaControl, @unchecked Sendable {
    // @unchecked: every mutable field is behind `lock`.

    private struct Running {
        var process: Process?
        var buffer = Data()
        var state = MediaRemoteState()
        var failed = false
        var lastStart = Date.distantPast
        /// Someone wants the stream: a clean exit starts it again after the wait.
        var wanted = false
        /// A line arrived since the last start. The stream prints the state at once, so none
        /// within `refusalSeconds` means MediaRemote refused it (review fix).
        var heard = false
        var watchers: [UUID: AsyncStream<Void>.Continuation] = [:]
        var names: [String: String] = [:]
    }

    private let script: URL
    private let framework: URL
    private let lock = Mutex(Running())
    private static let log = Logger(subsystem: "dev.mindora", category: "nowplaying")

    public init(script: URL, framework: URL) {
        self.script = script
        self.framework = framework
    }

    /// The adapter bundled in the app (`Contents/Resources/MediaRemoteAdapter`), if it's there.
    public static func bundled(in bundle: Bundle = .main) -> AdapterNowPlaying? {
        guard let folder = bundle.resourceURL?.appending(path: "MediaRemoteAdapter") else { return nil }
        let script = folder.appending(path: "mediaremote-adapter.pl")
        let framework = folder.appending(path: "MediaRemoteAdapter.framework")
        guard FileManager.default.fileExists(atPath: script.path), FileManager.default.fileExists(atPath: framework.path) else { return nil }
        return AdapterNowPlaying(script: script, framework: framework)
    }

    /// False once the adapter has failed this launch.
    public var isAvailable: Bool { !lock.withLock { $0.failed } }

    /// How long a silent stream gets before it counts as refused.
    static let refusalSeconds = 10.0

    /// Starts the stream if it isn't running. A stream that ended cleanly is started again, at
    /// most every 30 s.
    public func start() {
        let process: Process? = lock.withLock { running in
            running.wanted = true
            guard !running.failed, running.process == nil, Date().timeIntervalSince(running.lastStart) > 30 else { return nil }
            running.lastStart = Date()
            running.heard = false
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            process.arguments = [script.path, framework.path, "stream", "--micros", "--debounce=200"]
            running.process = process
            running.buffer = Data()
            return process
        }
        guard let process else { return }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            self?.received(data)
        }
        process.terminationHandler = { [weak self] ended in
            output.fileHandleForReading.readabilityHandler = nil
            self?.ended(status: ended.terminationStatus, reason: ended.terminationReason)
        }
        do {
            try process.run()
            // Silent: MediaRemote refused it, so Spotify and Music take over (review fix).
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.refusalSeconds))
                self?.checkHeard(process)
            }
        } catch {
            Self.log.error("now playing adapter didn't start: \(error.localizedDescription, privacy: .public)")
            lock.withLock {
                $0.process = nil
                $0.failed = true
            }
            notify()
        }
    }

    /// Stops the stream; what it last said is forgotten. Starting again isn't held back (review
    /// fix: off and on within 30 s left now playing empty).
    public func stop() {
        let process = lock.withLock { running -> Process? in
            let process = running.process
            running.process = nil
            running.state = MediaRemoteState()
            running.wanted = false
            running.lastStart = .distantPast
            return process
        }
        if let process, process.isRunning { process.terminate() }
        notify()
    }

    // MARK: MediaControl

    public func current() async -> NowPlaying? {
        start()
        let (track, names) = lock.withLock { ($0.state.nowPlaying(), $0.names) }
        guard var track else { return nil }
        if let name = names[track.app] {
            track.appTitle = name
        } else if let name = Self.appName(track.app) {
            lock.withLock { $0.names[track.app] = name }
            track.appTitle = name
        }
        return track
    }

    /// The adapter's `seek`, in microseconds.
    public func seek(to seconds: Double, in app: String) async {
        guard seconds.isFinite else { return }
        await run([script.path, framework.path, "seek", String(Int(max(0, seconds) * 1_000_000))])
    }

    public func send(_ command: MediaCommand, to app: String) async {
        await run([script.path, framework.path, "send", String(MediaRemoteState.commandID(command))])
    }

    /// Runs one short adapter command and waits for it.
    private func run(_ arguments: [String]) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { _ in continuation.resume() }
            do { try process.run() } catch { continuation.resume() }
        }
    }

    /// Something is playing or paused: the stream has a track.
    public func playerRunning() async -> Bool {
        start()
        return lock.withLock { $0.state.nowPlaying() != nil }
    }

    /// One element per change the stream reports, and when it stops or fails.
    public func playerChanges() -> AsyncStream<Void>? {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        lock.withLock { $0.watchers[id] = continuation }
        continuation.onTermination = { [weak self] _ in _ = self?.lock.withLock { $0.watchers.removeValue(forKey: id) } }
        return stream
    }

    // MARK: Stream

    private func received(_ data: Data) {
        let changed = lock.withLock { running -> Bool in
            running.buffer.append(data)
            var changed = false
            running.heard = true
            while let end = running.buffer.firstIndex(of: 0x0A) {
                let line = running.buffer[running.buffer.startIndex..<end]
                running.buffer.removeSubrange(running.buffer.startIndex...end)
                if !line.isEmpty, running.state.apply(line: Data(line)) { changed = true }
            }
            return changed
        }
        if changed { notify() }
    }

    private func ended(status: Int32, reason: Process.TerminationReason) {
        let restart = lock.withLock { running -> Bool in
            running.process = nil
            running.state = MediaRemoteState()
            // An error exit means the adapter can't work here; the README asks not to relaunch it.
            if reason == .exit, status != 0 { running.failed = true }
            return running.wanted && !running.failed
        }
        if reason == .exit, status != 0 { Self.log.error("now playing adapter exited with status \(status, privacy: .public)") }
        notify()
        // A clean end while still wanted: start again once the wait is up, so the hub isn't left
        // waiting for an app to launch (review fix).
        if restart {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(31))
                guard let self, self.lock.withLock({ $0.wanted }) else { return }
                self.start()
                self.notify()
            }
        }
    }

    /// No line from `process` since it started: refused.
    private func checkHeard(_ process: Process) {
        let refused = lock.withLock { running -> Bool in
            guard running.process === process, !running.heard else { return false }
            running.failed = true
            return true
        }
        guard refused else { return }
        Self.log.error("now playing adapter said nothing; using Spotify and Music")
        process.terminate()
        notify()
    }

    private func notify() {
        for watcher in lock.withLock({ Array($0.watchers.values) }) { watcher.yield() }
    }

    /// The app's name as Finder shows it.
    private static func appName(_ bundleID: String) -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}

/// Now playing from the adapter while `shell.nowPlayingAnyApp` is on and it works, else from
/// Spotify and Music through AppleScript (N1). `useAnyApp` follows the setting live.
public final class SwitchableNowPlaying: MediaControl, @unchecked Sendable {
    // @unchecked: `anyApp` is a Mutex; the two sources are Sendable.
    private let adapter: AdapterNowPlaying?
    private let scripted: ScriptedNowPlaying
    private let anyApp: Mutex<Bool>
    private let toggles = Mutex<[UUID: AsyncStream<Void>.Continuation]>([:])

    public init(adapter: AdapterNowPlaying?, scripted: ScriptedNowPlaying = ScriptedNowPlaying(), anyApp: Bool) {
        self.adapter = adapter
        self.scripted = scripted
        self.anyApp = Mutex(anyApp)
    }

    /// Whether the adapter is bundled and hasn't failed.
    public var adapterAvailable: Bool { adapter?.isAvailable ?? false }

    /// Follows `shell.nowPlayingAnyApp`.
    public func useAnyApp(_ on: Bool) {
        let changed = anyApp.withLock { value -> Bool in
            defer { value = on }
            return value != on
        }
        guard changed else { return }
        if !on { adapter?.stop() }
        for toggle in toggles.withLock({ Array($0.values) }) { toggle.yield() }
    }

    private var source: any MediaControl {
        if anyApp.withLock({ $0 }), let adapter, adapter.isAvailable { return adapter }
        return scripted
    }

    public func current() async -> NowPlaying? { await source.current() }
    public func send(_ command: MediaCommand, to app: String) async { await source.send(command, to: app) }
    public func seek(to seconds: Double, in app: String) async { await source.seek(to: seconds, in: app) }
    public func playerRunning() async -> Bool { await source.playerRunning() }

    /// App launches and quits, the adapter's changes, and the setting changing.
    public func playerChanges() -> AsyncStream<Void>? {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        toggles.withLock { $0[id] = continuation }
        let sources = [scripted.playerChanges(), adapter?.playerChanges()].compactMap { $0 }
        let tasks = sources.map { source in
            Task {
                for await _ in source { continuation.yield() }
            }
        }
        continuation.onTermination = { [weak self] _ in
            tasks.forEach { $0.cancel() }
            _ = self?.toggles.withLock { $0.removeValue(forKey: id) }
        }
        return stream
    }
}
