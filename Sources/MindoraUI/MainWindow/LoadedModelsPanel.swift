import MindoraCore
import SwiftUI

/// One model in memory, for the sidebar's list: a server's (Ollama, LM Studio) or Mindora's own
/// autocomplete model in its engine helper.
public struct MemoryItem: Identifiable, Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case server(LoadedModel)
        case autocomplete
    }

    public var id: String
    public var name: String
    public var place: String
    public var bytes: Int64?
    public var source: Source
    /// What it's used for now ("chats and summaries", "autocomplete"); nil when nothing uses it.
    public var job: String?
}

/// What the list can do: read what's loaded now, and free one.
public struct ModelMemoryActions {
    public var list: @MainActor () async -> [MemoryItem]
    public var unload: @MainActor (MemoryItem) async -> Bool
    /// Where Auto unload (`models.autoUnload`) is kept; nil hides the switch.
    public var config: ConfigStore?
}

/// The sidebar card's popover (manual override): the models in memory with their size, an Unload
/// button each and Unload all. Unloading frees the memory now; a model loads again the next time
/// something asks for it.
struct LoadedModelsPanel: View {
    let actions: ModelMemoryActions
    var engine = EngineHealth.unknown
    /// Inside a card (Home): no padding of its own, as wide as the card. Otherwise a 340 pt popover.
    var inline = false
    let openModels: () -> Void
    @State private var items: [MemoryItem] = []
    @State private var loaded = false
    @State private var busy: Set<String> = []
    @State private var problem: String?
    /// Bound straight to the switch (no hand-made Binding: see HomeScreen's crash note), saved
    /// in `.onChange` when it differs from what `config.json` says.
    @State private var autoUnload = true
    @State private var savedAutoUnload = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Models in memory").font(.headline)
                Spacer()
                if !items.isEmpty {
                    Text(total).font(.callout).foregroundStyle(.secondary)
                }
            }
            if !loaded {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            } else if items.isEmpty {
                Text("No model is loaded.").foregroundStyle(.secondary)
            } else {
                VStack(spacing: 6) {
                    ForEach(items) { item in row(item) }
                }
            }
            if let problem {
                Text(problem).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if actions.config != nil {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Auto unload")
                        Text(autoUnload ? "Models leave memory after a while unused" : "Autocomplete and Ollama models stay loaded until you unload them")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Toggle("Auto unload", isOn: $autoUnload)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.small)
                }
            }
            Label(engine.line, systemImage: engineSymbol)
                .font(.caption)
                .foregroundStyle(engineColor)
            Divider()
            HStack {
                Button("Open Models", action: openModels)
                Spacer()
                Button("Unload all") { Task { await unloadAll() } }
                    .disabled(items.isEmpty || !busy.isEmpty)
            }
        }
        .padding(inline ? 0 : 14)
        .frame(width: inline ? nil : 340)
        .frame(maxWidth: inline ? .infinity : nil, alignment: .leading)
        .task { await refresh() }
        .onChange(of: autoUnload) { _, on in
            guard on != savedAutoUnload else { return }
            Task { await setAutoUnload(on) }
        }
    }

    private func row(_ item: MemoryItem) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                // Where it runs, what it's for, and its size: "Ollama · chats and summaries · 16 GB".
                Text([item.place, item.job ?? "not in use", item.bytes.map(Self.size)].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if busy.contains(item.id) {
                ProgressView().controlSize(.small)
            } else {
                Button("Unload") { Task { await unload(item) } }
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }

    private var engineSymbol: String {
        switch engine {
        case .ready: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .unknown: "circle.dotted"
        }
    }

    private var engineColor: Color {
        switch engine {
        case .ready: Brand.success
        case .failed: Brand.needsApproval
        case .unknown: .secondary
        }
    }

    private var total: String {
        Self.size(items.reduce(0) { $0 + ($1.bytes ?? 0) })
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory)
    }

    private func refresh() async {
        if let config = actions.config {
            savedAutoUnload = await config.config.models.autoUnload
            autoUnload = savedAutoUnload
        }
        items = await actions.list()
        loaded = true
    }

    private func setAutoUnload(_ on: Bool) async {
        guard let config = actions.config else { return }
        problem = nil
        do {
            _ = try await config.update { $0.models.autoUnload = on }
            savedAutoUnload = on
        } catch {
            autoUnload = savedAutoUnload
            problem = "Mindora couldn't save that: \(error.localizedDescription)"
        }
    }

    private func unload(_ item: MemoryItem) async {
        busy.insert(item.id)
        let freed = await actions.unload(item)
        busy.remove(item.id)
        problem = freed ? nil : "\(item.place) didn't unload \(item.name). Try it in \(item.place) itself."
        await refresh()
    }

    private func unloadAll() async {
        for item in items { await unload(item) }
    }
}
