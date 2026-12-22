import CoreText
import Foundation
import SwiftUI

/// The About window: the mark, the wordmark (its only appearance), the version and credits.
public struct AboutView: View {
    /// The `Window` scene's ID, for `openWindow(id:)`.
    public static let windowID = "about"

    private let version: String
    @State private var showsFontLicence = false
    @State private var showsAcknowledgments = false

    public init(version: String) {
        self.version = version
    }

    public var body: some View {
        VStack(spacing: 14) {
            MindoraMark(state: .idle)
                .frame(width: 96, height: 96)
            Wordmark()
                .padding(.top, -6)
            Text("Version \(version)")
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Text("A private, local-first assistant for your Mac.")
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            // GPL-3.0's notice, with the open-source parts one click away.
            VStack(spacing: 4) {
                Text(MindoraLicence.notice)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Acknowledgments\u{2026}") { showsAcknowledgments = true }
                    .buttonStyle(.link)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            Divider()
                .padding(.vertical, 4)
            VStack(spacing: 4) {
                Text("The wordmark is set in Bricolage Grotesque, by Mathieu Triay, under the SIL Open Font License 1.1.")
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Font Licence") { showsFontLicence = true }
                    .buttonStyle(.link)
                    .accessibilityLabel("Show the font licence")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(28)
        .frame(width: 340)
        .sheet(isPresented: $showsFontLicence) { FontLicenceSheet() }
        .sheet(isPresented: $showsAcknowledgments) { AcknowledgmentsSheet() }
    }
}

/// "Mind|ora": Bricolage Grotesque Bold, a blue cursor, "ora" in ghost gray. About window only;
/// everything else uses the system font.
struct Wordmark: View {
    var size: CGFloat = 40
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let font = BrandFonts.wordmark(size: size)
        HStack(alignment: .center, spacing: size * 0.04) {
            Text("Mind").foregroundStyle(Brand.markInk)
            TimelineView(.periodic(from: .now, by: 0.6)) { context in
                let on = reduceMotion || Int(context.date.timeIntervalSinceReferenceDate / 0.6) % 2 == 0
                RoundedRectangle(cornerRadius: size * 0.03)
                    .fill(Brand.blue)
                    .frame(width: size * 0.08, height: size * 0.92)
                    .opacity(on ? 1 : 0.25)
            }
            .frame(width: size * 0.08, height: size * 0.92)
            Text("ora").foregroundStyle(Brand.ghost)
        }
        .font(font)
        .dynamicTypeSize(.large)  // A logo: fixed size.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Mindora")
    }
}

/// The bundled wordmark font, registered for this process on first use.
enum BrandFonts {
    static let wordmarkName = "BricolageGrotesque-Bold"

    /// True once the font is available (registered now, or already).
    static let isRegistered: Bool = {
        guard let url = Bundle.module.url(forResource: wordmarkName, withExtension: "ttf") else { return false }
        var error: Unmanaged<CFError>?
        if CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) { return true }
        // Already registered (a second window, or tests) counts as success.
        return CTFontCreateWithName(wordmarkName as CFString, 12, nil).postScriptName == wordmarkName
    }()

    static func wordmark(size: CGFloat) -> Font {
        isRegistered ? .custom(wordmarkName, fixedSize: size) : .system(size: size, weight: .bold)
    }

    /// The font's licence, bundled next to it.
    static var licence: String {
        Bundle.module.url(forResource: "BricolageGrotesque-OFL", withExtension: "txt")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "SIL Open Font License 1.1"
    }
}

private extension CTFont {
    var postScriptName: String { CTFontCopyPostScriptName(self) as String }
}

private struct FontLicenceSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Bricolage Grotesque").font(.headline)
            ScrollView {
                Text(BrandFonts.licence)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 320)
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

// MARK: - Previews

#Preview("About") { AboutView(version: "2.0.0") }
#Preview("About, dark") { AboutView(version: "2.0.0").preferredColorScheme(.dark) }
#Preview("About, large text") { AboutView(version: "2.0.0").dynamicTypeSize(.accessibility2) }
