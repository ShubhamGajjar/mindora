import Foundation

/// Something done at the keyboard or mouse that may change the text or move the caret. Only the
/// kind is kept, never the key.
public struct KeystrokePulse: Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// A key that types (letters, digits, punctuation, space).
        case text
        case delete
        case newline
        case tab
        case escape
        /// Arrows, Home, End, Page Up and Down.
        case navigation
        /// A ⌘ or ⌃ chord (⌘V, ⌘Z) or a function key.
        case shortcut
        case click
        case scroll
    }

    public var kind: Kind
    /// Seconds of system uptime.
    public var time: Double
    /// What a typing key wrote ("a", "A", " "), for spotting a field the app hasn't redrawn yet.
    /// Kept in memory only, never logged or stored.
    public var characters: String?

    public init(_ kind: Kind, time: Double, characters: String? = nil) {
        self.kind = kind
        self.time = time
        self.characters = characters
    }

    static let navigationKeys: Set<Int> = [123, 124, 125, 126, 115, 119, 116, 121]
    static let functionKeys: Set<Int> = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80]

    /// A key-down's kind from its virtual key code and `CGEventFlags` bits.
    public static func kind(keyCode: Int, flags: UInt64) -> Kind {
        let modifiers = Hotkey.Modifiers(rawValue: flags)
        let chord = modifiers.contains(.command) || modifiers.contains(.control)
        switch keyCode {
        case 53: return .escape
        case 48: return chord ? .shortcut : .tab
        case 36, 76: return chord ? .shortcut : .newline
        case 51, 117: return .delete
        case _ where navigationKeys.contains(keyCode): return .navigation
        case _ where functionKeys.contains(keyCode): return .shortcut
        default: return chord ? .shortcut : .text
        }
    }
}

/// When the next reading is due (M3.2): soon after typing stops, but at least every `maxWait`
/// while it goes on, and every `poll` when nothing happens (focus moves without a key, text
/// changes on its own, and Accessibility notifications can't be relied on). Once nothing has
/// happened for `activeFor` seconds the poll slows to `idlePoll` (Q1): reading the front app
/// twice a second all day cost CPU in both apps for nothing.
public struct ReadSchedule: Sendable, Equatable {
    /// After the last trigger.
    public var delay: Double
    /// The longest a trigger waits while triggers keep coming.
    public var maxWait: Double
    /// Between readings when nothing triggers one, soon after the last activity.
    public var poll: Double
    /// Between readings once idle.
    public var idlePoll: Double
    /// How long after the last trigger the quick poll lasts.
    public var activeFor: Double
    public private(set) var firstPending: Double?
    public private(set) var lastTrigger: Double?
    public private(set) var lastRead: Double?
    /// The last trigger, kept after its reading (unlike `lastTrigger`), for the backoff.
    public private(set) var lastActivity: Double?

    public init(delay: Double = 0.05, maxWait: Double = 0.25, poll: Double = 0.5, idlePoll: Double = 3, activeFor: Double = 5) {
        self.delay = delay
        self.maxWait = maxWait
        self.poll = poll
        self.idlePoll = max(poll, idlePoll)
        self.activeFor = activeFor
    }

    public mutating func trigger(at time: Double) {
        if firstPending == nil { firstPending = time }
        lastTrigger = time
        lastActivity = time
    }

    /// When to read next; `now` or earlier means now. The very first reading is immediate.
    public func nextRead(now: Double) -> Double {
        if let first = firstPending, let last = lastTrigger { return min(last + delay, first + maxWait) }
        guard let lastRead else { return now }
        let active = lastActivity.map { now - $0 < activeFor } ?? true
        return lastRead + (active ? poll : idlePoll)
    }

    /// A reading started at `time`: triggers up to now are served. The first reading counts as
    /// activity, so watching starts with the quick poll.
    public mutating func didRead(at time: Double) {
        lastRead = time
        firstPending = nil
        lastTrigger = nil
        if lastActivity == nil { lastActivity = time }
    }
}

/// Watches the focused field while autocomplete is active (M3.2): reads it on a timer and soon
/// after each keystroke, debounced, and reports each new reading once. Keystroke kinds are passed
/// on at once (`.typing`), so a suggestion can hide or advance before the next reading.
///
/// An actor: readings run on the reader's own queue, never on the main actor.
public actor ContextWatcher {
    public enum Update: Sendable, Equatable {
        case typing(KeystrokePulse.Kind)
        /// What a typing key wrote, just before its `.typing(.text)`.
        case characters(String)
        /// A reading that differs from the one before.
        case context(TextContext)
    }

    private let reader: any TextContextReading
    private let makeKeys: (@Sendable () -> any KeystrokeMonitoring)?
    private let clock: @Sendable () -> Double
    private var request: ContextReadRequest
    private var schedule: ReadSchedule
    private var loop: Task<Void, Never>?
    private var nap: Task<Void, Never>?
    private var keyTask: Task<Void, Never>?
    private var keyRetry: Task<Void, Never>?
    private var keys: (any KeystrokeMonitoring)?
    private var continuation: AsyncStream<Update>.Continuation?
    private var last: TextContext?
    /// Counts runs, so a dropped stream from an earlier run can't stop a later one.
    private var generation = 0

    /// Readings taken since `start`.
    public private(set) var reads = 0
    /// The keystroke tap is running; without it the watcher only polls.
    public private(set) var keyTapRunning = false

    /// Seconds between tries to start the key tap when it can't start or macOS took it down.
    private let keyRetrySeconds: Double

    public init(
        reader: any TextContextReading, keystrokes: (@Sendable () -> any KeystrokeMonitoring)?, request: ContextReadRequest,
        schedule: ReadSchedule = ReadSchedule(), clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
        keyRetrySeconds: Double = 3
    ) {
        self.keyRetrySeconds = keyRetrySeconds
        self.reader = reader
        self.makeKeys = keystrokes
        self.request = request
        self.schedule = schedule
        self.clock = clock
    }

    /// Starts watching (replacing an earlier run) and returns its updates. Ends with `stop()`, or
    /// when the stream is dropped.
    public func start() -> AsyncStream<Update> {
        stop()
        let (stream, continuation) = AsyncStream.makeStream(of: Update.self, bufferingPolicy: .bufferingNewest(32))
        self.continuation = continuation
        generation += 1
        let run = generation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.stop(run: run) }
        }
        reads = 0
        last = nil
        schedule = ReadSchedule(
            delay: schedule.delay, maxWait: schedule.maxWait, poll: schedule.poll, idlePoll: schedule.idlePoll, activeFor: schedule.activeFor)
        startKeys(run: run)
        loop = Task { [weak self] in await self?.run() }
        return stream
    }

    /// Starts the listen-only key tap. It can't start until Input Monitoring is allowed, and macOS
    /// may take it down later (a permission changed): then it's tried again every few seconds, so
    /// typing is noticed again without a restart.
    private func startKeys(run: Int) {
        guard run == generation, continuation != nil, keys == nil, let makeKeys else { return }
        let monitor = makeKeys()
        guard let pulses = try? monitor.start() else {
            retryKeys(run: run)
            return
        }
        keys = monitor
        keyTapRunning = true
        keyTask = Task { [weak self] in
            for await pulse in pulses {
                if pulse.kind == .text, let characters = pulse.characters, !characters.isEmpty {
                    await self?.typed(characters)
                }
                await self?.trigger(pulse.kind)
            }
            await self?.keysEnded(run: run)
        }
    }

    private func keysEnded(run: Int) {
        guard run == generation, continuation != nil else { return }
        keys?.stop()
        keys = nil
        keyTask = nil
        keyTapRunning = false
        retryKeys(run: run)
    }

    private func retryKeys(run: Int) {
        keyRetry?.cancel()
        keyRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(self?.keyRetrySeconds ?? 3))
            guard !Task.isCancelled else { return }
            await self?.startKeys(run: run)
        }
    }


    public func stop() {
        loop?.cancel()
        nap?.cancel()
        keyRetry?.cancel()
        keyRetry = nil
        keyTask?.cancel()
        keys?.stop()
        loop = nil
        nap = nil
        keyTask = nil
        keys = nil
        keyTapRunning = false
        continuation?.finish()
        continuation = nil
    }

    private func stop(run: Int) {
        if run == generation { stop() }
    }

    /// New limits or rules (a settings change); the next reading uses them.
    public func update(_ request: ContextReadRequest) {
        guard request != self.request else { return }
        self.request = request
        // A reading soon, but no pulse: a settings change isn't a keystroke and mustn't hide a
        // suggestion (M3.3 review fix).
        schedule.trigger(at: clock())
        nap?.cancel()
    }

    /// Reports the next reading even if it's the same as the last one (after an app switch hid
    /// everything, the same field must be drawn again), and takes it soon.
    public func refresh() {
        last = nil
        schedule.trigger(at: clock())
        nap?.cancel()
    }

    /// The characters a typing key wrote, passed on before its pulse.
    public func typed(_ characters: String) {
        continuation?.yield(.characters(characters))
    }

    /// A keystroke or click: passed on at once, and a reading follows once things settle. Esc
    /// changes nothing in the field, so it doesn't ask for one.
    public func trigger(_ kind: KeystrokePulse.Kind) {
        continuation?.yield(.typing(kind))
        guard kind != .escape else { return }
        schedule.trigger(at: clock())
        nap?.cancel()
    }

    private func run() async {
        while !Task.isCancelled {
            let now = clock()
            let due = schedule.nextRead(now: now)
            if due > now {
                // Woken early by a trigger, which may have moved the time.
                let nap = Task { _ = try? await Task.sleep(for: .seconds(due - now)) }
                self.nap = nap
                await nap.value
                self.nap = nil
                continue
            }
            schedule.didRead(at: now)
            reads += 1
            let context = await reader.read(request)
            guard !Task.isCancelled else { break }
            if !(last?.sameReading(as: context) ?? false) {
                last = context
                continuation?.yield(.context(context))
            }
        }
    }
}
