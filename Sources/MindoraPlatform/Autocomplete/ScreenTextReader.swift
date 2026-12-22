import CoreGraphics
import Foundation
import MindoraCore
import ScreenCaptureKit

/// Reads text in a screen region with Vision OCR (R5b's fallback for the conversation above a
/// field). Only with Screen Recording already granted: autocomplete never asks for it. Mindora's
/// own panels are left out of captures (`sharingType = .none`), so a suggestion is never read back.
public struct ScreenTextReader: ScreenTextReading {
    public init() {}

    /// The field's window alone (ScreenCaptureKit's window filter), cropped to `region`: a
    /// notification or another app's panel over it isn't in the picture. No matching window, no read.
    public func lines(in region: ScreenRect, window frame: ScreenRect, bundleID: String?) async -> [String] {
        guard CGPreflightScreenCaptureAccess(), let bundleID,
            let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
            let window = content.windows.first(where: { window in
                window.owningApplication?.bundleIdentifier == bundleID && Self.close(window.frame, frame)
            })
        else { return [] }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = CGRect(x: region.x - frame.x, y: region.y - frame.y, width: region.width, height: region.height)
        let scale = Double(filter.pointPixelScale)
        configuration.width = max(2, Int(region.width * scale))
        configuration.height = max(2, Int(region.height * scale))
        configuration.showsCursor = false
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) else { return [] }
        let text = await SlideOCR.read(image).text
        return text.split(whereSeparator: \.isNewline).map(String.init)
    }

    /// The same window: frames within a few points (Accessibility and ScreenCaptureKit round differently).
    static func close(_ a: CGRect, _ b: ScreenRect) -> Bool {
        abs(a.minX - b.x) <= 4 && abs(a.minY - b.y) <= 4 && abs(a.width - b.width) <= 4 && abs(a.height - b.height) <= 4
    }
}
