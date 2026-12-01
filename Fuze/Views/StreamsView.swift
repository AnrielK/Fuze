import SwiftUI

struct StreamsView: View {
    @Environment(AddonStore.self) private var store
    @Environment(\.openURL) private var openURL
    let context: PlaybackContext

    private var type: String { context.item.type }
    private var videoID: String { context.videoID }

    private struct Source: Identifiable {
        let id = UUID()
        let addonName: String
        let order: Int
        let stream: StreamItem
    }

    @State private var sources: [Source] = []
    @State private var failed: [String] = []
    @State private var loaded = false
    @State private var playing: Source?

    var body: some View {
        List {
            ForEach(sources) { source in
                Button { open(source.stream) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(source.stream.name ?? source.addonName).font(.headline)
                        if let details = source.stream.description ?? source.stream.title {
                            Text(details).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(source.addonName).font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                .tint(.primary)
                .contextMenu { externalPlayers(source.stream) }
            }
            ForEach(failed, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
            if !loaded { ProgressView() }
        }
        .overlay {
            if loaded && sources.isEmpty && failed.isEmpty {
                ContentUnavailableView("Žádné zdroje", systemImage: "film.stack")
            }
        }
        .navigationTitle(context.title)
        .task { await load() }
        .fullScreenCover(item: $playing) { source in
            if let url = source.stream.url.flatMap(URL.init(string:)) {
                PlayerView(url: url, headers: source.stream.headers, context: context)
            }
        }
    }

    private func open(_ stream: StreamItem) {
        if let url = stream.url.flatMap(URL.init(string:)) {
            // Addon nesmí přehrávači podstrčit místní soubor ani jiný protokol.
            guard ["http", "https", "rtmp", "rtsp"].contains(url.scheme?.lowercased()) else { return }
            playing = sources.first { $0.stream == stream }
        } else if let url = stream.externalUrl.flatMap(URL.init(string:)) {
            openURL(url)
        }
    }

    /// Předání do externího přehrávače.
    @ViewBuilder
    private func externalPlayers(_ stream: StreamItem) -> some View {
        if let raw = stream.url,
           let encoded = raw.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
            if let url = URL(string: "infuse://x-callback-url/play?url=\(encoded)") {
                Button("Otevřít v Infuse") { openURL(url) }
            }
            if let url = URL(string: "vlc-x-callback://x-callback-url/stream?url=\(encoded)") {
                Button("Otevřít ve VLC") { openURL(url) }
            }
        }
    }

    private func load() async {
        guard !loaded else { return }
        sources = []
        failed = []
        let providers = store.addons.filter { $0.manifest.handles("stream", type: type, id: videoID) }
        await withTaskGroup(of: (Int, String, Result<[StreamItem], Error>).self) { group in
            for (order, addon) in providers.enumerated() {
                let type = type, videoID = videoID
                group.addTask {
                    do {
                        let streams = try await AddonClient.streams(base: addon.base, type: type, id: videoID)
                        return (order, addon.manifest.name, .success(streams))
                    } catch {
                        return (order, addon.manifest.name, .failure(error))
                    }
                }
            }
            for await (order, name, result) in group {
                switch result {
                case .success(let streams):
                    // Torrenty (jen infoHash) tato verze nepřehrává.
                    sources += streams.filter { $0.url != nil || $0.externalUrl != nil }
                        .map { Source(addonName: name, order: order, stream: $0) }
                    // Stabilní řazení zachová pořadí addonů i pořadí uvnitř addonu.
                    sources.sort { $0.order < $1.order }
                case .failure(let error):
                    failed.append("\(name): \(error.localizedDescription)")
                }
            }
        }
        if !Task.isCancelled { loaded = true }
    }
}
