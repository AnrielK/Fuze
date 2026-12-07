import SwiftUI

struct StreamsView: View {
    @Environment(AddonStore.self) private var store
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    let context: PlaybackContext
    /// Ve skleněném modálním okně (z detailu) místo vložení do navigace.
    var modal = false

    private var type: String { context.item.type }
    private var videoID: String { context.videoID }

    private struct Source: Identifiable {
        let id = UUID()
        let addonName: String
        let addonBase: String
        let order: Int
        let stream: StreamItem
    }

    @State private var sources: [Source] = []
    @State private var failed: [String] = []
    @State private var loaded = false
    @State private var playing: Playback?
    @State private var resolveError: String?

    var body: some View {
        List {
            ForEach(sources) { source in
                Button { open(source) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(source.stream.name ?? source.addonName).font(.headline)
                        if let details = source.stream.description ?? source.stream.title {
                            Text(details).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(source.addonName).font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                .tint(.primary)
                .listRowBackground(Color.white.opacity(0.07))
                .contextMenu { externalPlayers(source.stream) }
            }
            ForEach(failed, id: \.self) {
                Text($0).font(.caption).foregroundStyle(.secondary).listRowBackground(Color.white.opacity(0.07))
            }
            if !loaded { ProgressView().frame(maxWidth: .infinity).listRowBackground(Color.clear) }
        }
        .scrollContentBackground(.hidden)
        .containerBackground(.clear, for: .navigation)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if modal {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Zavřít", systemImage: "xmark") { dismiss() }
                }
            }
        }
        .overlay {
            if loaded && sources.isEmpty && failed.isEmpty {
                ContentUnavailableView("Žádné zdroje", systemImage: "film.stack")
            }
        }
        .navigationTitle(context.title)
        .task { await load() }
        .fullScreenCover(item: $playing) { PlayerScreen(playback: $0) }
        .alert("Nelze přehrát", isPresented: Binding(get: { resolveError != nil }, set: { if !$0 { resolveError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(resolveError ?? "")
        }
    }

    private func open(_ source: Source) {
        // Výchozí přehrávač z Nastavení → Přehrávač.
        if let raw = source.stream.url, PlaybackPreferences.defaultPlayer != .fuze {
            openExternal(raw, in: PlaybackPreferences.defaultPlayer)
        } else if source.stream.url != nil {
            playing = Playback(stream: source.stream, addonBase: source.addonBase, context: context)
        } else if let url = source.stream.externalUrl.flatMap(URL.init(string:)) {
            openURL(url)
        }
    }

    /// Předání do externího přehrávače.
    @ViewBuilder
    private func externalPlayers(_ stream: StreamItem) -> some View {
        if let raw = stream.url {
            if PlaybackPreferences.defaultPlayer != .fuze {
                Button("Přehrát ve Fuze") {
                    if let source = sources.first(where: { $0.stream.url == raw }) {
                        playing = Playback(stream: source.stream, addonBase: source.addonBase, context: context)
                    }
                }
            }
            ForEach(PlaybackPreferences.Player.allCases.filter { $0 != .fuze }) { player in
                if player.url(for: raw) != nil {
                    Button("Otevřít v \(player.name)") { openExternal(raw, in: player) }
                }
            }
        }
    }

    /// Do jiné aplikace jde už odkaz vyžádaný z telefonu (Webshare je vázaný na IP adresu).
    private func openExternal(_ raw: String, in player: PlaybackPreferences.Player) {
        Task {
            var link = raw
            if let url = URL(string: raw) {
                do { link = try await StreamResolver.resolve(url).absoluteString } catch {
                    resolveError = error.localizedDescription
                    return
                }
            }
            if let external = player.url(for: link) { openURL(external) }
        }
    }

    private func load() async {
        guard !loaded else { return }
        sources = []
        failed = []
        let providers = store.addons.filter { $0.manifest.handles("stream", type: type, id: videoID) }
        await withTaskGroup(of: (Int, Addon, Result<[StreamItem], Error>).self) { group in
            for (order, addon) in providers.enumerated() {
                let type = type, videoID = videoID
                group.addTask {
                    do {
                        let streams = try await AddonClient.streams(base: addon.base, type: type, id: videoID)
                        return (order, addon, .success(streams))
                    } catch {
                        return (order, addon, .failure(error))
                    }
                }
            }
            for await (order, addon, result) in group {
                switch result {
                case .success(let streams):
                    // Torrenty (jen infoHash) tato verze nepřehrává.
                    sources += streams.filter { $0.url != nil || $0.externalUrl != nil }
                        .map { Source(addonName: addon.manifest.name, addonBase: addon.base, order: order, stream: $0) }
                    // Stabilní řazení zachová pořadí addonů i pořadí uvnitř addonu.
                    sources.sort { $0.order < $1.order }
                case .failure(let error):
                    failed.append("\(addon.manifest.name): \(error.localizedDescription)")
                }
            }
        }
        if !Task.isCancelled { loaded = true }
    }
}
