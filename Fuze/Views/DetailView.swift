import SwiftUI

struct DetailView: View {
    @Environment(AddonStore.self) private var store
    @Environment(WatchStore.self) private var watch
    let item: MetaPreview

    @State private var meta: MetaDetail?
    @State private var loaded = false

    private var videos: [MetaDetail.Video] { meta?.videos?.compactMap(\.value) ?? [] }
    private var seasons: [Int] { Set(videos.map { $0.season ?? 0 }).sorted() }

    var body: some View {
        List {
            Section {
                AsyncImage(url: (meta?.background ?? item.poster).flatMap(URL.init(string:))) { image in
                    image.resizable().scaledToFit()
                } placeholder: {
                    Rectangle().fill(.quaternary).aspectRatio(16 / 9, contentMode: .fit)
                }
                .frame(maxWidth: .infinity, maxHeight: 320)
                .listRowInsets(EdgeInsets())

                if let info = meta?.releaseInfo { Text(info).foregroundStyle(.secondary) }
                if let description = meta?.description { Text(description) }
            }

            if !loaded {
                ProgressView()
            } else if item.type != "series" || videos.isEmpty {
                NavigationLink {
                    StreamsView(context: PlaybackContext(item: item, videoID: item.id, title: meta?.name ?? item.name))
                } label: {
                    Label("Zdroje", systemImage: "play.fill")
                }
            } else {
                ForEach(seasons, id: \.self) { season in
                    Section(season == 0 ? "Speciály" : "\(season). série") {
                        ForEach(videos.filter { ($0.season ?? 0) == season }
                            .sorted { ($0.episode ?? $0.number ?? 0) < ($1.episode ?? $1.number ?? 0) }, id: \.self) { video in
                            episodeRow(video)
                        }
                    }
                }
            }
        }
        .navigationTitle(meta?.name ?? item.name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard !loaded else { return }
            meta = await store.meta(type: item.type, id: item.id)
            loaded = true
        }
    }

    private func episodeRow(_ video: MetaDetail.Video) -> some View {
        let context = PlaybackContext(item: item, videoID: video.id,
                                      title: "\(meta?.name ?? item.name) · \(video.label)")
        let seen = watch.isWatched(context)
        return NavigationLink {
            StreamsView(context: context)
        } label: {
            HStack {
                Text(video.label).foregroundStyle(seen ? .secondary : .primary)
                Spacer()
                if seen {
                    Image(systemName: "checkmark.circle.fill").accessibilityLabel("Zhlédnuto")
                }
            }
        }
        .swipeActions {
            Button(seen ? "Nezhlédnuto" : "Zhlédnuto", systemImage: seen ? "eye.slash" : "eye") {
                watch.setWatched(!seen, context)
            }
        }
    }
}
