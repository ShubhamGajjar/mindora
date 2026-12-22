import Foundation
import MindoraCore
import SwiftUI

/// The answer to an "Ask about this meeting" question, above the composer. Text, so it sits on an
/// opaque surface (never on glass); each cited source jumps to its moment in the transcript.
struct AnswerCard: View {
    let exchange: AskExchange
    let onSource: (MeetingAnswer.Source) -> Void
    let onDismiss: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast
    @ScaledMetric(relativeTo: .body) private var maxHeight: CGFloat = 260

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(exchange.question)
                    .windowText(.label)
                    .foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help("Hide the answer")
                .accessibilityLabel("Hide the answer")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    content
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: maxHeight)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(contrast == .increased ? AnyShapeStyle(Palette.text.opacity(0.6)) : AnyShapeStyle(Palette.cardBorder)))
        .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Answer to: \(exchange.question)")
    }

    @ViewBuilder
    private var content: some View {
        if exchange.isBusy {
            HStack(spacing: 8) {
                MindoraMark(state: .thinking)
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)
                Text("Reading the meeting…")
                    .windowText(.body)
                    .foregroundStyle(Palette.secondaryText)
            }
            .accessibilityElement(children: .combine)
        } else if let failure = exchange.failure {
            Label(failure, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if let answer = exchange.answer {
            MarkdownBlocks(text: answer.text)
            if !answer.sources.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Sources")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(answer.sources) { source in
                        Button {
                            onSource(source)
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("[\(source.number)] \(Timestamp.text(source.at))")
                                    .font(.caption.monospacedDigit().weight(.medium))
                                    .foregroundStyle(Color.accentColor)
                                Text(source.excerpt.replacingOccurrences(of: "\n", with: " "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                        }
                        .buttonStyle(.plain)
                        .help("Jump to \(Timestamp.text(source.at)) in the transcript")
                        .accessibilityLabel("Source \(source.number), at \(Timestamp.spoken(source.at))")
                        .accessibilityHint("Jumps to that moment in the transcript")
                    }
                }
            }
            if let model = answer.model {
                Text("Answered by \(model)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

/// A bullet line, with inline Markdown.
struct BulletText: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("•").foregroundStyle(.secondary).accessibilityHidden(true)
            Text(MarkdownBlocks.inline(text))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .font(.callout)
    }
}

/// Block Markdown as written by another app or a model: headings, bullets (and task boxes),
/// quotes and paragraphs, with inline emphasis and links. Enough for summaries; not a full renderer.
struct MarkdownBlocks: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(Self.blocks(text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let title):
                    Text(Self.inline(title))
                        .font(level <= 2 ? .headline : .subheadline.weight(.semibold))
                        .padding(.top, 4)
                        .accessibilityAddTraits(.isHeader)
                case .bullet(let depth, let line):
                    BulletText(line).padding(.leading, CGFloat(depth) * 12)
                case .quote(let line):
                    Text(Self.inline(line))
                        .font(.callout.italic())
                        .foregroundStyle(.secondary)
                        .padding(.leading, 8)
                        .overlay(alignment: .leading) { Rectangle().fill(.separator).frame(width: 2) }
                case .paragraph(let line):
                    Text(Self.inline(line))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    enum Block: Equatable {
        case heading(Int, String)
        case bullet(Int, String)
        case quote(String)
        case paragraph(String)
    }

    static func blocks(_ text: String) -> [Block] {
        text.components(separatedBy: .newlines).compactMap { raw in
            let indent = raw.prefix { $0 == " " || $0 == "\t" }
            let depth = indent.filter { $0 == "\t" }.count + indent.filter { $0 == " " }.count / 2
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("%%") else { return nil }
            if line.hasPrefix("#") {
                let level = line.prefix { $0 == "#" }.count
                return .heading(level, line.dropFirst(level).trimmingCharacters(in: .whitespaces))
            }
            for marker in ["- [ ] ", "- [x] ", "- [X] ", "- ", "* ", "+ "] where line.hasPrefix(marker) {
                let done = marker.contains("x") || marker.contains("X")
                return .bullet(depth, (done ? "✓ " : "") + String(line.dropFirst(marker.count)))
            }
            if line.hasPrefix(">") { return .quote(line.dropFirst().trimmingCharacters(in: .whitespaces)) }
            return .paragraph(line)
        }
    }

    /// Inline Markdown (bold, italics, code, links), or the text as written if it doesn't parse.
    static func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}

// MARK: - Previews

private struct AnswerPreview: View {
    var body: some View {
        let busy = AskExchange(question: "Who owns the release notes?")
        var done = AskExchange(question: "Who owns the release notes?")
        done.answer = MeetingAnswer(
            text: "Arjun owns the release notes and shares a draft by **Wednesday** [1]. The review moved to Thursday [2].",
            sources: [
                .init(number: 1, at: 312, excerpt: "Arjun Mehta: I'll write the release notes and share a draft Wednesday."),
                .init(number: 2, at: 545, excerpt: "Priya Sharma: Review ko Thursday pe shift karte hain."),
            ], model: "ollama/gemma3:27b")
        var failed = AskExchange(question: "What did we decide about pricing?")
        failed.failure = "No model could answer. Start Ollama or LM Studio, then ask again."
        return VStack(spacing: 14) {
            AnswerCard(exchange: busy, onSource: { _ in }, onDismiss: {})
            AnswerCard(exchange: done, onSource: { _ in }, onDismiss: {})
            AnswerCard(exchange: failed, onSource: { _ in }, onDismiss: {})
            MarkdownBlocks(text: "## Overview\nBudget **approved** for Q1.\n- Infra spend capped\n\t- Load tests first\n- [x] Send the plan\n> \"Ship it\" (Priya)")
        }
        .padding()
        .frame(width: 560)
        .background(.background.secondary)
    }
}

#Preview("Answers") { AnswerPreview() }
#Preview("Answers, dark") { AnswerPreview().preferredColorScheme(.dark) }
#Preview("Answers, large text") { AnswerPreview().dynamicTypeSize(.accessibility2) }
