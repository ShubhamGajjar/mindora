import Foundation
import Logging

/// Captures the slides of one meeting (M1.5): frames from the call window go through the
/// detector; a kept frame that looks like shared content has its text read, its image saved
/// (unless it's a slide shown again) and a row stored.
public actor SlideRecorder {
    private let source: any ScreenSource
    private let store: Store?
    private let events: EventBus?
    private var detector = SlideDetector()
    private var timeline = SlideTimeline()
    private var latest: ScreenFrame?
    private var task: Task<Void, Never>?
    private var meetingID = ""
    private var folder = URL(fileURLWithPath: "/")
    private var origin: Double = 0
    private var paused = false
    private var open: StoredSlide?
    private var files: [Int: String] = [:]
    /// Whether frames are arriving (the call window is being captured), and when the last came.
    private var active = false
    private var lastFrame = ContinuousClock.now
    private var watchdog: Task<Void, Never>?
    /// Frames stop for this long: the capture ended (the window closed, permission was taken away).
    private let quietAfter: Duration
    /// Keeps run one at a time (each reads text, which suspends): the last one queued.
    private var pending: Task<Void, Never>?
    public private(set) var saved: [StoredSlide] = []
    private let log = Logger(label: "slides")

    public init(source: any ScreenSource, store: Store? = nil, events: EventBus? = nil, quietAfter: Duration = .seconds(5)) {
        self.quietAfter = quietAfter
        self.source = source
        self.store = store
        self.events = events
    }

    /// Starts watching. Without screen recording permission (or the call window) it logs and
    /// records no slides; the meeting goes on.
    public func start(meetingID: String, folder: URL, origin: Double) async {
        self.meetingID = meetingID
        self.folder = folder.appending(path: "slides", directoryHint: .isDirectory)
        self.origin = origin
        let frames: AsyncStream<ScreenFrame>
        do {
            frames = try await source.start()
        } catch {
            log.notice("No slides for this meeting", metadata: ["reason": "\(error)"])
            return
        }
        task = Task { [weak self] in
            for await frame in frames {
                guard let self else { return }
                await self.take(frame)
            }
        }
        let quiet = quietAfter
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                // Gone without a stop(): the loop ends too (Q2), instead of waking every second forever.
                guard let self else { return }
                await self.checkQuiet(quiet)
            }
        }
    }

    private func setActive(_ value: Bool) async {
        guard active != value else { return }
        active = value
        await events?.publish(.slideCapture(meetingID: meetingID, active: value))
    }

    private func checkQuiet(_ quiet: Duration) async {
        if active, ContinuousClock.now - lastFrame > quiet { await setActive(false) }
    }

    private func take(_ frame: ScreenFrame) async {
        latest = frame
        lastFrame = .now
        await setActive(true)
        guard !paused, let candidate = detector.add(frame.thumb) else { return }
        await enqueue(candidate, frame).value
    }

    /// Takes the current frame as a slide ("Capture now"). False when there's no frame yet.
    @discardableResult
    public func captureNow() async -> Bool {
        guard let frame = latest else { return false }
        await enqueue(detector.capture(frame.thumb), frame).value
        return true
    }

    private func enqueue(_ candidate: SlideCandidate, _ frame: ScreenFrame) -> Task<Void, Never> {
        let before = pending
        let task = Task {
            await before?.value
            await self.keep(candidate, frame)
        }
        pending = task
        return task
    }

    public func setPaused(_ paused: Bool) async {
        self.paused = paused
        await source.setPaused(paused)
    }

    private func keep(_ candidate: SlideCandidate, _ frame: ScreenFrame) async {
        let text = await frame.image.readText(crop: candidate.crop)
        // The call app says who's presenting somewhere in its window (often outside the stage).
        let window = candidate.crop == .full ? text : await frame.image.readText(crop: .full)
        let time = max(0, candidate.time - origin)
        guard SlideTimeline.isShare(candidate, textLength: text.text.count, share: ShareState.of(windowText: window.text)) else {
            // The call is back to faces: the share ended, and so does its slide.
            if candidate.reason != .manual {
                await closeOpen(at: time)
                timeline.endShowing()
            }
            return
        }
        guard let showing = timeline.add(frame.thumb, crop: candidate.crop, at: time) else { return }
        await closeOpen(at: time)
        let file: String
        if let repeats = showing.repeats, let earlier = files[repeats] {
            file = earlier
        } else {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                file = try frame.image.save(crop: candidate.crop, to: folder.appending(path: String(format: "slide-%02d", showing.number))).path
            } catch {
                log.error("Couldn't save slide \(showing.number)", metadata: ["error": "\(error)"])
                return
            }
            files[showing.number] = file
        }
        var slide = StoredSlide(
            meetingId: meetingID, number: showing.number, start: time, hash: showing.hash, text: text.text, title: text.title, file: file,
            repeats: showing.repeats)
        if let store { slide = (try? await store.saveSlide(slide)) ?? slide }
        open = slide
        saved.append(slide)
        await events?.publish(.slideCaptured(meetingID: meetingID, number: showing.number))
    }

    private func closeOpen(at time: Double) async {
        guard var current = open else { return }
        current.end = time
        if let id = current.id { try? await store?.endSlide(id, at: time) }
        if let index = saved.lastIndex(where: { $0.start == current.start && $0.number == current.number }) { saved[index].end = time }
        open = nil
    }

    /// Stops capturing; the last slide ends at `time` (seconds from the meeting's start).
    public func stop(at time: Double) async -> [StoredSlide] {
        await source.stop()
        task?.cancel()
        _ = await task?.value
        task = nil
        watchdog?.cancel()
        watchdog = nil
        await setActive(false)
        await pending?.value  // A slide still being read is saved before the last one closes.
        await closeOpen(at: time)
        return saved
    }
}
