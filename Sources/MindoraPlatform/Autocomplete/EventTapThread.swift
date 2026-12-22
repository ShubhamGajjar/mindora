import CoreGraphics
import Foundation
import Synchronization

/// A `CGEventTap` on a thread of its own with its own run loop, the way `HotkeyTap` runs its tap
/// (autocomplete's listen-only key tap and S2's Tab test). The handler runs on the tap's thread
/// and must never block: it decides and returns.
///
/// `@unchecked Sendable`: `port` and `runLoop` are only touched under `plumbing`; `stopped` is a Mutex.
final class EventTapThread: @unchecked Sendable {
    /// One event; true swallows it (active taps only; a listen-only tap ignores the answer).
    typealias Handler = @Sendable (CGEventType, CGEvent) -> Bool

    private let handler: Handler
    /// Called once when the tap ends without `stop` (macOS invalidated it: Accessibility revoked or
    /// granted again, often after a rebuild), so its owner can start a new one.
    private let onEnd: (@Sendable () -> Void)?
    private let listenOnly: Bool
    private let mask: CGEventMask
    private let plumbing = NSLock()
    private var port: CFMachPort?
    private var runLoop: CFRunLoop?
    private let stopped = Mutex(false)
    /// Off: the tap stays made but macOS doesn't route events through it (M3.3's consuming tap,
    /// armed only while a suggestion shows).
    private let enabled = Mutex(true)

    private init(mask: CGEventMask, listenOnly: Bool, onEnd: (@Sendable () -> Void)?, handler: @escaping Handler) {
        self.mask = mask
        self.listenOnly = listenOnly
        self.onEnd = onEnd
        self.handler = handler
    }

    static func mask(_ types: [CGEventType]) -> CGEventMask {
        types.reduce(0) { $0 | 1 << CGEventMask($1.rawValue) }
    }

    /// Makes the tap on a new thread and waits (up to 2 s) until it runs there. Throws when macOS
    /// refuses it (no Accessibility, or no Input Monitoring for a listen-only tap) or is too slow.
    static func start(
        name: String, mask: CGEventMask, listenOnly: Bool, onEnd: (@Sendable () -> Void)? = nil, handler: @escaping Handler
    ) throws -> EventTapThread {
        let tap = EventTapThread(mask: mask, listenOnly: listenOnly, onEnd: onEnd, handler: handler)
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { tap.run(signalling: ready) }
        thread.name = name
        thread.qualityOfService = .userInteractive
        thread.start()
        guard ready.wait(timeout: .now() + 2) == .success else {
            tap.stop()  // A tap that turns up after this takes itself down.
            throw HotkeyTapError.timedOut
        }
        guard tap.plumbing.withLock({ tap.port != nil }) else { throw HotkeyTapError.accessibilityNotGranted }
        return tap
    }

    private func run(signalling ready: DispatchSemaphore) {
        let info = Unmanaged.passUnretained(self).toOpaque()
        guard
            // A listening tap goes last, so it sees only keys that reach the app: never the Tab or
            // ` a consuming tap took for a suggestion (they'd count as typed into the field).
            let port = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: listenOnly ? .tailAppendEventTap : .headInsertEventTap,
                options: listenOnly ? .listenOnly : .defaultTap,
                eventsOfInterest: mask, callback: eventTapThreadCallback, userInfo: info)
        else {
            ready.signal()
            return
        }
        // An active tap nobody services holds up every key: never leave one behind.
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
        if stopped.withLock({ $0 }) {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
            ready.signal()
            return
        }
        if !enabled.withLock({ $0 }) { CGEvent.tapEnable(tap: port, enable: false) }
        ready.signal()
        CFRunLoopRun()  // Until `stop` invalidates the port and stops the loop, or macOS does.
        let endedByUs = stopped.withLock { $0 }
        stop()
        if !endedByUs { onEnd?() }
    }

    /// Turns the tap on or off without removing it: off, it sees and holds up nothing. Cheap, so a
    /// consuming tap can be armed per suggestion.
    func setEnabled(_ on: Bool) {
        enabled.withLock { $0 = on }
        guard !stopped.withLock({ $0 }), let port = plumbing.withLock({ self.port }) else { return }
        CGEvent.tapEnable(tap: port, enable: on)
    }

    /// Removes the tap and ends its thread. Safe to call more than once, from any thread.
    func stop() {
        let first = stopped.withLock { stopped -> Bool in
            defer { stopped = true }
            return !stopped
        }
        guard first else { return }
        let (port, loop) = plumbing.withLock { (self.port, runLoop) }
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let loop { CFRunLoopStop(loop) }
    }

    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // macOS turns off a tap it thinks is slow: back on, unless it's meant to be off.
            if let port = plumbing.withLock({ self.port }), !stopped.withLock({ $0 }), enabled.withLock({ $0 }) {
                CGEvent.tapEnable(tap: port, enable: true)
            }
            return false
        }
        guard !stopped.withLock({ $0 }) else { return false }
        return handler(type, event) && !listenOnly
    }
}

private func eventTapThreadCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, info: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let info else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<EventTapThread>.fromOpaque(info).takeUnretainedValue()
    return tap.handle(type, event) ? nil : Unmanaged.passUnretained(event)
}
