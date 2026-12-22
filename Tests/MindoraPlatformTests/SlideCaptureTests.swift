import AppKit
import CoreGraphics
import Foundation
import MindoraCore
import Testing
@testable import MindoraPlatform

@Suite struct SlideCaptureTests {
    /// A 1280 × 720 slide with a big title and two lines of body text.
    func renderedSlide() -> CGImage {
        let size = NSSize(width: 1280, height: 720)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            ("Quarterly budget" as NSString).draw(at: NSPoint(x: 80, y: 560), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 72), .foregroundColor: NSColor.black])
            ("Hiring moves to the platform team" as NSString).draw(at: NSPoint(x: 80, y: 400), withAttributes: [.font: NSFont.systemFont(ofSize: 40), .foregroundColor: NSColor.black])
            ("Marketing keeps a sixty forty split" as NSString).draw(at: NSPoint(x: 80, y: 320), withAttributes: [.font: NSFont.systemFont(ofSize: 40), .foregroundColor: NSColor.black])
            return true
        }
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)!
    }

    @Test func readsTheSlidesTextAndTitle() async {
        let text = await SlideOCR.read(renderedSlide())
        #expect(text.title == "Quarterly budget")
        #expect(text.text.contains("platform team"))
        #expect(text.text.count >= SlideTimeline.minimumText)
    }

    @Test func savesACroppedImage() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mindora-slides-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = renderedSlide()
        let url = try CGSlideImage(image: source).save(crop: SlideRect(x: 0, y: 0, width: 0.5, height: 0.5), to: folder.appending(path: "slide-01"))
        #expect(["webp", "jpg"].contains(url.pathExtension))
        let saved = try #require(NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(saved.width == source.width / 2 && saved.height == source.height / 2)  // Half each way (2× on a Retina Mac).
    }

    @Test func shrinksFramesToTheDetectorsThumbnail() {
        let thumb = CallWindowCapture.thumb(renderedSlide(), at: 5)
        #expect(thumb?.width == ScreenThumb.size.width && thumb?.height == ScreenThumb.size.height)
        #expect(thumb.map { Set($0.luma).count > 2 } == true)  // Text drew dark pixels on the white.
    }
}

@Suite struct BrowserMeetTests {
    @Test func onlyAMeetCallCounts() {
        #expect(BrowserMeetWindows.isMeet(URL(string: "https://meet.google.com/abc-defg-hij")!))
        #expect(BrowserMeetWindows.isMeet(URL(string: "https://meet.google.com/abc-defg-hij?authuser=0")!))
        #expect(!BrowserMeetWindows.isMeet(URL(string: "https://meet.google.com/")!))  // The start page.
        #expect(!BrowserMeetWindows.isMeet(URL(string: "https://www.google.com/search?q=meet.google.com")!))
    }
}
