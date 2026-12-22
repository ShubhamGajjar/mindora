import AppKit
import SwiftUI

/// The main window's colours, light and dark (and stronger with Increase Contrast): the opaque
/// content surface, its text, cards, chips and hairlines, speaker names, and the sidebar's
/// selection. Brand blue and the status colours come from `Brand`.
///
/// Nonisolated: AppKit resolves dynamic colours wherever it draws.
nonisolated enum Palette {
    /// The content behind every screen: white, or near-black in dark mode. Never glass.
    static let surface = dynamic(light: 0xFFFFFF, dark: 0x1E1E20)
    /// Cards on the surface (a slide in the transcript, form groups): a step off it.
    static let raised = dynamic(light: 0xF5F5F7, dark: 0x2A2A2D)
    static let cardBorder = dynamic(light: 0xE2E2E4, dark: 0x404042, lightContrast: 0xB8B8BC, darkContrast: 0x6A6A6E)
    /// The line under a screen's header.
    static let hairline = dynamic(light: 0xEBEBEB, dark: 0x353537, lightContrast: 0xBDBDBD, darkContrast: 0x5C5C5F)
    static let text = dynamic(light: 0x1D1D1F, dark: 0xF5F5F7, lightContrast: 0x000000, darkContrast: 0xFFFFFF)
    static let secondaryText = dynamic(light: 0x6E6E73, dark: 0xA1A1A6, lightContrast: 0x48484C, darkContrast: 0xC7C7CC)
    /// A small capsule label ("English · Hinglish").
    static let chip = dynamic(light: 0xF5F5F7, dark: 0x2A2A2D)

    /// Header buttons: an outlined capsule on the surface.
    static let buttonFill = dynamic(light: 0xFFFFFF, dark: 0x3A393D)
    static let buttonBorder = dynamic(light: 0xE6E6E8, dark: 0x5A595D, lightContrast: 0x9E9EA3, darkContrast: 0x8E8E93)
    /// Text and symbols on brand blue: white in light mode, deep ink on the lighter dark-mode blue.
    static let onBrand = dynamic(light: 0xFFFFFF, dark: 0x0B1020)

    /// The sidebar's selected row: a soft brand-blue fill under brand-blue text.
    static let selectionFill = Color(nsColor: NSColor(name: nil) { @Sendable appearance in
        isDark(appearance) ? NSColor(srgb: 0x4D82FF, alpha: 0.25) : NSColor(srgb: 0x2F6BFF, alpha: 0.15)
    })
    static let selectionText = dynamic(light: 0x1D4FD8, dark: 0xB7CCFF, lightContrast: 0x0B3AA8, darkContrast: 0xD6E2FF)

    /// The sidebar's tint, the design's blue: a pale periwinkle in light mode, deep navy in dark.
    static let sidebarTint = dynamic(light: 0xC9D3F5, dark: 0x24304A)
    /// How strongly the tint covers the sidebar's glass.
    static let sidebarTintOpacity = 0.6

    /// A sidebar row under the pointer, and while it's pressed: a faint wash over the tint.
    static let sidebarHover = Color(nsColor: NSColor(name: nil) { @Sendable appearance in
        isDark(appearance) ? NSColor(white: 1, alpha: 0.08) : NSColor(white: 0, alpha: 0.06)
    })
    static let sidebarPressed = Color(nsColor: NSColor(name: nil) { @Sendable appearance in
        isDark(appearance) ? NSColor(white: 1, alpha: 0.14) : NSColor(white: 0, alpha: 0.11)
    })

    /// The sidebar's status card: frosted, letting a little of the sidebar's tint through.
    static let sidebarCard = Color(nsColor: NSColor(name: nil) { @Sendable appearance in
        isDark(appearance) ? NSColor(white: 1, alpha: 0.12) : NSColor(white: 1, alpha: 0.8)
    })
    static let sidebarCardBorder = Color(nsColor: NSColor(name: nil) { @Sendable appearance in
        isDark(appearance) ? NSColor(white: 1, alpha: 0.16) : NSColor(white: 0, alpha: 0.08)
    })
    /// A progress bar's empty part.
    static let track = Color(nsColor: NSColor(name: nil) { @Sendable appearance in
        isDark(appearance) ? NSColor(white: 1, alpha: 0.14) : NSColor(white: 0, alpha: 0.1)
    })

    /// Lines in a drawn slide (slides are light pages in either appearance).
    static let slideLine = Color(srgb: 0xD0D5DD)
    /// A slide thumbnail's edge: a hairline on white; none needed on dark.
    static let slideBorder = dynamic(light: 0xEBEBEB, dark: 0x2A2A2D)

    // MARK: Speakers

    /// "You" in the transcript.
    static let speakerYou = dynamic(light: 0x0F766E, dark: 0x6EE7A0)
    /// Everyone else, in the order they appear.
    static let speakers: [Color] = [
        dynamic(light: 0x2F6BFF, dark: 0x8FB0FF),
        dynamic(light: 0xB45309, dark: 0xFFC27A),
        dynamic(light: 0x7C3AED, dark: 0xC4B5FD),
        dynamic(light: 0xBE185D, dark: 0xF9A8D4),
        dynamic(light: 0x0E7490, dark: 0x67E8F9),
        dynamic(light: 0x4D7C0F, dark: 0xBEF264),
    ]

    /// A drawn slide's accent bar, by slide number: blue, red, teal, amber.
    static let slideAccents: [Color] = [
        dynamic(light: 0x2F6BFF, dark: 0x4D82FF), Color(srgb: 0xE5484D), Color(srgb: 0x0F766E), Color(srgb: 0xB45309),
    ]

    // MARK: Helpers

    private static let appearances: [NSAppearance.Name] = [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]

    static func isDark(_ appearance: NSAppearance) -> Bool {
        let match = appearance.bestMatch(from: appearances)
        return match == .darkAqua || match == .accessibilityHighContrastDarkAqua
    }

    static func isHighContrast(_ appearance: NSAppearance) -> Bool {
        let match = appearance.bestMatch(from: appearances)
        return match == .accessibilityHighContrastAqua || match == .accessibilityHighContrastDarkAqua
    }

    /// A colour with light and dark values (`0xRRGGBB`), and optional Increase Contrast values.
    static func dynamic(light: UInt32, dark: UInt32, lightContrast: UInt32? = nil, darkContrast: UInt32? = nil) -> Color {
        Color(nsColor: NSColor(name: nil) { @Sendable appearance in
            let value: UInt32 = isDark(appearance)
                ? (isHighContrast(appearance) ? darkContrast ?? dark : dark)
                : (isHighContrast(appearance) ? lightContrast ?? light : light)
            return NSColor(srgb: value)
        })
    }
}

extension NSColor {
    nonisolated convenience init(srgb value: UInt32, alpha: CGFloat = 1) {
        self.init(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255, blue: CGFloat(value & 0xFF) / 255,
            alpha: alpha)
    }
}

extension Color {
    nonisolated init(srgb value: UInt32) {
        self.init(nsColor: NSColor(srgb: value))
    }
}
