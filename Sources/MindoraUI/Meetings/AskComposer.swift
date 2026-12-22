import MindoraCore
import SwiftUI

/// The floating "Ask about this meeting" pill: the mark, the question, and a blue send button. A
/// custom floating control, so it's Liquid Glass (interactive), with Send as a brand-blue
/// `.glassProminent` button in the same container; it only ever floats over content, and nothing
/// reads text through glass at rest. With Reduce Transparency it's an opaque field, and with
/// Increase Contrast it gets a clear border.
struct AskComposer: View {
    @Binding var question: String
    let prompt: String
    /// Bumped to put the cursor in the field (the header's Ask Mindora).
    var focusRequest = 0
    let onSubmit: () -> Void
    @Environment(\.reduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var focused: Bool
    @ScaledMetric(relativeTo: .body) private var markSize: CGFloat = 24
    /// The send arrow's box; the glass button adds its own padding around it.
    @ScaledMetric(relativeTo: .body) private var sendIcon: CGFloat = 17
    @ScaledMetric(relativeTo: .body) private var minHeight: CGFloat = 44

    private var isEmpty: Bool { question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        GlassEffectContainer {
            HStack(alignment: .center, spacing: 0) {
                MindoraMark(state: focused ? .listening : .idle, level: .constant(isEmpty ? 0.2 : 0.8))
                    .frame(width: markSize, height: markSize)
                    .padding(.leading, 17)
                    .accessibilityHidden(true)
                TextField(text: $question, prompt: Text(prompt).foregroundStyle(Palette.secondaryText), axis: .vertical) {
                    Text(prompt)
                }
                .textFieldStyle(.plain)
                .windowText(.body)
                .foregroundStyle(Palette.text)
                .lineLimit(1...4)
                .focused($focused)
                .onSubmit(submit)
                .padding(.leading, 12.5)
                .padding(.vertical, 12)
                .accessibilityLabel(prompt)
                Spacer(minLength: 8)
                Button(action: submit) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: sendIcon, height: sendIcon)
                }
                .adaptiveGlassButton(prominent: true)
                .buttonBorderShape(.circle)
                .tint(Brand.blue)
                .disabled(isEmpty)
                .padding(.trailing, 7)
                .help("Ask")
                .accessibilityLabel("Ask")
            }
            .frame(minHeight: minHeight)
            .contentShape(RoundedRectangle(cornerRadius: minHeight / 2, style: .continuous))
            .onTapGesture { focused = true }
            .surface(in: RoundedRectangle(cornerRadius: minHeight / 2, style: .continuous), reduceTransparency, contrast)
        }
        .onChange(of: focusRequest) { focused = true }
    }

    private func submit() {
        guard !isEmpty else { return }
        onSubmit()
    }
}

private extension View {
    /// Glass for the floating pill, with a hairline edge; an opaque surface when transparency is reduced.
    @ViewBuilder
    func surface<S: Shape>(in shape: S, _ reduceTransparency: Bool, _ contrast: ColorSchemeContrast) -> some View {
        let border = contrast == .increased ? AnyShapeStyle(Palette.text.opacity(0.6)) : AnyShapeStyle(Palette.buttonBorder)
        if reduceTransparency {
            background(Palette.buttonFill, in: shape)
                .overlay(shape.stroke(border, lineWidth: 1))
                .background(FloatingShadow(shape: shape))
        } else {
            glassEffect(.regular.interactive(), in: shape)
                .overlay(shape.stroke(border, lineWidth: contrast == .increased ? 1 : 0.5))
                .background(FloatingShadow(shape: shape))
        }
    }
}

/// A soft shadow under a floating shape, drawn only outside it so the glass above stays clear.
private struct FloatingShadow<S: Shape>: View {
    let shape: S

    var body: some View {
        shape
            .fill(Color.black.opacity(0.09))
            .blur(radius: 9)
            .offset(y: 5)
            .mask {
                ZStack {
                    Rectangle().padding(-40)
                    shape.blendMode(.destinationOut)
                }
                .compositingGroup()
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// MARK: - Previews

private struct ComposerPreview: View {
    @State private var empty = ""
    @State private var filled = "Who owns the release notes, and when are they due?"

    var body: some View {
        ZStack {
            // Content behind, as in the transcript, to judge the glass.
            VStack(alignment: .leading, spacing: 8) {
                ForEach(SampleMeetings.weeklySync().transcript.prefix(8)) { Text($0.text) }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            VStack(spacing: 16) {
                Spacer()
                AskComposer(question: $empty, prompt: "Ask about this meeting") {}
                AskComposer(question: $filled, prompt: "Ask about this meeting") {}
            }
            .padding()
        }
        .frame(width: 560, height: 360)
        .background(Palette.surface)
    }
}

#Preview("Ask composer") { ComposerPreview() }
#Preview("Ask composer, dark") { ComposerPreview().preferredColorScheme(.dark) }
#Preview("Ask composer, large text") { ComposerPreview().dynamicTypeSize(.accessibility2) }
