import Foundation

/// The text read off a slide (M1.5).
public struct SlideText: Sendable, Equatable {
    public var text: String
    /// The line in the largest type.
    public var title: String?

    public init(text: String = "", title: String? = nil) {
        self.text = text
        self.title = title
    }
}

/// One full-size frame, kept until the next arrives in case it becomes a slide.
public protocol SlideImage: Sendable {
    /// Saves the cropped frame next to `base` (a path without extension); returns the file written.
    func save(crop: SlideRect, to base: URL) throws -> URL
    /// The text in the cropped frame, read on this Mac.
    func readText(crop: SlideRect) async -> SlideText
}

public struct ScreenFrame: Sendable {
    public var thumb: ScreenThumb
    public var image: any SlideImage

    public init(thumb: ScreenThumb, image: any SlideImage) {
        self.thumb = thumb
        self.image = image
    }
}

/// Frames of the call window, about one a second (ScreenCaptureKit on macOS).
public protocol ScreenSource: Sendable {
    func start() async throws -> AsyncStream<ScreenFrame>
    func stop() async
    func setPaused(_ paused: Bool) async
}
