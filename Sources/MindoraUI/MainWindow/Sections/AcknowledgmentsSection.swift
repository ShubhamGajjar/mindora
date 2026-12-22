import AppKit
import SwiftUI

/// The open-source code inside Mindora.app, with its copyright and licence (2026-12-21). MIT, BSD
/// and Apache require their notices to travel with the app, and GPL-3.0 asks an interactive app to
/// show its own licence and that it has no warranty. Kept in step with THIRD_PARTY_NOTICES.md,
/// which the app bundles in full (`AcknowledgmentsSheet`).
struct Acknowledgment: Identifiable, Hashable {
    let name: String
    let credit: String
    let licence: String
    let url: String
    var id: String { name }

    /// Only what's built into Mindora.app: the terminal UI's crates ship apart from it.
    static let all: [Acknowledgment] = [
        Acknowledgment(name: "Sparkle", credit: "Copyright (c) 2006-2013 Andy Matuschak and others", licence: "MIT", url: "https://github.com/sparkle-project/Sparkle"),
        Acknowledgment(name: "GRDB.swift", credit: "Copyright (C) 2015-2025 Gwendal Roué", licence: "MIT", url: "https://github.com/groue/GRDB.swift"),
        Acknowledgment(name: "swift-log", credit: "Copyright 2018, 2019 The SwiftLog Project", licence: "Apache-2.0", url: "https://github.com/apple/swift-log"),
        Acknowledgment(name: "FluidAudio", credit: "FluidInference; with fastcluster, © 2011 Daniel Müllner (BSD-2-Clause)", licence: "Apache-2.0", url: "https://github.com/FluidInference/FluidAudio"),
        Acknowledgment(name: "llama.cpp", credit: "Copyright (c) 2023-2026 The ggml authors", licence: "MIT", url: "https://github.com/ggml-org/llama.cpp"),
        Acknowledgment(name: "mediaremote-adapter", credit: "Copyright (c) 2025, Jonas van den Berg and contributors", licence: "BSD-3-Clause", url: "https://github.com/ungive/mediaremote-adapter"),
        Acknowledgment(name: "Bricolage Grotesque", credit: "Copyright 2022 The Bricolage Grotesque Project Authors", licence: "SIL Open Font License 1.1", url: "https://github.com/ateliertriay/bricolage"),
        Acknowledgment(name: "Yogurt", credit: "Copyright (c) Frigade Inc.; Teams participant reading adapted from it", licence: "MIT", url: "https://github.com/FrigadeHQ/yogurt"),
    ]
}

/// Settings › General › Acknowledgments: Mindora's own licence, then each component.
struct AcknowledgmentsSection: View {
    @State private var showsNotices = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Mindora").font(.body.weight(.semibold))
                Text(MindoraLicence.notice).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 14) {
                    Button("GPL-3.0 Licence") { openURL(MindoraLicence.url) }
                    Button("Full Notices\u{2026}") { showsNotices = true }
                }
                .buttonStyle(.link)
                .font(.caption)
                .padding(.top, 2)
            }
            .padding(.vertical, 2)
            ForEach(Acknowledgment.all) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Button(item.name) { if let url = URL(string: item.url) { openURL(url) } }
                        .buttonStyle(.link)
                        .help(item.url)
                    Text("\(item.credit) \u{00B7} \(item.licence)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 1)
            }
        } header: {
            Text("Acknowledgments")
        } footer: {
            Text("The models you download (Gemma, Qwen, Llama, Parakeet, Nemotron, Silero and others) aren't part of Mindora; each comes under its own licence and terms.")
                .foregroundStyle(.secondary)
        }
        .sheet(isPresented: $showsNotices) { AcknowledgmentsSheet() }
    }
}

/// Mindora's own licence notice (GPL-3.0's "appropriate legal notices").
enum MindoraLicence {
    static let notice = "Copyright © 2026 the Mindora authors. Free software under the GNU General Public License, version 3 or later: you may share and change it under its terms. It comes with no warranty."
    static let url = URL(string: "https://www.gnu.org/licenses/gpl-3.0.html")!

    /// The bundled notices and licence texts, when the app carries them.
    static func bundled(_ name: String, _ ext: String?) -> String? {
        Bundle.main.url(forResource: name, withExtension: ext).flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }
}

/// Every notice and licence text in full, from the copies bundled in the app.
struct AcknowledgmentsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var page = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Show", selection: $page) {
                Text("Third-party notices").tag(0)
                Text("Mindora's licence").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            ScrollView {
                Text(text)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 420)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 640)
    }

    private var text: String {
        page == 0
            ? MindoraLicence.bundled("THIRD_PARTY_NOTICES", "md") ?? "The notices aren't in this build. They're in THIRD_PARTY_NOTICES.md beside Mindora's source."
            : MindoraLicence.bundled("LICENSE", nil) ?? "The licence isn't in this build. It's the GNU GPL version 3: \(MindoraLicence.url.absoluteString)"
    }
}
