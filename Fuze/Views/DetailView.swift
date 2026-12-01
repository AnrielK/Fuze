import SwiftUI

struct DetailView: View {
    @Environment(AddonStore.self) private var store
    @Environment(WatchStore.self) private var watch
    @Environment(TMDBSettings.self) private var tmdb
    let item: MetaPreview

    @State private var meta: MetaDetail?
    @State private var loaded = false
    @State private var info: TMDBInfo?
    @State private var episodes: [Int: [Int: TMDBEpisode]] = [:]
    @State private var tmdbError: String?

    private var videos: [MetaDetail.Video] { meta?.videos?.compactMap(\.value) ?? [] }
    private var seasons: [Int] { Set(videos.map { $0.season ?? 0 }).sorted() }

    var body: some View {
        List {
            Section {
                AsyncImage(url: info?.backdrop ?? (meta?.background ?? item.poster).flatMap(URL.init(string:))) { image in
                    image.resizable().scaledToFit()
                } placeholder: {
                    Rectangle().fill(.quaternary).aspectRatio(16 / 9, contentMode: .fit)
                }
                .frame(maxWidth: .infinity, maxHeight: 320)
                .listRowInsets(EdgeInsets())

                if !facts.isEmpty { Text(facts).font(.subheadline).foregroundStyle(.secondary) }
                if let description = info?.overview ?? meta?.description { Text(description) }
                if let tmdbError { Text(tmdbError).font(.caption).foregroundStyle(.secondary) }
                if let cast = info?.cast, !cast.isEmpty { CastRow(cast: cast) }
            }

            if !loaded {
                ProgressView()
            } else if item.type != "series" || videos.isEmpty {
                NavigationLink {
                    StreamsView(context: PlaybackContext(item: item, videoID: item.id, title: displayName))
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
        .navigationTitle(displayName)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard !loaded else { return }
            meta = await store.meta(type: item.type, id: item.id)
            loaded = true
        }
        .task(id: tmdb.credential) { await loadTMDB() }
    }

    private var displayName: String { info?.title ?? meta?.name ?? item.name }

    private var facts: String {
        [meta?.releaseInfo ?? info?.year,
         info?.rating.map { "★ " + $0.formatted(.number.precision(.fractionLength(1))) },
         info?.genres.joined(separator: ", ")]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// TMDB jen doplňuje údaje z addonu; bez klíče nebo při chybě zůstává původní obsah.
    private func loadTMDB() async {
        info = nil
        episodes = [:]
        tmdbError = nil
        guard let client = tmdb.client else { return }
        do {
            guard let found = try await client.info(id: item.id, type: item.type) else { return }
            info = found
            guard found.isSeries else { return }
            // Seznam řad se bere z addonu, ten se může načíst později než TMDB.
            while !loaded { try await Task.sleep(for: .milliseconds(200)) }
            for season in seasons {
                // Chybějící řada na TMDB nesmí zastavit ostatní.
                if let list = try? await client.season(found.id, season) { episodes[season] = list }
            }
        } catch {
            if !Task.isCancelled { tmdbError = "TMDB: \(error.localizedDescription)" }
        }
    }

    private func episodeRow(_ video: MetaDetail.Video) -> some View {
        let context = PlaybackContext(item: item, videoID: video.id,
                                      title: "\(meta?.name ?? item.name) · \(video.label)")
        let seen = watch.isWatched(context)
        let number = video.episode ?? video.number ?? 0
        let extra = episodes[video.season ?? 0]?[number]
        return NavigationLink {
            StreamsView(context: context)
        } label: {
            HStack {
                if let still = extra?.still {
                    AsyncImage(url: still) { $0.resizable().scaledToFill() } placeholder: {
                        Rectangle().fill(.quaternary)
                    }
                    .frame(width: 96, height: 54)
                    .clipShape(.rect(cornerRadius: 8))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(extra?.name.map { "\(number). \($0)" } ?? video.label)
                        .foregroundStyle(seen ? .secondary : .primary)
                    if let overview = extra?.overview {
                        Text(overview).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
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
