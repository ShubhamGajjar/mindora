import AppKit
import ApplicationServices
import AudioToolbox
import CoreAudio
import CoreGraphics
import Darwin
import Foundation
import Logging
import MindoraCore
import Synchronization

/// The volume and brightness keys in a system-defined event's `data1` (N1). Pure, so it's tested
/// without a tap.
public enum SystemKeyEvent {
    /// NSEvent's subtype for special keys (NX_SUBTYPE_AUX_CONTROL_BUTTONS).
    public static let subtype = 8

    /// The NX_KEYTYPE_* codes handled.
    public enum Key: Int, Sendable, CaseIterable {
        case soundUp = 0
        case soundDown = 1
        case brightnessUp = 2
        case brightnessDown = 3
        case mute = 7

        public var kind: SystemLevelKind {
            switch self {
            case .soundUp, .soundDown, .mute: .volume
            case .brightnessUp, .brightnessDown: .brightness
            }
        }

        /// Up or down; nil for mute.
        public var isUp: Bool? {
            switch self {
            case .soundUp, .brightnessUp: true
            case .soundDown, .brightnessDown: false
            case .mute: nil
            }
        }
    }

    public struct Decoded: Sendable, Equatable {
        public var key: Key
        public var isDown: Bool
        /// A key-down macOS sends while the key is held.
        public var isRepeat: Bool

        public init(key: Key, isDown: Bool, isRepeat: Bool = false) {
            self.key = key
            self.isDown = isDown
            self.isRepeat = isRepeat
        }
    }

    /// Bits 16–31 hold the key code, bits 8–15 the state (0xA down, 0xB up), bit 0 the repeat flag.
    /// Nil for any other key or state.
    public static func decode(data1: Int) -> Decoded? {
        let code = (data1 & 0xFFFF_0000) >> 16
        let flags = data1 & 0xFFFF
        let state = (flags & 0xFF00) >> 8
        guard let key = Key(rawValue: code), state == 0xA || state == 0xB else { return nil }
        return Decoded(key: key, isDown: state == 0xA, isRepeat: flags & 0x1 != 0)
    }
}

/// Takes over the volume and brightness keys (N1 "Volume and brightness"): an active `CGEventTap`
/// on system-defined events sets the level itself, reports it for the notch and consumes the key,
/// so macOS's own overlay doesn't show. Volume is the default output device's virtual main volume
/// and mute (CoreAudio); brightness is the built-in display's, through the private DisplayServices
/// framework. A key it can't handle (no settable volume, DisplayServices or built-in display
/// missing, a call failing) passes to macOS untouched. Needs Accessibility.
///
/// The tap runs on a thread of its own (`EventTapThread`, like the other taps), not the main run
/// loop: a consuming tap holds up every system-defined event while its thread is busy.
public final class MediaKeyHUD: SystemKeys {
    private struct State {
        var tap: EventTapThread?
        var onLevel: (@Sendable (SystemLevel) -> Void)?
        /// Key codes whose key-down was consumed, so their key-up is too.
        var swallowed: Set<Int> = []
    }

    /// Shared with the tap's handler.
    private final class Shared: Sendable {
        let state = Mutex(State())
    }

    private let shared = Shared()
    private let log = Logger(label: "notch")

    /// NX_SYSDEFINED (NSEvent.EventType.systemDefined); CGEventType has no case for it.
    static let systemDefinedMask = CGEventMask(1) << 14

    public init() {}

    deinit {
        shared.state.withLock { $0.tap }?.stop()
    }

    /// Off the caller's actor: starting the tap waits up to 2 s for its thread (review fix: it
    /// blocked the main actor).
    @concurrent
    public func start(onLevel: @escaping @Sendable (SystemLevel) -> Void) async -> SystemKeysStart {
        guard AXIsProcessTrusted() else { return .needsAccessibility }
        // Already running: only the handler changes.
        let running = shared.state.withLock { state -> Bool in
            state.onLevel = onLevel
            return state.tap != nil
        }
        if running { return .started }
        let shared = shared
        let log = log
        do {
            let tap = try EventTapThread.start(
                name: "dev.mindora.notch.mediakeys", mask: Self.systemDefinedMask, listenOnly: false,
                onEnd: {
                    // macOS ended it (Accessibility changed): every key goes to macOS until `start` again.
                    shared.state.withLock {
                        $0.tap = nil
                        $0.swallowed = []
                    }
                    log.debug("media key tap ended by macOS")
                }
            ) { _, event in Self.handle(event, shared: shared) }
            let replaced = shared.state.withLock { state -> EventTapThread? in
                defer { state.tap = tap }
                return state.tap
            }
            replaced?.stop()  // Two starts at once: keep one tap.
            log.debug("media key tap started")
            return .started
        } catch HotkeyTapError.accessibilityNotGranted {
            return .needsAccessibility
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    @concurrent
    public func stop() async {
        let tap = shared.state.withLock { state -> EventTapThread? in
            defer {
                state.tap = nil
                state.onLevel = nil
                state.swallowed = []
            }
            return state.tap
        }
        tap?.stop()
        if tap != nil { log.debug("media key tap stopped") }
    }

    /// On the tap's thread: true consumes the event. Decides, sets the level and returns; never waits.
    private static func handle(_ event: CGEvent, shared: Shared) -> Bool {
        guard let nsEvent = NSEvent(cgEvent: event), nsEvent.type == .systemDefined,
            Int(nsEvent.subtype.rawValue) == SystemKeyEvent.subtype,
            let decoded = SystemKeyEvent.decode(data1: nsEvent.data1)
        else { return false }
        let code = decoded.key.rawValue
        guard decoded.isDown else {
            return shared.state.withLock { $0.swallowed.remove(code) != nil }
        }
        let flags = event.flags
        let fine = flags.contains(.maskAlternate) && flags.contains(.maskShift)
        let level = decoded.key.kind == .volume ? OutputVolume.press(decoded.key, fine: fine) : Brightness.press(decoded.key, fine: fine)
        guard let level else {
            shared.state.withLock { _ = $0.swallowed.remove(code) }
            return false
        }
        let onLevel = shared.state.withLock { state in
            state.swallowed.insert(code)
            return state.onLevel
        }
        onLevel?(level)
        return true
    }
}

// MARK: - Volume

/// The default output device's volume and mute through CoreAudio. Each call is a quick property
/// read or write, fine on the tap's thread.
enum OutputVolume {
    /// One press of a volume key: the level set, or nil when this device can't be set (the key then
    /// passes to macOS).
    static func press(_ key: SystemKeyEvent.Key, fine: Bool) -> SystemLevel? {
        guard let device = defaultOutputDevice() else { return nil }
        if let up = key.isUp {
            guard isSettable(device, volumeAddress), let volume = float(device, volumeAddress) else { return nil }
            let target = Float32(SystemLevelStep.next(Double(volume), up: up, fine: fine))
            guard setFloat(device, volumeAddress, target) else { return nil }
            // Changing the volume unmutes, as macOS does.
            var muted = (uint(device, muteAddress) ?? 0) != 0
            if muted, isSettable(device, muteAddress), setUInt(device, muteAddress, 0) { muted = false }
            return SystemLevel(kind: .volume, value: Double(target), muted: muted)
        }
        guard isSettable(device, muteAddress), let current = uint(device, muteAddress) else { return nil }
        let muted = current == 0
        guard setUInt(device, muteAddress, muted ? 1 : 0) else { return nil }
        return SystemLevel(kind: .volume, value: Double(float(device, volumeAddress) ?? 0), muted: muted)
    }

    static var volumeAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume, mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
    }

    static var muteAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    }

    static func defaultOutputDevice() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    private static func isSettable(_ device: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        guard AudioObjectHasProperty(device, &address) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(device, &address, &settable) == noErr && settable.boolValue
    }

    private static func float(_ device: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Float32? {
        var address = address
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func setFloat(_ device: AudioObjectID, _ address: AudioObjectPropertyAddress, _ value: Float32) -> Bool {
        var address = address
        var value = value
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr
    }

    private static func uint(_ device: AudioObjectID, _ address: AudioObjectPropertyAddress) -> UInt32? {
        var address = address
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func setUInt(_ device: AudioObjectID, _ address: AudioObjectPropertyAddress, _ value: UInt32) -> Bool {
        var address = address
        var value = value
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }
}

// MARK: - Brightness

/// The built-in display's brightness through DisplayServices, a private framework loaded at run
/// time. Missing (a later macOS) or failing, every brightness key passes to macOS.
enum Brightness {
    /// `@unchecked Sendable`: two C function pointers into a framework that stays loaded.
    private struct API: @unchecked Sendable {
        typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
        typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32
        let get: Get
        let set: Set
    }

    /// Loaded once, on first use.
    private static let api: API? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
            let get = dlsym(handle, "DisplayServicesGetBrightness"),
            let set = dlsym(handle, "DisplayServicesSetBrightness")
        else { return nil }
        return API(get: unsafeBitCast(get, to: API.Get.self), set: unsafeBitCast(set, to: API.Set.self))
    }()

    /// One press of a brightness key: the level set, or nil to let the key pass to macOS.
    static func press(_ key: SystemKeyEvent.Key, fine: Bool) -> SystemLevel? {
        guard let up = key.isUp, let api, let display = builtInDisplay() else { return nil }
        var current: Float = 0
        guard api.get(display, &current) == 0, current.isFinite else { return nil }
        let target = Float(SystemLevelStep.next(Double(current), up: up, fine: fine))
        guard api.set(display, target) == 0 else { return nil }
        return SystemLevel(kind: .brightness, value: Double(target))
    }

    /// The built-in display while it's online (not with the lid closed).
    static func builtInDisplay() -> CGDirectDisplayID? {
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(displays.count), &displays, &count) == .success else { return nil }
        return displays.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }
}
