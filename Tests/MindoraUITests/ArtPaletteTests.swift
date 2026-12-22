import SwiftUI
import Testing

@testable import MindoraUI

/// N3: the album art's colours for the player.
@Suite struct ArtPaletteTests {
    private func samples(_ colours: [(h: Double, s: Double, v: Double, count: Int)]) -> [(h: Double, s: Double, v: Double)] {
        colours.flatMap { colour in Array(repeating: (h: colour.h, s: colour.s, v: colour.v), count: colour.count) }
    }

    @Test func aColourfulCoverGivesItsTwoHues() throws {
        // Mostly blue, some orange, a dark background.
        let palette = try #require(ArtPalette.from(samples: samples([(0.6, 0.8, 0.7, 300), (0.08, 0.9, 0.9, 120), (0, 0, 0.05, 156)])))
        #expect(abs(palette.primary.hue - 0.6) < 0.05)
        #expect(abs(palette.secondary.hue - 0.08) < 0.05)
        // Lifted to read on black.
        #expect(palette.primary.brightness >= 0.78)
    }

    @Test func aGreyCoverGivesNothing() {
        #expect(ArtPalette.from(samples: samples([(0, 0.05, 0.5, 400), (0, 0, 0.95, 176)])) == nil)
    }

    @Test func oneHueGivesALighterSecond() throws {
        let palette = try #require(ArtPalette.from(samples: samples([(0.33, 0.7, 0.6, 576)])))
        #expect(palette.secondary.hue == palette.primary.hue)
        #expect(palette.secondary.saturation < palette.primary.saturation)
    }

    @Test func calendarColoursParse() {
        #expect(Color(hex: "#1BADF8") != nil)
        #expect(Color(hex: "nope") == nil)
    }
}
