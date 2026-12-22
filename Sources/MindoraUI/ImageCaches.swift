import AppKit
import MindoraCore

/// Images decoded once instead of on every render (Q1): now-playing artwork by track (its
/// position changes every poll, which re-renders the view), and file icons by path.
@MainActor
enum ImageCaches {
    private static var artwork: (key: String, image: NSImage?)?
    private static let icons = NSCache<NSString, NSImage>()

    static func artwork(for playing: NowPlaying) -> NSImage? {
        guard let data = playing.artwork else { return nil }
        let key = "\(playing.app)|\(playing.title)|\(playing.artist ?? "")|\(data.count)"
        if let artwork, artwork.key == key { return artwork.image }
        let image = NSImage(data: data)
        artwork = (key, image)
        return image
    }

    private static var palette: (key: String, palette: ArtPalette?)?

    /// The artwork's colours (N3), worked out once per track.
    static func palette(for playing: NowPlaying) -> ArtPalette? {
        guard let data = playing.artwork else { return nil }
        let key = "\(playing.app)|\(playing.title)|\(playing.artist ?? "")|\(data.count)"
        if let palette, palette.key == key { return palette.palette }
        let found = artwork(for: playing)?.cgImage(forProposedRect: nil, context: nil, hints: nil).flatMap(ArtPalette.from)
        palette = (key, found)
        return found
    }

    static func icon(forFile path: String) -> NSImage {
        if let cached = icons.object(forKey: path as NSString) { return cached }
        let icon = NSWorkspace.shared.icon(forFile: path)
        icons.setObject(icon, forKey: path as NSString)
        return icon
    }
}
