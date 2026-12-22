import MindoraCore
import SwiftUI

/// Emoji (M3.7): `:` and a name offers the emoji in its place, emoticons offer theirs, and your
/// skin tone and gender are used where an emoji has them. Tab swaps it in, as with a spelling fix.
struct AutocompleteEmojiPane: View {
    typealias Emoji = MindoraConfig.Autocomplete.Emoji
    let settings: AutocompleteSettings
    @State private var autocomplete = MindoraConfig.Autocomplete()
    /// The example's name, changed as you try others.
    @State private var trial = "fire"

    var body: some View {
        Form {
            Section {
                Toggle(isOn: binding(\.emoji.shortcodes)) {
                    Text("Suggest emoji after a colon")
                    Text("Type :fire or :tada, then Tab: the name becomes 🔥 or 🎉.")
                }
                Toggle(isOn: binding(\.emoji.emoticons)) {
                    Text("Turn emoticons into emoji")
                    Text(":) becomes 🙂, <3 becomes ❤️, :D becomes 😄. Tab swaps it in.")
                }
            } header: {
                Text("As you type")
            }

            Section {
                Picker("Skin tone", selection: binding(\.emoji.skinTone)) {
                    ForEach(Emoji.SkinTone.allCases) { tone in
                        Text(Self.sample("👋", tone: tone, gender: .neutral) + "  " + Self.title(tone)).tag(tone)
                    }
                }
                Picker("Gender", selection: binding(\.emoji.gender)) {
                    ForEach(Emoji.Gender.allCases) { gender in
                        Text(Self.sample("🤷", tone: autocomplete.emoji.skinTone, gender: gender) + "  " + Self.title(gender)).tag(gender)
                    }
                }
            } header: {
                Text("Your emoji")
            } footer: {
                Text("Used for emoji that come in skin tones, and gestures that have a woman's and a man's form.")
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    Text(":")
                    TextField("emoji name", text: $trial).textFieldStyle(.roundedBorder).frame(maxWidth: 200)
                    Spacer()
                    Text(EmojiSuggestions.search(trial, settings: autocomplete.emoji, limit: 8).joined(separator: " "))
                        .font(.title3)
                        .accessibilityLabel("Matches")
                }
            } header: {
                Text("Example: what a colon and a name offer")
            } footer: {
                Text("A preview only: type a name to see its emoji. The first match is the one offered as you type; names come from Unicode, plus the short ones used in Slack and GitHub (+1, tada, joy).")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task {
            for await config in await settings.config.changes() { autocomplete = config.autocomplete }
        }
    }

    private func binding<Value: Sendable>(_ path: WritableKeyPath<MindoraConfig.Autocomplete, Value>) -> Binding<Value> {
        autocompleteBinding($autocomplete, path, config: settings.config)
    }

    static func sample(_ emoji: String, tone: Emoji.SkinTone, gender: Emoji.Gender) -> String {
        EmojiSuggestions.search(emoji == "👋" ? "wave" : "shrug", settings: Emoji(skinTone: tone, gender: gender), limit: 1).first ?? emoji
    }

    static func title(_ tone: Emoji.SkinTone) -> String {
        switch tone {
        case .none: "Default"
        case .light: "Light"
        case .mediumLight: "Medium light"
        case .medium: "Medium"
        case .mediumDark: "Medium dark"
        case .dark: "Dark"
        }
    }

    static func title(_ gender: Emoji.Gender) -> String {
        switch gender {
        case .neutral: "Neutral"
        case .woman: "Woman"
        case .man: "Man"
        }
    }
}
