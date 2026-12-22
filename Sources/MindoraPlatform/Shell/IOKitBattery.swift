import CoreFoundation
import Foundation
import IOKit.ps
import MindoraCore
import Synchronization

/// The internal battery through IOKit's power-source API (N1 "Battery"). `changes()` is
/// event-driven: an `IOPSNotificationCreateRunLoopSource` on the main run loop and Low Power Mode's
/// notification, both only while someone is listening. Nothing polls.
public final class IOKitBattery: BatteryReading {
    public init() {}

    public func current() async -> BatteryState? {
        Self.read()
    }

    public func changes() -> AsyncStream<BatteryState?> {
        let (stream, continuation) = AsyncStream.makeStream(of: BatteryState?.self, bufferingPolicy: .bufferingNewest(1))
        let listener = Listener(continuation: continuation)
        listener.publish()
        listener.attach()
        continuation.onTermination = { _ in listener.detach() }
        return stream
    }

    /// The battery now; nil on a Mac without an internal battery. Cheap, from any thread.
    static func read() -> BatteryState? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return nil }
        let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] ?? []
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                description[kIOPSIsPresentKey] as? Bool ?? true,
                let capacity = description[kIOPSCurrentCapacityKey] as? Int,
                let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0
            else { continue }
            let pluggedIn = description[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
            let charging = description[kIOPSIsChargingKey] as? Bool ?? false
            // -1 while macOS is still estimating; 0 means nothing useful either.
            let toEmpty = (description[kIOPSTimeToEmptyKey] as? Int).flatMap { $0 > 0 ? $0 : nil }
            let toFull = (description[kIOPSTimeToFullChargeKey] as? Int).flatMap { $0 > 0 ? $0 : nil }
            return BatteryState(
                level: Int((Double(capacity) / Double(maximum) * 100).rounded()),
                isCharging: charging,
                isPluggedIn: pluggedIn,
                lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                minutesToEmpty: pluggedIn ? nil : toEmpty,
                minutesToFull: charging ? toFull : nil)
        }
        return nil
    }

    /// One `changes()` stream's sources. The run loop source's callback gets this object as its
    /// context (retained while attached).
    ///
    /// `@unchecked Sendable`: `source` and `observer` are only touched on the main thread (`attach`
    /// and `detach` hop there; the run loop source fires there); `last` is a Mutex.
    private final class Listener: @unchecked Sendable {
        let continuation: AsyncStream<BatteryState?>.Continuation
        /// The last state sent (outer nil: nothing sent yet), so repeats aren't sent again: IOKit
        /// notifies on every change of its time estimates too.
        private let last = Mutex<BatteryState??>(.none)
        private var source: CFRunLoopSource?
        private var observer: (any NSObjectProtocol)?
        private var detached = false

        init(continuation: AsyncStream<BatteryState?>.Continuation) {
            self.continuation = continuation
        }

        func publish() {
            let state = IOKitBattery.read()
            let changed = last.withLock { last -> Bool in
                if case .some(let sent) = last, sent == state { return false }
                last = .some(state)
                return true
            }
            if changed { continuation.yield(state) }
        }

        func attach() {
            DispatchQueue.main.async { [self] in
                guard !detached else { return }
                let context = Unmanaged.passRetained(self).toOpaque()
                // IOKit's callback, on the main run loop.
                let callback: IOPowerSourceCallbackType = { context in
                    guard let context else { return }
                    Unmanaged<Listener>.fromOpaque(context).takeUnretainedValue().publish()
                }
                if let source = IOPSNotificationCreateRunLoopSource(callback, context)?.takeRetainedValue() {
                    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
                    self.source = source
                } else {
                    Unmanaged<Listener>.fromOpaque(context).release()
                }
                observer = NotificationCenter.default.addObserver(
                    forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: nil
                ) { [weak self] _ in self?.publish() }
                publish()  // Anything that changed between the first reading and now.
            }
        }

        /// On the main thread, so a callback already running there finishes before the context is released.
        func detach() {
            DispatchQueue.main.async { [self] in
                detached = true
                if let source {
                    CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
                    CFRunLoopSourceInvalidate(source)
                    self.source = nil
                    Unmanaged.passUnretained(self).release()  // The retain `attach` gave the callback.
                }
                if let observer { NotificationCenter.default.removeObserver(observer) }
                observer = nil
            }
        }
    }
}

