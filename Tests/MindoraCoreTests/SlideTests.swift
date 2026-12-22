import Foundation
import Testing
@testable import MindoraCore

/// Synthetic call-window frames: a slide (text-like stripes, different per slide) on the left
/// three quarters, a strip of "video" that changes every frame on the right.
enum FakeScreen {
    static let width = ScreenThumb.size.width, height = ScreenThumb.size.height

    static func frame(slide: Int?, at time: Double, video: Bool = true, seed: UInt64 = 0, shift: Int = 0) -> ScreenThumb {
        var luma = [UInt8](repeating: 235, count: width * height)
        var random = seed &+ UInt64(time * 1000) &+ 1
        func next() -> UInt8 {
            random = random &* 6364136223846793005 &+ 1442695040888963407
            return UInt8(truncatingIfNeeded: random >> 56)
        }
        for y in 0..<height {
            for x in 0..<width {
                if x >= width * 3 / 4 {
                    if video { luma[y * width + x] = next() }  // Faces moving.
                } else if let slide, (8..<(height - 8)).contains(y) {
                    // Rows of "text": dark runs whose lengths depend on the slide.
                    let row = (y - 8) / 6, inRow = (y - 8) % 6
                    let lineLength = 30 + ((row * 37 + slide * 53) % 80)
                    if inRow < 3, (8..<(8 + lineLength)).contains(x - shift), ((x - shift) / (3 + (slide + row) % 4)) % 2 == 0 {
                        luma[y * width + x] = 30
                    }
                }
            }
        }
        return ScreenThumb(width: width, height: height, luma: luma, time: time)
    }
}

@Suite struct SlideDetectorTests {
    /// Feeds one frame a second; returns the candidates with their times.
    func run(_ slides: [(from: Double, slide: Int?)], until end: Double, video: Bool = true) -> [SlideCandidate] {
        var detector = SlideDetector()
        var found: [SlideCandidate] = []
        var t = 0.0
        while t <= end {
            let slide = slides.last { $0.from <= t }?.slide
            if let candidate = detector.add(FakeScreen.frame(slide: slide, at: t, video: video)) { found.append(candidate) }
            t += 1
        }
        return found
    }

    @Test func aStaticSlideIsTakenOnce() {
        let found = run([(0, nil), (15, 1)], until: 35)
        #expect(found.filter { !$0.first && $0.crop.width > 0.3 }.count == 1)
        #expect(found.last?.reason == .settled)
    }

    @Test func aChangeIsTakenOnceItHolds() {
        let found = run([(0, nil), (15, 1), (25, 2)], until: 30)
        // Shown at 25 s; taken once it held 1.5 s (two frames later at 1 fps), not on the change itself.
        #expect(found.last.map { $0.time >= 26.5 && $0.time <= 27 && $0.reason == .settled } == true)
    }

    @Test func movingVideoDoesntBlockOrTriggerSlides() {
        // Video changes every frame all along; only the slide changes count.
        let found = run([(0, nil), (15, 1), (23, 2), (31, 3)], until: 45).filter { !$0.first }
        #expect(found.count == 3)
        // The stage leaves out the video strip on the right.
        #expect(found.allSatisfy { $0.crop.x + $0.crop.width <= 0.81 })  // At most one block of bleed.
    }

    @Test func anAnimationThatSettlesGivesOneKeyframe() {
        // 10–12 s: the slide flickers between builds, then settles on slide 3.
        let found = run([(0, nil), (15, 1), (25, 2), (26, 3), (27, 2), (28, 3)], until: 40).filter { !$0.first }
        #expect(found.count == 2)
    }

    @Test func contentThatNeverSettlesIsSampled() {
        var detector = SlideDetector()
        var found: [SlideCandidate] = []
        for second in 0...60 {
            // A different picture every second: a demo or a scrolling page.
            if let candidate = detector.add(FakeScreen.frame(slide: second, at: Double(second), video: false)) { found.append(candidate) }
        }
        // The first picture once things settle around it, then a sample about every 25 s.
        #expect(found.dropFirst().allSatisfy { $0.reason == .sampled })
        #expect((2...4).contains(found.count))
    }

    @Test func captureNowTakesTheFrame() {
        var detector = SlideDetector()
        let candidate = detector.capture(FakeScreen.frame(slide: 4, at: 3))
        #expect(candidate.reason == .manual)
    }

    @Test func slidesClickedThroughEveryFewSecondsAreAllTaken() {
        let found = run([(0, nil), (15, 1), (23, 2), (26, 3), (29, 4), (32, 5), (35, 6)], until: 45).filter { !$0.first }
        #expect(found.count == 6)
    }

    @Test func theCropKeepsATitleAndItsBullets() {
        // A title band at the top, a blank band, then bullets: one stage, not two.
        var detector = SlideDetector()
        func slide(at t: Double) -> ScreenThumb {
            var thumb = FakeScreen.frame(slide: 1, at: t, video: false)
            for y in 20..<40 { for x in 0..<thumb.width { thumb.luma[y * thumb.width + x] = 235 } }  // The blank band.
            return thumb
        }
        var found: SlideCandidate?
        for t in 0..<5 { found = detector.add(slide(at: Double(t))) ?? found }
        let crop = try! #require(found).crop
        #expect(crop.y < 0.2 && crop.y + crop.height > 0.8)
    }

    @Test func onlySomeoneElsesShareMakesSlides() {
        let settled = SlideCandidate(time: 2, reason: .settled, crop: .full, stageShare: 0.9, hash: 0)
        #expect(!SlideTimeline.isShare(settled, textLength: 300, share: .none))  // A camera or gallery, however much text.
        #expect(!SlideTimeline.isShare(settled, textLength: 300, share: .selfSharing))  // Your own share: a placeholder.
        #expect(SlideTimeline.isShare(settled, textLength: 20, share: .othersSharing))
        #expect(!SlideTimeline.isShare(settled, textLength: 0, share: .othersSharing))  // A blank stage.
        let sampled = SlideCandidate(time: 2, reason: .sampled, crop: .full, stageShare: 0.9, hash: 0)
        #expect(!SlideTimeline.isShare(sampled, textLength: 50, share: .othersSharing))
        #expect(SlideTimeline.isShare(SlideCandidate(time: 0, reason: .manual, crop: .full, stageShare: 0, hash: 0), textLength: 0, share: .none))
    }

    @Test func aGridOfFacesIsNoShare() {
        // No slide: only moving video and a blank stage.
        let found = run([(0, nil)], until: 15)
        #expect(found.allSatisfy { !SlideTimeline.isShare($0, textLength: 60, share: .none) })
    }
}

@Suite struct DHashTests {
    @Test func samePictureSameHash() {
        let a = FakeScreen.frame(slide: 1, at: 0, video: false)
        #expect(DHash.distance(DHash.hash(a), DHash.hash(a)) == 0)
    }

    @Test func aSmallShiftStaysClose() {
        let a = FakeScreen.frame(slide: 1, at: 0, video: false), b = FakeScreen.frame(slide: 1, at: 0, video: false, shift: 1)
        #expect(DHash.distance(DHash.hash(a), DHash.hash(b)) <= SlideTimeline.sameSlide)
    }

    @Test func differentSlidesAreFarApart() {
        let a = FakeScreen.frame(slide: 1, at: 0, video: false), b = FakeScreen.frame(slide: 2, at: 0, video: false)
        #expect(DHash.distance(DHash.hash(a), DHash.hash(b)) > SlideTimeline.sameSlide)
    }
}

@Suite struct SlideTimelineTests {
    let crop = SlideRect(x: 0, y: 0, width: 0.75, height: 1)

    @Test func numbersSlidesAndLinksOnesShownAgain() {
        var timeline = SlideTimeline()
        let one = FakeScreen.frame(slide: 1, at: 0), two = FakeScreen.frame(slide: 2, at: 0)
        #expect(timeline.add(one, crop: crop, at: 5)?.number == 1)
        #expect(timeline.add(one, crop: crop, at: 9) == nil)  // Still showing.
        #expect(timeline.add(two, crop: crop, at: 30)?.number == 2)
        let again = timeline.add(one, crop: crop, at: 60)
        #expect(again?.number == 1 && again?.repeats == 1)
        #expect(timeline.showings.count == 3)
    }

    @Test func aRepeatIsFoundThoughItsCropDiffers() {
        var timeline = SlideTimeline()
        let one = FakeScreen.frame(slide: 1, at: 0), two = FakeScreen.frame(slide: 2, at: 0)
        _ = timeline.add(one, crop: SlideRect(x: 0, y: 0, width: 1, height: 1), at: 5)  // A still strip joined the stage.
        _ = timeline.add(two, crop: crop, at: 20)
        #expect(timeline.add(one, crop: crop, at: 40)?.repeats == 1)
    }

    @Test func aSlideSharedAgainAfterTheShareEndedIsAShowing() {
        var timeline = SlideTimeline()
        let one = FakeScreen.frame(slide: 1, at: 0)
        _ = timeline.add(one, crop: crop, at: 5)
        timeline.endShowing()  // Back to faces.
        let again = timeline.add(one, crop: crop, at: 600)
        #expect(again?.repeats == 1)
    }

    @Test func readsWhoIsPresentingFromTheWindow() {
        #expect(ShareState.of(windowText: "fpv-ggbj-xmf\nPriya Sharma is presenting\nPeople") == .othersSharing)
        #expect(ShareState.of(windowText: "You're viewing Rahul Mehta's screen") == .othersSharing)
        #expect(ShareState.of(windowText: "Priya Sharma (Presenting)") == .othersSharing)
        // Your own share, as Meet showed it: the line naming you doesn't make it someone else's.
        #expect(ShareState.of(windowText: "You're sharing your screen with everyone\nStop sharing\nAlex Doe is sharing their screen") == .selfSharing)
        #expect(ShareState.of(windowText: "Pinned\nRecents\nRatatui\nAlex Doe") == .none)
    }
}

/// Frames from FakeScreen; each image "reads" as the slide it shows.
final class FakeScreenSource: ScreenSource, @unchecked Sendable {
    let frames: [ScreenFrame]
    init(_ frames: [ScreenFrame]) { self.frames = frames }

    func start() async throws -> AsyncStream<ScreenFrame> {
        AsyncStream { continuation in
            for frame in frames { continuation.yield(frame) }
            continuation.finish()
        }
    }

    func stop() async {}
    func setPaused(_ paused: Bool) async {}
}

struct FakeSlideImage: SlideImage {
    let slide: Int?

    func save(crop: SlideRect, to base: URL) throws -> URL {
        let url = base.appendingPathExtension("webp")
        try Data("slide \(slide ?? 0)".utf8).write(to: url)
        return url
    }

    func readText(crop: SlideRect) async -> SlideText {
        guard let slide else { return SlideText(text: "Priya") }  // A face tile's name.
        if crop == .full { return SlideText(text: "Priya Sharma is presenting\nSlide \(slide) heading") }
        return SlideText(text: "Slide \(slide) heading\nA long line of body text about the plan for the quarter", title: "Slide \(slide) heading")
    }
}

func fakeFrames(_ plan: [(from: Double, slide: Int?)], until end: Double, start: Double = 100) -> [ScreenFrame] {
    stride(from: 0.0, through: end, by: 1).map { t in
        let slide = plan.last { $0.from <= t }?.slide
        return ScreenFrame(thumb: FakeScreen.frame(slide: slide, at: start + t), image: FakeSlideImage(slide: slide))
    }
}

@Suite struct SlideRecorderTests {
    @Test func savesEachSlideOnceAndLinksRepeats() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-slides-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try Store.inMemory()
        try await store.save(StoredMeeting(id: "mtg_SL", app: "teams", start: Date(), folder: folder.path))
        // Faces first, then slides 1, 2 and 1 again.
        let frames = fakeFrames([(0, nil), (15, 1), (30, 2), (45, 1)], until: 55)
        let recorder = SlideRecorder(source: FakeScreenSource(frames), store: store)
        await recorder.start(meetingID: "mtg_SL", folder: folder, origin: 100)
        try await Task.sleep(for: .milliseconds(300))
        let slides = await recorder.stop(at: 60)
        #expect(slides.map(\.number) == [1, 2, 1])
        #expect(slides.last?.repeats == 1 && slides.last?.file == slides.first?.file)
        #expect(slides.first?.title == "Slide 1 heading")
        #expect(slides.map { $0.end != nil } == [true, true, true])
        #expect(slides.first.map { $0.start >= 15 && $0.start <= 18 } == true)  // Seconds from the meeting's start.
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "slides").path)
        #expect(files.sorted() == ["slide-01.webp", "slide-02.webp"])
        #expect(try await store.slides(of: "mtg_SL").count == 3)
    }
}

@Suite struct SlideShareEndTests {
    @Test func theSlideEndsWhenTheShareDoes() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-slides-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Slide 1 from 5 s, faces again from 20 s, slide 1 again from 40 s.
        let frames = fakeFrames([(0, nil), (15, 1), (30, nil), (45, 1)], until: 60)
        let recorder = SlideRecorder(source: FakeScreenSource(frames))
        await recorder.start(meetingID: "mtg_E", folder: folder, origin: 100)
        try await Task.sleep(for: .milliseconds(300))
        let slides = await recorder.stop(at: 65)
        #expect(slides.map(\.number) == [1, 1])
        #expect(slides.first?.end.map { $0 >= 30 && $0 <= 34 } == true)  // Closed when the faces came back.
        #expect(slides.last?.repeats == 1)
    }
}

@Suite struct SlideNoteTests {
    @Test func rendersSlidesAndMarksThemInTheTranscript() {
        let note = MeetingNote(
            id: "mtg_N", app: "teams", start: Date(timeIntervalSince1970: 1_800_000_000), duration: 120,
            transcript: [
                TranscriptSegment(speaker: .them, start: 5, end: 8, text: "Let's begin."),
                TranscriptSegment(speaker: .them, start: 70, end: 75, text: "Here's the budget."),
            ],
            slides: [
                NoteSlide(number: 1, start: 60, title: "Quarterly budget", image: "Mindora/Meetings/_assets/mtg_N/slide-01.webp"),
                NoteSlide(number: 2, start: 90, title: nil, image: "Mindora/Meetings/_assets/mtg_N/slide-02.webp"),
                NoteSlide(number: 1, start: 100, title: "Quarterly budget", image: "Mindora/Meetings/_assets/mtg_N/slide-01.webp", repeats: 1),
            ])
        let body = note.slidesBody
        #expect(body.contains("### Slide 1 · Quarterly budget · ([01:00](mindora://meeting/mtg_N?t=60))"))
        #expect(body.contains("![[Mindora/Meetings/_assets/mtg_N/slide-01.webp]]"))
        #expect(body.contains("### Slide 2 · ([01:30]"))
        #expect(body.contains("_Shown again at ([01:40](mindora://meeting/mtg_N?t=100))._"))
        #expect(body.components(separatedBy: "### ").count == 3)  // The repeat isn't listed twice.
        let transcript = note.transcriptBody
        let lines = transcript.components(separatedBy: "\n")
        let marker = lines.firstIndex(of: "── Slide 1 · Quarterly budget ──")
        let budget = lines.firstIndex { $0.contains("Here's the budget.") }
        #expect(marker != nil && budget != nil && marker! < budget!)
        #expect(lines.contains("── Slide 2 ──"))  // After the last line.
        #expect(note.markdown.contains("%% mindora:begin slides"))
    }
}

@Suite struct SlideServiceTests {
    @Test func slidesReachTheNoteWithImagesInTheVault() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "mindora-vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: vault) }
        let store = try Store.inMemory()
        let events = EventBus()
        let config = try ConfigStore(url: vault.appending(path: ".mindora-test/config.json"))
        try await config.update { [path = vault.path] in $0.vault.path = path }
        let frames = fakeFrames([(0, nil), (15, 1), (25, 2)], until: 35)
        let service = MeetingService(
            store: store, config: config, events: events, jobs: JobQueue(store: store, events: events),
            meetingsFolder: vault.appending(path: ".mindora-test/meetings"),
            makeRecorder: { config, _, folder, store, events in
                MeetingRecorder(
                    app: config.meetings.app, meetingsFolder: folder,
                    me: ScriptedSource([]),
                    them: ScriptedSource([AudioChunk(samples: [1] + Array(repeating: 0, count: 31_999), hostTime: 100)]),
                    transcriber: { ScriptedTranscriber(words: [1: "Can everyone see my screen?"]) },
                    clock: { 100 }, store: store, events: events,
                    slides: SlideRecorder(source: FakeScreenSource(frames), store: store, events: events))
            },
            summarizer: { _, _, _ in throw ChatClientError.unreachable("none") })
        let (id, _) = try await service.start()
        try await Task.sleep(for: .milliseconds(300))
        let stopped = try #require(try await service.stop())
        let note = try String(contentsOfFile: try #require(stopped.notePath), encoding: .utf8)
        #expect(note.contains("## Slides"))
        #expect(note.contains("![[Mindora/Meetings/_assets/\(id)/slide-01.webp]]"))
        #expect(FileManager.default.fileExists(atPath: vault.appending(path: "Mindora/Meetings/_assets/\(id)/slide-02.webp").path))

        // Deleting them takes everything away: rows, images in both places, the section and the markers.
        #expect(try await service.deleteSlides(of: id) == 2)
        #expect(try await store.slides(of: id).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: vault.appending(path: "Mindora/Meetings/_assets/\(id)").path))
        #expect(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: stopped.folder).appending(path: "slides").path))
        let after = try String(contentsOfFile: try #require(stopped.notePath), encoding: .utf8)
        #expect(!after.contains("## Slides") && !after.contains("mindora:begin slides") && !after.contains("── Slide"))
        #expect(after.contains("Can everyone see my screen?"))
    }
}

@Suite struct SlideCaptureStatusTests {
    @Test func saysCapturingWhileFramesArriveAndStopsWhenTheyDont() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-slides-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let events = EventBus()
        var stream = await events.subscribe().makeAsyncIterator()
        // A few frames, then nothing: the window closed.
        let recorder = SlideRecorder(source: FakeScreenSource(fakeFrames([(0, nil)], until: 3)), events: events, quietAfter: .milliseconds(200))
        await recorder.start(meetingID: "mtg_C", folder: folder, origin: 100)
        var seen: [Bool] = []
        while seen.count < 2, let event = await stream.next() {
            if case .slideCapture(_, let active) = event { seen.append(active) }
        }
        #expect(seen == [true, false])
        _ = await recorder.stop(at: 5)
    }
}
