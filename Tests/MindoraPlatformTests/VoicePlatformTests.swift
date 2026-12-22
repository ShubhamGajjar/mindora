import AVFoundation
import Foundation
import MindoraCore
import Testing
@testable import MindoraPlatform

// M5.1/M5.3: which voice says what. No sound is played.

@Suite struct VoicePlatformTests {
    @Test func theKindOfText() {
        #expect(MacSpeechSynthesizer.kind(of: "आज तीन मीटिंग हैं।", hint: nil) == "hi")
        #expect(MacSpeechSynthesizer.kind(of: "Aaj teen meetings hain, pehli 10 baje hai.", hint: nil) == "hinglish")
        #expect(MacSpeechSynthesizer.kind(of: "You have three meetings today.", hint: nil) == "en")
        #expect(MacSpeechSynthesizer.kind(of: "You have three meetings today.", hint: "en") == "en")
        #expect(MacSpeechSynthesizer.kind(of: "Vous avez trois réunions aujourd'hui.", hint: nil) == "fr")
        // English that shares a few short words with Hinglish stays English; a hint wins (review fix).
        #expect(MacSpeechSynthesizer.kind(of: "It's time to go to the store.", hint: nil) == "en")
        #expect(MacSpeechSynthesizer.kind(of: "Aaj teen meetings hain, pehli 10 baje hai.", hint: "en") == "en")
    }

    @Test func voicesForEachKind() {
        #expect(MacSpeechSynthesizer.voiceLanguage(for: "hi") == "hi-IN")
        #expect(MacSpeechSynthesizer.voiceLanguage(for: "hinglish") == "en-IN")
        #expect(MacSpeechSynthesizer.voiceLanguage(for: "en").hasPrefix("en"))
        // An English voice is always installed with macOS.
        #expect(MacSpeechSynthesizer.voice(for: "en-US")?.language.hasPrefix("en") == true)
    }
}
