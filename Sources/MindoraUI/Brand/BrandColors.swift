import SwiftUI

/// Mindora's brand tokens, from `Resources/Brand.xcassets` (light and dark values).
///
/// What the colours mean: blue is working, red is recording, amber is waiting for you or a problem
/// to fix, green is done. Controls use the system accent colour (brand blue by default, from the app's
/// AccentColor); use these for the mark and for status.
public enum Brand {
    public static let carbon = Color("Carbon", bundle: .module)
    public static let blue = Color("BrandBlue", bundle: .module)
    /// Behind white text: the primary button. Stays light blue in dark mode, where white on the
    /// dark mode's brighter blue would be only 3.5 : 1 (D1).
    public static let blueFill = Color("BrandBlueFill", bundle: .module)
    public static let ghost = Color("Ghost", bundle: .module)
    public static let echoGray = Color("EchoGray", bundle: .module)
    public static let recording = Color("Recording", bundle: .module)
    /// Red words, such as "Recording now" or a timer: 4.7 : 1 on white, where `recording` is 3.9.
    public static let recordingText = Color("RecordingText", bundle: .module)
    /// Behind white text: the Stop button, in both modes.
    public static let recordingFill = Color("RecordingFill", bundle: .module)
    public static let needsApproval = Color("NeedsApproval", bundle: .module)
    public static let success = Color("Success", bundle: .module)
    /// The m: carbon on light backgrounds, white on dark ones.
    public static let markInk = Color("MarkInk", bundle: .module)
}

#Preview("Brand colours") {
    BrandSwatches()
}

#Preview("Brand colours, dark") {
    BrandSwatches().preferredColorScheme(.dark)
}

#Preview("Brand colours, large text") {
    BrandSwatches().dynamicTypeSize(.accessibility2)
}

private struct BrandSwatches: View {
    private let swatches: [(String, Color)] = [
        ("Carbon", Brand.carbon), ("Brand blue", Brand.blue), ("Brand blue fill", Brand.blueFill), ("Ghost", Brand.ghost), ("Echo gray", Brand.echoGray),
        ("Recording", Brand.recording), ("Recording text", Brand.recordingText), ("Recording fill", Brand.recordingFill), ("Needs approval", Brand.needsApproval), ("Success", Brand.success),
        ("Mark ink", Brand.markInk),
    ]

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
            ForEach(swatches, id: \.0) { name, color in
                GridRow {
                    RoundedRectangle(cornerRadius: 6).fill(color).frame(width: 44, height: 28)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
                    Text(name)
                }
            }
        }
        .padding()
        .background(.background)
    }
}
