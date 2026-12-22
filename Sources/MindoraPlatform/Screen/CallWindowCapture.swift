import AppKit
import ApplicationServices
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ImageIO
import MindoraCore
import ScreenCaptureKit
import Synchronization
import UniformTypeIdentifiers
import Vision
import os

/// A window known to hold the call, and the part of it with the call (a browser's page, without
/// its sidebar and tabs). Screen points, top-left origin.
public struct CallWindowHint: Sendable, Equatable {
    public var window: CGRect
    public var content: CGRect?

    public init(window: CGRect, content: CGRect? = nil) {
        self.window = window
        self.content = content
    }
}

/// Frames of the call window, about one a second, for slides (M1.5). Only that window is
/// captured, never the screen, and only while Screen Recording is allowed. Until the permission
/// and the window are there it checks every few seconds, so allowing it mid-call starts slides.
public final class CallWindowCapture: NSObject, ScreenSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// The recording's call app: "teams", "zoom", "meet", "browser"…
    public let app: String
    /// Titles the call window may have (Teams' call windows, read from accessibility).
    private let titles: @Sendable () async -> [String]
    /// Frames of windows known to hold the call (browser windows showing Meet, read from accessibility).
    private let frames: @Sendable () async -> [CallWindowHint]
    /// Undoes what finding windows turned on in other apps.
    private let finishHints: @Sendable () async -> Void

    private struct State {
        var stream: StreamBox?
        var continuation: AsyncStream<ScreenFrame>.Continuation?
        var paused = false
        var stopped = false
        var last: (thumb: ScreenThumb, image: CGSlideImage)?
        var lastSent: Double = 0
        var search: Task<Void, Never>?
        var ticker: Task<Void, Never>?
        /// The captured window and its size, to follow a resize.
        var windowID: CGWindowID = 0
        var size = CGSize.zero
        /// The window's frame and when the page inside it was last looked for (Q4).
        var hintedFrame: CGRect?
        var hintedAt: ContinuousClock.Instant?
        /// The part of the window captured (window-relative points), when not all of it.
        var region: CGRect?
    }

    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "dev.mindora.screen")
    private let log = Logger(subsystem: "dev.mindora", category: "slides")
    private static let context = CIContext(options: [.cacheIntermediates: false])

    public init(
        app: String, titles: @escaping @Sendable () async -> [String] = { [] }, frames: @escaping @Sendable () async -> [CallWindowHint] = { [] },
        finishHints: @escaping @Sendable () async -> Void = {}
    ) {
        self.app = app
        self.titles = titles
        self.frames = frames
        self.finishHints = finishHints
    }

    public func start() async throws -> AsyncStream<ScreenFrame> {
        let (stream, continuation) = AsyncStream.makeStream(of: ScreenFrame.self, bufferingPolicy: .bufferingNewest(2))
        state.withLock { $0.continuation = continuation }
        searchForWindow()
        // ScreenCaptureKit sends a frame only when the window changes; the detector needs to see a
        // picture hold, so the last one is repeated each second while nothing new comes.
        let ticker = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self?.repeatLast()
                tick += 1
                // The window grows when someone shares (or you maximize it): the output follows.
                if tick % 5 == 0 { await self?.followResize() }
            }
        }
        state.withLock { $0.ticker = ticker }
        return stream
    }

    public func stop() async {
        let stream = state.withLock { state -> StreamBox? in
            state.stopped = true
            state.search?.cancel()
            state.ticker?.cancel()
            state.continuation?.finish()
            state.continuation = nil
            defer { state.stream = nil }
            return state.stream
        }
        try? await stream?.stream.stopCapture()
        await finishHints()
    }

    public func setPaused(_ paused: Bool) async {
        state.withLock { $0.paused = paused }
    }

    /// Looks for the call window every 5 s until it's found (and allowed), then streams it.
    private func searchForWindow() {
        let task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if await self.startStream() { return }
                try? await Task.sleep(for: .seconds(5))
            }
        }
        state.withLock { $0.search = task }
    }

    private func startStream() async -> Bool {
        guard CGPreflightScreenCaptureAccess(), !state.withLock({ $0.stopped }) else { return false }
        let hints = await frames()
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
            let window = Self.callWindow(in: content.windows, app: app, titles: await titles(), frames: hints)
        else { return false }
        // Only the part with the call: a browser's page, never its sidebar, tabs or address bar.
        let region = Self.region(of: window, hints: hints)
        // A browser is captured only by its page: without it the tabs, sidebar and address bar
        // (your other pages' titles) would be in every frame. It waits until the page is found.
        if app == "browser" || app == "meet", region == nil { return false }
        let configuration = SCStreamConfiguration()
        let size = Self.outputSize(for: region.map { CGRect(origin: window.frame.origin, size: $0.size) } ?? window.frame)
        configuration.width = Int(size.width)
        configuration.height = Int(size.height)
        if let region { configuration.sourceRect = region }
        configuration.scalesToFit = true
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = false
        configuration.queueDepth = 3
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await stream.startCapture()
        } catch {
            log.notice("Couldn't capture the call window: \(String(describing: error), privacy: .public)")
            return false
        }
        let box = StreamBox(stream: stream)
        let keep = state.withLock { state -> Bool in
            guard !state.stopped else { return false }
            state.stream = box
            state.windowID = window.windowID
            state.size = size
            state.region = region
            return true
        }
        if !keep { try? await stream.stopCapture() }
        log.notice("Capturing \(self.app, privacy: .public)'s call window for slides")
        return keep
    }

    /// Output pixels for a window frame in points: at the display's scale (Retina is 2×), at most 1920 wide.
    static func outputSize(for frame: CGRect) -> CGSize {
        let screen = NSScreen.screens.first { $0.frame.intersects(frame) } ?? NSScreen.main
        let backing = screen?.backingScaleFactor ?? 2
        let pixels = CGSize(width: frame.width * backing, height: frame.height * backing)
        let scale = min(1, 1920 / max(1, pixels.width))
        return CGSize(width: max(2, Int(pixels.width * scale) / 2 * 2), height: max(2, Int(pixels.height * scale) / 2 * 2))
    }

    /// Updates the stream's size when the captured window was resized.
    private func followResize() async {
        let (box, id, size, oldRegion) = state.withLock { ($0.stream, $0.windowID, $0.size, $0.region) }
        guard let box, id != 0, let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
            let window = content.windows.first(where: { $0.windowID == id })
        else { return }
        // The page is looked for again only when the window moved or changed size, or 10 s on
        // (Q4: every 5 s it walked every browser window's Accessibility tree for the whole call).
        let now = ContinuousClock.now
        let lookAgain = state.withLock { state in
            // Every 10 s at most otherwise (review fix: at a minute, a side panel opening in the same
            // window could put browser chrome into slides for that long).
            let due = state.hintedFrame != window.frame || state.hintedAt.map { now - $0 >= .seconds(10) } ?? true
            if due {
                state.hintedFrame = window.frame
                state.hintedAt = now
            }
            return due
        }
        let region = oldRegion == nil ? nil : (lookAgain ? Self.region(of: window, hints: await frames()) ?? oldRegion : oldRegion)
        let wanted = Self.outputSize(for: region.map { CGRect(origin: window.frame.origin, size: $0.size) } ?? window.frame)
        let regionMoved = region.map { r in oldRegion.map { !Self.matches(r, $0) } ?? true } ?? false
        guard regionMoved || abs(wanted.width - size.width) > 16 || abs(wanted.height - size.height) > 16 else { return }
        let configuration = SCStreamConfiguration()
        configuration.width = Int(wanted.width)
        configuration.height = Int(wanted.height)
        if let region { configuration.sourceRect = region }
        configuration.scalesToFit = true
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = false
        configuration.queueDepth = 3
        if (try? await box.stream.updateConfiguration(configuration)) != nil {
            state.withLock {
                $0.size = wanted
                $0.region = region
            }
        }
    }

    /// The window holding the call: a Teams window titled like the call, Zoom's meeting window, a
    /// browser window with Meet open; otherwise the app's largest window.
    /// The hint's content area relative to the window, when a hint matches it.
    static func region(of window: SCWindow, hints: [CallWindowHint]) -> CGRect? {
        guard let hint = hints.first(where: { matches($0.window, window.frame) }), let content = hint.content else { return nil }
        let relative = content.offsetBy(dx: -window.frame.minX, dy: -window.frame.minY)
            .intersection(CGRect(origin: .zero, size: window.frame.size))
        return relative.width >= 200 && relative.height >= 150 ? relative : nil
    }

    static func matches(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 4 && abs(a.minY - b.minY) <= 4 && abs(a.width - b.width) <= 4 && abs(a.height - b.height) <= 4
    }

    static func callWindow(in windows: [SCWindow], app: String, titles: [String], frames: [CallWindowHint] = []) -> SCWindow? {
        let mine = windows.filter { window in
            guard let bundle = window.owningApplication?.bundleIdentifier, window.frame.width >= 400, window.frame.height >= 300,
                window.windowLayer == 0, let owner = CallApp.from(bundleID: bundle)
            else { return false }
            return owner.id == app || (app == "meet" && owner == .browser) || (app == "browser" && owner == .browser)
        }
        let titled: (SCWindow) -> Bool = { window in
            let title = window.title ?? ""
            switch app {
            case "teams": return titles.contains { !$0.isEmpty && (title == $0 || title.contains($0) || $0.contains(title)) && !title.isEmpty }
            case "zoom": return title.hasPrefix("Zoom Meeting") || title.hasPrefix("Zoom Webinar") || title == "zoom floating video window"
            case "meet", "browser": return title.range(of: #"\bMeet\b"#, options: .regularExpression) != nil
            default: return false
            }
        }
        let area: (SCWindow) -> CGFloat = { $0.frame.width * $0.frame.height }
        // A window known to hold the call (a browser window whose page is on Meet), matched by where it is.
        let placed: (SCWindow) -> Bool = { window in frames.contains { matches($0.window, window.frame) } }
        if let match = mine.filter(placed).max(by: { area($0) < area($1) }) { return match }
        if let match = mine.filter(titled).max(by: { area($0) < area($1) }) { return match }
        // A browser without a Meet tab in front isn't the call. Teams keeps chat in a window shaped
        // like the call's: without its call window's title (read with Accessibility) Mindora waits,
        // rather than capture the chat all meeting; only without Accessibility it takes the largest.
        if app == "meet" || app == "browser" || (app == "teams" && AXIsProcessTrusted()) { return nil }
        return mine.max(by: { area($0) < area($1) })
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
            let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
            let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
            let buffer = sampleBuffer.imageBuffer
        else { return }
        let image = CIImage(cvPixelBuffer: buffer)
        guard let cgImage = Self.context.createCGImage(image, from: image.extent), let thumb = Self.thumb(cgImage, at: HostClock.now()) else { return }
        send(thumb, CGSlideImage(image: cgImage))
    }

    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        log.notice("The call window's capture stopped: \(String(describing: error), privacy: .public)")
        // The window closed or moved to another app's control: look for it again.
        let again = state.withLock { state -> Bool in
            state.stream = nil
            return !state.stopped
        }
        if again { searchForWindow() }
    }

    private func send(_ thumb: ScreenThumb, _ image: CGSlideImage) {
        state.withLock { state in
            state.last = (thumb, image)
            state.lastSent = thumb.time
            guard !state.paused else { return }
            state.continuation?.yield(ScreenFrame(thumb: thumb, image: image))
        }
    }

    private func repeatLast() {
        state.withLock { state in
            let now = HostClock.now()
            guard let last = state.last, now - state.lastSent >= 0.9, !state.paused else { return }
            var thumb = last.thumb
            thumb.time = now
            state.lastSent = now
            state.continuation?.yield(ScreenFrame(thumb: thumb, image: last.image))
        }
    }

    /// The frame shrunk to the detector's grayscale thumbnail.
    static func thumb(_ image: CGImage, at time: Double) -> ScreenThumb? {
        let (width, height) = ScreenThumb.size
        var luma = [UInt8](repeating: 0, count: width * height)
        let drawn = luma.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? ScreenThumb(width: width, height: height, luma: luma, time: time) : nil
    }
}

/// The stream, touched only under the capture's lock or after it's taken out.
private struct StreamBox: @unchecked Sendable {
    let stream: SCStream
}

/// A captured frame: saved as WebP (or JPEG where ImageIO can't write WebP) and read with Vision.
struct CGSlideImage: SlideImage, @unchecked Sendable {
    let image: CGImage

    func cropped(_ crop: SlideRect) -> CGImage {
        let width = Double(image.width), height = Double(image.height)
        let rect = CGRect(x: crop.x * width, y: crop.y * height, width: crop.width * width, height: crop.height * height).integral
        return image.cropping(to: rect) ?? image
    }

    static let webP = (CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []).contains(UTType.webP.identifier)

    func save(crop: SlideRect, to base: URL) throws -> URL {
        let (type, ext) = Self.webP ? (UTType.webP, "webp") : (UTType.jpeg, "jpg")
        let url = base.appendingPathExtension(ext)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, cropped(crop), [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return url
    }

    func readText(crop: SlideRect) async -> SlideText {
        await SlideOCR.read(cropped(crop))
    }
}

/// Apple Vision text recognition, on this Mac.
public enum SlideOCR {
    public static func read(_ image: CGImage) async -> SlideText {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                request.automaticallyDetectsLanguage = true
                try? VNImageRequestHandler(cgImage: image).perform([request])
                let observations = request.results ?? []
                // Top to bottom, as read.
                let lines = observations.sorted { $0.boundingBox.maxY > $1.boundingBox.maxY }
                    .compactMap { observation in observation.topCandidates(1).first.map { (observation.boundingBox.height, $0.string) } }
                let title = lines.filter { $0.1.trimmingCharacters(in: .whitespaces).count >= 3 }.max { $0.0 < $1.0 }?.1
                continuation.resume(returning: SlideText(text: lines.map(\.1).joined(separator: "\n"), title: title))
            }
        }
    }
}
