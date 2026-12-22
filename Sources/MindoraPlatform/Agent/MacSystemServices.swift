import AVFoundation
import AppKit
import CoreAudio
import CoreWLAN
import Foundation
import IOKit.ps
import ImageIO
import MindoraCore
import ScreenCaptureKit
import UniformTypeIdentifiers

/// The agent's apps, clipboard, screen, camera and system on macOS (M4.2).
public struct MacSystemServices: AgentSystemServices {
    public init() {}

    struct Failure: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    // MARK: Apps

    public func runningApps() async -> [AgentRunningApp] {
        await MainActor.run {
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            return NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.map {
                AgentRunningApp(name: $0.localizedName ?? $0.bundleIdentifier ?? "?", bundleID: $0.bundleIdentifier, frontmost: $0.processIdentifier == front)
            }
        }
    }

    /// A running app by name or bundle id.
    @MainActor static func running(_ app: String) -> NSRunningApplication? {
        let key = app.lowercased()
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        return apps.first { $0.bundleIdentifier?.lowercased() == key } ?? apps.first { $0.localizedName?.lowercased() == key }
            ?? apps.first { ($0.localizedName?.lowercased()).map { $0.hasPrefix(key) } ?? false }
    }

    /// An installed app by bundle id or name, in the usual folders.
    /// Where the agent may open apps from: an app in Downloads or on a disk image is never opened
    /// (A1 review: opening an app doesn't ask).
    static var applicationFolders: [String] {
        ["/Applications", "/System/Applications", "/System/Library/CoreServices", NSHomeDirectory() + "/Applications"]
    }

    static func inApplicationFolder(_ url: URL) -> Bool {
        // The path as installed, not where a link points: Safari sits behind a link into the
        // system's cryptex (A1 review). Standardizing still removes any "..".
        let path = url.standardizedFileURL.path
        return applicationFolders.contains { path.hasPrefix($0 + "/") }
    }

    @MainActor static func installed(_ app: String) -> URL? {
        if app.contains("."), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) {
            return inApplicationFolder(url) ? url : nil
        }
        let key = app.lowercased().replacingOccurrences(of: ".app", with: "")
        let folders = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"]
        var prefixMatch: URL?
        for folder in folders {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            for name in names where name.hasSuffix(".app") {
                let base = String(name.dropLast(4)).lowercased()
                if base == key { return URL(filePath: folder).appending(path: name) }
                if prefixMatch == nil, base.hasPrefix(key) || base.replacingOccurrences(of: "microsoft ", with: "") == key {
                    prefixMatch = URL(filePath: folder).appending(path: name)
                }
            }
        }
        return prefixMatch
    }

    public func openApp(exactly app: String) async throws -> String {
        let key = app.lowercased()
        func same(_ name: String?) -> Bool {
            guard let name = name?.lowercased() else { return false }
            return name == key || name.replacingOccurrences(of: "microsoft ", with: "") == key
        }
        let running = await MainActor.run { () -> NSRunningApplication? in
            let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
            return apps.first { $0.bundleIdentifier?.lowercased() == key } ?? apps.first { same($0.localizedName) }
        }
        if let running {
            _ = await MainActor.run { running.activate() }
            return await MainActor.run { running.localizedName ?? app }
        }
        let folders = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"]
        let url = folders.lazy.compactMap { folder in
            ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).first { $0.hasSuffix(".app") && same(String($0.dropLast(4))) }
                .map { URL(filePath: folder).appending(path: $0) }
        }.first
        guard let url else { throw Failure("no app is called exactly \(app)") }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let opened = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        return await MainActor.run { opened.localizedName ?? url.deletingPathExtension().lastPathComponent }
    }

    public func openApp(_ app: String) async throws -> String {
        if let running = await MainActor.run(body: { Self.running(app) }) {
            _ = await MainActor.run { running.activate() }
            return await MainActor.run { running.localizedName ?? app }
        }
        guard let url = await MainActor.run(body: { Self.installed(app) }) else { throw Failure("no app called \(app) is installed") }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let opened = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        return await MainActor.run { opened.localizedName ?? url.deletingPathExtension().lastPathComponent }
    }

    public func quitApp(_ app: String) async throws -> String {
        try await MainActor.run {
            // Exactly the app you approved: its bundle id or its whole name, never a guess from the
            // start of one (review fix: "Te" could quit Terminal or TextEdit).
            let key = app.lowercased()
            let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
            guard let running = apps.first(where: { $0.bundleIdentifier?.lowercased() == key }) ?? apps.first(where: { $0.localizedName?.lowercased() == key })
            else {
                let close = apps.compactMap(\.localizedName).filter { $0.lowercased().hasPrefix(key) }
                throw Failure("no running app is called \(app)" + (close.isEmpty ? "" : "; did you mean \(close.joined(separator: " or "))?"))
            }
            if running.bundleIdentifier == Bundle.main.bundleIdentifier { throw Failure("Mindora doesn't quit itself") }
            if running.bundleIdentifier == "com.apple.finder" { throw Failure("Finder stays open") }
            guard running.terminate() else { throw Failure("\(running.localizedName ?? app) didn't agree to quit") }
            return running.localizedName ?? app
        }
    }

    public func openURL(_ url: URL) async throws {
        let opened = await MainActor.run { NSWorkspace.shared.open(url) }
        if !opened { throw Failure("\(url.absoluteString) couldn't be opened") }
    }

    // MARK: Clipboard

    public func clipboardText() async -> String? {
        await MainActor.run { NSPasteboard.general.string(forType: .string) }
    }

    public func setClipboardText(_ text: String) async {
        await MainActor.run {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    // MARK: Screen

    /// The main display, without Mindora's own windows.
    static func captureMainDisplay() async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            throw Failure("no display to capture")
        }
        let own = content.windows.filter { $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingWindows: own)
        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        configuration.width = Int(CGFloat(display.width) * scale)
        configuration.height = Int(CGFloat(display.height) * scale)
        configuration.showsCursor = false
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }

    public func screenText() async throws -> String {
        await SlideOCR.read(try await Self.captureMainDisplay()).text
    }

    public func screenshot(to output: URL) async throws {
        try Self.write(try await Self.captureMainDisplay(), to: output, type: .png)
    }

    static func write(_ image: CGImage, to output: URL, type: UTType) throws {
        guard let destination = CGImageDestinationCreateWithURL(output as CFURL, type.identifier as CFString, 1, nil) else {
            throw Failure("\(output.lastPathComponent) couldn't be made")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure("\(output.lastPathComponent) couldn't be written") }
    }

    // MARK: Camera

    public func cameraStill(to output: URL) async throws {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .video) else { throw Failure("Mindora isn't allowed to use the camera") }
        default:
            throw Failure("Mindora isn't allowed to use the camera: turn it on in System Settings → Privacy & Security → Camera")
        }
        let data = try await StillCapture().take()
        try data.write(to: output, options: .atomic)
    }

    // MARK: System

    public func status() async -> AgentSystemStatus {
        var status = AgentSystemStatus()
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() {
            let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] ?? []
            for source in sources {
                guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                    description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
                else { continue }
                if let current = description[kIOPSCurrentCapacityKey] as? Int, let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0 {
                    status.battery = current * 100 / maximum
                }
                status.charging = description[kIOPSIsChargingKey] as? Bool
                status.onBattery = (description[kIOPSPowerSourceStateKey] as? String) == kIOPSBatteryPowerValue
            }
        }
        let wifi = CWWiFiClient.shared().interface()
        status.wifiOn = wifi?.powerOn()
        status.wifi = wifi?.ssid()
        if let device = Self.outputDevice() {
            status.volume = Self.volume(of: device).map { Int(($0 * 100).rounded()) }
            status.muted = Self.muted(device)
        }
        return status
    }

    public func setVolume(_ percent: Int) async throws {
        guard let device = Self.outputDevice() else { throw Failure("there's no sound output") }
        var value = Float32(min(max(percent, 0), 100)) / 100
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
        guard status == noErr else { throw Failure("the volume can't be set on this output (\(status))") }
        if percent > 0, Self.muted(device) == true {
            var unmute: UInt32 = 0
            var muteAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            AudioObjectSetPropertyData(device, &muteAddress, 0, nil, UInt32(MemoryLayout<UInt32>.size), &unmute)
        }
    }

    static func outputDevice() -> AudioObjectID? {
        var device = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != 0 ? device : nil
    }

    static func volume(of device: AudioObjectID) -> Float32? {
        var value = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    static func muted(_ device: AudioObjectID) -> Bool? {
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr ? value != 0 : nil
    }
}

/// One photo from the default camera: the session runs just long enough for exposure to settle.
final class StillCapture: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "dev.mindora.camera-still")
    private var continuation: CheckedContinuation<Data, any Error>?

    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    func take() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                self.continuation = continuation
                guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device),
                    session.canAddInput(input), session.canAddOutput(output)
                else { return finish(.failure(Failure(description: "no camera is available"))) }
                session.beginConfiguration()
                session.sessionPreset = .photo
                session.addInput(input)
                session.addOutput(output)
                session.commitConfiguration()
                session.startRunning()
                // Exposure and white balance settle in the first moments.
                queue.asyncAfter(deadline: .now() + 1.0) { [self] in
                    guard self.continuation != nil else { return }
                    // Without a running session and a live connection, capturePhoto raises an
                    // exception Swift can't catch (review fix).
                    guard session.isRunning, output.connection(with: .video)?.isActive == true else {
                        return finish(.failure(Failure(description: "the camera didn't start (another app may be using it)")))
                    }
                    let settings = output.availablePhotoCodecTypes.contains(.jpeg)
                        ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg]) : AVCapturePhotoSettings()
                    output.capturePhoto(with: settings, delegate: self)
                }
                queue.asyncAfter(deadline: .now() + 10) { [self] in finish(.failure(Failure(description: "the camera didn't take a photo"))) }
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: (any Error)?) {
        // Read here, where the photo is handed over; only the bytes cross to the queue.
        let data = photo.fileDataRepresentation()
        let problem = error.map { "\($0.localizedDescription)" }
        queue.async { [self] in
            if let data, problem == nil {
                finish(.success(data))
            } else {
                finish(.failure(Failure(description: problem ?? "the photo couldn't be read")))
            }
        }
    }

    /// On `queue`: resumes once, and stops the camera.
    private func finish(_ result: Result<Data, any Error>) {
        guard let continuation else { return }
        self.continuation = nil
        if session.isRunning { session.stopRunning() }
        continuation.resume(with: result)
    }
}
