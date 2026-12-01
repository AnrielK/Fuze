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
    @State private var season: Int?
    @State private var expanded = false

    private var videos: [MetaDetail.Video] { meta?.videos?.compactMap(\.value) ?? [] }
    /// Speciály (řada 0) až na konec.
    private var seasons: [Int] {
        Set(videos.map { $0.season ?? 0 }).sorted { ($0 == 0 ? Int.max : $0) < ($1 == 0 ? Int.max : $1) }
    }
    private var isSeries: Bool { item.type == "series" && !videos.isEmpty }
    private var displayName: String { info?.title ?? meta?.name ?? item.name }

    private var art: Showcase {
        var art = Showcase(preview: item)
        if let meta { art.apply(meta) }
        if let info { art.apply(info) }
        return art
    }

    /// Náhled s obrázkem pozadí pro řadu Pokračovat ve sledování.
    private var richItem: MetaPreview {
        MetaPreview(id: item.id, type: item.type, name: displayName, poster: item.poster ?? meta?.poster,
                    background: info?.backdrop?.absoluteString ?? meta?.background ?? item.background,
                    releaseInfo: item.releaseInfo)
    }

    private var movieContext: PlaybackContext {
        PlaybackContext(item: richItem, videoID: item.id, title: displayName)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                ArtHeader(art: art, height: 540, showOverview: false)
                actions.padding(.horizontal)
                if let overview = art.overview {
                    Text(overview)
                        .lineLimit(expanded ? nil : 3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                        .onTapGesture { withAnimation { expanded.toggle() } }
                }
                if let tmdbError {
                    Text(tmdbError).font(.caption).foregroundStyle(.secondary).padding(.horizontal)
                }
                if isSeries { episodesSection }
                if let cast = info?.cast, !cast.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        SectionHeader(title: "Obsazení")
                        CastRow(cast: cast)
                    }
                }
                if let about = info?.about, !about.isEmpty { aboutSection(about) }
            }
            .padding(.bottom, 32)
        }
        .ignoresSafeArea(edges: .top)
        .scrollEdgeEffectHidden(true, for: .top)
        .background(Color.fuzeBackground)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard !loaded else { return }
            meta = await store.meta(type: item.type, id: item.id)
            loaded = true
        }
        .task(id: tmdb.credential) { await loadTMDB() }
    }

    // MARK: Akce

    private struct PlayTarget {
        let context: PlaybackContext
        let label: String
    }

    /// U seriálu rozkoukaný díl, jinak první nezhlédnutý.
    private var playTarget: PlayTarget? {
        guard isSeries else {
            return PlayTarget(context: movieContext,
                              label: watch.position(for: movieContext) > 0 ? "Pokračovat" : "Přehrát")
        }
        if let entry = watch.entries.first(where: { $0.context.item.id == item.id }) {
            return PlayTarget(context: entry.context, label: "Pokračovat")
        }
        let regular = videos.filter { ($0.season ?? 0) > 0 && $0.isReleased }.sorted { $0.order < $1.order }
        guard let video = regular.first(where: { !watch.isWatched(context(for: $0)) }) ?? regular.first ?? videos.first
        else { return nil }
        return PlayTarget(context: context(for: video),
                          label: "Přehrát S\(video.season ?? 0) E\(video.episode ?? video.number ?? 0)")
    }

    private var actions: some View {
        HStack(spacing: 12) {
            if !loaded {
                ProgressView().frame(maxWidth: .infinity, minHeight: 50)
            } else if let target = playTarget {
                NavigationLink {
                    StreamsView(context: target.context)
                } label: {
                    Label(target.label, systemImage: "play.fill")
                        .font(.headline)
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(.white, in: .capsule)
                }
                .buttonStyle(.plain)
            }
            if loaded && !isSeries {
                let seen = watch.isWatched(movieContext)
                Button {
                    watch.setWatched(!seen, movieContext)
                } label: {
                    Image(systemName: seen ? "eye.fill" : "eye").font(.title3).frame(width: 36, height: 36)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel(seen ? "Označit jako nezhlédnuté" : "Označit jako zhlédnuté")
            }
        }
    }

    // MARK: Epizody

    private func seasonName(_ number: Int) -> String {
        number == 0 ? "Speciály" : "\(number). série"
    }

    private func context(for video: MetaDetail.Video) -> PlaybackContext {
        PlaybackContext(item: richItem, videoID: video.id, title: "\(displayName) · \(episodeTitle(video))")
    }

    private func episodeTitle(_ video: MetaDetail.Video) -> String {
        let number = video.episode ?? video.number ?? 0
        return episodes[video.season ?? 0]?[number]?.name.map { "\(number). \($0)" } ?? video.label
    }

    private var episodesSection: some View {
        let current = season ?? seasons.first ?? 0
        let list = videos.filter { ($0.season ?? 0) == current }.sorted { $0.order < $1.order }
        return VStack(alignment: .leading, spacing: 14) {
            Menu {
                ForEach(seasons, id: \.self) { number in
                    Button(seasonName(number)) { season = number }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(seasonName(current)).font(.title3.bold())
                    Image(systemName: "chevron.down").font(.subheadline.bold())
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .glassEffect()
            }
            .padding(.horizontal)

            LazyVStack(spacing: 14) {
                ForEach(list, id: \.self) { episodeRow($0) }
            }
            .padding(.horizontal)
        }
    }

    private func episodeRow(_ video: MetaDetail.Video) -> some View {
        let context = context(for: video)
        let seen = watch.isWatched(context)
        let extra = episodes[video.season ?? 0]?[video.episode ?? video.number ?? 0]
        return NavigationLink {
            StreamsView(context: context)
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Color.clear
                    .frame(width: 130, height: 73)
                    .overlay {
                        AsyncImage(url: extra?.still ?? video.thumbnail.flatMap(URL.init(string:))) {
                            $0.resizable().scaledToFill()
                        } placeholder: {
                            Rectangle().fill(.white.opacity(0.08))
                                .overlay(Image(systemName: "play.fill").foregroundStyle(.secondary))
                        }
                    }
                    .clipShape(.rect(cornerRadius: 10))
                    .overlay(alignment: .bottomTrailing) {
                        if seen {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.white, .green)
                                .padding(4)
                                .accessibilityLabel("Zhlédnuto")
                        }
                    }
                VStack(alignment: .leading, spacing: 4) {
                    Text(episodeTitle(video)).font(.subheadline.weight(.semibold)).lineLimit(2)
                    if let overview = extra?.overview ?? video.overview {
                        Text(overview).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                    }
                }
                .foregroundStyle(seen ? .secondary : .primary)
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(seen ? "Označit jako nezhlédnuté" : "Označit jako zhlédnuté",
                   systemImage: seen ? "eye.slash" : "eye") {
                watch.setWatched(!seen, context)
            }
        }
    }

    // MARK: Informace

    private func aboutSection(_ rows: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Informace").font(.title2.bold())
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    if index > 0 { Divider() }
                    LabeledContent(row.0, value: row.1).padding(.vertical, 10)
                }
            }
        }
        .padding(.horizontal)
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
            for number in seasons {
                // Chybějící řada na TMDB nesmí zastavit ostatní.
                if let list = try? await client.season(found.id, number) { episodes[number] = list }
            }
        } catch {
            if !Task.isCancelled { tmdbError = "TMDB: \(error.localizedDescription)" }
        }
    }
}
