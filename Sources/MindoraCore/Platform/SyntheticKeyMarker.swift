import Foundation

/// Mindora's own key events carry this in `eventSourceUserData` (dictation, autocomplete, and a
/// key the notch hands back to your app), so Mindora's taps know them from your typing. Here, not
/// in MindoraPlatform, so the notch (MindoraUI) can mark the keys it hands back too.
public enum SyntheticKeyMarker {
    public static let value: Int64 = 0x4D49_4E44  // "MIND"
}
