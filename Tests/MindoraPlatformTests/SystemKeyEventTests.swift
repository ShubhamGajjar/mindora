import Foundation
import MindoraCore
import Testing
@testable import MindoraPlatform

// N1: decoding the volume and brightness keys from a system-defined event's data1. Pure: no tap,
// and nothing touches the volume or brightness.

@Suite struct SystemKeyEventTests {
    /// data1 as macOS builds it: key code in bits 16–31, state (0xA down, 0xB up) in 8–15, repeat in bit 0.
    func data1(_ code: Int, down: Bool, repeating: Bool = false) -> Int {
        code << 16 | (down ? 0xA : 0xB) << 8 | (repeating ? 1 : 0)
    }

    @Test func decodesEachKeyDownAndUp() {
        let codes: [(Int, SystemKeyEvent.Key)] = [(0, .soundUp), (1, .soundDown), (2, .brightnessUp), (3, .brightnessDown), (7, .mute)]
        for (code, key) in codes {
            #expect(SystemKeyEvent.decode(data1: data1(code, down: true)) == .init(key: key, isDown: true))
            #expect(SystemKeyEvent.decode(data1: data1(code, down: false)) == .init(key: key, isDown: false))
        }
    }

    @Test func realEventValues() {
        // Sound up pressed: key 0, state 0xA → 0x00000A00.
        #expect(SystemKeyEvent.decode(data1: 0x0000_0A00) == .init(key: .soundUp, isDown: true))
        // Mute released: key 7, state 0xB → 0x00070B00.
        #expect(SystemKeyEvent.decode(data1: 0x0007_0B00) == .init(key: .mute, isDown: false))
        // Brightness down held: key 3, down, repeat bit → 0x00030A01.
        #expect(SystemKeyEvent.decode(data1: 0x0003_0A01) == .init(key: .brightnessDown, isDown: true, isRepeat: true))
    }

    @Test func otherKeysAndStatesAreIgnored() {
        #expect(SystemKeyEvent.decode(data1: data1(16, down: true)) == nil)  // Play.
        #expect(SystemKeyEvent.decode(data1: data1(17, down: true)) == nil)  // Next.
        #expect(SystemKeyEvent.decode(data1: data1(21, down: true)) == nil)  // Keyboard backlight.
        #expect(SystemKeyEvent.decode(data1: data1(4, down: true)) == nil)  // Help.
        #expect(SystemKeyEvent.decode(data1: 0x0000_0C00) == nil)  // Neither down nor up.
        #expect(SystemKeyEvent.decode(data1: 0) == nil)
    }

    @Test func keysKnowTheirKindAndDirection() {
        #expect(SystemKeyEvent.Key.soundUp.kind == .volume)
        #expect(SystemKeyEvent.Key.mute.kind == .volume)
        #expect(SystemKeyEvent.Key.brightnessDown.kind == .brightness)
        #expect(SystemKeyEvent.Key.soundUp.isUp == true)
        #expect(SystemKeyEvent.Key.brightnessDown.isUp == false)
        #expect(SystemKeyEvent.Key.mute.isUp == nil)
    }

    @Test func theTapListensOnlyToSystemDefinedEvents() {
        #expect(MediaKeyHUD.systemDefinedMask == 1 << 14)
    }
}
