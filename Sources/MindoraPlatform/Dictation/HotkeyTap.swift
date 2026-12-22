import CoreGraphics
import Foundation
import Logging
import MindoraCore
import Synchronization

/// Why the hotkey can't be watched.
public enum HotkeyTapError: Error, LocalizedError, Equatable {
    /// macOS refused the event tap: Accessibility isn't granted.
    case accessibilityNotGranted
    /// macOS didn't make the tap within a couple of seconds.
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .accessibilityNotGranted:
            "Mindora can't watch the keyboard: allow it in System Settings → Privacy & Security → Accessibility."
        case .timedOut:
            "macOS didn't set up Mindora's keyboard watcher in time."
        }
    }
}

/// Watches for a dictation hotkey system-wide (M2.1): an active `CGEventTap` at session level, on a
/// thread of its own with its own run loop. A modifier hotkey's events always pass through; a key
/// chord, a mouse button and, while capture is on, Esc are swallowed. `HotkeyClassifier` decides;
/// the callback never blocks or waits. Needs Accessibility. One instance watches one hotkey.
public final class HotkeyTap: HotkeyMonitoring {
    private struct State {
        var session: TapSession?
        var escapeCapture = false
    }

    private let state = Mutex(State())

    public init() {}

    deinit { stop() }

    /// Starts watching `hotkey`, replacing (and ending the stream of) any earlier one. When the tap
    /// can't be made it throws (`HotkeyTapError`) and nothing changes.
    public func start(_ hotkey: Hotkey) throws -> AsyncStream<HotkeyEvent> {
        let session = try TapSession.start(hotkey)
        let replaced = state.withLock { state -> TapSession? in
            session.setEscapeCapture(state.escapeCapture)
            defer { state.session = session }
            return state.session
        }
        replaced?.stop()
        return session.events
    }

    public func setEscapeCapture(_ on: Bool) {
        state.withLock { state in
            state.escapeCapture = on
            state.session?.setEscapeCapture(on)
        }
    }

    /// Removes the tap, ends its thread's run loop and finishes the stream. Escape capture is off after.
    public func stop() {
        let session = state.withLock { state -> TapSession? in
            defer { state = State() }
            return state.session
        }
        session?.stop()
    }
}

/// One tap: its thread, run loop and stream. The C callback reaches it through the tap's user info.
///
/// `@unchecked Sendable`: `port` and `runLoop` are only touched under `plumbing`; everything else
/// that changes lives in `state`.
private final class TapSession: @unchecked Sendable {
    let hotkey: Hotkey
    let events: AsyncStream<HotkeyEvent>
    private let continuation: AsyncStream<HotkeyEvent>.Continuation

    private struct Running {
        var tap = HotkeyTapState()
        var escapeCapture = false
        var stopped = false
    }

    private let state = Mutex(Running())
    private let plumbing = NSLock()
    private var port: CFMachPort?
    private var runLoop: CFRunLoop?
    private let log = Logger(label: "dictation")

    /// Key and modifier events, every button's down and up (a click means a modifier hotkey was a
    /// shortcut; a button held means a drag), and the other buttons' drags (a mouse hotkey).
    static let mask: CGEventMask = [
        CGEventType.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown,
        .otherMouseUp, .otherMouseDragged,
    ].reduce(0) { $0 | 1 << CGEventMask($1.rawValue) }

    private init(hotkey: Hotkey) {
        self.hotkey = hotkey
        (events, continuation) = AsyncStream.makeStream(of: HotkeyEvent.self)
    }

    /// Makes the tap on a new thread and waits (up to 2 s) until it's running there, or couldn't be made.
    static func start(_ hotkey: Hotkey) throws -> TapSession {
        let session = TapSession(hotkey: hotkey)
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { session.run(signalling: ready) }
        thread.name = "dev.mindora.hotkey"
        thread.qualityOfService = .userInteractive
        thread.start()
        guard ready.wait(timeout: .now() + 2) == .success else {
            session.stop()  // A tap that turns up after this takes itself down.
            throw HotkeyTapError.timedOut
        }
        guard session.plumbing.withLock({ session.port != nil }) else {
            session.continuation.finish()
            throw HotkeyTapError.accessibilityNotGranted
        }
        // Nobody listening any more: the tap goes, so a chord or Esc isn't swallowed for nothing.
        session.continuation.onTermination = { [weak session] _ in session?.stop() }
        return session
    }

    /// The tap thread. Its closure keeps the session alive while the run loop can call back.
    private func run(signalling ready: DispatchSemaphore) {
        let info = Unmanaged.passUnretained(self).toOpaque()
        guard
            let port = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: Self.mask,
                callback: hotkeyTapCallback, userInfo: info)
        else {
            ready.signal()
            return
        }
        // An active tap nobody services holds up every key and click: never leave one behind.
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0), let loop = CFRunLoopGetCurrent() else {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
            ready.signal()
            return
        }
        CFRunLoopAddSource(loop, source, .commonModes)
        plumbing.withLock {
            self.port = port
            runLoop = loop
        }
        if state.withLock({ $0.stopped }) {  // `start` stopped waiting for it.
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
            ready.signal()
            return
        }
        ready.signal()
        CFRunLoopRun()  // Until `stop` invalidates the port and stops the loop.
        stop()  // If the loop ended some other way, the stream still ends.
    }

    func setEscapeCapture(_ on: Bool) {
        state.withLock { $0.escapeCapture = on }
    }

    func stop() {
        let first = state.withLock { running -> Bool in
            defer { running.stopped = true }
            return !running.stopped
        }
        guard first else { return }
        let (port, loop) = plumbing.withLock { (self.port, runLoop) }
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let loop { CFRunLoopStop(loop) }
        continuation.finish()
    }

    /// One event, on the tap thread. True swallows it. Never blocks: a lock held for a few
    /// instructions, and a yield.
    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            reenable()
            return false
        }
        // Mindora's own typing and ⌘V (`TextInserter`) are never the hotkey.
        if event.getIntegerValueField(.eventSourceUserData) == SyntheticKeys.marker { return false }
        guard let input = HotkeyInput(type, event, time: ProcessInfo.processInfo.systemUptime) else { return false }
        let decision = state.withLock { running -> HotkeyDecision? in
            guard !running.stopped else { return nil }
            let decision = HotkeyClassifier.classify(input, hotkey: hotkey, escapeCapture: running.escapeCapture, state: running.tap)
            running.tap = decision.state
            return decision
        }
        guard let decision else { return false }
        if let event = decision.event { continuation.yield(event) }
        return decision.consume
    }

    /// macOS turns off a tap it thinks is slow, or on some user input: turned back on, and a release
    /// that went missing meanwhile is reported from what the keyboard and mouse say now.
    private func reenable() {
        guard let port = plumbing.withLock({ self.port }), !state.withLock({ $0.stopped }) else { return }
        CGEvent.tapEnable(tap: port, enable: true)
        log.notice("Hotkey tap turned back on after macOS turned it off")
        let source = CGEventSourceStateID.combinedSessionState
        let hotkeyDown =
            switch hotkey.kind {
            case .modifier: HotkeyClassifier.isModifierDown(hotkey.code, flags: CGEventSource.flagsState(source).rawValue)
            case .key: CGEventSource.keyState(source, key: CGKeyCode(clamping: hotkey.code))
            case .mouse: CGMouseButton(rawValue: UInt32(clamping: hotkey.code)).map { CGEventSource.buttonState(source, button: $0) } ?? true
            }
        let escapeDown = CGEventSource.keyState(source, key: CGKeyCode(HotkeyClassifier.escapeKeyCode))
        let buttonsDown = (0..<5).reduce(UInt32(0)) { mask, number in
            guard let button = CGMouseButton(rawValue: UInt32(number)), CGEventSource.buttonState(source, button: button) else { return mask }
            return mask | 1 << UInt32(number)
        }
        let now = ProcessInfo.processInfo.systemUptime
        let event = state.withLock { running -> HotkeyEvent? in
            guard !running.stopped else { return nil }
            let decision = HotkeyClassifier.resync(
                hotkey: hotkey, state: running.tap, hotkeyDown: hotkeyDown, escapeDown: escapeDown, buttonsDown: buttonsDown, time: now)
            running.tap = decision.state
            return decision.event
        }
        if let event { continuation.yield(event) }
    }
}

extension HotkeyInput {
    /// The classifier's view of a CGEvent, stamped with `time` (the tap uses the system uptime, the
    /// clock `DictationController` ticks on). Nil for events the tap doesn't watch.
    init?(_ type: CGEventType, _ event: CGEvent, time: Double) {
        let kind: Kind
        switch type {
        case .keyDown: kind = .keyDown
        case .keyUp: kind = .keyUp
        case .flagsChanged: kind = .flagsChanged
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: kind = .mouseDown
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: kind = .mouseUp
        case .otherMouseDragged: kind = .mouseDragged
        default: return nil
        }
        self.init(kind: kind, flags: event.flags.rawValue, time: time)
        switch kind {
        case .keyDown, .keyUp, .flagsChanged:
            keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            isAutorepeat = kind == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        case .mouseDown, .mouseUp, .mouseDragged:
            button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
        }
    }
}

/// The tap's C callback: it can't capture, so the session comes through `info`. Returning nil
/// swallows the event.
private func hotkeyTapCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, info: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let info else { return Unmanaged.passUnretained(event) }
    let session = Unmanaged<TapSession>.fromOpaque(info).takeUnretainedValue()
    return session.handle(type, event) ? nil : Unmanaged.passUnretained(event)
}
