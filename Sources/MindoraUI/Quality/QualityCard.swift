import MindoraCore
import SwiftUI

/// MQ1's Quality card: how much you change what Mindora writes, and how its summaries check out.
/// Numbers only. Placement: Today › Statistics, beside the other features' cards (the redesign
/// decides where).
public struct QualityCard: View {
    let report: QualityReport

    public init(report: QualityReport) {
        self.report = report
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Quality").font(.headline).foregroundStyle(Palette.text)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                row("Dictation words you changed", rate: report.postEdit.rate, detail: "\(report.postEdit.total) words checked")
                row("Hinglish typed without the model", rate: report.romanizer.rate, detail: "\(report.romanizer.total) romanized")
                row("Suggestions taken", rate: report.acceptance.rate, detail: "\(report.acceptance.total) shown")
                row("Taken and still there 30 s later", rate: report.keeping.rate, detail: "\(report.keeping.total) checked")
                row("Replay: first word right", rate: report.replay.rate, detail: "\(report.replay.total) of your sentences")
                row("Summary points not found in the transcript", rate: report.flags.rate, detail: "\(report.flags.total) checked")
                row("Summaries you edited", rate: Eval.rate(report.edited, of: report.summaries), detail: "\(report.summaries) written")
            }
            Text("Counts only: no text you typed, said or kept is in these numbers.")
                .font(.caption).foregroundStyle(Palette.secondaryText)
        }
        .padding(14)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Palette.cardBorder))
    }

    private func row(_ title: String, rate: Double?, detail: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(Palette.text)
            Text(Eval.percent(rate)).monospacedDigit().foregroundStyle(Palette.text)
            Text(detail).font(.caption).foregroundStyle(Palette.secondaryText)
        }
    }
}

/// MQ5's "Your style": per kind of app, the style measured from what you kept, a switch to use it,
/// your rules, and rules proposed from your edits. Placement: Settings → Dictation (the redesign
/// decides where).
public struct DictationStyleCard: View {
    @Bindable var model: DictationStyleModel

    public init(model: DictationStyleModel) {
        self.model = model
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Your style").font(.headline).foregroundStyle(Palette.text)
            Text(
                model.keepsEdits
                    ? "Learned from the dictations you kept (sealed, 30 days). Used only where you turn it on."
                    : "Mindora isn't keeping what you change after dictating, so there's nothing to learn from yet."
            )
            .font(.caption).foregroundStyle(Palette.secondaryText)
            ForEach(DictationStyleModel.categories) { category in
                categoryRow(category)
            }
            if !model.proposals.isEmpty {
                Divider()
                Text("Proposed from your edits").font(.subheadline.weight(.semibold)).foregroundStyle(Palette.text)
                ForEach(model.proposals) { proposal in
                    HStack {
                        Text("\(proposal.category.title): \(proposal.rule)").foregroundStyle(Palette.text)
                        Spacer()
                        Button("Add") { model.accept(proposal) }
                        Button("Dismiss") { model.dismiss(proposal) }
                    }
                }
            }
            if model.spellings > 0 {
                Text("\(model.spellings) Hinglish and Gujlish spellings of yours are used after romanizing.")
                    .font(.caption).foregroundStyle(Palette.secondaryText)
            }
        }
        .task { await model.load() }
    }

    private func categoryRow(_ category: AppCategory) -> some View {
        let card = model.card(category)
        let samples = model.traits[category]?.samples ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            Toggle(
                isOn: Binding(get: { model.card(category).enabled }, set: { model.setEnabled($0, for: category) })
            ) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(category.title).foregroundStyle(Palette.text)
                    Text(samples == 0 ? "No dictations kept here yet" : "\(samples) dictations kept · " + (model.rules(category).joined(separator: " ")))
                        .font(.caption).foregroundStyle(Palette.secondaryText).lineLimit(2)
                }
            }
            if card.enabled {
                TextField(
                    "Your rules, one a line", text: Binding(get: { model.card(category).rules.joined(separator: "\n") }, set: { model.setRules($0, for: category) }),
                    axis: .vertical
                )
                .lineLimit(2...5)
                Toggle("Two of my dictations here as examples", isOn: Binding(get: { model.card(category).examples }, set: { model.setExamples($0, for: category) }))
                    .font(.caption)
            }
        }
    }
}
